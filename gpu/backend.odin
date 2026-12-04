// oplat's gpu/ backend for ovg: Vulkan 1.3 on Linux and Windows, Metal 3 on
// macOS, with ovg's shaders compiled by oksl at `init` in gpu/'s layout
// (shaders/push.glsl).
//
// gpu/ tracks nothing, so this backend owns what a driver API would do for
// it. A frame's tables live in a frame slot's memory: one CPU-written slab,
// filled in place, which the slot keeps until the GPU has finished the frame
// that read it. Image uploads wait in the same memory and are copied at the
// head of the next frame (or before a read). A pass, copy or program waits
// behind a barrier when it touches a texture work since the last one
// wrote (or writes one it read); host work, before and after, always does.
// Textures and slabs let go of wait on
// the slot whose frame last could have used them.
package ovg_gpu

import "base:runtime"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"

import cv "deps:ocurves"
import "deps:oksl"
import gpu "deps:oplat/gpu"
import vg ".."

// The fragment shaders (vg.Shader_Unit), each with its motion-blur variant
// where it has one (render.odin).
Frag :: vg.Shader_Unit

// Motion blur (vg.canvas_motion_blur): a frame's velocity, in pixels (the
// shutter's middle minus its opening), and nearness (larger is nearer), as
// `velocity_textures` gives them; and the twins of the targets drawn with
// motion, each pixel (a * velocity, a * nearness, a) by coverage.
VELOCITY_FORMAT :: gpu.Format.RG16_Float
NEARNESS_FORMAT :: gpu.Format.R16_Float
TWIN_FORMAT :: gpu.Format.RGBA16_Float

MAX_FRAMES_IN_FLIGHT :: 4

// A texture backing one image.
Image :: struct {
	texture:  gpu.Texture,
	format:   gpu.Format,
	width:    u32,
	height:   u32,
	flags:    vg.Image_Flags,
	// Its mip levels, level 0 included (vg.image_level_count).
	levels:   u32,
	// The caller's texture (`wrap_texture`), never destroyed here.
	borrowed: bool,
}

// A backend-owned texture kept across frames, with the frame it was last
// used in.
Cached_Texture :: struct {
	image:     Image,
	last_used: u64,
}

// A caller-owned texture to render the screen into, passed to
// `vg.renderer_flush` or `vg.renderer_draw` with `output`: a surface's
// image the host acquired, say. With `recorder`
// set the frame is recorded into it and the host submits it before ovg's
// next frame, or up to `frames_in_flight` frames later; otherwise the
// backend records and submits its own. The backend reads `recorder` until
// then (that frame's render), so it is a recorder that stays put (not a
// local of the render's caller). The backend never
// reads it back: `vg.renderer_screenshot` after such a frame is
// Unsupported_Operation, as a window's image is copied from by nothing, and
// the caller reads its own texture (`read_texture`) when it can.
Output :: struct {
	texture:  gpu.Texture,
	format:   gpu.Format,
	width:    u32,
	height:   u32,
	recorder: ^gpu.Recorder,
}

output :: proc(o: ^Output) -> vg.Render_Output {
	return vg.Render_Output(uintptr(o))
}

// A frame's memory: its recorder, the point its last submit reached, and
// one CPU-written slab holding the uploads staged since that frame and then
// the next frame's tables (render.odin), grown to the largest so far.
// Taken again once the GPU is done with it (slot_settle), when what it
// retired is freed too.
Frame_Slot :: struct {
	recorder: gpu.Recorder,
	ready:    bool,
	// Its last frame not yet waited for (slot_next marks it, slot_settle
	// waits).
	due:      bool,
	point:    gpu.Timeline,
	// A frame recorded into a host's recorder: that recorder and its point
	// before, so the slot's point is the host's next submit.
	host:     ^gpu.Recorder,
	host_was: gpu.Timeline,
	// Which frame that was (Gpu_Backend.frames when it was recorded).
	seq:      u64,
	slab:     gpu.Slab,
	size:     int,
	staged:   int,
	// Uploads staged into the slab, recorded at the next frame's head.
	uploads:  [dynamic]Upload,
}

// A staged copy into a texture level, from the slot's slab at `from`.
Upload :: struct {
	from:    int,
	texture: gpu.Texture,
	region:  gpu.Texture_Region,
}

// A texture or a slab let go of, freed when its slot comes round again and
// the device's newest submit when it was let go of is done: a texture of
// a device shared between threads may be sampled by another's work.
Retired :: struct {
	texture: gpu.Texture,
	slab:    gpu.Slab,
	after:   gpu.Timeline,
	// Gpu_Backend.frames when it was let go of: the frames that may read it
	// are numbered at most this (sweep_retired).
	frame:   u64,
}

@(private)
State_Frac :: struct {
	box:    [4]f32,
	active: bool,
}

Gpu_Backend :: struct {
	allocator:        mem.Allocator,
	device:           ^gpu.Device,
	owns_device:      bool,
	// Each unit's vertex and fragment code, [1] its motion variant, and the
	// vertex shader of custom programs.
	shaders:          [Frag][2]Unit_Shaders,
	program_vert:     gpu.Shader,
	shapes:           Shape_Store,
	screen_width:     u32,
	screen_height:    u32,
	// Default screen target, rendered into when a frame gets no output.
	offscreen:        ^Image,
	// The last frame's screen when the backend's own (`offscreen`), for
	// screenshot; none after a frame into a caller's Output.
	last_screen:      Image,
	// The frame slots (slot_count of them in use) and the current one.
	slots:            [MAX_FRAMES_IN_FLIGHT + 1]Frame_Slot,
	// The frames recorded so far, a host's too.
	frames:           u64,
	slot_count:       int,
	slot:             int,
	// Readback memory (read_texture), grown to the largest read.
	readback:         gpu.Slab,
	readback_size:    int,
	// Motion blur: the twins of the frame's twinned targets (`twin_of`), and
	// the velocity and nearness of the last frame drawn with motion
	// (`velocity_textures`).
	twins:            [dynamic]Cached_Texture,
	twin_of:          [dynamic]Twin_Of,
	velocity:         ^Image,
	nearness:         ^Image,
	motion_frame:     bool,
	// The intermediates of image filters (`scratch_image`) and per-frame
	// pooled targets / uploads; unused ones are freed after a while.
	scratch:          [dynamic]Cached_Texture,
	target_pool:      [dynamic]Cached_Texture,
	upload_pool:      [dynamic]Cached_Texture,
	target_use:       [dynamic][2]int,
	target_order:     [dynamic][2]int,
	target_live:      [dynamic][2]int,
	frame_entries:    [dynamic]vg.Image,
	// Counts `render` calls.
	frame:            u64,
	// Frames `render` may leave running on the GPU when it returns (0, the
	// default: it waits for each frame; at most MAX_FRAMES_IN_FLIGHT - 1).
	frames_in_flight: int,
	pipelines:        map[Pipeline_Key]gpu.Graphics_Pipeline,
	// The planned frame (render.odin): the quads the backend adds, their
	// blocks (vec4s after the frame's paint rows), and the rows that draw
	// them all.
	quad_rows:        [dynamic]Quad_Row,
	quads:            [dynamic][4]f32,
	rows:             [dynamic]Row,
	// Textures made (create_texture / gpu_create_target) and not yet used:
	// each gets texture_init right before its first use.
	fresh:                [dynamic]gpu.Texture,
	pending_clears:       [dynamic]gpu.Texture,
	// A maker on another thread submitted an upload since the last frame's
	// head (atomic: set there, taken by record_staged).
	needs_upload_barrier: bool,
	retired:              [dynamic]Retired,
	// Device images let go of (vg.image_destroy, any thread) and not yet
	// retired, and the list the render thread retires from (retire_let_go).
	let_go_lock:          sync.Mutex,
	let_go:               [dynamic]vg.Image,
	letting_go:           [dynamic]vg.Image,
	// Recording's hazards (render.odin): the textures written and read
	// since the last barrier, and a pass's reads.
	written:          [dynamic]gpu.Texture,
	read:             [dynamic]gpu.Texture,
	pass_reads:       [dynamic]gpu.Texture,
	// Each frame shape instance's shape, as a word offset in `shapes`, and
	// its scissor's pixels (target pixels x0, y0, x1, y1).
	shape_offsets:    [dynamic]u32,
	shape_clips:      [dynamic][4]f32,
	state_frac:       [dynamic]State_Frac,
	// The frame's own words as the shader reads them (store_place).
	frame_words:      [dynamic]u32,
	frame_at:         [dynamic]u32,
	frame_order:      [dynamic][2]u32,
	grid_builder:     cv.Builder,
	// The frame's group records, after its instances, and their grids.
	groups:           [dynamic]vg.Shader_Instance,
	group_words:      [dynamic]u32,
	group_grid:       vg.Group_Grid_Scratch,
	// What the last `render` recorded.
	stats:            Frame_Stats,
}

// A unit's code for the device: its vertex shader's and its own, compiled
// together so their push blocks agree.
Unit_Shaders :: struct {
	vertex, fragment: gpu.Shader,
}

// A frame's twinned target: its texture, and its twin's index in `twins`.
Twin_Of :: struct {
	target: gpu.Texture,
	twin:   int,
}

// Counts of the GPU work one frame recorded.
Frame_Stats :: struct {
	draws:              int,
	pipeline_binds:     int,
	render_passes:      int,
	barriers:           int,
	// Shape instances drawn, words of shapes uploaded to the store, whether
	// the store started over in a fresh slab (1) this frame, and whether it
	// grew into a larger one, keeping what it held (1).
	shape_instances:    int,
	shape_upload_words: int,
	shape_restarts:     int,
	shape_grows:        int,
}

// Prepares the backend on `device`, or on a device of its own when nil. oplat
// keeps one Device per process, so an app that has one passes it; with nil
// while another lives, init fails. On failure what was made is released:
// `destroy` is not needed.
init :: proc(b: ^Gpu_Backend, device: ^gpu.Device = nil, allocator := context.allocator) -> (err: vg.Error) {
	b^ = {
		allocator     = allocator,
		device        = device,
		scratch       = make([dynamic]Cached_Texture, allocator),
		target_pool   = make([dynamic]Cached_Texture, allocator),
		upload_pool   = make([dynamic]Cached_Texture, allocator),
		target_use    = make([dynamic][2]int, allocator),
		target_order  = make([dynamic][2]int, allocator),
		target_live   = make([dynamic][2]int, allocator),
		frame_entries = make([dynamic]vg.Image, allocator),
		let_go        = make([dynamic]vg.Image, runtime.heap_allocator()),
		letting_go    = make([dynamic]vg.Image, runtime.heap_allocator()),
		pipelines     = make(map[Pipeline_Key]gpu.Graphics_Pipeline, allocator),
		quad_rows     = make([dynamic]Quad_Row, allocator),
		quads         = make([dynamic][4]f32, allocator),
		rows          = make([dynamic]Row, allocator),
		shape_offsets = make([dynamic]u32, allocator),
		shape_clips   = make([dynamic][4]f32, allocator),
		state_frac    = make([dynamic]State_Frac, allocator),
		frame_words   = make([dynamic]u32, allocator),
		frame_at      = make([dynamic]u32, allocator),
		frame_order   = make([dynamic][2]u32, allocator),
		grid_builder  = {curves = make([dynamic]cv.Curve, allocator)},
		groups        = make([dynamic]vg.Shader_Instance, allocator),
		group_words   = make([dynamic]u32, allocator),
		twins         = make([dynamic]Cached_Texture, allocator),
		twin_of       = make([dynamic]Twin_Of, allocator),
		written       = make([dynamic]gpu.Texture, allocator),
		fresh         = make([dynamic]gpu.Texture, allocator),
		pending_clears = make([dynamic]gpu.Texture, allocator),
		retired       = make([dynamic]Retired, allocator),
		read          = make([dynamic]gpu.Texture, allocator),
		pass_reads    = make([dynamic]gpu.Texture, allocator),
	}
	defer if err != nil {
		destroy(b)
	}
	if b.device == nil {
		b.device = new(gpu.Device, allocator)
		b.owns_device = true
		if gpu.device_init(b.device, {}, allocator) != .None {
			free(b.device, allocator)
			b.device, b.owns_device = nil, false
			return .General
		}
	}
	shaders_init(b) or_return
	store_init(b)
	for &s in b.slots {
		s.uploads = make([dynamic]Upload, allocator)
	}
	b.slot_count = 2
	return nil
}

destroy :: proc(b: ^Gpu_Backend) {
	d := b.device
	if d != nil {
		// Every frame submitted, a host's too, without reading a host's
		// recorder, which may be gone.
		_ = gpu.wait(d, gpu.submitted(d))
		for _, p in b.pipelines {
			gpu.pipeline_destroy(d, p)
		}
		for t in b.scratch {
			gpu.texture_destroy(d, t.image.texture)
		}
		for t in b.target_pool {
			gpu.texture_destroy(d, t.image.texture)
		}
		for t in b.upload_pool {
			gpu.texture_destroy(d, t.image.texture)
		}
		for t in b.twins {
			gpu.texture_destroy(d, t.image.texture)
		}
		image_destroy(b, b.velocity)
		image_destroy(b, b.nearness)
		image_destroy(b, b.offscreen)
		store_destroy(b)
		retire_let_go(b)
		for r in b.retired {
			_ = gpu.wait(d, r.after)
			if r.texture != 0 {
				gpu.texture_destroy(d, r.texture)
			}
			if r.slab != 0 {
				gpu.slab_destroy(d, r.slab)
			}
		}
		clear(&b.retired)
		for &s in b.slots {
			if s.slab != 0 {
				gpu.slab_destroy(d, s.slab)
			}
			if s.ready {
				gpu.recorder_destroy(&s.recorder)
			}
		}
		if b.readback != 0 {
			gpu.slab_destroy(d, b.readback)
		}
	}
	for &s in b.slots {
		delete(s.uploads)
	}
	delete(b.retired)
	delete(b.pending_clears)
	for &variants in b.shaders {
		for &u in variants {
			shader_free(b, &u.vertex)
			shader_free(b, &u.fragment)
		}
	}
	shader_free(b, &b.program_vert)
	delete(b.pipelines)
	delete(b.scratch)
	delete(b.target_pool)
	delete(b.upload_pool)
	delete(b.target_use)
	delete(b.target_order)
	delete(b.target_live)
	delete(b.frame_entries)
	delete(b.let_go)
	delete(b.letting_go)
	delete(b.twins)
	delete(b.twin_of)
	delete(b.quad_rows)
	delete(b.quads)
	delete(b.rows)
	delete(b.written)
	delete(b.fresh)
	delete(b.read)
	delete(b.pass_reads)
	delete(b.shape_offsets)
	delete(b.shape_clips)
	delete(b.state_frac)
	delete(b.frame_words)
	delete(b.frame_at)
	delete(b.frame_order)
	cv.builder_destroy(&b.grid_builder)
	delete(b.groups)
	delete(b.group_words)
	vg.group_grid_scratch_destroy(&b.group_grid)
	if b.owns_device {
		gpu.device_destroy(d)
		free(d, b.allocator)
	}
	b^ = {}
}

backend :: proc(b: ^Gpu_Backend) -> vg.Backend {
	return {
		data           = b,
		set_size       = gpu_set_size,
		render         = gpu_render,
		screenshot     = gpu_screenshot,
		read_image     = gpu_read_image,
		create_program = gpu_create_program,
		delete_program = gpu_delete_program,
		maker_init     = gpu_maker_init,
		maker_make     = gpu_maker_make,
		maker_destroy  = gpu_maker_destroy,
		maker_release  = gpu_maker_release,
		create_target  = gpu_create_target,
		retire_image   = gpu_retire_image,
		current_point  = gpu_current_point,
	}
}

// A custom program (`Backend_Program.user`): its fragment shader and one
// pipeline per (target format, opaque).
Program :: struct {
	frag:         gpu.Shader,
	uniform_size: int,
	num_samplers: int,
	pipelines:    [dynamic]Program_Pipeline,
}

Program_Pipeline :: struct {
	format:   gpu.Format,
	opaque:   bool,
	pipeline: gpu.Graphics_Pipeline,
}

@(private = "file")
gpu_create_program :: proc(data: rawptr, desc: vg.Program_Desc) -> (vg.Backend_Program, vg.Error) {
	b := (^Gpu_Backend)(data)
	if len(desc.spirv) == 0 && len(desc.msl) == 0 {
		return {}, .Unsupported_Operation
	}
	p := new(Program, b.allocator)
	p^ = {
		frag = {
			spirv = slice.clone(desc.spirv, b.allocator),
			spirv_entry = strings.clone(string(desc.spirv_entry) if desc.spirv_entry != nil else "main", b.allocator),
			msl = string(slice.clone(desc.msl, b.allocator)),
			msl_entry = strings.clone(string(desc.msl_entry) if desc.msl_entry != nil else "main", b.allocator),
		},
		uniform_size = desc.uniform_size,
		num_samplers = desc.num_samplers,
		pipelines = make([dynamic]Program_Pipeline, b.allocator),
	}
	return {user = p}, nil
}

@(private = "file")
gpu_delete_program :: proc(data: rawptr, program: vg.Backend_Program) {
	b := (^Gpu_Backend)(data)
	p := (^Program)(program.user)
	if p == nil {
		return
	}
	// Frames in flight may still draw with them.
	_ = gpu.wait(b.device, gpu.submitted(b.device))
	for pp in p.pipelines {
		gpu.pipeline_destroy(b.device, pp.pipeline)
	}
	delete(p.pipelines)
	// A program's entry names are its own copies (the units' are oksl's).
	delete(p.frag.spirv_entry, b.allocator)
	delete(p.frag.msl_entry, b.allocator)
	shader_free(b, &p.frag)
	free(p, b.allocator)
}

// A host's `gpu.Texture` as an image canvases draw. `vg.image_destroy`
// leaves it alone: the host owns it, and keeps it until the last frame
// that draws it is done.
wrap_texture :: proc(texture: gpu.Texture, info: vg.Image_Info) -> vg.Image {
	if texture == 0 {
		return {}
	}
	return {info = info, backing = {handle = u32(texture), kind = .Host_Texture}}
}

// The default screen texture of the last frame flushed without an output.
offscreen_texture :: proc(b: ^Gpu_Backend) -> gpu.Texture {
	return b.offscreen.texture if b.offscreen != nil else 0
}

// Motion blur (vg.canvas_motion_blur): the last frame's velocity
// (VELOCITY_FORMAT: pixels, the shutter's middle minus its opening) and
// nearness (NEARNESS_FORMAT, larger is nearer) at each screen pixel, each
// the draws' over the pixel by their coverage over still, farthest ground,
// as o3d's record_motion_blur takes them. They are written at Color_Output:
// work reading them, in the frame's recorder after its render or a later
// one, follows a barrier from Color_Output. 0 after a frame without.
velocity_textures :: proc(b: ^Gpu_Backend) -> (velocity, nearness: gpu.Texture) {
	if !b.motion_frame || b.velocity == nil || b.nearness == nil {
		return 0, 0
	}
	return b.velocity.texture, b.nearness.texture
}

@(private = "file")
gpu_set_size :: proc(data: rawptr, width, height: u32, dpi: f32) {
	b := (^Gpu_Backend)(data)
	b.screen_width, b.screen_height = width, height
}

// ---- frame slots ----------------------------------------------------------------------

// The slot the next frame and uploads go into, settled (slot_settle), its
// recorder made on first use.
@(private)
slot_current :: proc(b: ^Gpu_Backend) -> ^Frame_Slot {
	s := slot_settle(b)
	if !s.ready {
		if gpu.recorder_init(b.device, &s.recorder) != .None {
			return nil
		}
		s.ready = true
	}
	return s
}

// After a frame in the current slot: the next slot, due. Its last frame is
// waited for when the slot is next used (slot_settle), not here, so a host
// submits this frame before ovg waits for the one before it, and the GPU
// has it queued while the next frame records. The ring's count follows
// `frames_in_flight` (gpu_render grows it).
@(private)
slot_next :: proc(b: ^Gpu_Backend) {
	b.slot = (b.slot + 1) % b.slot_count
	b.slots[b.slot].due = true
}

// The current slot, once the GPU is done with the frame that last used it,
// its retired textures and slabs freed (slot_done). Everything that puts
// something into the slot settles it first, so what it frees is only what
// that frame let go of.
@(private)
slot_settle :: proc(b: ^Gpu_Backend) -> ^Frame_Slot {
	s := &b.slots[b.slot]
	if s.due {
		s.due = false
		slot_done(b, s)
	}
	return s
}

// Waits for the slot's last frame and empties its staging.
@(private = "file")
slot_done :: proc(b: ^Gpu_Backend, s: ^Frame_Slot) {
	if s.host != nil {
		// The host's submit of the frame it was recorded into.
		assert(s.host.point != s.host_was, "a host submits the recorder an ovg frame went into before ovg's next frame, or up to frames_in_flight frames later")
		s.point, s.host = s.host.point, nil
	}
	_ = gpu.wait(b.device, s.point)
	s.staged = 0
	clear(&s.uploads)
}

@(private = "file")
has_pending_host :: proc(b: ^Gpu_Backend) -> bool {
	for &s in b.slots {
		if s.host != nil {
			return true
		}
	}
	return false
}

// Destroys every retired texture and slab whose GPU work has completed,
// called at each frame's start.
// A frame recorded into a host's recorder has no point until its slot
// settles (slot_done), so an entry waits while one numbered at most its
// `frame` is still in a slot: the frames that may have read it.
@(private)
sweep_retired :: proc(b: ^Gpu_Backend) {
	if len(b.retired) == 0 {
		return
	}
	oldest_host := max(u64)
	for &s in b.slots {
		if s.host != nil {
			oldest_host = min(oldest_host, s.seq)
		}
	}
	for i := 0; i < len(b.retired); {
		r := b.retired[i]
		if r.frame >= oldest_host || !gpu.done(b.device, r.after) {
			i += 1
			continue
		}
		if r.texture != 0 {
			gpu.texture_destroy(b.device, r.texture)
		}
		if r.slab != 0 {
			gpu.slab_destroy(b.device, r.slab)
		}
		unordered_remove(&b.retired, i)
	}
}

// Lets go of a texture or slab once the frames that may use it are done:
// those already submitted on any thread.
@(private)
retire :: proc(b: ^Gpu_Backend, r: Retired, ready: gpu.Timeline = 0) {
	if r.texture == 0 && r.slab == 0 {
		return
	}
	// One never used needs no initialising or clearing.
	for f, i in b.fresh {
		if f == r.texture {
			unordered_remove(&b.fresh, i)
			break
		}
	}
	for t, i in b.pending_clears {
		if t == r.texture {
			unordered_remove(&b.pending_clears, i)
			break
		}
	}
	r := r
	r.after = max(gpu.submitted(b.device), ready)
	r.frame = b.frames
	append(&b.retired, r)
}

// Makes the slot's slab hold `size` bytes, keeping its first `keep`; false
// when the device can't. The slot's frame is done (slot_settle), so the old
// slab goes at once.
@(private)
slot_reserve :: proc(b: ^Gpu_Backend, s: ^Frame_Slot, size, keep: int) -> bool {
	if size <= s.size {
		return true
	}
	n := math.next_power_of_two(max(size, 1 << 20))
	slab, err := gpu.slab_create(b.device, .Cpu_Write, n)
	if err != .None {
		return false
	}
	if s.slab != 0 {
		copy(gpu.slab_cpu(b.device, slab)[:keep], gpu.slab_cpu(b.device, s.slab)[:keep])
		gpu.slab_destroy(b.device, s.slab)
	}
	s.slab, s.size = slab, n
	return true
}

// `size` bytes of the current slot's memory for an upload, aligned to 16:
// its offset there; -1 when the device can't make it.
@(private)
stage :: proc(b: ^Gpu_Backend, size: int) -> int {
	s := slot_current(b)
	if s == nil {
		return -1
	}
	at := mem.align_forward_int(s.staged, 16)
	if !slot_reserve(b, s, at + size, s.staged) {
		return -1
	}
	s.staged = at + size
	return at
}

// Records the current slot's pending target clears and staged uploads into
// `r`, plus one barrier per frame when a maker on another thread uploaded
// since the last frame.
//
// The frame head's barrier also orders the shape store's copies
// (store_record, recorded next) after earlier submits: a frame's own words
// go where the last frame's were, and a grow reads the old slab, while the
// frames before may still be reading them. A frame that copies no words
// and uploads nothing needs none.
@(private)
record_staged :: proc(b: ^Gpu_Backend, s: ^Frame_Slot, r: ^gpu.Recorder) {
	ALL :: gpu.Stages{.Color_Output, .Vertex, .Fragment, .Copy}
	has_pending := len(b.pending_clears) > 0
	worker_uploads := sync.atomic_exchange(&b.needs_upload_barrier, false)
	store_copies := len(b.shapes.pending) > 0 || b.shapes.grow_from != 0
	if len(s.uploads) > 0 || has_pending || store_copies {
		gpu.barrier(r, ALL, ALL)
		b.stats.barriers += 1
	} else if worker_uploads {
		// Worker-uploaded device images have Copy writes on the queue; one
		// frame-head barrier makes every one visible.
		gpu.barrier(r, {.Copy}, {.Copy, .Fragment})
		b.stats.barriers += 1
	}
	for t in b.pending_clears {
		init_fresh(b, r, t)
		gpu.pass_begin(r, {colors = {0 = {texture = t, load = .Clear, store = .Store}}})
		gpu.pass_end(r)
	}
	clear(&b.pending_clears)
	if len(s.uploads) == 0 {
		return
	}
	if has_pending {
		gpu.barrier(r, ALL, ALL)
		b.stats.barriers += 1
	}
	base := gpu.slab_gpu(b.device, s.slab)
	since := 0
	for u, i in s.uploads {
		// Updates of one texture land in order: one after another that
		// wrote it waits for it.
		for v in s.uploads[since:i] {
			if v.texture == u.texture {
				gpu.barrier(r, {.Copy}, {.Copy})
				b.stats.barriers += 1
				since = i
				break
			}
		}
		init_fresh(b, r, u.texture)
		gpu.copy_buffer_to_texture(r, base + gpu.Gpu_Ptr(u.from), u.texture, u.region)
	}
}

// ---- images ---------------------------------------------------------------------------

// A texture drawn into and sampled, or with `sampled_only` sampled alone
// where the device can't draw into its format (R16_Unorm on some Vulkan
// devices).
@(private)
create_texture :: proc(b: ^Gpu_Backend, w, h: u32, format: gpu.Format, levels: u32 = 1, sampled_only := false) -> (^Image, vg.Error) {
	usage := gpu.Texture_Usage{.Sampled} if sampled_only else {.Sampled, .Color_Target}
	tex, err := gpu.texture_create(b.device, {width = max(w, 1), height = max(h, 1), format = format, usage = usage, levels = levels})
	if err != .None {
		return nil, .Out_Of_Memory if err == .Out_Of_Memory else .Unsupported_Format if err == .Missing_Feature else .General
	}
	img := new(Image, b.allocator)
	img^ = {texture = tex, format = format, width = w, height = h, levels = levels}
	append(&b.fresh, tex)
	return img, nil
}

// Initialises `t` (gpu.texture_init) if it is fresh (made and not yet
// used), right before its first use, which follows at once.
@(private)
init_fresh :: proc(b: ^Gpu_Backend, r: ^gpu.Recorder, t: gpu.Texture) {
	for f, i in b.fresh {
		if f == t {
			gpu.texture_init(r, t)
			unordered_remove(&b.fresh, i)
			return
		}
	}
}

// Frees the image's struct, its texture retired (a borrowed one is the
// caller's).
@(private)
image_destroy :: proc(b: ^Gpu_Backend, img: ^Image) {
	if img == nil {
		return
	}
	if !img.borrowed {
		retire(b, {texture = img.texture})
	}
	free(img, b.allocator)
}

// The texture format storing `f`.
texture_format :: proc "contextless" (f: vg.Pixel_Format) -> gpu.Format {
	switch f {
	case .Gray8:
		return .R8_Unorm
	case .Gray16:
		return .R16_Unorm
	case .RGBA16F:
		return .RGBA16_Float
	case .RGBA8:
	}
	return .RGBA8_Unorm
}

// Copies a texture back to the CPU as RGBA8, top-down (half-float
// textures: as stored), after the uploads staged so far: one submit of the
// current slot's recorder, waited for.
read_texture :: proc(b: ^Gpu_Backend, img: Image, allocator := context.allocator) -> (pixels: []u8, err: vg.Error) {
	bpp := gpu.FORMAT_SIZE[img.format]
	size := int(img.width * img.height * bpp)
	if size == 0 {
		// A 0 x 0 image (its texture is 1 x 1).
		return nil, nil
	}
	if size > b.readback_size {
		if b.readback != 0 {
			gpu.slab_destroy(b.device, b.readback)
			b.readback, b.readback_size = 0, 0
		}
		slab, serr := gpu.slab_create(b.device, .Cpu_Read, math.next_power_of_two(size))
		if serr != .None {
			return nil, .Out_Of_Memory
		}
		b.readback, b.readback_size = slab, math.next_power_of_two(size)
	}
	s := slot_current(b)
	if s == nil {
		return nil, .General
	}
	// The slot's last frame is done (slot_current), so its recorder can begin.
	r := &s.recorder
	gpu.begin(r)
	record_staged(b, s, r)
	gpu.barrier(r, {.Color_Output, .Copy}, {.Copy})
	init_fresh(b, r, img.texture)
	gpu.copy_texture_to_buffer(r, img.texture, gpu.slab_gpu(b.device, b.readback))
	gpu.barrier(r, {.Copy}, {.Host})
	s.point = gpu.submit(r)
	_ = gpu.wait(b.device, s.point)
	s.staged = 0
	clear(&s.uploads)

	mapped := gpu.slab_cpu(b.device, b.readback)
	alloc_err: mem.Allocator_Error
	pixels, alloc_err = make([]u8, int(img.width * img.height * max(bpp, 4)), allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	n := int(img.width * img.height)
	#partial switch img.format {
	case .R8_Unorm:
		for i in 0 ..< n {
			v := mapped[i]
			pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = v, v, v, 255
		}
	case .BGRA8_Unorm:
		for i in 0 ..< n {
			pixels[i * 4 + 0] = mapped[i * 4 + 2]
			pixels[i * 4 + 1] = mapped[i * 4 + 1]
			pixels[i * 4 + 2] = mapped[i * 4 + 0]
			pixels[i * 4 + 3] = mapped[i * 4 + 3]
		}
	case:
		copy(pixels, mapped[:size])
	}
	return pixels, nil
}

// ---- device image maker & targets -----------------------------------------------------

// Per-maker upload state (one per worker thread or render-thread maker):
// own recorder, own `.Cpu_Write` staging slab (level 0 staged straight from
// `src.data`), and `1/3`-size CPU `mip_scratch` for levels `>= 1`.
@(private)
Maker :: struct {
	allocator:   mem.Allocator,
	recorder:    gpu.Recorder,
	slab:        gpu.Slab,
	slab_size:   int,
	mip_scratch: []u8,
}

@(private = "file")
retire_maker_reuse :: proc(b: ^Gpu_Backend, reuse: vg.Image) {
	if reuse.backing.kind == .Texture {
		if reuse.ready != 0 {
			_ = gpu.wait(b.device, gpu.Timeline(reuse.ready))
		}
		gpu.texture_destroy(b.device, gpu.Texture(reuse.backing.handle))
	}
}

@(private = "file")
gpu_maker_init :: proc(data: rawptr, allocator: mem.Allocator) -> (rawptr, vg.Error) {
	b := (^Gpu_Backend)(data)
	m := new(Maker, allocator)
	m.allocator = allocator
	if gpu.recorder_init(b.device, &m.recorder) != .None {
		free(m, allocator)
		return nil, .General
	}
	return m, nil
}

@(private = "file")
gpu_maker_make :: proc(data: rawptr, state: rawptr, src: vg.Image_Source, flags: vg.Image_Flags, reuse: vg.Image) -> (vg.Image, vg.Error) {
	b := (^Gpu_Backend)(data)
	m := (^Maker)(state)
	if m == nil || src.format == {} {
		retire_maker_reuse(b, reuse)
		return {}, .Unsupported_Format if src.format == {} else .General
	}
	info := vg.Image_Info{flags, src.width, src.height, src.format}
	bpp := int(vg.bytes_per_pixel(info.format))
	row_bytes := int(src.width) * bpp
	src_stride := int(vg.image_source_stride(src))
	if src.width > 0 && src.height > 0 && (src_stride < row_bytes || len(src.data) < int(src.height - 1) * src_stride + row_bytes) {
		retire_maker_reuse(b, reuse)
		return {}, .Image_Update_Out_Of_Bounds
	}
	if m.recorder.point != 0 {
		_ = gpu.wait(b.device, m.recorder.point)
	}
	levels := u32(vg.image_level_count(info))
	level_offsets: [vg.IMAGE_MAX_LEVELS]int
	total_stage := 0
	if info.width > 0 && info.height > 0 {
		lw, lh := info.width, info.height
		for l in 0 ..< int(levels) {
			total_stage = mem.align_forward_int(total_stage, 16)
			level_offsets[l] = total_stage
			total_stage += int(lw) * int(lh) * bpp
			lw, lh = max(lw >> 1, 1), max(lh >> 1, 1)
		}
		if total_stage > m.slab_size {
			if m.slab != 0 {
				gpu.slab_destroy(b.device, m.slab)
				m.slab, m.slab_size = 0, 0
			}
			need := mem.align_forward_int(max(total_stage, 65536), 65536)
			slab, serr := gpu.slab_create(b.device, .Cpu_Write, need)
			if serr != .None {
				retire_maker_reuse(b, reuse)
				return {}, .Out_Of_Memory
			}
			m.slab, m.slab_size = slab, need
		}
		slab_bytes := gpu.slab_cpu(b.device, m.slab)
		out0 := slab_bytes[level_offsets[0]:]
		for y in 0 ..< int(src.height) {
			copy(out0[y * row_bytes:][:row_bytes], src.data[y * src_stride:][:row_bytes])
		}
		mips_bytes := vg.image_mips_bytes(info)
		if levels > 1 && mips_bytes > 0 {
			if len(m.mip_scratch) < mips_bytes {
				delete(m.mip_scratch, m.allocator)
				m.mip_scratch = make([]u8, mips_bytes, m.allocator)
			}
			vg.image_levels_build_from_src(info, src, m.mip_scratch[:mips_bytes])
			lvl0_bytes := row_bytes * int(src.height)
			mlw, mlh := max(info.width >> 1, 1), max(info.height >> 1, 1)
			for l in 1 ..< int(levels) {
				_, _, src_at := vg.image_level(info, l)
				n := int(mlw) * int(mlh) * bpp
				copy(slab_bytes[level_offsets[l]:][:n], m.mip_scratch[src_at - lvl0_bytes:][:n])
				mlw, mlh = max(mlw >> 1, 1), max(mlh >> 1, 1)
			}
		}
	}
	reused := false
	tex: gpu.Texture
	if reuse.backing.kind != .None {
		if reuse.backing.kind == .Texture &&
			reuse.info.width == info.width &&
			reuse.info.height == info.height &&
			reuse.info.format == info.format &&
			u32(vg.image_level_count(reuse.info)) == levels {
			if reuse.ready != 0 {
				_ = gpu.wait(b.device, gpu.Timeline(reuse.ready))
			}
			tex = gpu.Texture(reuse.backing.handle)
			reused = true
		} else {
			retire_maker_reuse(b, reuse)
		}
	}
	if !reused {
		t, terr := gpu.texture_create(b.device, {
			width  = max(info.width, 1),
			height = max(info.height, 1),
			format = texture_format(info.format),
			usage  = {.Sampled},
			levels = levels,
		})
		if terr != .None {
			return {}, .Out_Of_Memory if terr == .Out_Of_Memory else .Unsupported_Format if terr == .Missing_Feature else .General
		}
		tex = t
	}
	gpu.begin(&m.recorder)
	if !reused {
		gpu.texture_init(&m.recorder, tex)
	}
	if info.width > 0 && info.height > 0 {
		base := gpu.slab_gpu(b.device, m.slab)
		clw, clh := info.width, info.height
		for l in 0 ..< int(levels) {
			gpu.copy_buffer_to_texture(&m.recorder, base + gpu.Gpu_Ptr(level_offsets[l]), tex, {level = u32(l), width = clw, height = clh})
			clw, clh = max(clw >> 1, 1), max(clh >> 1, 1)
		}
	}
	pt := gpu.submit(&m.recorder)
	sync.atomic_store(&b.needs_upload_barrier, true)
	return {info = info, backing = {handle = u32(tex), kind = .Texture}, ready = u64(pt)}, nil
}

// Frees the maker's staging slab and mip scratch once its last upload,
// which reads the slab, is done.
@(private = "file")
gpu_maker_release :: proc(data: rawptr, state: rawptr) {
	b := (^Gpu_Backend)(data)
	m := (^Maker)(state)
	if m == nil {
		return
	}
	if m.recorder.point != 0 {
		_ = gpu.wait(b.device, m.recorder.point)
	}
	if m.slab != 0 {
		gpu.slab_destroy(b.device, m.slab)
		m.slab, m.slab_size = 0, 0
	}
	delete(m.mip_scratch, m.allocator)
	m.mip_scratch = nil
}

@(private = "file")
gpu_maker_destroy :: proc(data: rawptr, state: rawptr) {
	m := (^Maker)(state)
	if m == nil {
		return
	}
	gpu_maker_release(data, state)
	gpu.recorder_destroy(&m.recorder)
	free(m, m.allocator)
}

@(private = "file")
gpu_create_target :: proc(data: rawptr, info: vg.Image_Info) -> (vg.Image, vg.Error) {
	b := (^Gpu_Backend)(data)
	t, terr := gpu.texture_create(b.device, {
		width  = max(info.width, 1),
		height = max(info.height, 1),
		format = texture_format(info.format),
		usage  = {.Sampled, .Color_Target},
		levels = 1,
	})
	if terr != .None {
		return {}, .Out_Of_Memory if terr == .Out_Of_Memory else .Unsupported_Format if terr == .Missing_Feature else .General
	}
	append(&b.fresh, t)
	append(&b.pending_clears, t)
	return {info = info, backing = {handle = u32(t), kind = .Texture}}, nil
}

// Notes `img` as let go of, from any thread: nothing of the render
// thread's is touched. Its texture is retired by the thread that renders,
// at its next frame's start or when the backend is destroyed
// (retire_let_go).
@(private = "file")
gpu_retire_image :: proc(data: rawptr, img: vg.Image) {
	b := (^Gpu_Backend)(data)
	if img.backing.kind != .Texture {
		return
	}
	sync.lock(&b.let_go_lock)
	append(&b.let_go, img)
	sync.unlock(&b.let_go_lock)
}

// Retires the images let go of so far, taken whole under the lock (the two
// lists swap): each waits for the frames submitted by now and for its own
// upload, and for the host frames still in the ring (sweep_retired), which
// are the frames that may have drawn it.
@(private)
retire_let_go :: proc(b: ^Gpu_Backend) {
	sync.lock(&b.let_go_lock)
	b.let_go, b.letting_go = b.letting_go, b.let_go
	sync.unlock(&b.let_go_lock)
	for img in b.letting_go {
		retire(b, {texture = gpu.Texture(img.backing.handle)}, gpu.Timeline(img.ready))
	}
	clear(&b.letting_go)
}

@(private = "file")
gpu_current_point :: proc(data: rawptr) -> u64 {
	b := (^Gpu_Backend)(data)
	return u64(gpu.submitted(b.device))
}

@(private = "file")
gpu_read_image :: proc(data: rawptr, image: vg.Image, allocator: mem.Allocator) -> ([]u8, vg.Error) {
	b := (^Gpu_Backend)(data)
	info := image.info
	if info.format != .RGBA8 && info.format != .RGBA16F {
		return nil, .Unsupported_Format
	}
	if image.backing.handle == 0 {
		return nil, .Unsupported_Format
	}
	img := Image {
		texture  = gpu.Texture(image.backing.handle),
		format   = texture_format(info.format),
		width    = info.width,
		height   = info.height,
		flags    = info.flags,
		levels   = u32(vg.image_level_count(info)),
		borrowed = image.backing.kind == .Host_Texture,
	}
	return read_texture(b, img, allocator)
}

@(private = "file")
gpu_screenshot :: proc(data: rawptr, allocator: mem.Allocator) -> (vg.Screenshot, vg.Error) {
	b := (^Gpu_Backend)(data)
	if b.last_screen.texture == 0 {
		return {}, .Unsupported_Operation
	}
	pixels, err := read_texture(b, b.last_screen, allocator)
	if err != nil {
		return {}, err
	}
	return {pixels, b.last_screen.width, b.last_screen.height}, nil
}

// ---- shaders --------------------------------------------------------------------------

// Compiles every fragment unit (and its motion variant) with the vertex
// shader that draws it, in gpu/'s layout, keeping the device's code for
// pipelines made as frames need them.
@(private = "file")
shaders_init :: proc(b: ^Gpu_Backend) -> vg.Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for src, u in vg.SHADER_SOURCES {
		for k in 0 ..< (2 if src.motion else 1) {
			vp, fp := vg.shader_vertex_prelude(u, context.temp_allocator), vg.shader_prelude(u, k == 1, false, context.temp_allocator)
			p, _, ok := oksl.compile_pipeline({vertex = vg.shader_vertex(u), fragment = src.source, vertex_prelude = vp, fragment_prelude = fp}, {no_cpu = true})
			if !ok {
				oksl.destroy_pipeline(p)
				return .Shader_Compile
			}
			b.shaders[u][k] = {shader_keep(b, p.vertex), shader_keep(b, p.fragment)}
			oksl.destroy_pipeline(p)
		}
	}
	m, _, ok := oksl.compile(PROGRAM_VERT, {profile = .Glsl, stage = .Vertex, no_cpu = true})
	defer oksl.destroy(m)
	if !ok {
		return .Shader_Compile
	}
	b.program_vert = shader_keep(b, m)
	return nil
}

// Custom programs' vertex shader: two triangles over the whole target, uv
// 0..1 from its top-left at location 0 (program.odin), with no push block
// of its own (the fragment's reads none of it).
@(private = "file")
PROGRAM_VERT :: `
layout(location = 0) out vec2 uv;

void main() {
    // Two triangles: (0,0) (1,0) (1,1), (0,0) (1,1) (0,1).
    uint k = uint(gl_VertexID) % 6u;
    bool cx = k == 1u || k == 2u || k == 4u;
    bool cy = k == 2u || k == 4u || k == 5u;
    uv = vec2(cx ? 1.0 : 0.0, cy ? 1.0 : 0.0);
    gl_Position = vec4(2.0 * uv.x - 1.0, 1.0 - 2.0 * uv.y, 0.0, 1.0);
}
`

@(private = "file")
shader_keep :: proc(b: ^Gpu_Backend, m: ^oksl.Module) -> gpu.Shader {
	return {
		spirv       = slice.clone(mem.slice_to_bytes(m.spirv), b.allocator),
		spirv_entry = oksl.SPIRV_ENTRY,
		msl         = string(slice.clone(transmute([]u8)m.msl, b.allocator)),
		msl_entry   = oksl.MSL_ENTRY,
	}
}

@(private = "file")
shader_free :: proc(b: ^Gpu_Backend, s: ^gpu.Shader) {
	delete(s.spirv, b.allocator)
	delete(s.msl, b.allocator)
	s^ = {}
}
