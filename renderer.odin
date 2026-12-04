package ovg

import "base:runtime"
import "core:mem"

// A renderer draws canvases' frames through a backend, on the backend's
// thread: it holds the device images (Image_Store) and backend programs its
// canvases name and applies each frame's logged program work before drawing it.
// Canvases record on any thread (canvas_init with renderer_target), and several
// may feed one renderer: one canvas's frames render in the order taken,
// different canvases' in whatever order the caller plays them. Several
// renderers may share one backend, on its thread. A direct canvas is one
// whose caller renders at once: renderer_flush.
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
	// Owners handed out (renderer_target); owner 0 is reserved so program keys
	// never collide with owner-0 slots.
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
// canvas's owner index, which its program ids carry. A plain value: a canvas
// keeps no pointer to its renderer, so either may be destroyed first.
Target :: struct {
	owner:    u32,
	// The backend runs custom programs (create_program).
	programs: bool,
}

// A creation a frame's apply couldn't make (renderer_apply).
Render_Failure :: struct {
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
	for o in 0 ..< len(r.programs) {
		renderer_free_owner(r, u32(o))
	}
	for &s in r.images.entries.slots {
		if s.occupied && s.value.image.user == nil && r.backend.retire_image != nil {
			r.backend.retire_image(r.backend.data, {s.value.info, s.value.image, s.value.ready}, true)
		}
	}
	slot_map_destroy(&r.images.entries)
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
	key := slot_map_insert(&r.images.entries, Image_Entry {
		info  = img.info,
		image = img.backing,
		ready = img.ready,
	})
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
	if r == nil || !image_id_valid(id) || image_id_is_frame(id) {
		return {}, img
	}
	e := slot_map_get(&r.images.entries, id.key)
	if e == nil {
		return {}, img
	}
	pt := r.backend.current_point(r.backend.data) if r.backend.current_point != nil else 0
	previous = {info = e.info, backing = e.image, ready = max(e.ready, pt)}
	e.info = img.info
	e.image = img.backing
	e.ready = img.ready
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
	if r == nil || !image_id_valid(id) || image_id_is_frame(id) {
		return
	}
	e, ok := slot_map_remove(&r.images.entries, id.key)
	if ok && e.image.user == nil && r.backend.retire_image != nil {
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
	info := Image_Info{flags, width, height, format}
	img := r.backend.create_target(r.backend.data, info) or_return
	return image_publish(r, img), nil
}

// A canvas's target on this renderer: a new owner index each call. Call on
// the renderer's thread; the target goes to canvas_init on any thread. A
// renderer hands out at most 65,535 owners in its life (they aren't
// reused, so a dead canvas's ids never name a later canvas's programs), and
// the next call fails even with assertions off, where an owner would wrap
// into another's ids: a host that makes canvases for days scopes its
// renderer to what they draw (a document, a script's load).
renderer_target :: proc(r: ^Renderer) -> Target {
	ensure(r.owners < 1 << 16, "a renderer hands out at most 65,535 canvas owners")
	owner := r.owners
	r.owners += 1
	return {owner = owner, programs = r.backend.create_program != nil}
}

// Frees what canvas `owner` made and didn't release: its programs (not shared
// programs, which other canvases may name). No frame of that owner renders
// after the call. The owner isn't handed out again (renderer_target), so a
// long-lived renderer keeps its canvases rather than making one per frame.
// A renderer that lives as long as its canvases needs none of this:
// renderer_destroy frees it all.
renderer_release_canvas :: proc(r: ^Renderer, owner: u32) {
	renderer_free_owner(r, owner)
}

@(private = "file")
renderer_free_owner :: proc(r: ^Renderer, owner: u32) {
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

// Applies frame `f`'s program work, in the order it was logged.
// Returns the first creation it couldn't make, and appends each to
// `failures` when given (nothing is allocated when nothing fails).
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
		owner := program_id_owner(op.key)
		for len(r.programs) <= int(owner) {
			append(&r.programs, nil)
		}
		list := &r.programs[owner]
		slot := program_id_slot(op.key).idx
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
	return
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
	owner := program_id_owner(id.key)
	slot := program_id_slot(id.key).idx
	if int(owner) >= len(r.programs) || int(slot) >= len(r.programs[owner]) {
		return {}
	}
	return r.programs[owner][slot].program
}

// Applies the program work canvas `c` has logged so far, now, ahead of its
// frame's draws (renderer_flush applies the rest): any programs it created
// exist in the renderer once it returns. For a canvas recording on the
// renderer's thread; `c` was made with this renderer's target.
renderer_apply_canvas :: proc(r: ^Renderer, c: ^Canvas, failures: ^[dynamic]Render_Failure = nil) -> Error {
	f := Frame {
		program_ops   = c.program_ops,
		program_bytes = c.program_bytes,
	}
	err := renderer_apply(r, &f, failures)
	clear(&c.program_ops)
	clear(&c.program_bytes)
	return err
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
	if !ok {
		return nil, .Image_Id_Not_Found
	}
	if r.backend.read_image == nil {
		return nil, .Unsupported_Operation
	}
	return r.backend.read_image(r.backend.data, e.image, e.info, allocator)
}

// Image `id`'s texels as stored on a backend that reads images from
// memory (Backend.memory_images: the software backend), tightly packed.
// False on another backend, for no such image, or for a frame-scoped image.
renderer_image_pixels :: proc(r: ^Renderer, id: Image_Id) -> (Image_Source, bool) {
	if !r.backend.memory_images || image_id_is_frame(id) {
		return {}, false
	}
	e, ok := image_store_get(&r.images, id)
	if !ok {
		return {}, false
	}
	n := int(e.info.width) * int(e.info.height) * int(bytes_per_pixel(e.info.format))
	if len(e.image.pixels) < n {
		return {}, false
	}
	return {e.info.format, e.image.pixels[:n], e.info.width, e.info.height, 0}, true
}
