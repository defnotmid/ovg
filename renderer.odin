package ovg

import "base:runtime"
import "core:mem"

// A renderer draws canvases' frames through a backend, on the backend's
// thread: it holds the backings of every image and program its canvases
// name (Image_Store: a slot table per canvas, and the keyed images by key)
// and applies each frame's logged image and program work before drawing
// it. Canvases record on any thread (canvas_init with renderer_target), and
// several may feed one renderer: one canvas's frames render in the order
// taken, different canvases' in whatever order the caller plays them.
// Several renderers may share one backend, on its thread. A direct canvas is
// one whose caller renders at once: renderer_flush.
Renderer :: struct {
	allocator: mem.Allocator,
	backend:   Backend,
	images:    Image_Store,
	// Lazily initialized warm maker for `renderer_make_image`.
	maker:       Image_Maker,
	maker_ready: bool,
	// Backend programs by owner, then by the canvas's program slot.
	programs:  [dynamic][dynamic]Program_Entry,
	// Shared programs' backend programs by key (create_program_shared).
	program_keys: map[u64]Backend_Program,
	// Owners handed out (renderer_target); owner 0 is never a canvas's.
	owners:    u32,
	// A frame's programs, run for run, while it draws.
	run_programs: [dynamic]Backend_Program,
}

// A canvas program's backend program; `shared` when it is a key's, which
// the canvas only names.
Program_Entry :: struct {
	program: Backend_Program,
	shared:  bool,
}

// What a canvas needs of its renderer, made by renderer_target: the
// backend's capabilities, which decide how a frame is recorded, and the
// canvas's owner index, which its ids carry. A plain value: a canvas keeps
// no pointer to its renderer, so either may be destroyed first.
Target :: struct {
	owner: u32,
	// Backend.transient_by_lifetime: a pool of `.Transient` images hands
	// out a fresh image for each use in a frame.
	transient_by_lifetime: bool,
	// The backend runs custom programs (create_program).
	programs: bool,
}

// A creation a frame's apply couldn't make (renderer_apply).
Render_Failure :: struct {
	image:   Image_Id,
	program: Program_Id,
	error:   Error,
}

renderer_init :: proc(r: ^Renderer, backend: Backend, allocator := context.allocator) {
	r^ = {allocator = allocator, backend = backend, owners = 1}
	image_store_init(&r.images, backend, allocator)
	r.programs = make([dynamic][dynamic]Program_Entry, allocator)
	r.program_keys = make(map[u64]Backend_Program, allocator)
	r.run_programs = make([dynamic]Backend_Program, allocator)
}

renderer_destroy :: proc(r: ^Renderer) {
	if r.maker_ready {
		image_maker_destroy(&r.maker)
		r.maker_ready = false
	}
	// Every owner that made an image or a program: a canvas may make
	// programs and no image.
	for o in 0 ..< max(len(r.images.owners), len(r.programs)) {
		renderer_free_owner(r, u32(o))
	}
	delete(r.images.owners)
	for &s in r.images.published.slots {
		if s.occupied && !s.value.borrowed && r.backend.retire_image != nil {
			r.backend.retire_image(r.backend.data, {s.value.info, s.value.image, s.value.ready}, true)
		}
	}
	slot_map_destroy(&r.images.published)
	for &s in r.images.keyed.slots {
		if s.occupied && !s.value.borrowed {
			r.backend.delete_image(r.backend.data, s.value.image, {})
		}
	}
	slot_map_destroy(&r.images.keyed)
	delete(r.images.keys)
	for _, p in r.program_keys {
		if r.backend.delete_program != nil {
			r.backend.delete_program(r.backend.data, p)
		}
	}
	delete(r.program_keys)
	delete(r.programs)
	delete(r.run_programs)
	r^ = {}
}

// ---- device images --------------------------------------------------------------------

// Prepares `m` to make and upload device images on any thread (e.g. a
// `work.Pool` worker) for `r`. One maker at a time per caller/worker thread.
image_maker_init :: proc(m: ^Image_Maker, r: ^Renderer, allocator := context.allocator) -> Error {
	m^ = {}
	if r == nil || r.backend.maker_init == nil {
		return .Unsupported_Operation
	}
	state, err := r.backend.maker_init(r.backend.data, allocator)
	if err != nil {
		return err
	}
	m^ = {backend = r.backend, allocator = allocator, state = state}
	return nil
}

// Makes a device image from `src` (and optional mip chain) on any thread
// without taking a render-thread lock during pixel copy/upload. `make_image`
// always takes ownership of `reuse`: when `reuse` is an owned image whose
// width, height, format, and mip levels match `src` and `flags`, `make_image`
// waits on `reuse.ready` on this thread and uploads into its existing backing
// without allocating a new texture or buffer; otherwise (on mismatch or on
// error), it waits on `reuse.ready` on this thread and frees `reuse`. A
// borrowed host texture (`wrap_texture`) is never freed.
make_image :: proc(m: ^Image_Maker, src: Image_Source, flags: Image_Flags = {}, reuse: Device_Image = {}) -> (Device_Image, Error) {
	if m == nil || m.backend.maker_make == nil {
		return {}, .Unsupported_Operation
	}
	return m.backend.maker_make(m.backend.data, m.state, src, flags, reuse)
}

// Destroys `m`, waiting for any in-flight upload submitted through it.
image_maker_destroy :: proc(m: ^Image_Maker) {
	if m == nil || m.backend.maker_destroy == nil {
		return
	}
	m.backend.maker_destroy(m.backend.data, m.state)
	m^ = {}
}

// Publishes a made `Device_Image` or `wrap_texture` onto `r` (render thread),
// returning the `Image_Id` canvases draw with from frames recorded after
// `img.ready`.
image_publish :: proc(r: ^Renderer, img: Device_Image) -> Image_Id {
	if r == nil || (img.backing.pixels == nil && img.backing.handle == 0 && img.backing.user == nil) {
		return {}
	}
	borrowed := img.backing.user != nil
	key := slot_map_insert(&r.images.published, Image_Entry {
		info     = img.info,
		image    = img.backing,
		ready    = img.ready,
		borrowed = borrowed,
	})
	assert(key.idx < IMAGE_SLOTS, "published image count exceeds slot range")
	if r.backend.mark_published != nil {
		r.backend.mark_published(r.backend.data)
	}
	return {key, img.info}
}

// Replaces published image `id`'s backing with `img` on the render thread
// so a caller can cycle a small ring of reusable backings for video or dynamic
// textures, returning the updated handle (carrying the new `img.info`) and the
// previous `Device_Image` with `previous.ready` set to the latest submitted
// GPU timeline point so a worker can wait and `reuse` it. If `id`'s size or
// format changed, frames recorded against the old `id` skip drawing it.
image_replace :: proc(r: ^Renderer, id: Image_Id, img: Device_Image) -> (updated: Image_Id, previous: Device_Image) {
	if r == nil || image_id_owner(id) != 0 {
		return {}, img
	}
	e := slot_map_get(&r.images.published, id.key)
	if e == nil {
		return {}, img
	}
	pt := r.backend.current_point(r.backend.data) if r.backend.current_point != nil else 0
	previous = {info = e.info, backing = e.image, ready = max(e.ready, pt)}
	e.info = img.info
	e.image = img.backing
	e.ready = img.ready
	e.borrowed = img.backing.user != nil
	if r.backend.mark_published != nil {
		r.backend.mark_published(r.backend.data)
	}
	return {id.key, img.info}, previous
}

// Frees either a published `Image_Id` or an unpublished/retired `Device_Image`
// on the render thread (retiring GPU textures on the timeline and freeing CPU
// memory at once).
image_destroy :: proc {
	image_destroy_id,
	image_destroy_pending,
}

image_destroy_id :: proc(r: ^Renderer, id: Image_Id) {
	if r == nil || image_id_owner(id) != 0 {
		return
	}
	e, ok := slot_map_remove(&r.images.published, id.key)
	if ok && !e.borrowed && r.backend.retire_image != nil {
		r.backend.retire_image(r.backend.data, {e.info, e.image, e.ready}, true)
	}
}

image_destroy_pending :: proc(r: ^Renderer, img: Device_Image) {
	if r == nil || img.backing.user != nil {
		return
	}
	if (img.backing.pixels != nil || img.backing.handle != 0) && r.backend.retire_image != nil {
		r.backend.retire_image(r.backend.data, img, false)
	}
}

// Convenience render-thread image creation using `r`'s warm `Image_Maker`
// and `image_publish`.
renderer_make_image :: proc(r: ^Renderer, src: Image_Source, flags: Image_Flags = {}) -> (id: Image_Id, err: Error) {
	if r == nil {
		return {}, .Unsupported_Operation
	}
	if !r.maker_ready {
		image_maker_init(&r.maker, r, r.allocator) or_return
		r.maker_ready = true
	}
	img := make_image(&r.maker, src, flags) or_return
	return image_publish(r, img), nil
}

// Creates a published render target (cleared to transparent before first read
// or draw) on `r`'s thread, for `set_render_target`, `filter_image`, and
// `run_program`. `.Generate_Mipmaps` is rejected.
renderer_create_target :: proc(r: ^Renderer, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> (id: Image_Id, err: Error) {
	if r == nil || r.backend.create_target == nil || .Generate_Mipmaps in flags {
		return {}, .Unsupported_Operation
	}
	if format == {} {
		return {}, .Unsupported_Format
	}
	info := Image_Info{flags - {.Transient}, width, height, format}
	img := r.backend.create_target(r.backend.data, info) or_return
	return image_publish(r, img), nil
}

// A canvas's target on this renderer: a new owner index each call. Call on
// the renderer's thread; the target goes to canvas_init on any thread. A
// renderer hands out at most 65,535 owners in its life (they aren't
// reused, so a dead canvas's ids never name a later canvas's images), and
// the next call fails even with assertions off, where an owner would wrap
// into another's ids: a host that makes canvases for days scopes its
// renderer to what they draw (a document, a script's load).
renderer_target :: proc(r: ^Renderer) -> Target {
	ensure(r.owners < 1 << 16, "a renderer hands out at most 65,535 canvas owners")
	owner := r.owners
	r.owners += 1
	return {owner = owner, transient_by_lifetime = r.backend.transient_by_lifetime, programs = r.backend.create_program != nil}
}

// Frees what canvas `owner` made and didn't release: its images and
// programs (not keyed images' backings or shared programs, which other
// canvases may name). No frame of that owner renders after the call;
// frames recorded and never rendered are fine, as their work never
// applied. The owner isn't handed out again (renderer_target), so a
// long-lived renderer keeps its canvases rather than making one per frame.
// A renderer that lives as long as its canvases needs none of this:
// renderer_destroy frees it all.
renderer_release_canvas :: proc(r: ^Renderer, owner: u32) {
	renderer_free_owner(r, owner)
}

@(private = "file")
renderer_free_owner :: proc(r: ^Renderer, owner: u32) {
	if int(owner) < len(r.images.owners) {
		t := &r.images.owners[owner]
		for &s in t.slots {
			if s.occupied && !s.value.virtual && !s.value.keyed && !s.value.borrowed {
				r.backend.delete_image(r.backend.data, s.value.image, {})
			}
		}
		slot_map_destroy(t)
	}
	if int(owner) < len(r.programs) {
		for p in r.programs[owner] {
			if p.program != {} && !p.shared && r.backend.delete_program != nil {
				r.backend.delete_program(r.backend.data, p.program)
			}
		}
		delete(r.programs[owner])
		r.programs[owner] = {}
	}
}

// The owner's slot table, made on its first image.
@(private = "file")
renderer_owner_images :: proc(r: ^Renderer, owner: u32) -> ^Slot_Map(Image_Entry) {
	for len(r.images.owners) <= int(owner) {
		t: Slot_Map(Image_Entry)
		slot_map_init(&t, r.allocator)
		append(&r.images.owners, t)
	}
	return &r.images.owners[owner]
}

// Applies frame `f`'s image and program work, in the order it was logged.
// Returns the first creation it couldn't make, and appends each to
// `failures` when given (nothing is allocated when nothing fails): such an
// id stays unbacked, and draws of it draw nothing.
renderer_apply :: proc(r: ^Renderer, f: ^Frame, failures: ^[dynamic]Render_Failure = nil) -> (first: Error) {
	fail :: proc(first: ^Error, failures: ^[dynamic]Render_Failure, f: Render_Failure) {
		if first^ == nil {
			first^ = f.error
		}
		if failures != nil {
			append(failures, f)
		}
	}
	b := r.backend
	for op in f.program_ops {
		owner := image_id_owner({key = op.key})
		for len(r.programs) <= int(owner) {
			append(&r.programs, nil)
		}
		list := &r.programs[owner]
		slot := op.key.idx & (IMAGE_SLOTS - 1)
		for len(list) <= int(slot) {
			append(list, Program_Entry{})
		}
		if e := list[slot]; e.program != {} && !e.shared && b.delete_program != nil {
			// Deleted, or a reused slot whose old program is gone.
			b.delete_program(b.data, e.program)
		}
		list[slot] = {}
		if op.delete {
			continue
		}
		if p, found := r.program_keys[op.shared_key]; op.shared && found {
			list[slot] = {p, true}
			continue
		}
		if b.create_program == nil {
			fail(&first, failures, {program = {op.key}, error = .Unsupported_Operation})
			continue
		}
		p, err := b.create_program(b.data, program_op_desc(f, op))
		if err != nil {
			fail(&first, failures, {program = {op.key}, error = err})
			continue
		}
		if op.shared {
			r.program_keys[op.shared_key] = p
		}
		list[slot] = {p, op.shared}
	}
	s := &r.images
	for op in f.image_ops {
		pixels := op.borrowed if op.borrowed != nil else f.pixels[op.copied.start:][:op.copied.count]
		src := Image_Source{op.info.format, pixels, op.width, op.height, 0}
		t := renderer_owner_images(r, image_id_owner(op.id))
		slot := image_id_slot(op.id)
		switch op.kind {
		case .Alloc:
			img, err := b.alloc_image(b.data, op.info)
			if err != nil {
				fail(&first, failures, {image = op.id, error = err})
				continue
			}
			slot_map_put(t, slot, Image_Entry{info = op.info, image = img})
		case .Realloc:
			if e := slot_map_get(t, slot); e != nil && !e.borrowed && !e.virtual && !e.keyed {
				b.delete_image(b.data, e.image, op.id)
				slot_map_remove(t, slot)
			}
			img, err := b.alloc_image(b.data, op.info)
			if err != nil {
				fail(&first, failures, {image = op.id, error = err})
				continue
			}
			slot_map_put(t, slot, Image_Entry{info = op.info, image = img})
		case .Update:
			if e := image_store_entry(s, op.id); e != nil && !e.virtual {
				target := image_store_backing(s, e) if e.keyed else e
				if target != nil {
					b.update_image(b.data, &target.image, target.info, src, op.x, op.y)
				}
			}
		case .Remove:
			if e, ok := slot_map_remove(t, slot); ok && !e.virtual && !e.keyed && !e.borrowed {
				b.delete_image(b.data, e.image, op.id)
			}
		case .Keyed:
			if err := renderer_keyed(r, op, src); err != nil {
				fail(&first, failures, {image = op.id, error = err})
				continue
			}
			slot_map_put(t, slot, Image_Entry{info = op.info, keyed = true, key = op.key, at = s.keys[op.key]})
		case .Stand_In:
			slot_map_put(t, slot, Image_Entry{info = op.info, virtual = true, stands_for = op.stands_for})
		}
	}
	return
}

// Makes the backing under a keyed op's key when there is none: from its
// pixels (borrowed outright on a backend that reads images from memory),
// or empty. A key already made must have the op's size and format.
@(private = "file")
renderer_keyed :: proc(r: ^Renderer, op: Image_Op, src: Image_Source) -> Error {
	s := &r.images
	b := r.backend
	if at, found := s.keys[op.key]; found {
		if e := slot_map_get(&s.keyed, at); e != nil {
			if e.info.width != op.info.width || e.info.height != op.info.height || e.info.format != op.info.format {
				return .Image_Update_With_Different_Format
			}
			return nil
		}
	}
	e := Image_Entry{info = op.info, key = op.key}
	has_pixels := op.borrowed != nil || op.copied.count > 0
	if b.memory_images && op.borrowed != nil {
		e.image = {pixels = op.borrowed}
		e.borrowed = true
	} else {
		img, err := b.alloc_image(b.data, op.info)
		if err != nil {
			return err
		}
		if has_pixels {
			if uerr := b.update_image(b.data, &img, op.info, src, 0, 0); uerr != nil {
				b.delete_image(b.data, img, {})
				return uerr
			}
		}
		e.image = img
	}
	s.keys[op.key] = slot_map_insert(&s.keyed, e)
	return nil
}

// Frees the keyed image under `key` at once. That no frame still to render
// names it is the caller's to know (the renderer can't see frames queued
// on recording threads). Releasing a key never made, or already released,
// does nothing. Canvases' ids for it stay theirs: drawn, they draw nothing
// until a frame makes the key again.
renderer_release :: proc(r: ^Renderer, key: u64) {
	at, found := r.images.keys[key]
	if !found {
		return
	}
	delete_key(&r.images.keys, key)
	if e, ok := slot_map_remove(&r.images.keyed, at); ok && !e.borrowed {
		r.backend.delete_image(r.backend.data, e.image, {})
	}
}

// Draws frame `f`, its work applied (renderer_apply). `output` is
// backend-specific (for ovg/gpu an `Output`, whose recorder, when it has
// one, the frame is recorded into and not submitted; 0 renders offscreen).
renderer_draw :: proc(r: ^Renderer, f: ^Frame, output: Render_Output = 0) {
	r.backend.set_size(r.backend.data, f.width, f.height, f.dpi)
	clear(&r.run_programs)
	for run in f.runs {
		append(&r.run_programs, renderer_program(r, run.program))
	}
	r.backend.render(r.backend.data, output, &r.images, frame_backend_view(f, r.run_programs[:]))
}

// The backend program behind `id`; zero when it isn't made.
@(private)
renderer_program :: proc(r: ^Renderer, id: Program_Id) -> Backend_Program {
	owner := image_id_owner({key = id.key})
	slot := id.key.idx & (IMAGE_SLOTS - 1)
	if int(owner) >= len(r.programs) || int(slot) >= len(r.programs[owner]) {
		return {}
	}
	return r.programs[owner][slot].program
}

// Applies the image and program work canvas `c` has logged so far, now,
// ahead of its frame's draws (renderer_flush applies the rest): the images
// and programs it created exist in the renderer once it returns, so the
// caller can write an image (renderer_update_image, or
// renderer_image_pixels on the software backend), find its texture
// (vgg.image_texture) or see a creation fail before the frame draws. An
// image created empty and written this way is copied once, where pixels
// given to create_image are copied into the frame and again by the render.
// For a canvas recording on the renderer's thread; `c` was made with this
// renderer's target.
renderer_apply_canvas :: proc(r: ^Renderer, c: ^Canvas, failures: ^[dynamic]Render_Failure = nil) -> Error {
	f := Frame {
		image_ops     = c.images.ops,
		pixels        = c.images.pixels,
		program_ops   = c.program_ops,
		program_bytes = c.program_bytes,
	}
	err := renderer_apply(r, &f, failures)
	clear(&c.images.ops)
	clear(&c.images.pixels)
	clear(&c.program_ops)
	clear(&c.program_bytes)
	return err
}

// An image of canvas `c` holding `src`, made now on the renderer's thread:
// created empty on the canvas, the canvas's logged work applied
// (renderer_apply_canvas, its failures to `failures`) and `src` written by
// the renderer (renderer_update_image). The pixels are copied once and the
// canvas's frame never holds them, where create_image copies them into
// the frame, the render copies them again, and the frame keeps that much
// capacity for the canvas's life. For a canvas recording on the
// renderer's thread (a direct caller decoding page or screen images); a
// canvas on another thread uses create_image. On failure the image is
// deleted and its error returned.
renderer_create_image :: proc(r: ^Renderer, c: ^Canvas, src: Image_Source, flags: Image_Flags = {}, failures: ^[dynamic]Render_Failure = nil) -> (Image_Id, Error) {
	id, err := create_image_empty(c, src.width, src.height, src.format, flags)
	if err != nil {
		return {}, err
	}
	applied := renderer_apply_canvas(r, c, failures)
	if err = renderer_update_image(r, id, src, 0, 0); err != nil {
		delete_image(c, id)
		// Not made: the apply's failure says why.
		return {}, applied if err == .Image_Id_Not_Found && applied != nil else err
	}
	return id, nil
}

// renderer_apply, then renderer_draw.
renderer_render :: proc(r: ^Renderer, f: ^Frame, output: Render_Output = 0, failures: ^[dynamic]Render_Failure = nil) -> Error {
	err := renderer_apply(r, f, failures)
	renderer_draw(r, f, output)
	return err
}

// Renders canvas `c`'s frame as it stands and starts its next: its work
// applied and its frame drawn from the canvas's own arrays, which are then
// cleared (canvas_take hands them over instead). Call on the renderer's
// thread; `c` was made with this renderer's target.
renderer_flush :: proc(r: ^Renderer, c: ^Canvas, output: Render_Output = 0, failures: ^[dynamic]Render_Failure = nil) -> Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	f := canvas_lend(c)
	err := renderer_render(r, &f, output, failures)
	canvas_lent_done(c)
	return err
}

// A copy of the screen the last frame drew, as RGBA8, top-down.
renderer_screenshot :: proc(r: ^Renderer, allocator := context.allocator) -> (Screenshot, Error) {
	if r.backend.screenshot == nil {
		return {}, .Unsupported_Operation
	}
	return r.backend.screenshot(r.backend.data, allocator)
}

// Image `id`'s texels as stored, tightly packed (RGBA16F: four f16 a
// pixel), as of the last frame drawn.
renderer_read_image :: proc(r: ^Renderer, id: Image_Id, allocator := context.allocator) -> ([]u8, Error) {
	e, ok := image_store_get(&r.images, id)
	if !ok || e.virtual {
		return nil, .Image_Id_Not_Found
	}
	if r.backend.read_image == nil {
		return nil, .Unsupported_Operation
	}
	return r.backend.read_image(r.backend.data, e.image, e.info, allocator)
}

// Writes `src` into image `id` at (x, y) now, on the renderer's thread:
// content only the render side makes (decoded video). The pixels are copied
// before it returns. Write after the frame that makes the image is applied
// (renderer_apply) and before the frame that reads it draws.
renderer_update_image :: proc(r: ^Renderer, id: Image_Id, src: Image_Source, x, y: u32) -> Error {
	e := image_store_entry(&r.images, id)
	if e == nil || e.virtual {
		return .Image_Id_Not_Found
	}
	if e.keyed {
		e = image_store_backing(&r.images, e)
		if e == nil {
			return .Image_Id_Not_Found
		}
	}
	if x + src.width > e.info.width || y + src.height > e.info.height {
		return .Image_Update_Out_Of_Bounds
	}
	if src.format != e.info.format {
		return .Image_Update_With_Different_Format
	}
	// Levels come from the whole of level 0, as update_image's.
	if .Generate_Mipmaps in e.info.flags && (x != 0 || y != 0 || src.width != e.info.width || src.height != e.info.height) {
		return .Unsupported_Operation
	}
	return r.backend.update_image(r.backend.data, &e.image, e.info, src, x, y)
}

// Image `id`'s texels as stored on a backend that reads images from
// memory (Backend.memory_images: the software backend), tightly packed, as
// of the last frame drawn: valid until the image is next updated,
// reallocated, removed or drawn into. False on another backend, for no such
// image, or for a transient one (its pixels are lent for one render).
renderer_image_pixels :: proc(r: ^Renderer, id: Image_Id) -> (Image_Source, bool) {
	if !r.backend.memory_images {
		return {}, false
	}
	e, ok := image_store_get(&r.images, id)
	if !ok || e.virtual || .Transient in e.info.flags {
		return {}, false
	}
	n := int(e.info.width) * int(e.info.height) * int(bytes_per_pixel(e.info.format))
	if len(e.image.pixels) < n {
		return {}, false
	}
	return {e.info.format, e.image.pixels[:n], e.info.width, e.info.height, 0}, true
}
