package ovg

import "base:intrinsics"
import "base:runtime"
import "core:math"
import "core:mem"
import "core:simd"
import "core:slice"
import "core:strings"
import "core:sync"
import cv "deps:ocurves"
import "deps:oksl"
import work "deps:oplat/work"

// CPU rasterizer writing RGBA8. It runs the GPU backends' shaders
// (shaders/) on oksl's CPU program, textures bound to oksl as images, so its
// output is a pixel reference for GPU backends: one sample at each pixel
// center, blending in [0, 1] with rounding to 8 bits.
Software_Backend :: struct {
	allocator: mem.Allocator,
	pixels:    []u8,
	width:     u32,
	height:    u32,
	target:    Image,
	// The target's `Cmd_Set_Render_Target.origin`.
	origin:    [2]i32,
	// A filter's intermediate (filter_plan), reused.
	blur_tmp:  []u8,
	// A run's draws by band (sw_draw_run): band k's are
	// `binned[starts[k]:starts[k + 1]]`, in drawing order; `bounds` holds
	// the run's instances' bounds by their index in the frame's shapes.
	binned:    [dynamic]Sw_Binned,
	starts:    [dynamic]u32,
	bounds:    [dynamic]Bounds,
	// The frame's glyph table (sw_glyph_assign): per instance its entry
	// (SW_NO_GLYPH for none) and the whole-pixel origin it lands at; per
	// entry its key, its rect (relative to the origin), the instance and
	// phase it is made from and where its accumulation rows start in
	// `glyph_acc` (stride rect width + 1); `glyph_slots` finds an entry by
	// key (entry + 1, 0 empty, zeroed once a frame has a draw it could
	// take). Nothing in it outlives the frame.
	glyph_of:        [dynamic]u32,
	glyph_org:       [dynamic][2]i32,
	glyph_keys:      [dynamic]Sw_Glyph_Key,
	glyph_slots:     [dynamic]u32,
	glyph_slots_set: bool,
	glyph_rects:     [dynamic][4]i32,
	glyph_src:       [dynamic]u32,
	glyph_phase:     [dynamic][2]f32,
	glyph_at:        [dynamic]u32,
	glyph_acc:       [dynamic]f32,
	// Entries accumulated so far (sw_glyph_fill).
	glyph_filled:    int,
	// Frame-scoped images (targets packed into `transient`, uploads into
	// `upload_pixels`) bound to `images.frame` for the duration of `sw_render`.
	frame_entries: [dynamic]Image,
	upload_pixels: []u8,
	transient:  []u8,
	lend_use:   [dynamic][2]int,
	lend_size:  [dynamic]int,
	lend_at:    [dynamic]int,
	lend_order: [dynamic][2]int,
	lend_live:  [dynamic]int,
	lend_free:  [dynamic][2]int,
	// Motion blur (Frame.motion): the velocity twins of the screen and of
	// each image a frame draws into with `velocity`, one block carved for a
	// render (sw_twins) and kept at the largest render's size; `twin_at`
	// holds an image's span start by its dense index (-1: none). A twin pixel is
	// (a * velocity, a * nearness, a): premultiplied by coverage.
	twins:     [][4]f32,
	twin_at:   [dynamic]int,
	// The screen's twin and the current target's (pixels nil: none).
	screen_twin: Sw_Twin,
	twin:      Sw_Twin,
	// The last frame's velocity and nearness (software_backend_velocity).
	velocity:  [dynamic][2]f32,
	nearness:  [dynamic]f32,
	// The units (shaders.odin) as oksl's CPU programs, [1] each's motion
	// variant: the shading the gpu backend's shaders do, from the same
	// source. Each is compiled the first time a run draws with it.
	programs:  [Sw_Unit][2]Sw_Program_Unit,
	// The frame's paints, draw states and motions as the shaders read them.
	// The frame's paint rows (Frame.paints), for one render.
	paint_rows:  [][5][4]f32,
	state_rows:  [dynamic][6][4]f32,
	motion_rows: [dynamic]Shader_Motion,
	// A run's groups (Cmd_Draw_Shapes.group), built before its bands: their
	// grids and members' words, the members' rows and motions as the shaders
	// read them, each group's grid and first row, and each command's group.
	group_words:   [dynamic]u32,
	group_rows:    [dynamic]Shader_Instance,
	group_motions: [dynamic]Shader_Motion,
	groups:        [dynamic]Sw_Group,
	group_of:      [dynamic]i32,
	group_grid:    Group_Grid_Scratch,
	// Which of a run's fills' pieces each band reads, listed before its
	// bands (sw_build_pieces) for sw_coverage: per instance (piece_at: its
	// first row in piece_rows, max(u32) for none), band piece_band0 + j's
	// are piece_list[piece_rows[at + j]:piece_rows[at + j + 1]], each the
	// word offset of a piece in the instance's words (cv.pieces_next's,
	// which cv.piece_in reads). A band maps the pieces it reads to drawing
	// coordinates as it accumulates them, so the run holds no copy of its
	// shapes' pieces.
	piece_at:      [dynamic]u32,
	piece_band0:   [dynamic]i32,
	// The grids of fills recorded as pieces alone (cv.pieces_append) that the
	// shader reads (sw_build_pieces): each instance's range of `grid_words`,
	// empty for none, built with `grid_builder`.
	grid_at:       [dynamic]Range,
	grid_words:    [dynamic]u32,
	grid_builder:  cv.Builder,
	piece_rows:    [dynamic]u32,
	piece_list:    [dynamic]u32,
	// One shading scratch set per lane, kept warm across frames on the heap
	// so the lanes can grow dynamic buffers together without inflating each
	// thread's temp arena. No lock is needed: every band runs inside
	// `sw_render`, one frame at a time per backend, and device-image makers
	// never touch `lanes`. `sw_render` sizes `lanes` to the render's lane
	// count before any stage runs, so each lane indexes `b.lanes[lane]`
	// without contention.
	lanes:         [dynamic]Sw_Lanes,
	// Serializes allocator access for device-image buffers made on workers and
	// retired on the render thread.
	// A stage's counters, zeroed by lane 0 before it hands the stage to
	// the lanes: the next band each claims (a filter's two passes have one
	// each) and the next glyph entry.
	// The stage lane 0 set up, which every lane reads in place from the
	// stage's broadcast to its last sync (one stage at a time).
	run_stage:     Sw_Run_Stage,
	quad_stage:    Sw_Quad_Pass,
	filter_stage:  Sw_Filter_Passes,
	program_stage: Sw_Program_Run,
	band_next:     [2]int,
	glyph_next:    int,
	// Device images let go of (image_destroy, any thread) and not yet freed,
	// and the list the render thread frees from (sw_free_retired).
	retire_lock:   sync.Mutex,
	retired:       [dynamic]Image,
	retiring:      [dynamic]Image,
	// The device images this frame draws into with velocity, in the order
	// sw_twins met them: their twins' slots follow the frame images'.
	twin_images:   [dynamic]Image_Backing,
	// Every draw through the shader, none through the direct solid fill
	// (sw_fill_solid) or image blit (sw_blit_image): what
	// test_sw_fast_paths_match_shader holds them to.
	no_fast_paths: bool,
}

// The units the software backend runs on oksl's CPU program: every one but
// the clears' (sw_clear_rect) and the velocity resolve's (a copy out of the
// screen's twin, sw_resolve_velocity).
@(private = "file")
Sw_Unit :: enum u8 {
	Shape,
	Shape_Box,
	// Shape_Box's paint at coverage 1 (SHAPE_INSIDE), for sw_coverage's quads.
	Shape_Inside,
	Shape_Group,
	Marker_Group,
	Filter,
	Composite_Velocity,
}

@(private = "file", rodata)
SW_UNITS := [Sw_Unit]Shader_Unit {
	.Shape              = .Shape,
	.Shape_Box          = .Shape_Box,
	.Shape_Inside       = .Shape_Box,
	.Shape_Group        = .Shape_Group,
	.Marker_Group       = .Marker_Group,
	.Filter             = .Filter,
	.Composite_Velocity = .Composite_Velocity,
}

// A unit's CPU program, under oplat's layout: its push block is a shape
// unit's Sw_Shape_Push or a quad unit's Sw_Quad_Push. It has no stage
// inputs.
@(private = "file")
Sw_Program_Unit :: struct {
	module: ^oksl.Module,
}

// The CPU's push blocks (shaders/push.glsl's CPU Shape_Draw and Quad_Draw),
// field for field (test_sw_push_blocks). What gpu/'s vertex shader works out
// for an instance or a quad is set per call: a shape's uv, data, state and
// map from drawing coordinates to its shape units (rc_linear (a, b, c, d),
// rc_offset (e, f) of a Transform2D), a quad's map from a pixel to its
// texture coordinates and its block. The textures are entries 0 (`tex`) and
// 1 (`glyphtex`) of the run's table, their samplers oplat's
// (oksl.oplat_sampler_index); the pointers are the spans' bases
// (SW_SPAN_*).
@(private)
Sw_Shape_Push :: struct {
	uv:         [4]f32,
	data:       [4]u32,
	rc_linear:  [4]f32,
	rc_offset:  [2]f32,
	state:      u32,
	tex:        u32,
	tex_smp:    u32,
	glyphtex:   u32,
	glyph_smp:  u32,
	instances:  u64,
	paints:     u64,
	shapes:     u64,
	states:     u64,
	motions:    u64,
}

@(private)
Sw_Quad_Push :: struct {
	quad_tc:   [4]f32,
	block:     u32,
	tex:       u32,
	tex_smp:   u32,
	glyphtex:  u32,
	glyph_smp: u32,
	paints:    u64,
}

// Where the push blocks' pointers point: each table a run reads is a span
// (oksl.Gpu_Span) at one of these, 64 GiB apart so none overlaps.
@(private = "file")
SW_SPAN_INSTANCES :: u64(1) << 36
@(private = "file")
SW_SPAN_PAINTS :: u64(2) << 36
@(private = "file")
SW_SPAN_SHAPES :: u64(3) << 36
@(private = "file")
SW_SPAN_STATES :: u64(4) << 36
@(private = "file")
SW_SPAN_MOTIONS :: u64(5) << 36

// A table as the span its pointer reaches.
@(private = "file")
sw_table_span :: #force_inline proc "contextless" (base: u64, table: []$T) -> oksl.Gpu_Span {
	return {base, slice.to_bytes(table)}
}

// A shape unit's push block: uv, data, its state row and `to_rc` (the map
// from fpos, a pixel's centre, to rc), with the draw's textures' samplers.
@(private = "file")
sw_shape_push :: proc "contextless" (to_rc: Transform2D, uv: [4]f32, data: [4]u32, state: u32, textures: []oksl.Channel_Image) -> Sw_Shape_Push {
	return {
		uv = uv,
		data = data,
		rc_linear = {to_rc[0], to_rc[1], to_rc[2], to_rc[3]},
		rc_offset = {to_rc[4], to_rc[5]},
		state = state,
		tex = 0,
		tex_smp = oksl.oplat_sampler_index(textures[0].filter, textures[0].wrap),
		glyphtex = 1,
		glyph_smp = oksl.oplat_sampler_index(textures[1].filter, textures[1].wrap),
		instances = SW_SPAN_INSTANCES,
		paints = SW_SPAN_PAINTS,
		shapes = SW_SPAN_SHAPES,
		states = SW_SPAN_STATES,
		motions = SW_SPAN_MOTIONS,
	}
}

// A group of a run: its grid in `group_words` and its first member's row
// in `group_rows`.
@(private = "file")
Sw_Group :: struct {
	grid:  Group_Grid,
	first: u32,
}

software_backend_init :: proc(b: ^Software_Backend, allocator := context.allocator) {
	b^ = {allocator = allocator}
	b.binned = make([dynamic]Sw_Binned, allocator)
	b.starts = make([dynamic]u32, allocator)
	b.frame_entries = make([dynamic]Image, allocator)
	b.retired = make([dynamic]Image, runtime.heap_allocator())
	b.retiring = make([dynamic]Image, runtime.heap_allocator())
	b.twin_images = make([dynamic]Image_Backing, allocator)
	b.bounds = make([dynamic]Bounds, allocator)
	b.glyph_of = make([dynamic]u32, allocator)
	b.lend_use = make([dynamic][2]int, allocator)
	b.lend_size = make([dynamic]int, allocator)
	b.lend_at = make([dynamic]int, allocator)
	b.lend_order = make([dynamic][2]int, allocator)
	b.lend_live = make([dynamic]int, allocator)
	b.lend_free = make([dynamic][2]int, allocator)
	b.glyph_org = make([dynamic][2]i32, allocator)
	b.glyph_keys = make([dynamic]Sw_Glyph_Key, allocator)
	b.glyph_slots = make([dynamic]u32, allocator)
	b.glyph_rects = make([dynamic][4]i32, allocator)
	b.glyph_src = make([dynamic]u32, allocator)
	b.glyph_phase = make([dynamic][2]f32, allocator)
	b.glyph_at = make([dynamic]u32, allocator)
	b.glyph_acc = make([dynamic]f32, allocator)
	b.twin_at = make([dynamic]int, allocator)
	b.velocity = make([dynamic][2]f32, allocator)
	b.nearness = make([dynamic]f32, allocator)
	b.state_rows = make([dynamic][6][4]f32, allocator)
	b.motion_rows = make([dynamic]Shader_Motion, allocator)
	b.group_words = make([dynamic]u32, allocator)
	b.group_rows = make([dynamic]Shader_Instance, allocator)
	b.group_motions = make([dynamic]Shader_Motion, allocator)
	b.groups = make([dynamic]Sw_Group, allocator)
	b.group_of = make([dynamic]i32, allocator)
	b.group_grid = {make([dynamic]Bounds, allocator), make([dynamic][4]i32, allocator), make([dynamic]u32, allocator)}
	b.piece_at = make([dynamic]u32, allocator)
	b.piece_band0 = make([dynamic]i32, allocator)
	b.grid_at = make([dynamic]Range, allocator)
	b.grid_words = make([dynamic]u32, allocator)
	b.grid_builder.curves = make([dynamic]cv.Curve, allocator)
	b.piece_rows = make([dynamic]u32, allocator)
	b.piece_list = make([dynamic]u32, allocator)
	b.lanes = make([dynamic]Sw_Lanes, runtime.heap_allocator())
}

// Compiles the units `needs` (their motion variants with `motion`) that
// aren't yet, before a run's bands read them. They are ovg's own sources,
// which test_shaders_compile compiles, so a failure is a bug.
@(private = "file")
sw_programs_need :: proc(b: ^Software_Backend, needs: bit_set[Sw_Unit], motion: int) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	for u in needs {
		p := &b.programs[u][motion]
		if p.module != nil {
			continue
		}
		unit := SW_UNITS[u]
		inside := "#define SHAPE_INSIDE\n" if u == .Shape_Inside else ""
		prelude := strings.concatenate({inside, shader_prelude(unit, motion == 1, true, context.temp_allocator)}, context.temp_allocator)
		context.allocator = b.allocator
		m, _, ok := oksl.compile(SHADER_SOURCES[unit].source, {profile = .Glsl, prelude = prelude, no_spirv = true, no_msl = true})
		assert(ok, "ovg's shaders compile for oksl's CPU program")
		assert(m.push.size == (size_of(Sw_Shape_Push) if SHADER_SOURCES[unit].shapes else size_of(Sw_Quad_Push)) && len(m.stage_inputs) == 0)
		p^ = {module = m}
	}
}

software_backend_destroy :: proc(b: ^Software_Backend) {
	delete(b.pixels, b.allocator)
	delete(b.blur_tmp, b.allocator)
	delete(b.binned)
	delete(b.starts)
	delete(b.bounds)
	delete(b.glyph_of)
	delete(b.lend_use)
	delete(b.lend_size)
	delete(b.lend_at)
	delete(b.lend_order)
	delete(b.lend_live)
	delete(b.lend_free)
	delete(b.glyph_org)
	delete(b.glyph_keys)
	delete(b.glyph_slots)
	delete(b.glyph_rects)
	delete(b.glyph_src)
	delete(b.glyph_phase)
	delete(b.glyph_at)
	delete(b.glyph_acc)
	delete(b.frame_entries)
	sw_free_retired(b)
	delete(b.retired)
	delete(b.retiring)
	delete(b.twin_images)
	delete(b.upload_pixels, b.allocator)
	delete(b.transient, b.allocator)
	delete(b.twins, b.allocator)
	delete(b.twin_at)
	delete(b.velocity)
	delete(b.nearness)
	delete(b.state_rows)
	delete(b.motion_rows)
	delete(b.group_words)
	delete(b.group_rows)
	delete(b.group_motions)
	delete(b.groups)
	delete(b.group_of)
	group_grid_scratch_destroy(&b.group_grid)
	delete(b.piece_at)
	delete(b.piece_band0)
	delete(b.grid_at)
	delete(b.grid_words)
	cv.builder_destroy(&b.grid_builder)
	delete(b.piece_rows)
	delete(b.piece_list)
	for &L in b.lanes {
		sw_lanes_destroy(&L)
	}
	delete(b.lanes)
	// The modules were compiled from b.allocator (sw_programs_need).
	context.allocator = b.allocator
	for variants in b.programs {
		for p in variants {
			if p.module != nil {
				oksl.destroy(p.module)
			}
		}
	}
	b^ = {}
}

software_backend :: proc(b: ^Software_Backend) -> Backend {
	return {
		data = b,
		set_size = sw_set_size,
		render = sw_render,
		screenshot = sw_screenshot,
		read_image = sw_read_image,
		memory_images = true,
		create_program = sw_create_program,
		delete_program = sw_delete_program,
		maker_init     = sw_maker_init,
		maker_make     = sw_maker_make,
		maker_destroy  = sw_maker_destroy,
		create_target  = sw_create_target,
		retire_image   = sw_retire_image,
		current_point  = sw_current_point,
	}
}

// Motion blur (canvas_motion_blur): the last frame's velocity (pixels, the
// shutter's middle minus its opening) and nearness at each screen pixel,
// top-down, each the draws' over the pixel by their coverage over still,
// farthest ground, as o3d's motion_blur takes them; empty after a frame
// without.
software_backend_velocity :: proc(b: ^Software_Backend) -> (velocity: [][2]f32, nearness: []f32) {
	return b.velocity[:], b.nearness[:]
}

@(private = "file")
sw_set_size :: proc(data: rawptr, width, height: u32, dpi: f32) {
	b := (^Software_Backend)(data)
	if width == b.width && height == b.height && b.pixels != nil {
		return
	}
	delete(b.pixels, b.allocator)
	b.pixels, _ = sw_make_pixels(int(width * height * 4), b.allocator)
	b.width = width
	b.height = height
}

// Pixels the backend owns, SW_PIXEL_ALIGN-aligned whatever the allocator
// gives a []u8: oksl reads half and f32 texels in place and requires them
// aligned, and a lent image's span is aligned within its block (sw_span).
@(private = "file")
SW_PIXEL_ALIGN :: 64

@(private = "file")
sw_make_pixels :: proc(n: int, allocator: mem.Allocator) -> ([]u8, mem.Allocator_Error) {
	return mem.make_aligned([]u8, n, SW_PIXEL_ALIGN, allocator)
}

@(private = "file")
sw_maker_init :: proc(data: rawptr, allocator: mem.Allocator) -> (rawptr, Error) {
	return nil, nil
}

// A device image's pixels come from the process heap, which any thread
// may allocate from and free to: a maker's thread makes them and the render
// thread frees them, with no lock between.
@(private = "file")
sw_maker_make :: proc(data: rawptr, state: rawptr, src: Image_Source, flags: Image_Flags, reuse: Image) -> (Image, Error) {
	free_reuse :: proc(reuse: Image) {
		if reuse.backing.kind == .Pixels {
			delete(image_pixels(reuse), runtime.heap_allocator())
		}
	}
	if src.format == {} {
		free_reuse(reuse)
		return {}, .Unsupported_Format
	}
	info := Image_Info{flags, src.width, src.height, src.format}
	bpp := bytes_per_pixel(info.format)
	row := src.width * bpp
	src_stride := image_source_stride(src)
	if src.width > 0 && src.height > 0 && (src_stride < row || len(src.data) < int(src.height - 1) * int(src_stride) + int(row)) {
		free_reuse(reuse)
		return {}, .Image_Update_Out_Of_Bounds
	}
	chain := image_chain_bytes(info)
	// The same size, format and levels: the same bytes.
	reusable := reuse.backing.kind == .Pixels &&
		reuse.info.width == info.width && reuse.info.height == info.height &&
		reuse.info.format == info.format && image_level_count(reuse.info) == image_level_count(info)
	pixels: []u8
	if reusable {
		pixels = image_pixels(reuse)
	} else {
		free_reuse(reuse)
		alloc_err: mem.Allocator_Error
		pixels, alloc_err = sw_make_pixels(chain, runtime.heap_allocator())
		if alloc_err != nil {
			return {}, .Out_Of_Memory
		}
	}
	for r in 0 ..< src.height {
		copy(pixels[r * row:][:row], src.data[r * src_stride:][:row])
	}
	lvl0 := int(row * src.height)
	if .Generate_Mipmaps in info.flags && chain > lvl0 {
		image_levels_build_from_src(info, src, pixels[lvl0:])
	}
	return {info = info, backing = {pixels = raw_data(pixels), kind = .Pixels}}, nil
}

@(private = "file")
sw_maker_destroy :: proc(data: rawptr, state: rawptr) {}

@(private = "file")
sw_create_target :: proc(data: rawptr, info: Image_Info) -> (Image, Error) {
	pixels, err := sw_make_pixels(image_chain_bytes(info), runtime.heap_allocator())
	if err != nil {
		return {}, .Out_Of_Memory
	}
	return {info = info, backing = {pixels = raw_data(pixels), kind = .Pixels}}, nil
}

// Notes `img` as let go of, from any thread: a render in progress may be
// reading it, so its pixels are freed by the thread that renders, between
// renders (sw_free_retired).
@(private = "file")
sw_retire_image :: proc(data: rawptr, img: Image) {
	b := (^Software_Backend)(data)
	if img.backing.kind != .Pixels {
		return
	}
	sync.lock(&b.retire_lock)
	append(&b.retired, img)
	sync.unlock(&b.retire_lock)
}

// Frees the images let go of so far: taken whole under the lock (the two
// lists swap), freed outside it. Called where no render is reading images:
// as a render starts, as it returns, and when the backend is destroyed.
@(private = "file")
sw_free_retired :: proc(b: ^Software_Backend) {
	sync.lock(&b.retire_lock)
	b.retired, b.retiring = b.retiring, b.retired
	sync.unlock(&b.retire_lock)
	for img in b.retiring {
		delete(image_pixels(img), runtime.heap_allocator())
	}
	clear(&b.retiring)
}

@(private = "file")
sw_current_point :: proc(data: rawptr) -> u64 {
	return 0
}

@(private = "file")
sw_read_image :: proc(data: rawptr, img: Image, allocator: mem.Allocator) -> ([]u8, Error) {
	info := img.info
	n := int(info.width * info.height * bytes_per_pixel(info.format))
	pixels, err := make([]u8, n, allocator)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	copy(pixels, image_pixels(img)[:n])
	return pixels, nil
}

@(private = "file")
sw_screenshot :: proc(data: rawptr, allocator: mem.Allocator) -> (Screenshot, Error) {
	b := (^Software_Backend)(data)
	pixels, err := make([]u8, len(b.pixels), allocator)
	if err != nil {
		return {}, .Out_Of_Memory
	}
	copy(pixels, b.pixels)
	return {pixels, b.width, b.height}, nil
}

// ---- frame execution ------------------------------------------------------------

@(private = "file")
Sw_Target :: struct {
	pixels: []u8,
	width:  u32,
	height: u32,
	format: Pixel_Format,
}

// A velocity twin: its target's pixels' motion (Software_Backend.twins).
@(private = "file")
Sw_Twin :: struct {
	pixels: [][4]f32,
	width:  u32,
	height: u32,
}

@(private = "file")
sw_active_target :: proc(b: ^Software_Backend, images: ^Image_Store) -> (Sw_Target, bool) {
	if image_valid(b.target) {
		entry, ok := image_store_get(images, b.target)
		if !ok || entry.backing.pixels == nil {
			return {}, false
		}
		return {image_pixels(entry), entry.info.width, entry.info.height, entry.info.format}, true
	}
	return {b.pixels, b.width, b.height, .RGBA8}, true
}

// Clears and draws gather into runs on one target, each drawn in row bands
// (sw_draw_run); a target switch, a filter or a program ends a run and runs
// on its own, after it.
@(private = "file")
sw_render :: proc(data: rawptr, output: Render_Output, images: ^Image_Store, frame: Backend_Frame) -> Error {
	sw_render_frame(data, output, images, frame)
	return nil
}

// Lane code: every lane that called the render (renderer_draw) runs this
// with the same frame; a plain thread runs it alone. Lane 0 does the
// frame's serial work (lending images, binning a run, a filter's plan) and
// every lane walks the same commands, so all arrive at each parallel stage
// (a run's glyph fills and row bands, a filter's passes, a program's
// bands). Lane 0 sets the stage up in the backend and tells the lanes to
// go (work.lane_broadcast of two flags, one sync point); they read the
// stage in place and claim bands from one counter, and lane 0 writes the
// next stage only after this one's last sync. The walk depends only on the frame's
// commands, never on what lane 0 found, so no lane waits at a stage the
// others skip.
//
// When the lanes' task is told to stop (oplat's work.stopped), the
// remaining stages are skipped: the stopped frame's pixels are undefined,
// and the caller reads work.stopped() after the render to know. Lane 0
// reads it for each stage and hands the answer on with the stage, so every
// lane leaves the render together.
@(private = "file")
sw_render_frame :: proc(data: rawptr, output: Render_Output, images: ^Image_Store, frame: Backend_Frame) {
	b := (^Software_Backend)(data)
	lane, lanes := work.lane_here()
	if lane == 0 {
		sw_frame_begin(b, images, frame, lanes)
	}
	defer if lane == 0 {
		sw_frame_end(b, images)
	}
	run := 0
	for cmd, i in frame.commands {
		#partial switch _ in cmd.type {
		case Cmd_Clear_Rect, Cmd_Draw_Shapes:
			continue
		}
		if sw_draw_run(b, images, frame, frame.commands[run:i]) {
			return
		}
		run = i + 1
		#partial switch v in cmd.type {
		case Cmd_Set_Render_Target:
			if lane == 0 {
				b.target = {}
				b.origin = v.origin
				if id, is_image := v.target.(Image); is_image {
					b.target = id
				}
				b.twin = sw_twin_of(b, images, v.target, v.velocity)
			}
		case Cmd_Composite_Velocity:
			if sw_composite_velocity(b, images, v) {
				return
			}
		case Cmd_Filter_Image:
			if sw_filter_image(b, images, frame, cmd, v) {
				return
			}
		case Cmd_Run_Program:
			if sw_run_program(b, images, frame, v.run) {
				return
			}
		}
	}
	if sw_draw_run(b, images, frame, frame.commands[run:]) {
		return
	}
	if lane == 0 && !work.stopped() {
		sw_resolve_velocity(b)
	}
}

// Lane 0's work before a frame's first stage.
@(private = "file")
sw_frame_begin :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame, lanes: int) {
	sw_lanes_ensure(b, lanes)
	sw_free_retired(b)
	sw_lend(b, images, frame)
	images.frame = b.frame_entries[:]
	sw_twins(b, images, frame)
	b.target = {}
	b.origin = {}
	b.twin = sw_twin_of(b, images, nil, frame.motion)
	// The frame's instances' bounds: room for its largest frame, kept.
	if len(b.bounds) < len(frame.shapes) {
		resize(&b.bounds, len(frame.shapes))
	}
	sw_glyph_frame(b, len(frame.shapes))
	// The paints, states and motions as the shaders read them, once a frame.
	b.paint_rows = frame.paints
	resize(&b.state_rows, len(frame.draw_states))
	for d, i in frame.draw_states {
		b.state_rows[i] = pack_draw_state(d)
	}
	resize(&b.motion_rows, len(frame.motions))
	for m, i in frame.motions {
		b.motion_rows[i] = shader_motion(m)
	}
}

// Lane 0's work after a frame's last stage.
@(private = "file")
sw_frame_end :: proc(b: ^Software_Backend, images: ^Image_Store) {
	b.paint_rows = nil
	images.frame = nil
	sw_free_retired(b)
}

// What lane 0 hands the lanes at a stage: whether the render is stopped
// (every lane leaves it), and whether the stage has work. Small enough
// to broadcast in one sync point; the stage itself is in the backend.
@(private = "file")
Sw_Stage :: struct {
	stop: bool,
	go:   bool,
}

// Image `id`'s slot in the frame's twin tables and its info: its index for
// a frame image, and after those a device image's place in `twin_images`
// (-1 and false for one the frame gives no twin).
@(private = "file")
sw_image_index :: proc(b: ^Software_Backend, images: ^Image_Store, frame_n: int, id: Image) -> (int, Image_Info, bool) {
	id := id
	if id.backing.kind == .Slot {
		id = image_store_get(images, id) or_else {}
	}
	#partial switch id.backing.kind {
	case .Frame:
		i := int(id.backing.handle)
		if i >= frame_n || images.frame[i].info != id.info {
			return -1, {}, false
		}
		return i, id.info, true
	case .Pixels:
		for t, i in b.twin_images {
			if t == id.backing {
				return frame_n + i, id.info, true
			}
		}
	}
	return -1, {}, false
}

// Gives the screen and every image the frame draws into with `velocity` a
// twin, its span of one block sized for them all (grown, never shrunk).
// Out of memory leaves them without: their motion is lost.
@(private = "file")
sw_twins :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame) {
	clear(&b.twin_at)
	b.screen_twin = {}
	if !frame.motion {
		return
	}
	// Each image's twin, from the first command that draws into the image
	// with velocity to the last that does or that composites its motion,
	// shares the block with twins whose uses don't overlap it; the
	// screen's comes first, live throughout.
	frame_n := len(frame.frame_images)
	clear(&b.twin_images)
	for cmd in frame.commands {
		c := cmd.type.(Cmd_Set_Render_Target) or_continue
		id := c.target.(Image) or_continue
		if id.backing.kind == .Slot {
			id = image_store_get(images, id) or_else {}
		}
		if c.velocity && id.backing.kind == .Pixels && !slice.contains(b.twin_images[:], id.backing) {
			append(&b.twin_images, id.backing)
		}
	}
	n := frame_n + len(b.twin_images)
	resize(&b.lend_use, n)
	resize(&b.lend_size, n)
	for &u in b.lend_use {
		u = {-1, -1}
	}
	slice.zero(b.lend_size[:])
	use :: proc(b: ^Software_Backend, images: ^Image_Store, frame_n: int, id: Image, at: int) {
		i, info, ok := sw_image_index(b, images, frame_n, id)
		if !ok {
			return
		}
		u := &b.lend_use[i]
		if u[0] < 0 {
			u[0] = at
		}
		u[1] = at
		b.lend_size[i] = int(info.width * info.height)
	}
	for cmd, k in frame.commands {
		#partial switch c in cmd.type {
		case Cmd_Set_Render_Target:
			if id, is_image := c.target.(Image); is_image && c.velocity {
				use(b, images, frame_n, id, k)
			}
		case Cmd_Composite_Velocity:
			// Only an image drawn into with velocity has a twin to read.
			if i, _, ok := sw_image_index(b, images, frame_n, c.source); ok && b.lend_use[i][0] >= 0 {
				use(b, images, frame_n, c.source, k)
			}
		}
	}
	screen := int(b.width * b.height)
	total := screen + sw_pack(b, b.lend_use[:], b.lend_size[:], &b.twin_at)
	for u, i in b.lend_use {
		b.twin_at[i] = screen + b.twin_at[i] if u[0] >= 0 else -1
	}
	if len(b.twins) < total {
		delete(b.twins, b.allocator)
		b.twins, _ = make([][4]f32, sw_grown(len(b.twins), total), b.allocator)
	}
	if len(b.twins) < total {
		clear(&b.twin_at)
		return
	}
	b.screen_twin = {b.twins[:b.width * b.height], b.width, b.height}
	mem.zero_slice(b.screen_twin.pixels)
}

// The twin of `target` (nil: the screen), none without `velocity`.
@(private = "file")
sw_twin_of :: proc(b: ^Software_Backend, images: ^Image_Store, target: Render_Target, velocity: bool) -> Sw_Twin {
	id, is_image := target.(Image)
	if !velocity || !is_image {
		return b.screen_twin if velocity else {}
	}
	i, info, ok := sw_image_index(b, images, len(images.frame), id)
	if !ok || i >= len(b.twin_at) || b.twin_at[i] < 0 {
		return {}
	}
	return {b.twins[b.twin_at[i]:][:info.width * info.height], info.width, info.height}
}

// A layer's motion onto the target's twin (Cmd_Composite_Velocity) with
// velocity.frag, over the part of its window inside the target: its twin and
// its coverage read nearest at the pixel, as the GPU draws it.
@(private = "file")
sw_composite_velocity :: proc(b: ^Software_Backend, images: ^Image_Store, c: Cmd_Composite_Velocity) -> (stopped: bool) {
	st: Sw_Stage
	lane, _ := work.lane_here()
	if lane == 0 {
		st.stop = work.stopped()
		if !st.stop {
			b.quad_stage, st.go = sw_composite_velocity_pass(b, images, c)
			b.band_next[0] = 0
		}
	}
	work.lane_broadcast(&st)
	if st.stop || !st.go {
		return st.stop
	}
	job := &b.quad_stage
	sw_band_sweep(&b.band_next[0], int(job.raster.twin.height), lane, job, sw_quad_band)
	work.lane_sync()
	return false
}

@(private = "file")
sw_composite_velocity_pass :: proc(b: ^Software_Backend, images: ^Image_Store, c: Cmd_Composite_Velocity) -> (job: Sw_Quad_Pass, ok: bool) {
	src := sw_twin_of(b, images, c.source, true)
	alpha, found := lookup_texture(images, c.alpha)
	if b.twin.pixels == nil || src.pixels == nil || !found || c.w <= 0 || c.h <= 0 {
		return
	}
	sw_programs_need(b, {.Composite_Velocity}, 0)
	// The window's corner on the target.
	wx, wy := i32(c.x) - b.origin.x, i32(c.y) - b.origin.y
	coverage := sw_channel(alpha, .Nearest, {})
	job = Sw_Quad_Pass {
		b       = b,
		unit    = b.programs[.Composite_Velocity][0],
		raster  = {twin = b.twin, x0 = max(wx, 0), y0 = max(wy, 0), x1 = min(wx + i32(c.w), i32(b.twin.width)), y1 = min(wy + i32(c.h), i32(b.twin.height))},
		quad_tc = {1 / c.w, 1 / c.h, -f32(wx) / c.w, -f32(wy) / c.h},
		images  = {oksl.channel_image(src.pixels, int(src.width), int(src.height)), coverage},
	}
	// The opacity rides in the paint's first word.
	job.paint[0] = {c.opacity, 0, 0, 0}
	return job, true
}

// The screen's twin as velocity and nearness (software_backend_velocity).
@(private = "file")
sw_resolve_velocity :: proc(b: ^Software_Backend) {
	n := len(b.screen_twin.pixels)
	resize(&b.velocity, n)
	resize(&b.nearness, n)
	for t, i in b.screen_twin.pixels {
		b.velocity[i] = t.xy
		b.nearness[i] = t.z
	}
}

// Resolves every frame-scoped image (packing `.Target`s by lifetime into
// `transient`, and copying `.Upload`s + mip chains into `upload_pixels`).
@(private = "file")
sw_lend :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame) {
	frame_n := len(frame.frame_images)
	resize(&b.frame_entries, frame_n)
	slice.zero(b.frame_entries[:])

	// 1. Frame `.Upload`s: copy level 0 (and build mips) into aligned `upload_pixels`.
	upload_total := 0
	for desc in frame.frame_images {
		if desc.kind == .Upload {
			upload_total += (image_chain_bytes(desc.info) + 63) &~ 63
		}
	}
	if len(b.upload_pixels) < upload_total {
		delete(b.upload_pixels, b.allocator)
		b.upload_pixels, _ = sw_make_pixels(sw_grown(len(b.upload_pixels), upload_total), b.allocator)
	}
	upload_at := 0
	if len(b.upload_pixels) >= upload_total {
		for desc, i in frame.frame_images {
			if desc.kind != .Upload {
				continue
			}
			chain := image_chain_bytes(desc.info)
			span := (chain + 63) &~ 63
			dst := b.upload_pixels[upload_at:][:chain]
			src_px := frame.frame_pixels[desc.pixels.start:][:desc.pixels.count]
			copy(dst[:len(src_px)], src_px)
			if .Generate_Mipmaps in desc.info.flags && chain > len(src_px) {
				image_levels_build(desc.info, dst)
			}
			b.frame_entries[i] = {info = desc.info, backing = {pixels = raw_data(dst), kind = .Pixels}}
			upload_at += span
		}
	}

	// 2. Frame `.Target`s packed by lifetime into `b.transient`.
	frame_target_lifetimes(frame, &b.lend_use)
	resize(&b.lend_size, frame_n)
	for desc, i in frame.frame_images {
		b.lend_size[i] = sw_span(desc.info) if desc.kind == .Target && b.lend_use[i][0] >= 0 else 0
	}
	total := sw_pack(b, b.lend_use[:frame_n], b.lend_size[:frame_n], &b.lend_at)
	if len(b.transient) < total {
		delete(b.transient, b.allocator)
		b.transient, _ = sw_make_pixels(sw_grown(len(b.transient), total), b.allocator)
	}
	for desc, i in frame.frame_images {
		if desc.kind == .Target && b.lend_use[i][0] >= 0 && len(b.transient) >= total {
			size := int(desc.info.width * desc.info.height * bytes_per_pixel(desc.info.format))
			b.frame_entries[i] = {info = desc.info, backing = {pixels = raw_data(b.transient[b.lend_at[i]:][:size]), kind = .Pixels}}
		}
	}
}

// Places each slot used (`uses[i][0] >= 0`) at an offset of one block, in
// order of first use: the smallest free run its size fits (what slots whose
// last use has passed gave back, adjacent runs merged), else the block's
// end. Slots whose uses don't overlap share room, so the block, whose size
// it returns, holds what is live at once.
@(private = "file")
sw_pack :: proc(b: ^Software_Backend, uses: [][2]int, sizes: []int, at: ^[dynamic]int) -> int {
	clear(&b.lend_order)
	for u, i in uses {
		if u[0] >= 0 {
			append(&b.lend_order, [2]int{u[0], i})
		}
	}
	slice.sort_by(b.lend_order[:], proc(x, y: [2]int) -> bool {
		return x[0] < y[0] || x[0] == y[0] && x[1] < y[1]
	})
	resize(at, len(uses))
	clear(&b.lend_free)
	clear(&b.lend_live)
	total := 0
	for o in b.lend_order {
		first, i := o[0], o[1]
		// Give back the runs of slots whose last use came before this one.
		for k := 0; k < len(b.lend_live); {
			l := b.lend_live[k]
			if uses[l][1] >= first {
				k += 1
				continue
			}
			sw_lend_free(&b.lend_free, at[l], sizes[l])
			unordered_remove(&b.lend_live, k)
		}
		n := sizes[i]
		best := -1
		for f, k in b.lend_free {
			if f[1] >= n && (best < 0 || f[1] < b.lend_free[best][1]) {
				best = k
			}
		}
		if best >= 0 {
			at[i] = b.lend_free[best][0]
			b.lend_free[best] += {n, -n}
			if b.lend_free[best][1] == 0 {
				ordered_remove(&b.lend_free, best)
			}
		} else if len(b.lend_free) > 0 && slice.last(b.lend_free[:])[0] + slice.last(b.lend_free[:])[1] == total {
			// The free run at the block's end grows to fit.
			f := pop(&b.lend_free)
			at[i] = f[0]
			total = f[0] + n
		} else {
			at[i] = total
			total += n
		}
		append(&b.lend_live, i)
	}
	return total
}

// Returns [at, at + n) to the free runs (sorted by offset), merged with the
// runs it touches.
@(private = "file")
sw_lend_free :: proc(free: ^[dynamic][2]int, at, n: int) {
	k := 0
	for k < len(free) && free[k][0] < at {
		k += 1
	}
	inject_at(free, k, [2]int{at, n})
	if k + 1 < len(free) && free[k][0] + free[k][1] == free[k + 1][0] {
		free[k][1] += free[k + 1][1]
		ordered_remove(free, k + 1)
	}
	if k > 0 && free[k - 1][0] + free[k - 1][1] == free[k][0] {
		free[k - 1][1] += free[k][1]
		ordered_remove(free, k)
	}
}

// A transient image's span of the block: its pixels, rounded up to a cache
// line so each starts on one.
@(private = "file")
sw_span :: #force_inline proc "contextless" (info: Image_Info) -> int {
	n := int(info.width * info.height * bytes_per_pixel(info.format))
	return (n + 63) &~ 63
}

// A draw of a run in the bands it reaches: the command (its index in the
// run) and its instance (index in the frame's shapes; SW_NO_INSTANCE for a
// clear).
@(private = "file")
Sw_Binned :: struct {
	cmd:  u32,
	inst: u32,
}

@(private = "file")
SW_NO_INSTANCE :: max(u32)

@(private = "file")
Sw_Run :: struct {
	b:      ^Software_Backend,
	images: ^Image_Store,
	frame:  Backend_Frame,
	cmds:   []Command,
	target: Sw_Target,
	origin: [2]i32,
	twin:   Sw_Twin,
}

// Draws a run's commands (clears and shape draws on the current target):
// each instance (or clear) is binned once into the row bands it reaches,
// then every band draws its own, in order, on the render's lanes. A pixel
// gets the same draws in the same order as drawing the commands one after
// another, so the result is the same.
@(private = "file")
sw_draw_run :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame, cmds: []Command) -> (stopped: bool) {
	// Every lane sees the same commands: an empty run is no stage.
	if len(cmds) == 0 {
		return false
	}
	st: Sw_Stage
	lane, _ := work.lane_here()
	if lane == 0 {
		st.stop = work.stopped()
		if !st.stop {
			b.run_stage.run, st.go = sw_run_bin(b, images, frame, cmds)
			b.run_stage.glyphs = sw_glyph_fill_begin(b, frame)
			b.band_next[0], b.glyph_next = 0, 0
			st.stop = work.stopped()
		}
	}
	work.lane_broadcast(&st)
	if st.stop || !st.go {
		return st.stop
	}
	stage := &b.run_stage
	// The run's new glyphs, each into its own span, before the bands read
	// them.
	sw_glyph_fill_sweep(&stage.glyphs)
	work.lane_sync()
	sw_band_sweep(&b.band_next[0], int(stage.run.target.height), lane, &stage.run, sw_run_band)
	work.lane_sync()
	return false
}

// A run as lane 0 binned it, and its new glyphs to fill.
@(private = "file")
Sw_Run_Stage :: struct {
	run:    Sw_Run,
	glyphs: Sw_Glyph_Fill,
}

// Lane 0's part of a run: its instances and clears binned into the row
// bands they reach, and the groups and pieces the bands read. False when
// the run draws nothing.
@(private = "file")
sw_run_bin :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame, cmds: []Command) -> (run: Sw_Run, ok: bool) {
	target, found := sw_active_target(b, images)
	if !found {
		return
	}
	run = Sw_Run{b, images, frame, cmds, target, b.origin, b.twin}
	rows := int(target.height)
	bands := (rows + SW_BAND_ROWS - 1) / SW_BAND_ROWS
	if bands == 0 {
		return
	}
	// Count each band's draws into starts[k + 1] (keeping the instances'
	// bounds), sum them into ends, fill each band from its start (leaving
	// starts[k] at band k's end), then shift back.
	resize(&b.starts, bands + 1)
	mem.zero_slice(b.starts[:])
	needs: bit_set[Sw_Unit]
	for fill in ([2]bool{false, true}) {
		if fill {
			for band in 0 ..< bands {
				b.starts[band + 1] += b.starts[band]
			}
			// Sized from the count: the bins keep their largest run's room.
			total := int(b.starts[bands])
			if total == 0 {
				return
			}
			if cap(b.binned) < total {
				reserve(&b.binned, total)
			}
			resize(&b.binned, total)
		}
		for cmd, k in cmds {
			r := sw_raster(&run, cmd)
			#partial switch c in cmd.type {
			case Cmd_Clear_Rect:
				sw_bin(&run, fill, {u32(k), SW_NO_INSTANCE}, max(r.y0, i32(c.y)), min(r.y1, i32(c.y + c.h)))
			case Cmd_Draw_Shapes:
				if image_valid(cmd.image) {
					if _, tex_ok := lookup_texture(images, cmd.image); !tex_ok {
						continue
					}
				}
				if image_valid(cmd.clip_image) {
					if _, clip_ok := lookup_texture(images, cmd.clip_image); !clip_ok {
						continue
					}
				}
				if !fill && c.group != 0 && c.instances.count > 0 {
					needs += {.Marker_Group if frame.shapes[c.instances.start].marker != .None else .Shape_Group}
				}
				for i in c.instances.start ..< c.instances.start + c.instances.count {
					if !fill {
						b.bounds[i] = instance_bounds(frame.shapes[i], frame.shape_words)
						if cmd.composite_operation == composite_state_from_op(.Source_Over) {
							b.bounds[i] = sw_scissor_cut(&b.state_rows[frame.shapes[i].state], b.bounds[i])
						}
						t := frame.shapes[i].transform
						if c.group == 0 && sw_glyph_assign(b, frame, cmd, target, i) {
							// Drawn by sw_fill_solid from the glyph table.
						} else if c.group == 0 {
							s := frame.shapes[i]
							if !sw_can_blit_image(b, images, cmd, target, run.twin, i, s, frame.shape_words) {
								fill_solid := s.hairline == 0 && s.marker == .None && s.widen == 0 && s.edge != .Aliased && sw_can_fill_solid(b, images, cmd, target, s)
								_, cuts := sw_scissor_cuts_box(&b.state_rows[s.state], sw_pixels(&r, b.bounds[i]))
								if !fill_solid || cuts {
									needs += {.Shape_Box if t[1] == 0 && t[2] == 0 else .Shape}
								}
								if !fill_solid && s.hairline == 0 && s.marker == .None && s.widen == 0 {
									needs += {.Shape_Inside}
								}
							}
						}
					}
					ib := b.bounds[i]
					sw_bin(&run, fill, {u32(k), i}, clamp_i32(math.floor(ib.miny), r.y0, r.y1), clamp_i32(math.ceil(ib.maxy), r.y0, r.y1))
				}
			}
		}
	}
	for band := bands; band > 0; band -= 1 {
		b.starts[band] = b.starts[band - 1]
	}
	b.starts[0] = 0
	sw_programs_need(b, needs, int(run.twin.pixels != nil))
	sw_build_groups(b, frame, cmds)
	sw_build_pieces(&run, bands)
	return run, true
}

// The run's groups as the group and marker shaders read them, before its
// bands: each group's grid and its members' words (copied after it, each
// drawn level once a member) in `group_words`, the members' rows (words at
// their copies) and motions in `group_rows` and `group_motions`, and each
// command's group in `group_of` (-1: none).
@(private = "file")
sw_build_groups :: proc(b: ^Software_Backend, frame: Backend_Frame, cmds: []Command) {
	clear(&b.group_words)
	clear(&b.group_rows)
	clear(&b.group_motions)
	clear(&b.groups)
	resize(&b.group_of, len(cmds))
	for cmd, k in cmds {
		b.group_of[k] = -1
		c, is_draw := cmd.type.(Cmd_Draw_Shapes)
		if !is_draw || c.group == 0 || c.instances.count == 0 {
			continue
		}
		members := frame.shapes[c.instances.start:][:c.instances.count]
		grid := group_grid(&b.group_grid, &b.group_words, members, frame.shape_words)
		b.group_of[k] = i32(len(b.groups))
		append(&b.groups, Sw_Group{grid, u32(len(b.group_rows))})
		for inst, i in members {
			at := u32(len(b.group_words))
			if inst.marker == .None {
				// The group shader reads each member's grid.
				if words := instance_words(inst, frame.shape_words); cv.has_grid(words) {
					append(&b.group_words, ..words)
				} else {
					cv.grid_append(&b.grid_builder, words, &b.group_words)
				}
			}
			append(&b.group_rows, shader_instance(inst, frame.shape_words, at, {}))
			m: Shader_Motion
			if len(frame.motions) > 0 {
				m = b.motion_rows[int(c.instances.start) + i]
			}
			append(&b.group_motions, m)
		}
	}
}

// A draw reaching rows [y0, y1) (drawing coordinates) of the run's target:
// counted in each band it reaches, or placed there (`fill`).
@(private = "file")
sw_bin :: proc(run: ^Sw_Run, fill: bool, item: Sw_Binned, y0, y1: i32) {
	if y0 >= y1 {
		return
	}
	b := run.b
	for band in int(y0 - run.origin.y) / SW_BAND_ROWS ..= int(y1 - 1 - run.origin.y) / SW_BAND_ROWS {
		if fill {
			b.binned[b.starts[band]] = item
			b.starts[band] += 1
		} else {
			b.starts[band + 1] += 1
		}
	}
}

// One band of a run: its draws, a command's together, with this lane's
// shading scratch set.
@(private = "file")
sw_run_band :: proc(data: rawptr, lane, y0, y1: int) {
	run := (^Sw_Run)(data)
	b := run.b
	k := y0 / SW_BAND_ROWS
	items := b.binned[b.starts[k]:b.starts[k + 1]]
	top, bottom := i32(y0) + run.origin.y, i32(y1) + run.origin.y
	lanes := &b.lanes[lane]
	// oksl's Scratch grows from context.allocator.
	context.allocator = runtime.heap_allocator()
	for i := 0; i < len(items); {
		j := i + 1
		for j < len(items) && items[j].cmd == items[i].cmd {
			j += 1
		}
		sw_band_command(run, items[i].cmd, items[i:j], k, top, bottom, lanes)
		i = j
	}
}

// Pixels are addressed in drawing coordinates: (x, y) is target pixel
// (x - ox, y - oy), and [x0, x1) x [y0, y1) is the drawable area.
@(private = "file")
Raster :: struct {
	target:  Sw_Target,
	ox, oy:  i32,
	x0, y0:  i32,
	x1, y1:  i32,
	blend:   Composite_Operation_State,
	twin:    Sw_Twin,
}

@(private = "file")
clamp_i32 :: #force_inline proc "contextless" (v: f32, lo, hi: i32) -> i32 {
	return i32(clamp(v, f32(lo), f32(hi)))
}

// The command's drawable area on the run's target (its scissor applied).
@(private = "file")
sw_raster :: proc(run: ^Sw_Run, cmd: Command) -> Raster {
	r := Raster {
		target  = run.target,
		blend   = cmd.composite_operation,
		ox      = run.origin.x,
		oy      = run.origin.y,
		x0      = run.origin.x,
		y0      = run.origin.y,
		x1      = run.origin.x + i32(run.target.width),
		y1      = run.origin.y + i32(run.target.height),
		twin    = run.twin,
	}
	if sr, ok := cmd.scissor_rect.?; ok {
		r.x0 = clamp_i32(math.floor(sr.x), r.x0, r.x1)
		r.y0 = clamp_i32(math.floor(sr.y), r.y0, r.y1)
		r.x1 = clamp_i32(math.ceil(sr.x + sr.w), r.x0, r.x1)
		r.y1 = clamp_i32(math.ceil(sr.y + sr.h), r.y0, r.y1)
	}
	return r
}

// Command `k`'s draws in band `band`, rows [top, bottom).
@(private = "file")
sw_band_command :: proc(run: ^Sw_Run, k: u32, items: []Sw_Binned, band: int, top, bottom: i32, lanes: ^Sw_Lanes) {
	cmd := run.cmds[k]
	r := sw_raster(run, cmd)
	r.y0 = max(r.y0, top)
	r.y1 = min(r.y1, bottom)
	if r.y0 >= r.y1 {
		return
	}
	frame := run.frame
	#partial switch c in cmd.type {
	case Cmd_Clear_Rect:
		sw_clear_rect(&r, c)
	case Cmd_Draw_Shapes:
		b := run.b
		// The draw's image as `tex`; white without one, as the GPU binds then.
		// Its clip's image as `glyphtex` (clip_coverage).
		textures := [2]oksl.Channel_Image{sw_white(), sw_white()}
		if tex, ok := lookup_texture(run.images, cmd.image); ok {
			textures[0] = sw_channel(tex, cmd.image_sampling, cmd.image_repeat)
			textures[0].levels = sw_levels(tex, &lanes.levels)
		}
		if clip, ok := lookup_texture(run.images, cmd.clip_image); ok {
			textures[1] = sw_channel(clip, .Nearest, {})
		}
		// With a twin, the units' motion variants, whose motion goes over it.
		motion := int(r.twin.pixels != nil)
		paints := sw_table_span(SW_SPAN_PAINTS, b.paint_rows[:])
		states := sw_table_span(SW_SPAN_STATES, b.state_rows[:])
		if g := b.group_of[k]; g >= 0 {
			group := b.groups[g]
			grid := group.grid
			unit := Sw_Unit.Marker_Group if frame.shapes[c.instances.start].marker != .None else .Shape_Group
			// Cell units at the pixel: the group's records map them to
			// drawing coordinates.
			to_cells := Transform2D{1 / grid.cell.x, 0, 0, 1 / grid.cell.y, -grid.area.minx / grid.cell.x, -grid.area.miny / grid.cell.y}
			spans := [5]oksl.Gpu_Span{paints, sw_table_span(SW_SPAN_SHAPES, b.group_words[:]), sw_table_span(SW_SPAN_INSTANCES, b.group_rows[:]), states, sw_table_span(SW_SPAN_MOTIONS, b.group_motions[:])}
			push := sw_shape_push(to_cells, {}, {u32(grid.head), c.group - 1, group.first, 0}, 0, textures[:])
			sw_shade_rect(lanes, &r, b.programs[unit][motion], sw_pixels(&r, grid.area), mem.ptr_to_bytes(&push), spans[:], textures[:])
			return
		}
		for it in items {
			inst := frame.shapes[it.inst]
			px := sw_pixels(&r, b.bounds[it.inst])
			if px[0] >= px[2] || px[1] >= px[3] {
				continue
			}
			words := instance_words(inst, frame.shape_words)
			if sw_blit_image(b, run.images, cmd, &r, it.inst, inst, words, px) {
				continue
			}
			mid, cuts := sw_scissor_cuts_box(&b.state_rows[inst.state], px)
			if !cuts {
				if sw_fill_solid(lanes, &r, b, run.images, cmd, it.inst, inst, words, px, band) {
					continue
				}
			}
			// The shader reads a grid built for it, where there is one.
			shader_words := words
			if g := b.grid_at[it.inst]; g.count > 0 {
				shader_words = b.grid_words[g.start:][:g.count]
			}
			unit := Sw_Unit.Shape_Box if inst.transform[1] == 0 && inst.transform[2] == 0 else .Shape
			uv, data := shader_instance_inputs(inst, 0)
			data.w = it.inst
			spans := [4]oksl.Gpu_Span{paints, sw_table_span(SW_SPAN_SHAPES, shader_words), states, sw_table_span(SW_SPAN_MOTIONS, b.motion_rows[:])}
			prog := b.programs[unit][motion]
			push := sw_shape_push(transform_inverse(inst.transform), uv, data, inst.state, textures[:])
			if cuts && (mid[0] >= mid[2] || mid[1] >= mid[3]) {
				sw_shade_rect(lanes, &r, prog, px, mem.ptr_to_bytes(&push), spans[:], textures[:])
				continue
			}
			box := mid if cuts else px
			// A fill: its coverage accumulated from its pieces (or sw_fill_solid
			// on the strict interior of a fractional scissor), and its paint
			// shaded where it covers: at coverage 1, scaled by the pixel's (the
			// paint's colour and motion are linear in it). An aliased fill's
			// partly covered quads take the shader's winding test.
			if !cuts || !sw_fill_solid(lanes, &r, b, run.images, cmd, it.inst, inst, words, box, band) {
				if !sw_coverage(lanes, b, it.inst, inst, words, box, band) {
					sw_shade_rect(lanes, &r, prog, box, mem.ptr_to_bytes(&push), spans[:], textures[:])
				} else {
					inside := b.programs[.Shape_Inside][motion]
					sw_shade_quads(lanes, &r, inside, box, lanes.inside[:], mem.ptr_to_bytes(&push), spans[:], textures[:])
					if inst.edge == .Aliased {
						sw_shade_quads(lanes, &r, prog, box, lanes.edge[:], mem.ptr_to_bytes(&push), spans[:], textures[:])
					} else {
						cov := Sw_Coverage{lanes.cov[:], box.xy &~ 1, int(box[2] - (box[0] &~ 1) + 1) / 2 * 2 + 1, inst.edge == .Smooth}
						sw_shade_quads(lanes, &r, inside, box, lanes.edge[:], mem.ptr_to_bytes(&push), spans[:], textures[:], cov)
					}
				}
			}
			if cuts {
				strips := [4][4]i32{
					{px[0], px[1], px[2], mid[1]},
					{px[0], mid[3], px[2], px[3]},
					{px[0], mid[1], mid[0], mid[3]},
					{mid[2], mid[1], px[2], mid[3]},
				}
				for st in strips {
					if st[0] < st[2] && st[1] < st[3] {
						sw_shade_rect(lanes, &r, prog, st, mem.ptr_to_bytes(&push), spans[:], textures[:])
					}
				}
			}
		}
	}
}

@(private = "file")
sw_clear_rect :: proc(r: ^Raster, c: Cmd_Clear_Rect) {
	x0 := max(r.x0, i32(c.x))
	y0 := max(r.y0, i32(c.y))
	x1 := min(r.x1, i32(c.x + c.w))
	y1 := min(r.y1, i32(c.y + c.h))
	if x0 >= x1 || y0 >= y1 {
		return
	}
	col := color_to_array(premultiplied(c.color))
	if r.target.format == .RGBA8 {
		packed := transmute(u32)to_unorm8x4(col)
		px := slice.reinterpret([]u32, r.target.pixels)
		w := int(r.target.width)
		tx0, tx1 := int(x0 - r.ox), int(x1 - r.ox)
		for y in y0 ..< y1 {
			row := px[int(y - r.oy) * w + tx0 : int(y - r.oy) * w + tx1]
			for &p in row {
				p = packed
			}
		}
	} else {
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				store_texel(r.target, u32(x - r.ox), u32(y - r.oy), col)
			}
		}
	}
	// What a clear leaves is still and farthest, at its alpha.
	if r.twin.pixels != nil {
		for y in y0 ..< y1 {
			row := r.twin.pixels[int(y - r.oy) * int(r.twin.width):]
			for x in x0 ..< x1 {
				row[x - r.ox] = {0, 0, 0, col[3]}
			}
		}
	}
}

// ---- textures ----------------------------------------------------------------

@(private = "file")
Sw_Texture :: struct {
	pixels: []u8,
	width:  u32,
	height: u32,
	format: Pixel_Format,
	flags:  Image_Flags,
}

@(private = "file")
lookup_texture :: proc(images: ^Image_Store, id: Image) -> (Sw_Texture, bool) {
	if !image_valid(id) {
		return {}, false
	}
	entry, ok := image_store_get(images, id)
	if !ok || entry.backing.pixels == nil || entry.info.width == 0 || entry.info.height == 0 {
		return {}, false
	}
	// Bound to oksl, and `fetch` reads it unchecked: an image's pixels are
	// all its levels (image_pixels).
	return {image_pixels(entry), entry.info.width, entry.info.height, entry.info.format, entry.info.flags}, true
}

// `t` as a shader's texture (a channel oksl reads itself), filtered and
// wrapped by `sampling` and `repeat` as the GPU backends' samplers are, its
// texels as stored (Gray8 and Gray16 are (g, 0, 0, 1)).
@(private = "file")
sw_channel :: proc "contextless" (t: Sw_Texture, sampling := Image_Sampling.Linear, repeat := Image_Repeat{}) -> oksl.Channel_Image {
	@(static, rodata)
	FORMATS := [Pixel_Format]oksl.Channel_Format {
		.RGBA8   = .Rgba8,
		.Gray8   = .Gray8,
		.Gray16  = .Gray16,
		.RGBA16F = .Rgba16f,
	}
	return {
		format = FORMATS[t.format],
		pixels = t.pixels,
		width  = int(t.width),
		height = int(t.height),
		filter = .Nearest if sampling == .Nearest else .Linear,
		wrap   = {.Repeat if .X in repeat else .Clamp, .Repeat if .Y in repeat else .Clamp},
	}
}

// A texture's levels above level 0 (Image_Flag.Generate_Mipmaps), in
// `levels`; none when it keeps only level 0, or its pixels (lent ones) hold
// no more.
@(private = "file")
sw_levels :: proc "contextless" (t: Sw_Texture, levels: ^[IMAGE_MAX_LEVELS - 1]oksl.Channel_Level) -> []oksl.Channel_Level {
	info := Image_Info{t.flags, t.width, t.height, t.format}
	n := image_level_count(info)
	if n == 1 || len(t.pixels) < image_chain_bytes(info) {
		return nil
	}
	for l in 1 ..< n {
		w, h, at := image_level(info, l)
		levels[l - 1] = {texels = t.pixels[at:][:int(w * h * bytes_per_pixel(t.format))], width = int(w), height = int(h)}
	}
	return levels[:n - 1]
}

@(private = "file", rodata)
SW_WHITE := [4]u8{255, 255, 255, 255}

// One white texel: the texture of a draw without an image.
@(private = "file")
sw_white :: proc "contextless" () -> oksl.Channel_Image {
	return {format = .Rgba8, pixels = SW_WHITE[:], width = 1, height = 1}
}

// ---- texels -------------------------------------------------------------------------

// Texel as a GPU sampler returns it: Gray8 and Gray16 are (g, 0, 0, 1).
@(private = "file")
fetch :: #force_inline proc "contextless" (t: Sw_Texture, x, y: u32) -> [4]f32 {
	i := int(y * t.width + x)
	_ = t.pixels[(i + 1) * int(bytes_per_pixel(t.format)) - 1]
	return decode_texel(raw_data(t.pixels), i, t.format)
}

// Texel `i` of pixels in `format`, unchecked: the caller knows it is there.
@(private = "file")
decode_texel :: #force_inline proc "contextless" (pixels: [^]u8, i: int, format: Pixel_Format) -> [4]f32 {
	switch format {
	case .RGBA8:
		p := pixels[i * 4:]
		return {f32(p[0]), f32(p[1]), f32(p[2]), f32(p[3])} / 255
	case .Gray8:
		return {f32(pixels[i]) / 255, 0, 0, 1}
	case .Gray16:
		return {f32(u16(pixels[i * 2]) | u16(pixels[i * 2 + 1]) << 8) / 65535, 0, 0, 1}
	case .RGBA16F:
		p := (^[4]u16)(&pixels[i * 8])^
		return {half_to_f32(p[0]), half_to_f32(p[1]), half_to_f32(p[2]), half_to_f32(p[3])}
	}
	return {}
}

// f32(f16) for every finite half, without the library call it is on CPUs
// without F16C (Odin's default target): the bits moved to f32's places,
// scaled by 2^112 for the exponent bias (subnormals included).
@(private = "file")
half_to_f32 :: #force_inline proc "contextless" (h: u16) -> f32 {
	return transmute(f32)(transmute(u32)(transmute(f32)(u32(h & 0x7fff) << 13) * 0h77800000) | u32(h & 0x8000) << 16)
}

@(private = "file")
load_texel :: #force_inline proc "contextless" (t: Sw_Target, x, y: u32) -> [4]f32 {
	return fetch({t.pixels, t.width, t.height, t.format, {}}, x, y)
}

@(private = "file")
to_unorm8 :: #force_inline proc "contextless" (v: f32) -> u8 {
	return u8(clamp(v * 255 + 0.5, 0, 255))
}

// to_unorm8 of each of the four at once.
@(private = "file")
to_unorm8x4 :: #force_inline proc "contextless" (c: [4]f32) -> [4]u8 {
	return simd.to_array(cast(#simd[4]u8)simd.clamp(simd.from_array(c) * 255 + 0.5, 0, 255))
}

// clamp(c, 0, 1) for each of the four at once.
@(private = "file")
saturate4 :: #force_inline proc "contextless" (c: [4]f32) -> [4]f32 {
	return simd.to_array(simd.clamp(simd.from_array(c), 0, 1))
}

@(private = "file")
store_texel :: #force_inline proc "contextless" (t: Sw_Target, x, y: u32, c: [4]f32) {
	i := int(y * t.width + x)
	switch t.format {
	case .RGBA8:
		(^[4]u8)(raw_data(t.pixels[i * 4:][:4]))^ = to_unorm8x4(c)
	case .Gray8:
		t.pixels[i] = to_unorm8(c[0])
	case .Gray16:
		v := u16(clamp(c[0], 0, 1) * 65535 + 0.5)
		t.pixels[i * 2], t.pixels[i * 2 + 1] = u8(v), u8(v >> 8)
	case .RGBA16F:
		(^[4]f16)(&t.pixels[i * 8])^ = {f16(c[0]), f16(c[1]), f16(c[2]), f16(c[3])}
	}
}

// ---- blending ------------------------------------------------------------------------

@(private = "file")
factor_rgb :: #force_inline proc "contextless" (f: Blend_Factor, src, dst: [4]f32) -> [3]f32 {
	switch f {
	case .Zero:
		return {0, 0, 0}
	case .One:
		return {1, 1, 1}
	case .Src_Color:
		return src.rgb
	case .One_Minus_Src_Color:
		return 1 - src.rgb
	case .Dst_Color:
		return dst.rgb
	case .One_Minus_Dst_Color:
		return 1 - dst.rgb
	case .Src_Alpha:
		return src.a
	case .One_Minus_Src_Alpha:
		return 1 - src.a
	case .Dst_Alpha:
		return dst.a
	case .One_Minus_Dst_Alpha:
		return 1 - dst.a
	case .Src_Alpha_Saturate:
		return min(src.a, 1 - dst.a)
	}
	return {}
}

@(private = "file")
factor_alpha :: #force_inline proc "contextless" (f: Blend_Factor, sa, da: f32) -> f32 {
	switch f {
	case .Zero:
		return 0
	case .One, .Src_Alpha_Saturate:
		return 1
	case .Src_Color, .Src_Alpha:
		return sa
	case .One_Minus_Src_Color, .One_Minus_Src_Alpha:
		return 1 - sa
	case .Dst_Color, .Dst_Alpha:
		return da
	case .One_Minus_Dst_Color, .One_Minus_Dst_Alpha:
		return 1 - da
	}
	return 0
}

// Blends `src` onto the target's texel as a GPU's blend unit does: a unorm
// target clamps the source to [0, 1] first and the result as it stores it
// (store_texel); an RGBA16F target clamps neither.
@(private = "file")
blend_texel :: #force_inline proc "contextless" (t: Sw_Target, x, y: u32, s: Composite_Operation_State, src: [4]f32) {
	src := src
	if t.format != .RGBA16F {
		src = saturate4(src)
	}
	if s.src_rgb == .One && s.src_alpha == .One {
		if (s.dst_rgb == .Zero && s.dst_alpha == .Zero) || (s.dst_rgb == .One_Minus_Src_Alpha && s.dst_alpha == .One_Minus_Src_Alpha && src[3] >= 1) {
			store_texel(t, x, y, src)
			return
		}
	}
	dst := load_texel(t, x, y)
	sf := factor_rgb(s.src_rgb, src, dst)
	df := factor_rgb(s.dst_rgb, src, dst)
	rgb := src.rgb * sf + dst.rgb * df
	a := src.a * factor_alpha(s.src_alpha, src.a, dst.a) + dst.a * factor_alpha(s.dst_alpha, src.a, dst.a)
	store_texel(t, x, y, {rgb.r, rgb.g, rgb.b, a})
}

// ---- image filters -------------------------------------------------------------------

// Runs one image filter with the filter unit (shaders/filter.frag), in the
// passes `filter_plan` lays out for every backend: each a quad over its
// output in row bands (sw_quad_band), a two-pass filter's second reading
// the whole first from the intermediate.
@(private = "file")
sw_filter_image :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame, cmd: Command, fi: Cmd_Filter_Image) -> (stopped: bool) {
	st: Sw_Stage
	lane, _ := work.lane_here()
	if lane == 0 {
		st.stop = work.stopped()
		if !st.stop {
			b.filter_stage, st.go = sw_filter_passes(b, images, cmd, fi.target_image, frame.filters[fi.filter])
			b.band_next = {}
		}
	}
	work.lane_broadcast(&st)
	if st.stop || !st.go {
		return st.stop
	}
	passes := &b.filter_stage
	// A two-pass filter's second pass reads the whole first.
	for &job, k in passes.jobs[:passes.count] {
		sw_band_sweep(&b.band_next[k], int(job.raster.target.height), lane, &job, sw_quad_band)
		work.lane_sync()
	}
	if lane == 0 && passes.copy && !work.stopped() {
		copy(passes.dst, passes.mid)
	}
	return false
}

// A filter's passes as lane 0 lays them out, and the copy that ends some
// (filter_plan).
@(private = "file")
Sw_Filter_Passes :: struct {
	jobs:     [2]Sw_Quad_Pass,
	count:    int,
	copy:     bool,
	dst, mid: []u8,
}

@(private = "file")
sw_filter_passes :: proc(b: ^Software_Backend, images: ^Image_Store, cmd: Command, target: Image, filter: Image_Filter) -> (passes: Sw_Filter_Passes, ok: bool) {
	src, src_ok := lookup_texture(images, cmd.image)
	dst_entry, dst_ok := image_store_get(images, target)
	if !src_ok || !dst_ok || dst_entry.backing.pixels == nil {
		return
	}
	backdrop := filter_backdrop(filter)
	back, back_ok := lookup_texture(images, backdrop)
	back_info: Maybe(Image_Info)
	if back_ok {
		back_info = Image_Info{back.flags, back.width, back.height, back.format}
	}
	src_info := Image_Info{src.flags, src.width, src.height, src.format}
	plan, planned := filter_plan(filter, src_info, dst_entry.info, back_info, target == cmd.image || target == backdrop)
	if !planned {
		return
	}
	dst := Sw_Target{image_pixels(dst_entry), dst_entry.info.width, dst_entry.info.height, dst_entry.info.format}
	mid: Sw_Texture
	if plan.count == 2 || plan.copy {
		info := src_info if plan.count == 2 else dst_entry.info
		mid = {sw_blur_tmp(b, int(info.width * info.height * bytes_per_pixel(info.format))), info.width, info.height, info.format, info.flags}
	}
	sw_programs_need(b, {.Filter}, 0)
	_, is_prefilter := filter.(Pattern_Prefilter)
	src_rep := Image_Repeat{.X, .Y} if is_prefilter else Image_Repeat{}
	for pass, k in plan.passes[:plan.count] {
		from := mid if pass.from_mid else src
		to := Sw_Target{mid.pixels, mid.width, mid.height, mid.format} if pass.to_mid else dst
		passes.jobs[k] = Sw_Quad_Pass {
			b       = b,
			unit    = b.programs[.Filter][0],
			raster  = {target = to, x1 = i32(to.width), y1 = i32(to.height), blend = composite_state_from_op(.Copy)},
			quad_tc = {1 / f32(to.width), 1 / f32(to.height), 0, 0},
			paint   = pass.paint,
			images  = {sw_channel(from, .Linear, src_rep if !pass.from_mid else {}), sw_channel(back, .Linear, {}) if back_ok else {}},
		}
	}
	passes.count, passes.copy, passes.dst, passes.mid = plan.count, plan.copy, dst.pixels, mid.pixels
	return passes, true
}

// The intermediate of a filter's passes, `n` bytes.
@(private = "file")
sw_blur_tmp :: proc(b: ^Software_Backend, n: int) -> []u8 {
	if len(b.blur_tmp) < n {
		delete(b.blur_tmp, b.allocator)
		b.blur_tmp, _ = sw_make_pixels(n, b.allocator)
	}
	return b.blur_tmp[:n]
}

// A quad unit drawn over the raster's area as the GPU draws a quad over it
// (its pixels are drawing coordinates): its paint `paint`, `quad_tc`
// the map from a pixel's centre to ftcoord, `images` its `tex` and
// `glyphtex`. A raster without a target takes the unit's output as motion
// over its twin.
@(private = "file")
Sw_Quad_Pass :: struct {
	b:       ^Software_Backend,
	unit:    Sw_Program_Unit,
	raster:  Raster,
	quad_tc: [4]f32,
	paint:   [14][4]f32,
	images:  [2]oksl.Channel_Image,
}

// Rows [y0, y1) of a quad pass, with this lane's shading scratch set.
@(private = "file")
sw_quad_band :: proc(data: rawptr, lane, y0, y1: int) {
	job := (^Sw_Quad_Pass)(data)
	r := job.raster
	r.y0, r.y1 = max(r.y0, i32(y0)), min(r.y1, i32(y1))
	if r.y0 >= r.y1 || r.x0 >= r.x1 {
		return
	}
	lanes := &job.b.lanes[lane]
	// oksl's Scratch grows from context.allocator.
	context.allocator = runtime.heap_allocator()
	// The pass's block is the paints span, alone.
	t := &job.images
	push := Sw_Quad_Push{job.quad_tc, 0, 0, oksl.oplat_sampler_index(t[0].filter, t[0].wrap), 1, oksl.oplat_sampler_index(t[1].filter, t[1].wrap), SW_SPAN_PAINTS}
	spans := [1]oksl.Gpu_Span{sw_table_span(SW_SPAN_PAINTS, job.paint[:])}
	sw_shade_rect(lanes, &r, job.unit, {r.x0, r.y0, r.x1, r.y1}, mem.ptr_to_bytes(&push), spans[:], job.images[:])
}

// ---- row bands -----------------------------------------------------------------------

@(private = "file")
SW_BAND_ROWS :: 16

// A lane's share of `rows` rows in bands of SW_BAND_ROWS: it claims one
// band at a time from the stage's counter, which lane 0 zeroed before
// handing the stage on. Bands write disjoint rows; a band never starts
// another sweep.
@(private = "file")
sw_band_sweep :: proc(next: ^int, rows, lane: int, data: rawptr, band: proc(data: rawptr, lane, y0, y1: int)) {
	count := (rows + SW_BAND_ROWS - 1) / SW_BAND_ROWS
	for !work.stopped() {
		k := sync.atomic_add(next, 1)
		if k >= count {
			return
		}
		y := k * SW_BAND_ROWS
		band(data, lane, y, min(y + SW_BAND_ROWS, rows))
	}
}

// ---- custom programs ------------------------------------------------------------------

@(private = "file")
Sw_Program :: struct {
	module: ^oksl.Module,
}

@(private = "file")
sw_create_program :: proc(data: rawptr, desc: Program_Desc) -> (Backend_Program, Error) {
	b := (^Software_Backend)(data)
	if desc.cpu == nil {
		return {}, .Unsupported_Operation
	}
	p := new(Sw_Program, b.allocator)
	p^ = {desc.cpu}
	return {user = p}, nil
}

@(private = "file")
sw_delete_program :: proc(data: rawptr, program: Backend_Program) {
	b := (^Software_Backend)(data)
	free(program.user, b.allocator)
}

// Rows per band of a program: oksl shades 8x8 batches of 2x2 quads laid
// out from a run's origin, so a band starting on an even row pairs its
// quads (and their derivatives) as a whole-image run does.
@(private = "file")
SW_PROGRAM_BAND_ROWS :: 16

// A program's run as lane 0 sets it up: the target cleared, the channels
// bound.
@(private = "file")
Sw_Program_Run :: struct {
	module:   ^oksl.Module,
	uniforms: []u8,
	width:    int,
	height:   int,
	out:      []u8,
	stride:   int,
	format:   Pixel_Format,
	// The channels as oksl binds them (oksl.fixed_push): channel k filtered
	// and wrapped as the run says, its size the image's own, texels as
	// stored; an unbound channel's entry is empty (a transparent texel).
	images:   [PROGRAM_MAX_CHANNELS]oksl.Channel_Image,
	opaque:   bool,
}

// Runs a program's module (oksl's CPU program) over its target, in bands
// the lanes claim one at a time, each with its own oksl scratch.
@(private = "file")
sw_run_program :: proc(b: ^Software_Backend, images: ^Image_Store, frame: Backend_Frame, run: u32) -> (stopped: bool) {
	st: Sw_Stage
	lane, _ := work.lane_here()
	if lane == 0 {
		st.stop = work.stopped()
		if !st.stop {
			b.program_stage, st.go = sw_program_begin(images, frame, run)
			b.band_next[0] = 0
		}
	}
	work.lane_broadcast(&st)
	if st.stop || !st.go {
		return st.stop
	}
	sw_program_sweep(b, &b.program_stage, lane)
	work.lane_sync()
	if lane == 0 && b.program_stage.opaque {
		r := &b.program_stage
		if r.format == .RGBA16F {
			for &px in slice.reinterpret([][4]f16, r.out) {
				px[3] = 1
			}
		} else {
			for i := 3; i < len(r.out); i += 4 {
				r.out[i] = 255
			}
		}
	}
	return false
}

@(private = "file")
sw_program_begin :: proc(images: ^Image_Store, frame: Backend_Frame, run: u32) -> (r: Sw_Program_Run, ok: bool) {
	cmd := frame.runs[run]
	p := (^Sw_Program)(frame.programs[run].user)
	entry, found := image_store_get(images, cmd.target)
	if p == nil || !found || entry.backing.pixels == nil || (entry.info.format != .RGBA8 && entry.info.format != .RGBA16F) {
		return
	}
	for id, i in cmd.channels {
		if t, bound := lookup_texture(images, id); bound {
			r.images[i] = sw_channel(t, cmd.channel_sampling[i], cmd.channel_repeat[i])
		}
	}
	w, h := int(entry.info.width), int(entry.info.height)
	r.module, r.uniforms, r.width, r.height = p.module, frame_bytes(frame, cmd.uniforms), w, h
	r.format, r.opaque = entry.info.format, .Opaque in cmd.flags
	// The target starts cleared; pixels the program discards stay that way.
	if r.format == .RGBA16F {
		r.out, r.stride = image_pixels(entry)[:w * h * 8], w * 8
		alpha: f16 = 1 if r.opaque else 0
		for &px in slice.reinterpret([][4]f16, r.out) {
			px = {0, 0, 0, alpha}
		}
	} else {
		r.out, r.stride = image_pixels(entry)[:w * h * 4], w * 4
		clear_to: u8 = 255 if r.opaque else 0
		for i := 0; i < len(r.out); i += 4 {
			r.out[i], r.out[i + 1], r.out[i + 2], r.out[i + 3] = 0, 0, 0, clear_to
		}
	}
	return r, true
}

// A lane's share of a program's bands. An RGBA16F target is shaded as
// floats into the lane's own band of them, then stored.
@(private = "file")
sw_program_sweep :: proc(b: ^Software_Backend, r: ^Sw_Program_Run, lane: int) {
	// The lane's scratch is the heap's (sw_lanes_destroy), whatever the
	// caller's allocator is.
	context.allocator = runtime.heap_allocator()
	L := &b.lanes[lane]
	bands := (r.height + SW_PROGRAM_BAND_ROWS - 1) / SW_PROGRAM_BAND_ROWS
	for !work.stopped() {
		k := sync.atomic_add(&b.band_next[0], 1)
		if k >= bands {
			return
		}
		y := k * SW_PROGRAM_BAND_ROWS
		h := min(SW_PROGRAM_BAND_ROWS, r.height - y)
		// The push block (the uniform block's address and each channel's
		// texture and sampler), on the stack.
		fp: oksl.Fixed_Push
		push, opts := oksl.fixed_push(&fp, r.module, r.uniforms, r.images[:], {y = y, w = r.width, h = h})
		if r.format != .RGBA16F {
			oksl.run(&r.module.program, push, r.width, r.height, r.out, r.stride, &L.scratch, opts)
			continue
		}
		resize(&L.program, r.width * h)
		rows := slice.reinterpret([][4]f16, r.out[y * r.stride:][:h * r.stride])
		for px, i in rows {
			L.program[i] = {f32(px[0]), f32(px[1]), f32(px[2]), f32(px[3])}
		}
		opts.region_targets = true
		oksl.run_f32(&r.module.program, push, r.width, r.height, L.program[:], &L.scratch, opts)
		for v, i in L.program {
			rows[i] = {f16(v[0]), f16(v[1]), f16(v[2]), f16(v[3])}
		}
	}
}

// ---- the shape shaders on oksl's CPU program ------------------------------------

// A band's working memory for the shaders: oksl's registers, and a call's
// quads and outputs (at most SW_SHADE_QUADS), kept per lane across draws and
// frames (`Software_Backend.lanes`).
@(private = "file")
Sw_Lanes :: struct {
	// The draw's image's levels above level 0 (sw_levels), bound with it.
	levels:   [IMAGE_MAX_LEVELS - 1]oksl.Channel_Level,
	scratch:  oksl.Scratch,
	// A program's band as floats (an RGBA16F target).
	program:  [dynamic][4]f32,
	origins:  [dynamic][2]i32,
	helpers:  [dynamic]oksl.Quad_Lanes,
	shaded:   [dynamic]oksl.Quad_Lanes,
	color:    [dynamic][4]f32,
	motion:   [dynamic][4]f32,
	// sw_coverage's: a coverage a pixel, and the quads it sorts.
	cov:      [dynamic]f32,
	edge:     [dynamic][2]i32,
	inside:   [dynamic][2]i32,
}

// Ensures `b.lanes` has at least `n` warm sets (the render's lane count),
// called once per frame by lane 0 before any stage runs.
@(private = "file")
sw_lanes_ensure :: proc(b: ^Software_Backend, n: int) {
	if len(b.lanes) >= n {
		return
	}
	was := len(b.lanes)
	heap := runtime.heap_allocator()
	resize(&b.lanes, n)
	for &L in b.lanes[was:] {
		L = {
			origins = make([dynamic][2]i32, heap),
			helpers = make([dynamic]oksl.Quad_Lanes, heap),
			shaded  = make([dynamic]oksl.Quad_Lanes, heap),
			color   = make([dynamic][4]f32, heap),
			motion  = make([dynamic][4]f32, heap),
			cov     = make([dynamic]f32, heap),
			edge    = make([dynamic][2]i32, heap),
			program = make([dynamic][4]f32, heap),
			inside  = make([dynamic][2]i32, heap),
		}
	}
}

@(private = "file")
sw_lanes_destroy :: proc(L: ^Sw_Lanes) {
	context.allocator = runtime.heap_allocator()
	oksl.scratch_destroy(&L.scratch)
	delete(L.program)
	delete(L.origins)
	delete(L.helpers)
	delete(L.shaded)
	delete(L.color)
	delete(L.motion)
	delete(L.cov)
	delete(L.edge)
	delete(L.inside)
}

// The pixels of `bounds` (drawing coordinates) in the raster: x0, y0, x1, y1.
@(private = "file")
sw_pixels :: proc "contextless" (r: ^Raster, bounds: Bounds) -> [4]i32 {
	return {clamp_i32(math.floor(bounds.minx), r.x0, r.x1), clamp_i32(math.floor(bounds.miny), r.y0, r.y1), clamp_i32(math.ceil(bounds.maxx), r.x0, r.x1), clamp_i32(math.ceil(bounds.maxy), r.y0, r.y1)}
}

// Quads one run_fragment call shades: 16 of oksl's batches, so a call's
// outputs (two colours a pixel, 32 KB) stay small and in cache however wide
// the pixels are.
@(private = "file")
SW_SHADE_QUADS :: 16 * oksl.LANES / 4

// Shades the raster's pixels `px` (x0, y0, x1, y1) in 2x2 quads with a
// unit, as the GPU rasterizes a quad over them, from its push block, the
// spans its pointers reach and its textures (entries 0 and 1). Then each pixel it
// shades blends in order (and with a twin, its motion over the twin's
// pixel, premultiplied source-over, whatever the blend); a raster without
// a target takes the unit's one output as that motion. The quads go
// SW_SHADE_QUADS at a time, row by row.
@(private = "file")
sw_shade_rect :: proc(L: ^Sw_Lanes, r: ^Raster, prog: Sw_Program_Unit, px: [4]i32, push: []u8, spans: []oksl.Gpu_Span, textures: []oksl.Channel_Image) {
	x0, y0, x1, y1 := px[0], px[1], px[2], px[3]
	if x0 >= x1 || y0 >= y1 {
		return
	}
	qx0, qy0 := x0 &~ 1, y0 &~ 1
	nqx := int(x1 - qx0 + 1) / 2
	quads := nqx * (int(y1 - qy0 + 1) / 2)
	resize(&L.origins, SW_SHADE_QUADS)
	for first := 0; first < quads; first += SW_SHADE_QUADS {
		count := min(quads - first, SW_SHADE_QUADS)
		for q in 0 ..< count {
			k := first + q
			L.origins[q] = {qx0 + i32(k % nqx) * 2, qy0 + i32(k / nqx) * 2}
		}
		sw_shade_batch(L, r, prog, px, L.origins[:count], push, spans, textures)
	}
}

// sw_shade_rect over the listed quads of `px` (their top-left pixels, on
// its grid) instead of all of them.
@(private = "file")
sw_shade_quads :: proc(L: ^Sw_Lanes, r: ^Raster, prog: Sw_Program_Unit, px: [4]i32, quads: [][2]i32, push: []u8, spans: []oksl.Gpu_Span, textures: []oksl.Channel_Image, cov := Sw_Coverage{}) {
	for first := 0; first < len(quads); first += SW_SHADE_QUADS {
		sw_shade_batch(L, r, prog, px, quads[first:min(first + SW_SHADE_QUADS, len(quads))], push, spans, textures, cov)
	}
}

// Coverage a pixel (sw_coverage's), which scales what a coverage-1 unit
// shades: from grid pixel `origin`, `stride` a row; eased as shape_ease
// when `ease`. No pixels: none.
@(private = "file")
Sw_Coverage :: struct {
	pixels: []f32,
	origin: [2]i32,
	stride: int,
	ease:   bool,
}

// One run_fragment call over at most SW_SHADE_QUADS quads, the lanes off
// `px` helpers, then their pixels blended.
@(private = "file")
sw_shade_batch :: proc(L: ^Sw_Lanes, r: ^Raster, prog: Sw_Program_Unit, px: [4]i32, origins: [][2]i32, push: []u8, spans: []oksl.Gpu_Span, textures: []oksl.Channel_Image, cov := Sw_Coverage{}) {
	x0, y0, x1, y1 := px[0], px[1], px[2], px[3]
	m := prog.module
	colour := r.target.pixels != nil
	moves := len(m.stage_outputs) > 1 || !colour
	count := len(origins)
	total := count * 4
	resize(&L.helpers, SW_SHADE_QUADS)
	resize(&L.shaded, SW_SHADE_QUADS)
	resize(&L.color, SW_SHADE_QUADS * 4)
	if moves {
		resize(&L.motion, SW_SHADE_QUADS * 4)
	}
	for o, q in origins {
		h: oksl.Quad_Lanes
		if o.x + 1 >= x1 {h += {1, 3}}
		if o.x < x0 {h += {0, 2}}
		if o.y + 1 >= y1 {h += {2, 3}}
		if o.y < y0 {h += {0, 1}}
		L.helpers[q] = h
	}
	targets := [2][][4]f32{L.color[:total], L.motion[:total] if moves else nil}
	outputs := targets[:2 if moves else 1]
	if !colour {
		outputs = targets[1:]
	}
	shaded := L.shaded[:count]
	in_ := oksl.Fragment_Quads{count = count, origin = origins, helpers = L.helpers[:count]}
	oksl.run_fragment(&m.program, push, in_, outputs, shaded, &L.scratch, {spans = spans, textures = textures, samplers = oksl.OPLAT_SAMPLERS[:]})
	fast_rgba8 := colour && r.target.format == .RGBA8
	blend_ok, is_copy := sw_solid_blend(r.blend)
	fast_over := fast_rgba8 && blend_ok && !is_copy
	fast_copy := fast_rgba8 && blend_ok && is_copy
	dst_px: []u32
	dst_stride: int
	if fast_over || fast_copy {
		dst_px = slice.reinterpret([]u32, r.target.pixels)
		dst_stride = int(r.target.width)
	}
	has_cov := cov.pixels != nil
	for lanes, q in shaded {
		o := origins[q]
		for l in lanes {
			if has_cov {
				// The shader's discard below half an 8-bit step, and its
				// scale.
				v := cov.pixels[int(o.y + i32(l >> 1) - cov.origin.y) * cov.stride + int(o.x + i32(l & 1) - cov.origin.x)]
				if v < 1.0 / 510 {
					continue
				}
				if cov.ease {
					v = v * v * (3 - 2 * v)
				}
				L.color[q * 4 + l] *= v
				if moves {
					L.motion[q * 4 + l] *= v
				}
			}
			tx, ty := int(o.x + i32(l & 1) - r.ox), int(o.y + i32(l >> 1) - r.oy)
			if fast_over {
				c := saturate4(L.color[q * 4 + l])
				if c[3] >= 1 {
					dst_px[ty * dst_stride + tx] = transmute(u32)to_unorm8x4(c)
				} else if c != {} {
					d := transmute([4]u8)dst_px[ty * dst_stride + tx]
					df := #simd[4]f32{f32(d[0]), f32(d[1]), f32(d[2]), f32(d[3])}
					ia := 1 - c[3]
					out := simd.fma(df, #simd[4]f32{ia, ia, ia, ia}, simd.from_array(c * 255 + 0.5))
					dst_px[ty * dst_stride + tx] = transmute(u32)cast(#simd[4]u8)simd.clamp(out, 0, 255)
				}
			} else if fast_copy {
				dst_px[ty * dst_stride + tx] = transmute(u32)to_unorm8x4(saturate4(L.color[q * 4 + l]))
			} else if colour {
				blend_texel(r.target, u32(tx), u32(ty), r.blend, L.color[q * 4 + l])
			}
			if moves {
				mo := L.motion[q * 4 + l]
				d := &r.twin.pixels[ty * int(r.twin.width) + tx]
				d^ = mo + d^ * (1 - mo[3])
			}
		}
	}
}

// A piece of a fill in drawing coordinates, monotone in y over [0, 1]:
// P(s) = a s^2 + b s + c, from y = c.y to y = a.y + b.y + c.y.
// Straight segments have a == {0, 0}.
@(private = "file")
Sw_Piece :: struct {
	a, b, c: [2]f32,
}

// Slack for rounding in the pieces' solves, in pixels.
@(private = "file")
SW_EPS :: 1.0 / 64

@(private = "file")
sw_floor :: #force_inline proc "contextless" (x: f32) -> i32 {
	i := i32(x)
	return i - 1 if f32(i) > x else i
}

@(private = "file")
sw_ceil :: #force_inline proc "contextless" (x: f32) -> i32 {
	i := i32(x)
	return i + 1 if f32(i) < x else i
}

// The run's fills' pieces for sw_coverage, listed once a run by the bands
// whose rows their footprints reach (the box of their points in drawing
// coordinates), counted and then placed (`piece_rows`, `piece_list`).
@(private = "file")
sw_build_pieces :: proc(run: ^Sw_Run, bands: int) {
	b := run.b
	frame := run.frame
	clear(&b.piece_rows)
	clear(&b.piece_list)
	clear(&b.grid_words)
	if len(b.piece_at) < len(frame.shapes) {
		resize(&b.piece_at, len(frame.shapes))
		resize(&b.piece_band0, len(frame.shapes))
		resize(&b.grid_at, len(frame.shapes))
	}
	for cmd in run.cmds {
		c, is_draw := cmd.type.(Cmd_Draw_Shapes)
		if !is_draw || c.group != 0 {
			continue
		}
		r := sw_raster(run, cmd)
		for i in c.instances.start ..< c.instances.start + c.instances.count {
			b.piece_at[i] = max(u32)
			b.grid_at[i] = {}
			if b.glyph_of[i] != SW_NO_GLYPH {
				continue
			}
			inst := frame.shapes[i]
			words := instance_words(inst, frame.shape_words)
			ib := b.bounds[i]
			y0, y1 := clamp_i32(math.floor(ib.miny), r.y0, r.y1), clamp_i32(math.ceil(ib.maxy), r.y0, r.y1)
			x0, x1 := clamp_i32(math.floor(ib.minx), r.x0, r.x1), clamp_i32(math.ceil(ib.maxx), r.x0, r.x1)
			// The shader reads the grid of a feathered fill and of an aliased
			// one's edges: built here for a fill recorded without one. A
			// hairline's or a marker's coverage isn't its pieces' area, nor a
			// widened footprint's a pixel's. A blitted image reads neither.
			plain := inst.marker == .None && inst.hairline == 0
			_, cuts := sw_scissor_cuts_box(&b.state_rows[inst.state], {x0, y0, x1, y1})
			needs_grid := plain && (inst.widen != 0 || inst.edge == .Aliased || cuts) && !cv.has_grid(words)
			needs_pieces := plain && inst.widen == 0 && y0 < y1 && x0 < x1
			if !needs_grid && !needs_pieces || sw_can_blit_image(b, run.images, cmd, run.target, run.twin, i, inst, frame.shape_words) {
				continue
			}
			if needs_grid {
				at := len(b.grid_words)
				if cv.grid_append(&b.grid_builder, words, &b.grid_words) {
					b.grid_at[i] = {u32(at), u32(len(b.grid_words) - at)}
				}
			}
			if !needs_pieces {
				continue
			}
			t := inst.transform
			band0 := int(y0 - run.origin.y) / SW_BAND_ROWS
			band1 := int(y1 - 1 - run.origin.y) / SW_BAND_ROWS
			nb := band1 - band0 + 1
			at := len(b.piece_rows)
			base := u32(len(b.piece_list))
			b.piece_at[i] = u32(at)
			b.piece_band0[i] = i32(band0)
			sw_grow(&b.piece_rows, at + nb + 1)
			rows := b.piece_rows[at:]
			slice.zero(rows)
			// Count each band's pieces into rows[j + 1], prefix-sum from `base`
			// shifted right by one slot, then fill each from rows[j + 1]
			// (leaving rows[j + 1] at band j's end).
			for fill in ([2]bool{false, true}) {
				if fill {
					rows[0] = base
					for j in 0 ..< nb {
						rows[j + 1] += rows[j]
					}
					sw_grow(&b.piece_list, int(rows[nb]))
					for j := nb; j > 0; j -= 1 {
						rows[j] = rows[j - 1]
					}
				}
				it := cv.pieces_of(words)
				for c, w in cv.pieces_next(&it) {
					fy0 := t[1] * c.p1.x + t[3] * c.p1.y + t[5]
					fy1 := t[1] * c.p2.x + t[3] * c.p2.y + t[5]
					fy2 := t[1] * c.p3.x + t[3] * c.p3.y + t[5]
					py0 := sw_floor(min(fy0, fy1, fy2) - SW_EPS)
					py1 := sw_ceil(max(fy0, fy1, fy2) + SW_EPS)
					if py1 <= y0 || py0 >= y1 {
						continue
					}
					j0 := (max(int(py0), int(y0)) - int(run.origin.y)) / SW_BAND_ROWS - band0
					j1 := (min(int(py1), int(y1)) - 1 - int(run.origin.y)) / SW_BAND_ROWS - band0
					for j in max(j0, 0) ..= min(j1, nb - 1) {
						if fill {
							b.piece_list[rows[j + 1]] = w
							rows[j + 1] += 1
						} else {
							rows[j + 1] += 1
						}
					}
				}
			}
		}
	}
}

// An instance's pieces (each once, by cv.pieces_next, a record's or a
// grid's) mapped to drawing coordinates, split where y turns into pieces on
// [0, 1]. Nearly-flat curves collapse to straight segments (a == 0) so
// accumulation skips solving roots.
@(private = "file")
sw_append_pieces :: proc(pieces: ^Sw_Piece_Grid, inst: Shape_Instance, words: []u32) {
	it := cv.pieces_of(words)
	for c in cv.pieces_next(&it) {
		sw_piece_emit(pieces, inst.transform, c)
	}
}

// Piece `c` under `t`, as sw_append_pieces maps each.
@(private = "file")
sw_piece_emit :: #force_inline proc(pieces: ^Sw_Piece_Grid, t: Transform2D, c: cv.Curve) {
	p1 := transform_point(t, c.p1.x, c.p1.y)
	p2 := transform_point(t, c.p2.x, c.p2.y)
	p3 := transform_point(t, c.p3.x, c.p3.y)
	a := p1 - 2 * p2 + p3
	// Max chord deviation of P(t) = a t^2 + b t + c on [0, 1] is |a|/4.
	if max(abs(a.x), abs(a.y)) <= 1.0 / 256 {
		if p1.y != p3.y {
			sw_piece_accumulate(pieces, Sw_Piece{{}, p3 - p1, p1})
		}
		return
	}
	b := 2 * (p2 - p1)
	if a.y != 0 {
		if s := -b.y / (2 * a.y); s > 0 && s < 1 {
			q0 := p1 + s * (p2 - p1)
			q1 := p2 + s * (p3 - p2)
			pm := q0 + s * (q1 - q0)
			// Both halves keep exact y-monotonicity at the split point.
			q0.y = pm.y
			q1.y = pm.y
			if p1.y != pm.y {
				sw_piece_accumulate(pieces, Sw_Piece{p1 - 2 * q0 + pm, 2 * (q0 - p1), p1})
			}
			if pm.y != p3.y {
				sw_piece_accumulate(pieces, Sw_Piece{pm - 2 * q1 + p3, 2 * (q1 - pm), pm})
			}
			return
		}
	}
	if p1.y != p3.y {
		sw_piece_accumulate(pieces, Sw_Piece{a, b, p1})
	}
}

// Where sw_append_pieces accumulates each piece: a band's grid, or a glyph
// table entry's.
@(private = "file")
Sw_Piece_Grid :: struct {
	cov:            []f32,
	gx, gy:         f32,
	w, h, stride:   int,
}

@(private = "file")
sw_piece_accumulate :: #force_inline proc(g: ^Sw_Piece_Grid, p: Sw_Piece) {
	sw_accumulate_piece(g.cov, p, g.gx, g.gy, g.w, g.h, g.stride)
}

// Accumulates a straight segment from (xa, sy0) to (xb, sy1) within one pixel row.
@(private = "file")
sw_accumulate_row_line :: #force_inline proc "contextless" (acc: []f32, xa, sy0, xb, sy1: f32, w: int) {
	fw := f32(w)
	dy_row := sy1 - sy0
	if max(xa, xb) <= 0 {
		acc[0] += dy_row
		return
	}
	if min(xa, xb) >= fw {
		return
	}
	if xa == xb {
		col := sw_floor(xa)
		if col >= 0 && col < i32(w) {
			area := dy_row * (f32(col + 1) - xa)
			acc[col] += area
			acc[col + 1] += dy_row - area
		}
		return
	}
	step: i32 = 1 if xb > xa else -1
	col := sw_floor(xa) if step > 0 else sw_ceil(xa) - 1
	side := f32(col + 1) if step > 0 else f32(col)
	if col >= 0 && col < i32(w) && ((step > 0 && xb <= side) || (step < 0 && xb >= side)) {
		area := dy_row * (f32(col + 1) - 0.5 * (xa + xb))
		acc[col] += area
		acc[col + 1] += dy_row - area
		return
	}
	inv_dx := 1 / (xb - xa)
	x, y := xa, sy0
	if step > 0 && x < 0 {
		yc := sy0 + clamp(-xa * inv_dx, 0, 1) * dy_row
		acc[0] += yc - y
		x, y = 0, yc
		col = 0
	} else if step < 0 && x > fw {
		y = sy0 + clamp((fw - xa) * inv_dx, 0, 1) * dy_row
		x = fw
		col = i32(w) - 1
	}
	for {
		if col >= i32(w) {
			break
		}
		if col < 0 {
			acc[0] += sy1 - y
			break
		}
		c_side := f32(col + 1) if step > 0 else f32(col)
		xu, yu := xb, sy1
		if (step > 0 && xb > c_side) || (step < 0 && xb < c_side) {
			xu = c_side
			yu = sy0 + clamp((c_side - xa) * inv_dx, 0, 1) * dy_row
		}
		d_y := yu - y
		area := d_y * (f32(col + 1) - 0.5 * (x + xu))
		acc[col] += area
		acc[col + 1] += d_y - area
		if xu == xb {
			break
		}
		x, y = xu, yu
		col += step
	}
}

// Accumulates a straight monotone segment (x0, y0) -> (x0 + dx, y0 + dy) on a
// `w x h` pixel grid into `L.cov`.
@(private = "file")
sw_accumulate_line :: #force_inline proc "contextless" (cov: []f32, x0, y0, dx, dy: f32, w, h, stride: int) {
	if dy == 0 {
		return
	}
	down := dy > 0
	ylo := y0 if down else y0 + dy
	yhi := y0 + dy if down else y0
	cy0, cy1 := max(ylo, 0), min(yhi, f32(h))
	if cy0 >= cy1 {
		return
	}
	dx_dy := dx / dy
	for row in sw_floor(cy0) ..< sw_ceil(cy1) {
		ra, rb := max(f32(row), cy0), min(f32(row + 1), cy1)
		if ra >= rb {
			continue
		}
		sy0 := ra if down else rb
		sy1 := rb if down else ra
		xa := x0 + (sy0 - y0) * dx_dy
		xb := x0 + (sy1 - y0) * dx_dy
		sw_accumulate_row_line(cov[int(row) * stride:][:stride], xa, sy0, xb, sy1, w)
	}
}

// Accumulates `list`'s pieces into `L.cov` on an integer pixel grid of size
// `w x h` starting at drawing coordinates `(gx, gy)`, with `stride` floats per
// row (`stride >= w + 1`).
@(private = "file")
sw_accumulate_pieces :: proc(L: ^Sw_Lanes, words: []u32, t: Transform2D, list: []u32, gx, gy: i32, w, h, stride: int) {
	resize(&L.cov, stride * h)
	slice.zero(L.cov[:])
	g := Sw_Piece_Grid{L.cov[:], f32(gx), f32(gy), w, h, stride}
	for at in list {
		sw_piece_emit(&g, t, cv.piece_in(words, at))
	}
}

// A piece's signed areas added to `cov` (rows of `stride`, a grid of w x h
// cells at gx, gy).
@(private = "file")
sw_accumulate_piece :: #force_inline proc(cov: []f32, p: Sw_Piece, fgx, fgy: f32, w, h, stride: int) {
	{
		a := p.a
		bb := p.b
		c := p.c - {fgx, fgy}
		if a.x == 0 && a.y == 0 {
			sw_accumulate_line(cov, c.x, c.y, bb.x, bb.y, w, h, stride)
			return
		}
		ya, yb := c.y, a.y + bb.y + c.y
		ylo, yhi := max(min(ya, yb), 0), min(max(ya, yb), f32(h))
		if ylo >= yhi {
			return
		}
		r0, r1 := sw_floor(ylo), sw_ceil(yhi)
		inc := yb > ya
		y_edge := ylo
		t_edge := (f32(0) if ylo == ya else sw_solve_monotone(a.y, bb.y, c.y, 0, 1, ya, yb, ylo)) if inc else (f32(1) if ylo == yb else sw_solve_monotone(a.y, bb.y, c.y, 0, 1, ya, yb, ylo))
		x_edge := sw_quad_at(a.x, bb.x, c.x, t_edge)
		sx_turn: f32
		has_x_turn := a.x != 0
		if has_x_turn {
			sx_turn = -bb.x / (2 * a.x)
		}
		for row in r0 ..< r1 {
			y_next := min(f32(row + 1), yhi)
			t_next := (f32(1) if y_next == yb else sw_solve_monotone(a.y, bb.y, c.y, 0, 1, ya, yb, y_next)) if inc else (f32(0) if y_next == ya else sw_solve_monotone(a.y, bb.y, c.y, 0, 1, ya, yb, y_next))
			x_next := sw_quad_at(a.x, bb.x, c.x, t_next)
			ta, xa, y_a, tb, xb, y_b := t_edge, x_edge, y_edge, t_next, x_next, y_next
			if !inc {
				ta, xa, y_a, tb, xb, y_b = t_next, x_next, y_next, t_edge, x_edge, y_edge
			}
			t_edge, x_edge, y_edge = t_next, x_next, y_next
			if ta >= tb {
				continue
			}
			acc := cov[int(row) * stride:][:stride]
			if has_x_turn && sx_turn > ta && sx_turn < tb {
				xm := sw_quad_at(a.x, bb.x, c.x, sx_turn)
				ym := sw_quad_at(a.y, bb.y, c.y, sx_turn)
				sw_accumulate_cells(acc, a, bb, c, ta, sx_turn, xa, y_a, xm, ym, w)
				sw_accumulate_cells(acc, a, bb, c, sx_turn, tb, xm, ym, xb, y_b, w)
			} else {
				sw_accumulate_cells(acc, a, bb, c, ta, tb, xa, y_a, xb, y_b, w)
			}
		}
	}
}

@(private = "file")
Sw_Blit_Op :: enum u8 {
	Source_Over,
	Copy,
	Source_In,
	Destination_Out,
}

@(private = "file")
sw_blit_op :: proc "contextless" (blend: Composite_Operation_State) -> (op: Sw_Blit_Op, ok: bool) {
	switch blend {
	case composite_state_from_op(.Source_Over):
		return .Source_Over, true
	case composite_state_from_op(.Copy):
		return .Copy, true
	case composite_state_from_op(.Source_In):
		return .Source_In, true
	case composite_state_from_op(.Destination_Out):
		return .Destination_Out, true
	}
	return {}, false
}

// Axis-aligned scissor bounds where the horizontal mask is 1 across `[x0, x0 + w)`.
@(private = "file")
sw_scissor_x :: proc "contextless" (sr: ^[6][4]f32, x0, w: int, is_copy: bool) -> (has_scissor: bool, in_x0, in_x1: int, alive: bool) {
	ax, bx, ex, sx := sr[0][0], sr[2][0], sr[3][0], sr[3][2]
	ay, by := sr[1][1], sr[2][1]
	has_scissor = ax != 0 || ay != 0 || bx != 0 || by != 0 || sr[3] != {1, 1, 1, 1}
	in_x0, in_x1 = 0, w
	if !has_scissor {
		return false, 0, w, true
	}
	if ax == 0 {
		mx := clamp(0.5 - (abs(bx) - ex) * sx, 0, 1)
		if mx <= 0 {
			if !is_copy {
				return true, 0, 0, false
			}
			return true, 0, 0, true
		}
		if mx < 1 {
			in_x0, in_x1 = 0, 0
		}
		return true, in_x0, in_x1, true
	}
	if sx <= 0 {
		return true, 0, 0, true
	}
	lim := ex - 0.5 / sx
	if lim < 0 {
		return true, 0, 0, true
	}
	c0 := (-lim - bx) / ax
	c1 := (lim - bx) / ax
	if c0 > c1 {
		c0, c1 = c1, c0
	}
	in_x0 = clamp(int(math.ceil(c0 - 0.5 + 1e-5)) - x0, 0, w)
	in_x1 = clamp(int(math.floor(c1 - 0.5 - 1e-5)) - x0 + 1, in_x0, w)
	return true, in_x0, in_x1, true
}

// Checks whether an instance is a 1:1 axis-aligned premultiplied RGBA8 image
// rectangle eligible for direct blitting (`sw_blit_image`).
@(private = "file")
// An image draw the 1:1 blit takes: an RGBA8 image whose texels land one per
// pixel, at whole pixels, on an axis-aligned rectangle with whole-pixel
// corners, where an exact edge covers each pixel fully or not at all. Rows
// may run bottom-up (Image_Flag.Flip_Y), and the image may hold straight
// alpha, premultiplied per texel as the shader's apply_tt does. A texel's
// row for pixel row y is y - oy, or oy - 1 - y when flipped.
sw_match_blit_image :: proc(b: ^Software_Backend, images: ^Image_Store, cmd: Command, target: Sw_Target, twin: Sw_Twin, idx: u32, inst: Shape_Instance, words: []u32) -> (src: Sw_Texture, op: Sw_Blit_Op, rx0, ry0, rx1, ry1, ox, oy: i32, flip, straight, ok: bool) {
	if b.no_fast_paths || target.format != .RGBA8 || target.pixels == nil {
		return
	}
	if inst.hairline > 0 || inst.marker != .None || inst.widen != 0 || inst.edge == .Smooth {
		return
	}
	if twin.pixels != nil && int(idx) < len(b.motion_rows) && b.motion_rows[idx][1][2] != 0 {
		return
	}
	bop, op_ok := sw_blit_op(cmd.composite_operation)
	if !op_ok {
		return
	}
	pr := &b.paint_rows[inst.paint]
	tex, ox_i, oy_i, tflip, tstraight, _, map_ok := sw_texel_map(images, cmd, pr, &b.state_rows[inst.state], true)
	if !map_ok {
		return
	}
	flip, straight = tflip, tstraight
	if cv.piece_count(words) != 4 {
		return
	}
	t := inst.transform
	pts: [4][4]f32 // {p1.x, p1.y, p3.x, p3.y}
	minx, miny := f32(1e30), f32(1e30)
	maxx, maxy := f32(-1e30), f32(-1e30)
	it := cv.pieces_of(words)
	for &p in pts {
		c, _, _ := cv.pieces_next(&it)
		p1 := transform_point(t, c.p1.x, c.p1.y)
		p2 := transform_point(t, c.p2.x, c.p2.y)
		p3 := transform_point(t, c.p3.x, c.p3.y)
		a := p1 - 2 * p2 + p3
		if max(abs(a.x), abs(a.y)) > 1e-4 {
			return
		}
		p = {p1.x, p1.y, p3.x, p3.y}
		minx = min(minx, min(p1.x, p3.x))
		miny = min(miny, min(p1.y, p3.y))
		maxx = max(maxx, max(p1.x, p3.x))
		maxy = max(maxy, max(p1.y, p3.y))
	}
	left_dy: f32 = 0
	for k in 0 ..< 4 {
		p := pts[k]
		horiz := abs(p[1] - p[3]) <= 1e-4
		vert := abs(p[0] - p[2]) <= 1e-4
		if !horiz && !vert {
			return
		}
		if (abs(p[0] - minx) > 1e-4 && abs(p[0] - maxx) > 1e-4) ||
		   (abs(p[2] - minx) > 1e-4 && abs(p[2] - maxx) > 1e-4) ||
		   (abs(p[1] - miny) > 1e-4 && abs(p[1] - maxy) > 1e-4) ||
		   (abs(p[3] - miny) > 1e-4 && abs(p[3] - maxy) > 1e-4) {
			return
		}
		if vert && abs(p[0] - minx) <= 1e-4 {
			left_dy += p[3] - p[1]
		}
	}
	if abs(abs(left_dy) - (maxy - miny)) > 1e-3 {
		return
	}
	ix0, iy0 := i32(math.round(minx)), i32(math.round(miny))
	ix1, iy1 := i32(math.round(maxx)), i32(math.round(maxy))
	if abs(f32(ix0) - minx) > 1e-4 || abs(f32(iy0) - miny) > 1e-4 || abs(f32(ix1) - maxx) > 1e-4 || abs(f32(iy1) - maxy) > 1e-4 {
		return
	}
	if ix0 >= ix1 || iy0 >= iy1 || ix0 < ox_i || ix1 > ox_i + i32(tex.width) {
		return
	}
	rows_lo, rows_hi := oy_i - i32(tex.height), oy_i
	if !flip {
		rows_lo, rows_hi = oy_i, oy_i + i32(tex.height)
	}
	if iy0 < rows_lo || iy1 > rows_hi {
		return
	}
	return tex, bop, ix0, iy0, ix1, iy1, ox_i, oy_i, flip, straight, true
}

// An image paint whose texels land one per pixel at whole pixels: its
// RGBA8 texture, the offset a pixel's texel is at (row y - oy, or oy - 1 - y
// flipped), and whether texels are straight (premultiplied as the shader's
// apply_tt does) or read as luminance (`luminance_ok`).
@(private = "file")
sw_texel_map :: proc(images: ^Image_Store, cmd: Command, pr: ^[5][4]f32, sr: ^[6][4]f32, luminance_ok: bool) -> (tex: Sw_Texture, ox, oy: i32, flip, straight, luminance, ok: bool) {
	// A luminance read's tex_type picks its weights; an image's is 0 for
	// premultiplied texels and 1 for straight ones. A bounded image is an
	// image (sw_blit_image skips its transparent texels).
	luminance = luminance_ok && paint_row_type(pr) == .Fill_Image_Luminance
	is_image := paint_row_type(pr) == .Fill_Image || paint_row_type(pr) == .Fill_Image_Bounded
	image := is_image && (paint_row_tex_type(pr) == 0 || paint_row_tex_type(pr) == 1)
	if !image && !luminance {
		return
	}
	straight = image && paint_row_tex_type(pr) == 1
	if sr[0][1] != 0 || sr[1][0] != 0 {
		return
	}
	if pr[0][0] != 1 || pr[0][1] != 0 || pr[0][2] != 0 || (pr[0][3] != 1 && pr[0][3] != -1) {
		return
	}
	flip = pr[0][3] == -1
	t, tex_ok := lookup_texture(images, cmd.image)
	if !tex_ok || t.format != .RGBA8 || cmd.image_repeat != {} {
		return
	}
	if pr[4][0] != f32(t.width) || pr[4][1] != f32(t.height) {
		return
	}
	// A texel's position is the pixel's, offset by the translation (y negated first
	// when flipped).
	ox_f, oy_f := -pr[1][0], pr[1][1] if flip else -pr[1][1]
	ox, oy = i32(math.round(ox_f)), i32(math.round(oy_f))
	if abs(f32(ox) - ox_f) > 1e-4 || abs(f32(oy) - oy_f) > 1e-4 {
		return
	}
	return t, ox, oy, flip, straight, luminance, true
}

@(private = "file")
sw_can_blit_image :: proc(b: ^Software_Backend, images: ^Image_Store, cmd: Command, target: Sw_Target, twin: Sw_Twin, idx: u32, inst: Shape_Instance, frame_words: []u32) -> bool {
	words := instance_words(inst, frame_words)
	_, _, _, _, _, _, _, _, _, _, ok := sw_match_blit_image(b, images, cmd, target, twin, idx, inst, words)
	return ok
}

// Fast 1:1 RGBA8 blit for axis-aligned layer/image rectangles, matching
// shape.frag (`textureLod * inner_col * scissor_mask`) without JIT shading.
@(private = "file")
sw_blit_image :: proc(b: ^Software_Backend, images: ^Image_Store, cmd: Command, r: ^Raster, idx: u32, inst: Shape_Instance, words: []u32, px: [4]i32) -> bool {
	src_tex, op, rx0, ry0, rx1, ry1, ox, oy, flip, straight, ok := sw_match_blit_image(b, images, cmd, r.target, r.twin, idx, inst, words)
	if !ok {
		return false
	}
	x0 := max(px[0], rx0)
	y0 := max(px[1], ry0)
	x1 := min(px[2], rx1)
	y1 := min(px[3], ry1)
	if x0 >= x1 || y0 >= y1 {
		return true
	}
	w := int(x1 - x0)
	pr := &b.paint_rows[inst.paint]
	sr := &b.state_rows[inst.state]
	tint := pr[2] * sr[4][0]
	has_scissor, in_x0, in_x1, alive := sw_scissor_x(sr, int(x0), w, op == .Copy)
	if !alive {
		return true
	}
	// A clip (clip_path): each pixel's coverage its clip image's, through
	// the per-pixel loops; one cut away whole draws nothing.
	clipped := sr[0][3] != 0
	if sr[0][3] < 0 {
		return true
	}
	clip_px: []u32
	clip_x0, clip_y0, clip_x1, clip_y1, clip_w: int
	if clipped {
		ct, found := lookup_texture(images, cmd.clip_image)
		if !found || ct.format != .RGBA8 {
			return false
		}
		clip_px = slice.reinterpret([]u32, ct.pixels)
		clip_w = int(ct.width)
		clip_x0, clip_y0, clip_x1, clip_y1 = int(sr[1][3]), int(sr[2][3]), int(sr[4][1]), int(sr[4][2])
	}
	// The clip's coverage at drawing x on a row of clip texels `crow`.
	clip_k :: #force_inline proc "contextless" (crow: []u32, x, x0, x1: int) -> f32 {
		if x < x0 || x >= x1 {
			return 0
		}
		return f32(crow[x - x0] >> 24) * (1.0 / 255)
	}
	// A bounded image leaves the pixels under its transparent texels as
	// they were, whatever the operation (Shader_Type.Fill_Image_Bounded).
	bounded := paint_row_type(pr) == .Fill_Image_Bounded
	// Straight texels are premultiplied in floats as each is blended, so
	// they take blend_px rather than the unit tint's byte loops, as do a
	// bounded image's under an operation that writes transparent texels.
	unit_tint := tint == {1, 1, 1, 1} && !straight && !(bounded && (op == .Copy || op == .Source_In))
	tint4 := simd.from_array(tint)
	src_px := slice.reinterpret([]u32, src_tex.pixels)
	dst_px := slice.reinterpret([]u32, r.target.pixels)
	src_stride := int(src_tex.width)
	dst_stride := int(r.target.width)
	sx0 := int(x0 - ox)
	dx0 := int(x0 - r.ox)
	ax, bx, ex, sx := sr[0][0], sr[2][0], sr[3][0], sr[3][2]
	ay, by, ey, sy := sr[1][1], sr[2][1], sr[3][1], sr[3][3]
	inv255 := #simd[4]f32{1.0 / 255, 1.0 / 255, 1.0 / 255, 1.0 / 255}
	half := #simd[4]f32{0.5, 0.5, 0.5, 0.5}
	c255 := #simd[4]f32{255, 255, 255, 255}

	blend_px :: #force_inline proc "contextless" (dst: ^u32, su: u32, op: Sw_Blit_Op, scale: #simd[4]f32, inv255, half, c255: #simd[4]f32, straight: bool) {
		sb := transmute([4]u8)su
		sf := #simd[4]f32{f32(sb[0]), f32(sb[1]), f32(sb[2]), f32(sb[3])} * inv255
		if straight {
			a := simd.extract(sf, 3)
			sf *= #simd[4]f32{a, a, a, 1}
		}
		sf *= scale
		sf = simd.clamp(sf, 0, 1)
		switch op {
		case .Copy:
			dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(sf * 255 + half, 0, 255)
		case .Source_Over:
			sa := simd.extract(sf, 3)
			if sa >= 1 {
				dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(sf * 255 + half, 0, 255)
			} else if sf != {} {
				db := transmute([4]u8)dst^
				df := #simd[4]f32{f32(db[0]), f32(db[1]), f32(db[2]), f32(db[3])}
				ia := 1 - sa
				out := simd.fma(df, #simd[4]f32{ia, ia, ia, ia}, simd.fma(sf, c255, half))
				dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(out, 0, 255)
			}
		case .Source_In:
			da := f32(u8(dst^ >> 24)) * (1.0 / 255)
			dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(sf * (da * 255) + half, 0, 255)
		case .Destination_Out:
			sa := simd.extract(sf, 3)
			if sa >= 1 {
				dst^ = 0
			} else if sa > 0 {
				db := transmute([4]u8)dst^
				df := #simd[4]f32{f32(db[0]), f32(db[1]), f32(db[2]), f32(db[3])}
				ia := 1 - sa
				dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(df * #simd[4]f32{ia, ia, ia, ia} + half, 0, 255)
			}
		}
	}

	if paint_row_type(pr) == .Fill_Image_Luminance {
		// Each texel's luminance as white of that alpha (fill_color's
		// FILL_IMAGE_LUMINANCE), then blended as the shader's.
		lw := #simd[4]f32{0.3, 0.59, 0.11, 0} if paint_row_tex_type(pr) == 1 else #simd[4]f32{0.2125, 0.7154, 0.0721, 0}
		for y in y0 ..< y1 {
			my: f32 = 1
			if has_scissor {
				my = clamp(0.5 - (abs(ay * (f32(y) + 0.5) + by) - ey) * sy, 0, 1)
			}
			crow: []u32
			if clipped {
				if int(y) < clip_y0 || int(y) >= clip_y1 {
					continue
				}
				crow = clip_px[(int(y) - clip_y0) * clip_w:]
			}
			srow := src_px[int(oy - 1 - y if flip else y - oy) * src_stride + sx0 :][:w]
			drow := dst_px[int(y - r.oy) * dst_stride + dx0 :][:w]
			for su, cx in srow {
				if su == 0 && (op == .Source_Over || op == .Destination_Out) {
					continue
				}
				mx := my
				if has_scissor {
					mx *= clamp(0.5 - (abs(ax * (f32(x0 + i32(cx)) + 0.5) + bx) - ex) * sx, 0, 1)
				}
				if clipped {
					// Cut below half a step, as the shaders discard.
					k := clip_k(crow, int(x0) + cx, clip_x0, clip_x1)
					if k < 1.0 / 510 {
						continue
					}
					mx *= k
				}
				sb := transmute([4]u8)su
				l := clamp(simd.reduce_add_ordered(#simd[4]f32{f32(sb[0]), f32(sb[1]), f32(sb[2]), 0} * lw), 0, 255)
				// As an 8-bit texel of that luminance, which blend_px reads.
				lu := u32(u8(l + 0.5)) * 0x01010101
				blend_px(&drow[cx], lu, op, tint4 * #simd[4]f32{mx, mx, mx, mx}, inv255, half, c255, false)
			}
		}
		return true
	}

	for y in y0 ..< y1 {
		my: f32 = 1
		if has_scissor {
			my = clamp(0.5 - (abs(ay * (f32(y) + 0.5) + by) - ey) * sy, 0, 1)
			if my <= 0 && op != .Copy && op != .Source_In {
				continue
			}
		}
		crow: []u32
		if clipped {
			if int(y) < clip_y0 || int(y) >= clip_y1 {
				continue
			}
			crow = clip_px[(int(y) - clip_y0) * clip_w:]
		}
		srow := src_px[int(oy - 1 - y if flip else y - oy) * src_stride + sx0 :][:w]
		drow := dst_px[int(y - r.oy) * dst_stride + dx0 :][:w]
		row_full := my >= 1
		i0 := in_x0 if row_full else 0
		i1 := in_x1 if row_full else 0
		if clipped {
			// Every pixel through the per-pixel loop.
			i0, i1 = w, w
		}

		for cx in 0 ..< i0 {
			if bounded && srow[cx] >> 24 == 0 {
				continue
			}
			mx := my
			if has_scissor {
				mx *= clamp(0.5 - (abs(ax * (f32(x0 + i32(cx)) + 0.5) + bx) - ex) * sx, 0, 1)
			}
			if clipped {
				// Cut below half a step, as the shaders discard.
				k := clip_k(crow, int(x0) + cx, clip_x0, clip_x1)
				if k < 1.0 / 510 {
					continue
				}
				mx *= k
			}
			blend_px(&drow[cx], srow[cx], op, tint4 * #simd[4]f32{mx, mx, mx, mx}, inv255, half, c255, straight)
		}

		if i1 > i0 {
			sr := srow[i0:i1]
			dr := drow[i0:i1]
			if unit_tint {
				switch op {
				case .Copy:
					copy(dr, sr)
				case .Source_Over:
					for su, cx in sr {
						if su == 0 {
							continue
						}
						if (su >> 24) == 255 {
							dr[cx] = su
							continue
						}
						sb := transmute([4]u8)su
						db := transmute([4]u8)dr[cx]
						sf := #simd[4]f32{f32(sb[0]), f32(sb[1]), f32(sb[2]), f32(sb[3])}
						df := #simd[4]f32{f32(db[0]), f32(db[1]), f32(db[2]), f32(db[3])}
						ia := 1 - f32(sb[3]) * (1.0 / 255)
						out := simd.fma(df, #simd[4]f32{ia, ia, ia, ia}, sf + half)
						dr[cx] = transmute(u32)cast(#simd[4]u8)simd.clamp(out, 0, 255)
					}
				case .Source_In:
					for su, cx in sr {
						du := dr[cx]
						if du == 0 {
							continue
						}
						da8 := du >> 24
						if da8 == 0 {
							dr[cx] = 0
							continue
						}
						if da8 == 255 {
							dr[cx] = su
							continue
						}
						if su == 0 {
							dr[cx] = 0
							continue
						}
						sb := transmute([4]u8)su
						sf := #simd[4]f32{f32(sb[0]), f32(sb[1]), f32(sb[2]), f32(sb[3])}
						da := f32(da8) * (1.0 / 255)
						dr[cx] = transmute(u32)cast(#simd[4]u8)simd.clamp(sf * #simd[4]f32{da, da, da, da} + half, 0, 255)
					}
				case .Destination_Out:
					for su, cx in sr {
						if su == 0 {
							continue
						}
						sa8 := su >> 24
						if sa8 == 255 {
							dr[cx] = 0
							continue
						}
						if sa8 == 0 {
							continue
						}
						db := transmute([4]u8)dr[cx]
						df := #simd[4]f32{f32(db[0]), f32(db[1]), f32(db[2]), f32(db[3])}
						ia := 1 - f32(sa8) * (1.0 / 255)
						dr[cx] = transmute(u32)cast(#simd[4]u8)simd.clamp(df * #simd[4]f32{ia, ia, ia, ia} + half, 0, 255)
					}
				}
			} else {
				for su, cx in sr {
					if su == 0 && op != .Copy && op != .Source_In || bounded && su >> 24 == 0 {
						continue
					}
					blend_px(&dr[cx], su, op, tint4, inv255, half, c255, straight)
				}
			}
		}

		for cx in i1 ..< w {
			if bounded && srow[cx] >> 24 == 0 {
				continue
			}
			mx := my
			if has_scissor && (cx < in_x0 || cx >= in_x1) {
				mx *= clamp(0.5 - (abs(ax * (f32(x0 + i32(cx)) + 0.5) + bx) - ex) * sx, 0, 1)
			}
			blend_px(&drow[cx], srow[cx], op, tint4 * #simd[4]f32{mx, mx, mx, mx}, inv255, half, c255, straight)
		}
	}
	return true
}

@(private = "file")
sw_solid_blend :: proc "contextless" (blend: Composite_Operation_State) -> (ok: bool, is_copy: bool) {
	if blend == composite_state_from_op(.Source_Over) {
		return true, false
	}
	if blend == composite_state_from_op(.Copy) {
		return true, true
	}
	return false, false
}

// Whether `sr` carries an active axis-aligned unit-ramp scissor with any
// non-integer edge, returning its strict interior integer pixel box.
@(private = "file")
sw_scissor_frac_box :: proc "contextless" (sr: ^[6][4]f32) -> (box: [4]i32, frac: bool) {
	if sr[0][1] != 0 || sr[1][0] != 0 || sr[0][0] == 0 || sr[1][1] == 0 {
		return
	}
	if abs(sr[3][2] - 1 / abs(sr[0][0])) > 1e-3 || abs(sr[3][3] - 1 / abs(sr[1][1])) > 1e-3 {
		return
	}
	cx, cy := -sr[2][0] / sr[0][0], -sr[2][1] / sr[1][1]
	hx, hy := sr[3][0] / abs(sr[0][0]), sr[3][1] / abs(sr[1][1])
	x0, y0, x1, y1 := cx - hx, cy - hy, cx + hx, cy + hy
	for v in ([4]f32{x0, y0, x1, y1}) {
		if abs(v - math.round(v)) > 1e-3 {
			frac = true
			break
		}
	}
	if !frac {
		return
	}
	box = {
		i32(math.ceil(x0 - 1e-3)),
		i32(math.ceil(y0 - 1e-3)),
		i32(math.floor(x1 + 1e-3)),
		i32(math.floor(y1 + 1e-3)),
	}
	return box, true
}

// Clips `px` to the interior integer pixel box of a fractional scissor;
// `cuts` is true when any pixel in `px` lies on a fractional scissor edge.
@(private = "file")
sw_scissor_cuts_box :: proc "contextless" (sr: ^[6][4]f32, px: [4]i32) -> (inner: [4]i32, cuts: bool) {
	box, frac := sw_scissor_frac_box(sr)
	if !frac || (px[0] >= box[0] && px[1] >= box[1] && px[2] <= box[2] && px[3] <= box[3]) {
		return px, false
	}
	mx0 := clamp(box[0], px[0], px[2])
	my0 := clamp(box[1], px[1], px[3])
	mx1 := clamp(box[2], mx0, px[2])
	my1 := clamp(box[3], my0, px[3])
	return {mx0, my0, mx1, my1}, true
}

// Fast path selector for solid/texel-mapped fills.
@(private = "file")
sw_can_fill_solid :: proc(b: ^Software_Backend, images: ^Image_Store, cmd: Command, target: Sw_Target, inst: Shape_Instance) -> bool {
	if b.no_fast_paths || target.format != .RGBA8 || target.pixels == nil {
		return false
	}
	if inst.hairline > 0 || inst.marker != .None || inst.widen != 0 || inst.edge == .Aliased {
		return false
	}
	blend_ok, _ := sw_solid_blend(cmd.composite_operation)
	if !blend_ok {
		return false
	}
	pr := &b.paint_rows[inst.paint]
	sr := &b.state_rows[inst.state]
	if paint_row_type(pr) == .Fill_Color {
		return sr[0][1] == 0 && sr[1][0] == 0
	}
	// A 1:1 image under source-over: its texels give each pixel's colour.
	_, _, _, _, _, _, ok := sw_texel_map(images, cmd, pr, sr, false)
	return ok && cmd.composite_operation == composite_state_from_op(.Source_Over)
}

// Fast path for solid-colour, axis-aligned-scissored fills on RGBA8 targets
// under Source_Over or Copy: accumulates coverage directly over `px`, skips empty
// spans and fills interior full-coverage spans without running the shader or
// building 2x2 quad lists. False when the instance must fall back.
@(private = "file")
sw_fill_solid :: proc(L: ^Sw_Lanes, r: ^Raster, b: ^Software_Backend, images: ^Image_Store, cmd: Command, i: u32, inst: Shape_Instance, words: []u32, px: [4]i32, band: int) -> bool {
	if b.no_fast_paths || r.target.format != .RGBA8 || r.target.pixels == nil {
		return false
	}
	glyph := b.glyph_of[i]
	if inst.edge == .Aliased || b.piece_at[i] == max(u32) && glyph == SW_NO_GLYPH {
		return false
	}
	blend_ok, is_copy := sw_solid_blend(r.blend)
	if !blend_ok {
		return false
	}
	pr := &b.paint_rows[inst.paint]
	sr := &b.state_rows[inst.state]
	// A clip (clip_path): each pixel's coverage times its clip image's, the
	// shaders' clip_coverage; one cut away whole draws nothing.
	clipped := sr[0][3] != 0
	if sr[0][3] < 0 {
		return true
	}
	clip_px: []u32
	clip_x0, clip_y0, clip_x1, clip_y1, clip_w: int
	if clipped {
		ct, ok := lookup_texture(images, cmd.clip_image)
		if !ok || ct.format != .RGBA8 {
			return false
		}
		clip_px = slice.reinterpret([]u32, ct.pixels)
		clip_w = int(ct.width)
		clip_x0, clip_y0, clip_x1, clip_y1 = int(sr[1][3]), int(sr[2][3]), int(sr[4][1]), int(sr[4][2])
	}
	// The clip's coverage at pixel x of a row whose clip texels are `crow`
	// (none outside the cell).
	clip_at :: #force_inline proc "contextless" (crow: []u32, x, x0, x1: int) -> f32 {
		if x < x0 || x >= x1 {
			return 0
		}
		return f32(crow[x - x0] >> 24) * (1.0 / 255)
	}
	tex: Sw_Texture
	tox, toy: i32
	tflip, tstraight, texels: bool
	if paint_row_type(pr) != .Fill_Color {
		ok: bool
		tex, tox, toy, tflip, tstraight, _, ok = sw_texel_map(images, cmd, pr, sr, false)
		if !ok || is_copy {
			return false
		}
		texels = true
	} else if sr[0][1] != 0 || sr[1][0] != 0 {
		return false
	}
	x0, y0, x1, y1 := px[0], px[1], px[2], px[3]
	if x0 >= x1 || y0 >= y1 {
		return true
	}
	w, h := int(x1 - x0), int(y1 - y0)
	// Axis-aligned scissor bounds where x mask == 1 across all rows.
	ax, bx, ex, sx := sr[0][0], sr[2][0], sr[3][0], sr[3][2]
	ay, by, ey, sy := sr[1][1], sr[2][1], sr[3][1], sr[3][3]
	has_scissor, in_x0, in_x1, alive := sw_scissor_x(sr, int(x0), w, is_copy)
	if !alive {
		return true
	}
	stride := w + 1
	if glyph != SW_NO_GLYPH {
		sw_glyph_rows(L, b, glyph, b.glyph_org[i], x0, y0, w, h, stride)
	} else {
		at := int(b.piece_at[i]) + band - int(b.piece_band0[i])
		list := b.piece_list[b.piece_rows[at]:b.piece_rows[at + 1]]
		sw_accumulate_pieces(L, words, inst.transform, list, x0, y0, w, h, stride)
	}

	// Base premultiplied color times the opacity, scaled by
	// stroke_mask(0.5, 1).
	base := saturate4(pr[2] * sr[4][0])
	packed_src := transmute(u32)to_unorm8x4(base)
	opaque_src := is_copy || base[3] >= 1
	base255_s := simd.from_array(base * 255)
	base255 := simd.from_array(base * 255 + 0.5)
	base_a := base[3]
	inv_a := #simd[4]f32{1 - base[3], 1 - base[3], 1 - base[3], 1 - base[3]}

	moves := r.twin.pixels != nil && int(i) < len(b.motion_rows) && b.motion_rows[i][1][2] != 0
	m: Shader_Motion
	if moves {
		m = b.motion_rows[i]
	}

	FULL :: 1 - 1.0 / 4096
	EMPTY :: 1.0 / 510
	even_odd := inst.rule == .Even_Odd
	smooth := inst.edge == .Smooth
	dst_stride := int(r.target.width)
	dst_px := slice.reinterpret([]u32, r.target.pixels)
	dst_x0 := int(x0 - r.ox)

	if texels {
		// Each pixel's colour is its texel (premultiplied, clamped to the
		// image's edge as the shader's sampler is) times the tint, times
		// coverage and scissor, source-over.
		src_px := slice.reinterpret([]u32, tex.pixels)
		tw, th := int(tex.width), int(tex.height)
		tint4 := simd.from_array(pr[2] * sr[4][0])
		inv255 := #simd[4]f32{1.0 / 255, 1.0 / 255, 1.0 / 255, 1.0 / 255}
		for row in 0 ..< h {
			py := int(y0) + row
			py_c := f32(py) + 0.5
			my: f32 = 1
			if has_scissor {
				my = clamp(0.5 - (abs(ay * py_c + by) - ey) * sy, 0, 1)
				if my <= 0 {
					continue
				}
			}
			crow: []u32
			if clipped {
				if py < clip_y0 || py >= clip_y1 {
					continue
				}
				crow = clip_px[(py - clip_y0) * clip_w:]
			}
			acc := L.cov[row * stride:][:stride]
			ty := int(i32(py) - r.oy)
			drow := dst_px[ty * dst_stride + dst_x0 :][:w]
			trow := clamp(int(toy) - 1 - py if tflip else py - int(toy), 0, th - 1)
			srow := src_px[trow * tw:][:tw]
			// Coverage holds across a run of zero accumulation: one value a
			// run, the texels per pixel.
			sum: f32 = 0
			x := 0
			for x < w {
				sum += acc[x]
				end := sw_skip_zeros(acc, x + 1, w)
				raw := abs(sum)
				cov := 1 - abs(1 - (raw * 0.5 - f32(sw_floor(raw * 0.5))) * 2) if even_odd else min(raw, 1)
				if cov < EMPTY {
					x = end
					continue
				}
				kr := (cov * cov * (3 - 2 * cov) if smooth else cov) * my
				for cx in x ..< end {
					k := kr
					px_x := int(x0) + cx
					if has_scissor && (cx < in_x0 || cx >= in_x1) {
						k *= clamp(0.5 - (abs(ax * (f32(px_x) + 0.5) + bx) - ex) * sx, 0, 1)
					}
					if clipped {
						k *= clip_at(crow, px_x, clip_x0, clip_x1)
						if k < EMPTY {
							continue
						}
					}
					su := srow[clamp(px_x - int(tox), 0, tw - 1)]
					if k <= 0 || su == 0 {
						continue
					}
					sb := transmute([4]u8)su
					sf := #simd[4]f32{f32(sb[0]), f32(sb[1]), f32(sb[2]), f32(sb[3])} * inv255
					if tstraight {
						a := simd.extract(sf, 3)
						sf *= #simd[4]f32{a, a, a, 1}
					}
					sf = simd.clamp(sf * tint4 * #simd[4]f32{k, k, k, k}, 0, 1)
					ia := 1 - simd.extract(sf, 3)
					d := &drow[cx]
					if ia <= 0 {
						d^ = transmute(u32)cast(#simd[4]u8)simd.fma(sf, #simd[4]f32{255, 255, 255, 255}, #simd[4]f32{0.5, 0.5, 0.5, 0.5})
					} else {
						db := transmute([4]u8)d^
						df := #simd[4]f32{f32(db[0]), f32(db[1]), f32(db[2]), f32(db[3])}
						out := simd.fma(df, #simd[4]f32{ia, ia, ia, ia}, simd.fma(sf, #simd[4]f32{255, 255, 255, 255}, #simd[4]f32{0.5, 0.5, 0.5, 0.5}))
						d^ = transmute(u32)cast(#simd[4]u8)simd.clamp(out, 0, 255)
					}
					if moves {
						write_motion(r.twin, dst_x0 + cx, ty, m, f32(px_x) + 0.5, py_c, simd.extract(sf, 3))
					}
				}
				x = end
			}
		}
		return true
	}

	blend_partial :: #force_inline proc "contextless" (dst: ^u32, base255_s: #simd[4]f32, base_a, k: f32, is_copy: bool) -> f32 {
		ca := base_a * k
		src := simd.fma(base255_s, #simd[4]f32{k, k, k, k}, #simd[4]f32{0.5, 0.5, 0.5, 0.5})
		if is_copy {
			dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(src, 0, 255)
			return ca
		}
		d := transmute([4]u8)dst^
		df := #simd[4]f32{f32(d[0]), f32(d[1]), f32(d[2]), f32(d[3])}
		ia := 1 - ca
		out := simd.fma(df, #simd[4]f32{ia, ia, ia, ia}, src)
		dst^ = transmute(u32)cast(#simd[4]u8)simd.clamp(out, 0, 255)
		return ca
	}

	write_motion :: #force_inline proc "contextless" (twin: Sw_Twin, tx, ty: int, m: Shader_Motion, px_x, px_y, ca: f32) {
		vx := m[0][0] * px_x + m[0][2] * px_y + m[1][0]
		vy := m[0][1] * px_x + m[0][3] * px_y + m[1][1]
		mo := [4]f32{vx, vy, m[1][2], 1} * ca
		d := &twin.pixels[ty * int(twin.width) + tx]
		d^ = mo + d^ * (1 - mo[3])
	}

	for row in 0 ..< h {
		py_c := f32(y0 + i32(row)) + 0.5
		my: f32 = 1
		if has_scissor {
			my = clamp(0.5 - (abs(ay * py_c + by) - ey) * sy, 0, 1)
			if my <= 0 && !is_copy {
				continue
			}
		}
		crow: []u32
		if clipped {
			py := int(y0) + row
			if py < clip_y0 || py >= clip_y1 {
				continue
			}
			crow = clip_px[(py - clip_y0) * clip_w:]
		}
		acc := L.cov[row * stride:][:stride]
		ty := int(y0 + i32(row) - r.oy)
		drow := dst_px[ty * dst_stride + dst_x0 :][:w]
		full_scissor := my >= 1
		sum: f32 = 0
		x := 0
		for x < w {
			sum += acc[x]
			raw := abs(sum)
			cov := 1 - abs(1 - (raw * 0.5 - math.floor(raw * 0.5)) * 2) if even_odd else min(raw, 1)
			if cov < EMPTY {
				x = sw_skip_zeros(acc, x + 1, w)
				continue
			}
			if cov >= FULL && full_scissor && x >= in_x0 && x < in_x1 {
				start := x
				x = sw_skip_zeros(acc, x + 1, in_x1)
				if clipped {
					// The span's coverage is its clip's: mostly whole or
					// none, written or skipped as the span would be.
					for cx in start ..< x {
						px_x := int(x0) + cx
						ck := u32(0) if px_x < clip_x0 || px_x >= clip_x1 else crow[px_x - clip_x0] >> 24
						ca: f32
						switch {
						case ck == 0:
							continue
						case ck == 255 && opaque_src:
							drow[cx] = packed_src
							ca = base[3]
						case ck == 255:
							d := transmute([4]u8)drow[cx]
							df := #simd[4]f32{f32(d[0]), f32(d[1]), f32(d[2]), f32(d[3])}
							drow[cx] = transmute(u32)cast(#simd[4]u8)simd.clamp(simd.fma(df, inv_a, base255), 0, 255)
							ca = base[3]
						case:
							ca = blend_partial(&drow[cx], base255_s, base_a, f32(ck) * (1.0 / 255), is_copy)
						}
						if moves {
							write_motion(r.twin, dst_x0 + cx, ty, m, f32(px_x) + 0.5, py_c, ca)
						}
					}
					continue
				}
				if opaque_src {
					for &px_out in drow[start:x] {
						px_out = packed_src
					}
				} else {
					for &px_out in drow[start:x] {
						d := transmute([4]u8)px_out
						df := #simd[4]f32{f32(d[0]), f32(d[1]), f32(d[2]), f32(d[3])}
						px_out = transmute(u32)cast(#simd[4]u8)simd.clamp(simd.fma(df, inv_a, base255), 0, 255)
					}
				}
				if moves {
					for cx in start ..< x {
						write_motion(r.twin, dst_x0 + cx, ty, m, f32(x0 + i32(cx)) + 0.5, py_c, base[3])
					}
				}
				continue
			}
			v := cov * cov * (3 - 2 * cov) if smooth else cov
			mx := my
			px_c := f32(x0 + i32(x)) + 0.5
			if has_scissor && (x < in_x0 || x >= in_x1) {
				mx *= clamp(0.5 - (abs(ax * px_c + bx) - ex) * sx, 0, 1)
			}
			if clipped {
				// Cut below half a step, as the shaders discard.
				mx *= clip_at(crow, int(x0) + x, clip_x0, clip_x1)
				if v * mx < EMPTY {
					x += 1
					continue
				}
			}
			if mx > 0 || is_copy {
				ca := blend_partial(&drow[x], base255_s, base_a, v * mx, is_copy)
				if moves {
					write_motion(r.twin, dst_x0 + x, ty, m, px_c, py_c, ca)
				}
			}
			x += 1
		}
	}
	return true
}

// Returns the smallest index in `start ..< limit` where `acc[i] != 0`, or `limit`.
@(private = "file")
sw_skip_zeros :: #force_inline proc "contextless" (acc: []f32, start, limit: int) -> int {
	x := start
	lim := min(limit, len(acc))
	ptr := raw_data(acc)
	zero := #simd[4]f32{}
	for x + 8 <= lim {
		v0 := intrinsics.unaligned_load((^#simd[4]f32)(&ptr[x]))
		v1 := intrinsics.unaligned_load((^#simd[4]f32)(&ptr[x + 4]))
		m := simd.bit_or(simd.lanes_ne(v0, zero), simd.lanes_ne(v1, zero))
		if simd.reduce_or(m) != 0 {
			break
		}
		x += 8
	}
	if x + 4 <= lim {
		v := intrinsics.unaligned_load((^#simd[4]f32)(&ptr[x]))
		if simd.reduce_or(simd.lanes_ne(v, zero)) == 0 {
			x += 4
		}
	}
	for x < lim && ptr[x] == 0 {
		x += 1
	}
	return x
}

// Adds a stretch [ta, tb] of P(t) = a t^2 + b t + c (grid units, monotone in
// x and y, within one row) to that row's cells: per column it crosses, the
// signed area between it and the column's right side (to that pixel), and
// the rest of its rise (to the next).
@(private = "file")
sw_accumulate_cells :: proc "contextless" (acc: []f32, a, b, c: [2]f32, ta, tb, xa, ya, xb, yb: f32, w: int) {
	if max(xa, xb) <= 0 {
		acc[0] += yb - ya
		return
	}
	if min(xa, xb) >= f32(w) {
		return
	}
	d := tb - ta
	if max(abs(a.x), abs(a.y)) * (d * d) <= 1.0 / 256 {
		sw_accumulate_row_line(acc, xa, ya, xb, yb, w)
		return
	}
	if xb >= xa {
		if xa >= 0 {
			col := sw_floor(xa)
			if xb <= f32(col + 1) {
				dy := yb - ya
				area := sw_cell_area(a, b, f32(col + 1) - xa, ta, d)
				acc[col] += area
				acc[col + 1] += dy - area
				return
			}
		}
	} else {
		if xb >= 0 && xa <= f32(w) {
			col := sw_ceil(xa) - 1
			if xb >= f32(col) {
				dy := yb - ya
				area := sw_cell_area(a, b, f32(col + 1) - xa, ta, d)
				acc[col] += area
				acc[col + 1] += dy - area
				return
			}
		}
	}
	t, x, y := ta, xa, ya
	step: i32 = 1 if xb > xa else -1
	if step > 0 && x < 0 {
		u0 := sw_solve_monotone(a.x, b.x, c.x, t, tb, x, xb, 0)
		y0 := sw_quad_at(a.y, b.y, c.y, u0)
		acc[0] += y0 - y
		t, x, y = u0, 0, y0
	} else if step < 0 && x > f32(w) {
		u0 := sw_solve_monotone(a.x, b.x, c.x, t, tb, x, xb, f32(w))
		y0 := sw_quad_at(a.y, b.y, c.y, u0)
		t, x, y = u0, f32(w), y0
	}
	col := sw_floor(x) if xb >= xa else sw_ceil(x) - 1
	for {
		if col >= i32(w) {
			break
		}
		if col < 0 {
			acc[0] += yb - y
			break
		}
		// Where it leaves this column, or its end.
		side := f32(col + 1) if step > 0 else f32(col)
		u, xu := tb, xb
		if (step > 0 && xb > side) || (step < 0 && xb < side) {
			u = sw_solve_monotone(a.x, b.x, c.x, t, tb, x, xb, side)
			xu = side
		}
		yu := yb if u >= tb else sw_quad_at(a.y, b.y, c.y, u)
		dy := yu - y
		// The area between the piece and the column's right side, by
		// the integral of (right - x(t)) y'(t) over [t, u], about t.
		area := sw_cell_area(a, b, f32(col + 1) - x, t, u - t)
		acc[col] += area
		acc[col + 1] += dy - area
		if u >= tb {
			break
		}
		t, x, y = u, xu, yu
		col += step
	}
}

// The integral over s in [0, d] of (g0 - (x(t + s) - x(t))) y'(t + s), where
// x and y are a t^2 + b t + c: g0 is the column's right side less x(t).
@(private = "file")
sw_cell_area :: #force_inline proc "contextless" (a, b: [2]f32, g0, t, d: f32) -> f32 {
	// x(t + s) - x(t) = dx s + a.x s^2, y'(t + s) = dy + 2 a.y s.
	dx := 2 * a.x * t + b.x
	dy := 2 * a.y * t + b.y
	// (g0 - dx s - a.x s^2)(dy + 2 a.y s)
	c0 := g0 * dy
	c1 := 2 * a.y * g0 - dx * dy
	c2 := -2 * a.y * dx - a.x * dy
	c3 := -2 * a.y * a.x
	return d * (c0 + d * (c1 * 0.5 + d * (c2 * (1.0 / 3.0) + d * c3 * 0.25)))
}

@(private = "file")
sw_quad_at :: #force_inline proc "contextless" (a, b, c, s: f32) -> f32 {
	return (a * s + b) * s + c
}

// The s in [sa, sb] where a s^2 + b s + c = v, the quadratic monotone there
// from ya to yb (v between them): the root within the range, by the stable
// form of the quadratic formula.
@(private = "file")
sw_solve_monotone :: proc "contextless" (a, b, c, sa, sb, ya, yb, v: f32) -> f32 {
	if v == ya {
		return sa
	}
	if v == yb {
		return sb
	}
	s: f32
	cv := c - v
	if abs(a) <= 1e-7 * abs(b) {
		s = -cv / b
	} else {
		sq := math.sqrt(max(b * b - 4 * a * cv, 0))
		q := -0.5 * (b + (sq if b >= 0 else -sq))
		r1 := q / a
		r2 := cv / q if q != 0 else r1
		s = r1 if abs(r1 - (sa + sb) * 0.5) <= abs(r2 - (sa + sb) * 0.5) else r2
	}
	return clamp(s, sa, sb)
}

// A fill instance's coverage over the quads of `px` in band `band` (on
// sw_shade_rect's grid), by accumulation: each piece adds, to each pixel
// cell it crosses, the signed area between it and the cell's right side,
// and the rest of its rise to the next cell, so a row's running sum is each
// pixel's signed area, read by the fill rule as curves_fill reads the
// shader's. That is the area the shader integrates over the pixel's
// footprint, which for a fill without widen is the pixel's box. Its quads
// covered whole go to `L.inside`, those with any coverage to `L.edge`, and
// the coverage to `L.cov` (one f32 a pixel of the grid, row by row). False,
// working out nothing, when the instance has no pieces (sw_build_pieces) or
// the band more pieces than quads.
@(private = "file")
sw_coverage :: proc(L: ^Sw_Lanes, b: ^Software_Backend, i: u32, inst: Shape_Instance, words: []u32, px: [4]i32, band: int) -> bool {
	clear(&L.edge)
	clear(&L.inside)
	if b.piece_at[i] == max(u32) {
		return false
	}
	x0, y0, x1, y1 := px[0], px[1], px[2], px[3]
	if x0 >= x1 || y0 >= y1 {
		return true
	}
	qx0, qy0 := x0 &~ 1, y0 &~ 1
	nqx := int(x1 - qx0 + 1) / 2
	nqy := int(y1 - qy0 + 1) / 2
	at := int(b.piece_at[i]) + band - int(b.piece_band0[i])
	list := b.piece_list[b.piece_rows[at]:b.piece_rows[at + 1]]
	w, h := 2 * nqx, 2 * nqy
	// One more column: a piece's rise past the last cell.
	stride := w + 1
	sw_accumulate_pieces(L, words, inst.transform, list, qx0, qy0, w, h, stride)
	even_odd := inst.rule == .Even_Odd
	for row in 0 ..< h {
		acc := L.cov[row * stride:][:stride]
		sum: f32 = 0
		for &v in acc[:w] {
			sum += v
			cov := abs(sum)
			v = 1 - abs(1 - (cov * 0.5 - math.floor(cov * 0.5)) * 2) if even_odd else min(cov, 1)
		}
	}
	FULL :: 1 - 1.0 / 4096
	EMPTY :: 1.0 / 510
	for qr in 0 ..< nqy {
		for q in 0 ..< nqx {
			o := [2]i32{qx0 + 2 * i32(q), qy0 + 2 * i32(qr)}
			full, any := true, false
			for l in 0 ..< 4 {
				px_x, px_y := o.x + i32(l & 1), o.y + i32(l >> 1)
				if px_x < x0 || px_x >= x1 || px_y < y0 || px_y >= y1 {
					continue
				}
				v := L.cov[(2 * qr + (l >> 1)) * stride + 2 * q + (l & 1)]
				full &&= v >= FULL
				any ||= v >= EMPTY
			}
			if full {
				append(&L.inside, o)
			} else if any {
				append(&L.edge, o)
			}
		}
	}
	return true
}

// ---- glyph table ----------------------------------------------------------------

@(private = "file")
SW_NO_GLYPH :: max(u32)

// What makes two draws one glyph table entry: the words they draw, the
// linear part of their transform, and the fraction of a pixel their origin
// sits at, to 1/1024 px. That much rounding moves a draw at most 1/2048 px
// (under 0.15 of a level), and absorbs what a kept shape's origin, folded
// into the transform, leaves in its last bits: glyphs a caller places on
// the same grid (a PDF renderer's quarter pixels) find each other.
@(private = "file")
Sw_Glyph_Key :: struct {
	words: rawptr,
	count: int,
	m:     [4]f32,
	phase: [2]i32,
}

@(private = "file")
SW_GLYPH_STEPS :: 1024

// The largest pixel area of a draw the table takes: a glyph's at text
// sizes. Larger shapes rarely repeat in a frame, and their own pieces draw
// them in parallel bands where an entry is accumulated whole.
@(private = "file")
SW_GLYPH_MAX_AREA :: 64 * 64

// A frame's table starts empty; its slots are zeroed by the first draw it
// could take (sw_glyph_assign).
@(private = "file")
sw_glyph_frame :: proc(b: ^Software_Backend, shapes: int) {
	if len(b.glyph_of) < shapes {
		resize(&b.glyph_of, shapes)
		resize(&b.glyph_org, shapes)
	}
	clear(&b.glyph_keys)
	b.glyph_slots_set = false
	clear(&b.glyph_rects)
	clear(&b.glyph_src)
	clear(&b.glyph_phase)
	clear(&b.glyph_at)
	clear(&b.glyph_acc)
	b.glyph_filled = 0
}

@(private = "file")
sw_glyph_hash :: proc "contextless" (k: Sw_Glyph_Key) -> u64 {
	h := u64(uintptr(k.words)) * 0x9E3779B97F4A7C15 ~ u64(k.count)
	for v in k.m {
		h = (h ~ u64(transmute(u32)v)) * 0x100000001B3
	}
	for v in k.phase {
		h = (h ~ u64(u32(v))) * 0x100000001B3
	}
	return h ~ (h >> 29)
}

// Gives instance i an entry of the frame's glyph table when sw_fill_solid
// will draw it (a kept shape's small solid fill with exact edges under
// source-over or copy, into RGBA8): the first draw of a key makes it, and
// every later one shares it. Even a key drawn once is cheaper so: its
// coverage is worked out whole, in parallel with the run's other entries,
// where its pieces would be binned into each band they cross. A draw lands
// at its origin rounded to 1/1024 px, and b.bounds[i] becomes the pixels it
// then covers.
@(private = "file")
sw_glyph_assign :: proc(b: ^Software_Backend, frame: Backend_Frame, cmd: Command, target: Sw_Target, i: u32) -> bool {
	b.glyph_of[i] = SW_NO_GLYPH
	inst := frame.shapes[i]
	if b.no_fast_paths || target.format != .RGBA8 || target.pixels == nil {
		return false
	}
	// Only a kept shape's words can be drawn again in the frame.
	if inst.shape == nil || inst.hairline > 0 || inst.marker != .None || inst.widen != 0 || inst.edge != .Exact {
		return false
	}
	if ok, _ := sw_solid_blend(cmd.composite_operation); !ok {
		return false
	}
	pr := &b.paint_rows[inst.paint]
	sr := &b.state_rows[inst.state]
	if paint_row_type(pr) != .Fill_Color || sr[0][1] != 0 || sr[1][0] != 0 {
		return false
	}
	bb := b.bounds[i]
	if _, cuts := sw_scissor_cuts_box(sr, {i32(math.floor(bb.minx)), i32(math.floor(bb.miny)), i32(math.ceil(bb.maxx)), i32(math.ceil(bb.maxy))}); cuts {
		return false
	}
	if (bb.maxx - bb.minx + 2) * (bb.maxy - bb.miny + 2) > SW_GLYPH_MAX_AREA {
		return false
	}
	if !b.glyph_slots_set {
		resize(&b.glyph_slots, max(int(math.next_power_of_two(2 * len(frame.shapes))), 16))
		slice.zero(b.glyph_slots[:])
		b.glyph_slots_set = true
	}
	// In f64, so a page's far corners keep every 1/1024 px.
	t := inst.transform
	qx := math.round(f64(t[4]) * SW_GLYPH_STEPS)
	qy := math.round(f64(t[5]) * SW_GLYPH_STEPS)
	ox, oy := math.floor(qx / SW_GLYPH_STEPS), math.floor(qy / SW_GLYPH_STEPS)
	steps := [2]i32{i32(qx - ox * SW_GLYPH_STEPS), i32(qy - oy * SW_GLYPH_STEPS)}
	words := instance_words(inst, frame.shape_words)
	// + 0 makes -0 +0, so keys that compare equal hash the same.
	key := Sw_Glyph_Key{raw_data(words), len(words), {t[0] + 0, t[1] + 0, t[2] + 0, t[3] + 0}, steps}
	mask := u64(len(b.glyph_slots) - 1)
	at := sw_glyph_hash(key) & mask
	entry := SW_NO_GLYPH
	for b.glyph_slots[at] != 0 {
		if b.glyph_keys[b.glyph_slots[at] - 1] == key {
			entry = b.glyph_slots[at] - 1
			break
		}
		at = (at + 1) & mask
	}
	if entry == SW_NO_GLYPH {
		entry = sw_glyph_make(b, frame, i, key, {f32(steps.x), f32(steps.y)} / SW_GLYPH_STEPS)
		b.glyph_slots[at] = entry + 1
	}
	r := b.glyph_rects[entry]
	org := [2]i32{i32(ox), i32(oy)}
	b.glyph_of[i] = entry
	b.glyph_org[i] = org
	b.bounds[i] = {f32(org.x + r[0]), f32(org.y + r[1]), f32(org.x + r[0] + r[2]), f32(org.y + r[1] + r[3])}
	return true
}

// A new entry, sized: the pixels the draw covers at its phase and its span
// of `glyph_acc`, which sw_glyph_fill accumulates.
@(private = "file")
sw_glyph_make :: proc(b: ^Software_Backend, frame: Backend_Frame, i: u32, key: Sw_Glyph_Key, phase: [2]f32) -> u32 {
	at_phase := frame.shapes[i]
	at_phase.transform[4], at_phase.transform[5] = phase.x, phase.y
	ib := instance_bounds(at_phase, frame.shape_words)
	gx0, gy0 := i32(math.floor(ib.minx)), i32(math.floor(ib.miny))
	ew, eh := max(i32(math.ceil(ib.maxx)) - gx0, 0), max(i32(math.ceil(ib.maxy)) - gy0, 0)
	start := u32(0)
	if n := len(b.glyph_rects); n > 0 {
		r := b.glyph_rects[n - 1]
		start = b.glyph_at[n - 1] + u32(r[2] + 1) * u32(r[3])
	}
	entry := u32(len(b.glyph_rects))
	append(&b.glyph_keys, key)
	append(&b.glyph_rects, [4]i32{gx0, gy0, ew, eh})
	append(&b.glyph_src, i)
	append(&b.glyph_phase, phase)
	append(&b.glyph_at, start)
	return entry
}

@(private = "file")
Sw_Glyph_Fill :: struct {
	b:     ^Software_Backend,
	frame: Backend_Frame,
	first: int,
	count: int,
}

// The entries made since the last fill (a run's new glyphs), for the lanes
// to accumulate (sw_glyph_fill_sweep): lane 0's part.
@(private = "file")
sw_glyph_fill_begin :: proc(b: ^Software_Backend, frame: Backend_Frame) -> Sw_Glyph_Fill {
	n, first := len(b.glyph_rects), b.glyph_filled
	b.glyph_filled = n
	if n == first {
		return {}
	}
	r := b.glyph_rects[n - 1]
	sw_grow(&b.glyph_acc, int(b.glyph_at[n - 1]) + int(r[2] + 1) * int(r[3]))
	return {b = b, frame = frame, first = first, count = n - first}
}

// A lane's share of the fill: each entry into its own span, one claimed at
// a time.
@(private = "file")
sw_glyph_fill_sweep :: proc(job: ^Sw_Glyph_Fill) {
	b := job.b
	for job.count > 0 && !work.stopped() {
		i := sync.atomic_add(&b.glyph_next, 1)
		if i >= job.count {
			return
		}
		k := job.first + i
		r := b.glyph_rects[k]
		inst := job.frame.shapes[b.glyph_src[k]]
		inst.transform[4], inst.transform[5] = b.glyph_phase[k].x, b.glyph_phase[k].y
		stride := int(r[2]) + 1
		acc := b.glyph_acc[b.glyph_at[k]:][:stride * int(r[3])]
		slice.zero(acc)
		g := Sw_Piece_Grid{acc, f32(r[0]), f32(r[1]), int(r[2]), int(r[3]), stride}
		sw_append_pieces(&g, inst, instance_words(inst, job.frame.shape_words))
	}
}

// An entry's accumulation rows copied into L.cov for the grid of w x h at
// (x0, y0), as sw_accumulate_pieces would leave them: what lies left of the
// grid folds into its first cell.
@(private = "file")
sw_glyph_rows :: proc(L: ^Sw_Lanes, b: ^Software_Backend, entry: u32, org: [2]i32, x0, y0: i32, w, h, stride: int) {
	resize(&L.cov, stride * h)
	slice.zero(L.cov[:])
	r := b.glyph_rects[entry]
	ax, ay := org.x + r[0], org.y + r[1]
	es := int(r[2]) + 1
	src := b.glyph_acc[b.glyph_at[entry]:]
	for row in 0 ..< h {
		ey := int(y0) + row - int(ay)
		if ey < 0 || ey >= int(r[3]) {
			continue
		}
		srow := src[ey * es:][:es]
		drow := L.cov[row * stride:][:stride]
		skip := int(x0 - ax)
		if skip > 0 {
			for v in srow[:min(skip, es)] {
				drow[0] += v
			}
		}
		for c in 0 ..< stride {
			ex := c + max(skip, 0) if skip > 0 else c + skip
			if ex < 0 {
				continue
			}
			if ex >= es {
				break
			}
			drow[c] += srow[ex]
		}
	}
}

// The room a block kept across renders grows to when `need` passes `have`:
// at least half again, so a need that creeps up render by render (packed
// lifetimes vary) reallocates a few times, not each time. Each reallocation
// frees a large block, and macOS's allocator keeps freed large blocks
// resident a while: 52 small growths over a video's software render held
// 2.3 GB at its peak, 8 growths by half 0.6 GB.
@(private = "file")
sw_grown :: proc "contextless" (have, need: int) -> int {
	return max(need, have + have / 2)
}

// Resizes `a` to n, its room grown geometrically: lists sized one shape at
// a time must not reallocate for each.
@(private = "file")
sw_grow :: proc(a: ^[dynamic]$T, n: int) {
	if n > cap(a) {
		reserve(a, max(2 * cap(a), n))
	}
	resize(a, n)
}

// A source-over draw's bounds cut to what it can change: its clip's cell
// (Params.clip_cell; nothing where the clip cuts it all away), and its
// axis-aligned scissor's pixels whose centres the scissor mask leaves
// above 0 (shape.frag's scissor_mask).
@(private = "file")
sw_scissor_cut :: proc "contextless" (sr: ^[6][4]f32, bb: Bounds) -> Bounds {
	bb := bb
	if sr[0][3] < 0 {
		bb.maxx, bb.maxy = bb.minx, bb.miny
		return bb
	}
	if sr[0][3] > 0 {
		bb.minx, bb.miny = max(bb.minx, sr[1][3]), max(bb.miny, sr[2][3])
		bb.maxx, bb.maxy = min(bb.maxx, sr[4][1]), min(bb.maxy, sr[4][2])
		if bb.minx > bb.maxx || bb.miny > bb.maxy {
			bb.maxx, bb.maxy = bb.minx, bb.miny
		}
	}
	ax, bx, ex, sx := sr[0][0], sr[2][0], sr[3][0], sr[3][2]
	ay, by, ey, sy := sr[1][1], sr[2][1], sr[3][1], sr[3][3]
	if sr[0][1] != 0 || sr[1][0] != 0 || ax == 0 || ay == 0 || sx <= 0 || sy <= 0 {
		return bb
	}
	// |a * centre + b| < e + 0.5 / s, widened by half a pixel to the
	// pixels' edges.
	cx0, cx1 := (-bx - (ex + 0.5 / sx)) / ax, (-bx + (ex + 0.5 / sx)) / ax
	cy0, cy1 := (-by - (ey + 0.5 / sy)) / ay, (-by + (ey + 0.5 / sy)) / ay
	r := bb
	r.minx = max(r.minx, min(cx0, cx1) - 0.5)
	r.maxx = min(r.maxx, max(cx0, cx1) + 0.5)
	r.miny = max(r.miny, min(cy0, cy1) - 0.5)
	r.maxy = min(r.maxy, max(cy0, cy1) + 0.5)
	if r.minx > r.maxx || r.miny > r.maxy {
		r.maxx, r.maxy = r.minx, r.miny
	}
	return r
}
