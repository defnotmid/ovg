package ovg

import "base:runtime"
import "core:mem"
import work "deps:oplat/work"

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
	r.images = {backend = backend}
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

// Prepares `m` to make images for `r` on the calling thread, on any thread:
// one maker per thread that makes images (on an Async's threads, a table
// of them indexed by work.worker_idx).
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

// Makes an image from `src` (with its mip chain under .Generate_Mipmaps) on
// any thread: any canvas of the renderer draws it, in frames recorded once
// this returns. Nothing of the render thread's is taken or waited for.
//
// `make_image` takes `reuse`, an image no frame still draws (image_reusable):
// when its size, format and levels match, the pixels go into its backing
// (waited for on this thread) and the result is that image again; otherwise
// it is freed.
make_image :: proc(m: ^Image_Maker, src: Image_Source, flags: Image_Flags = {}, reuse: Image = {}) -> (Image, Error) {
	if m == nil || m.backend.maker_make == nil {
		return {}, .Unsupported_Operation
	}
	return m.backend.maker_make(m.backend.data, m.state, src, flags, reuse)
}

// Frees the staging memory `m` keeps warm between makes (on a GPU backend,
// the size of the largest image it made with its mip chain, and a third
// of that again for building the chain), waiting for its last upload: for
// a maker gone idle. On the maker's thread. The next make allocates what
// it needs again.
image_maker_release :: proc(m: ^Image_Maker) {
	if m == nil || m.backend.maker_release == nil {
		return
	}
	m.backend.maker_release(m.backend.data, m.state)
}

// Destroys `m`, waiting for any upload submitted through it. Its images
// live on.
image_maker_destroy :: proc(m: ^Image_Maker) {
	if m == nil || m.backend.maker_destroy == nil {
		return
	}
	m.backend.maker_destroy(m.backend.data, m.state)
	m^ = {}
}

// Lets go of `img`, from any thread. Its owner calls this once the last
// frame that draws it has been submitted (a cache: once the scope that
// drew it has closed after that frame's submit); drawing it afterwards is
// the caller's bug, as with any freed handle. The backend frees it when the
// GPU is done with those frames (the software backend: when no render is
// reading it), at its next frame or when it is destroyed. A host's texture
// (wrap_texture) and the zero image are left alone.
image_destroy :: proc(r: ^Renderer, img: Image) {
	if r == nil || r.backend.retire_image == nil {
		return
	}
	if img.backing.kind == .Pixels || img.backing.kind == .Texture {
		r.backend.retire_image(r.backend.data, img)
	}
}

// `img` as make_image's `reuse` takes it: marked with the point the frames
// drawn so far finish at. Call on the render thread once the last frame
// that draws `img` has been submitted, then hand it to the thread that
// makes the next: a stream (a video's planes) cycles a few backings this
// way without making a texture a frame.
image_reusable :: proc(r: ^Renderer, img: Image) -> Image {
	img := img
	if r != nil && r.backend.current_point != nil {
		img.ready = max(img.ready, r.backend.current_point(r.backend.data))
	}
	return img
}

// make_image on the renderer's own maker, for the render thread.
renderer_make_image :: proc(r: ^Renderer, src: Image_Source, flags: Image_Flags = {}, reuse: Image = {}) -> (img: Image, err: Error) {
	if r == nil {
		return {}, .Unsupported_Operation
	}
	if !r.maker_ready {
		image_maker_init(&r.maker, r, r.allocator) or_return
		r.maker_ready = true
	}
	return make_image(&r.maker, src, flags, reuse)
}

// An image to draw into (set_render_target, filter_image, run_program),
// transparent until then. Call on the render thread. `.Generate_Mipmaps`
// is rejected.
renderer_create_target :: proc(r: ^Renderer, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> (img: Image, err: Error) {
	if r == nil || r.backend.create_target == nil || .Generate_Mipmaps in flags {
		return {}, .Unsupported_Operation
	}
	if format == {} {
		return {}, .Unsupported_Format
	}
	return r.backend.create_target(r.backend.data, Image_Info{flags, width, height, format})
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
//
// Lane code, as renderer_render and renderer_flush are: on a plain thread
// it draws alone; called by every lane of a lane program (oplat's
// work.run_lanes, or a wide task of an Async) with the same arguments,
// lane 0 does the frame's serial work, every lane takes its share of the
// parallel stages (the software backend's bands), and all return
// together. Lane 0's result is the one that counts.
//
// `slots` are the images the frame's slot images name for this draw
// (slot_image).
renderer_draw :: proc(r: ^Renderer, f: ^Frame, output: Render_Output = 0, slots: []Image = nil) -> (err: Error) {
	lane, _ := work.lane_here()
	programs: []Backend_Program
	if lane == 0 {
		r.backend.set_size(r.backend.data, f.width, f.height, f.dpi)
		clear(&r.run_programs)
		for run in f.runs {
			append(&r.run_programs, renderer_program(r, run.program))
		}
		programs = r.run_programs[:]
		r.images.slots = slots
	}
	// Lane 0 alone reads the programs and the store; the others walk the
	// frame's commands to the stages it hands them.
	err = r.backend.render(r.backend.data, output, &r.images, frame_backend_view(f, programs))
	// The frame is the lanes' until all have left it.
	work.lane_sync()
	if lane == 0 {
		r.images.slots = nil
	}
	return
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
renderer_render :: proc(r: ^Renderer, f: ^Frame, output: Render_Output = 0, failures: ^[dynamic]Render_Failure = nil, slots: []Image = nil) -> Error {
	err: Error
	if lane, _ := work.lane_here(); lane == 0 {
		err = renderer_apply(r, f, failures)
	}
	draw_err := renderer_draw(r, f, output, slots)
	return err if err != nil else draw_err
}

// Renders canvas `c`'s frame as it stands and starts its next: its work
// applied and its frame drawn from the canvas's own arrays, which are then
// cleared (canvas_take hands them over instead). Call on the renderer's
// thread; `c` was made with this renderer's target.
renderer_flush :: proc(r: ^Renderer, c: ^Canvas, output: Render_Output = 0, failures: ^[dynamic]Render_Failure = nil) -> Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	// Lane 0 lends the canvas's frame, and every lane renders that one.
	// The lanes read it through a pointer (one sync point) and nothing
	// writes it until they have all left renderer_draw.
	lane, _ := work.lane_here()
	lent: Frame
	f := &lent
	if lane == 0 {
		lent = canvas_lend(c)
	}
	work.lane_broadcast(&f)
	err := renderer_render(r, f, output, failures)
	if lane == 0 {
		canvas_lent_done(c)
	}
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
renderer_read_image :: proc(r: ^Renderer, id: Image, allocator := context.allocator) -> ([]u8, Error) {
	e, ok := image_store_get(&r.images, id)
	if !ok {
		return nil, .Image_Not_Found
	}
	if r.backend.read_image == nil {
		return nil, .Unsupported_Operation
	}
	return r.backend.read_image(r.backend.data, e, allocator)
}

// Image `id`'s texels as stored on a backend that reads images from
// memory (Backend.memory_images: the software backend), tightly packed.
// False on another backend, for no image, or for a frame's own image. The
// slice is the image's memory: valid until its owner destroys it.
renderer_image_pixels :: proc(r: ^Renderer, id: Image) -> (Image_Source, bool) {
	if !r.backend.memory_images || image_is_frame(id) {
		return {}, false
	}
	e, ok := image_store_get(&r.images, id)
	if !ok {
		return {}, false
	}
	px := image_pixels(e)
	n := int(e.info.width) * int(e.info.height) * int(bytes_per_pixel(e.info.format))
	if len(px) < n {
		return {}, false
	}
	return {e.info.format, px[:n], e.info.width, e.info.height, 0}, true
}
