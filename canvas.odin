package ovg

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:sync"

import cv "deps:ocurves"

// The 2D drawing context callers draw on. It records onto its Recorder
// (docs/scene.md, step 2: it becomes a builder of Scenes); a ^Canvas
// passes wherever a ^Canvas is taken.
Canvas :: struct {
	using rec: Recorder,
	// The frame's Scene as it is built (builder.odin).
	build:     Builder,
}

// What a canvas records for a frame: commands, paint rows, shape words,
// clips, and the state they are recorded under, which a renderer draws
// (renderer_flush, canvas_take): the state behind a Canvas (its compile of
// Scenes into the frame's tables), the package's own. Port of femtovg's
// `Canvas`.
@(private)
Recorder :: struct {
	allocator:             mem.Allocator,
	// The renderer's capabilities and this canvas's owner (renderer_target).
	target:                Target,
	width:                 u32,
	height:                u32,
	current_render_target: Render_Target,
	// Drawing coordinates of the target's top-left pixel.
	current_render_origin: [2]i32,
	// The target keeps a velocity twin (Cmd_Set_Render_Target.velocity).
	current_render_velocity: bool,
	// Image paints read their (premultiplied) image's luminance by these
	// weights (Shader_Type.Fill_Image_Luminance): layer masks set it.
	image_luminance:       Maybe(Mask_Luminance),
	// Image draws cover only where their texels aren't transparent
	// (Shader_Type.Fill_Image_Bounded): a layer's bounded composite.
	image_bounded:         bool,
	states:                [dynamic]State,
	commands:              [dynamic]Command,
	paints:                [dynamic][5][4]f32,
	// The draws' states (Draw_State), row 0 none: a run of shape draws
	// under one state shares a row.
	draw_states:           [dynamic]Draw_State,
	// The current scissor's and clip's row at opacity `state_alpha`, and
	// the axis-aligned scissor (a command's), while paint_gen is still
	// `state_gen`.
	state_row:             u32,
	state_rect:            Maybe(Rect),
	state_gen:             u64,
	state_alpha:           f32,
	// Uniform blocks of custom program runs (program.odin).
	bytes:                 [dynamic]u8,
	filters:               [dynamic]Image_Filter,
	runs:                  [dynamic]Program_Run,
	shapes:                [dynamic]Shape_Instance,
	// The words of the shapes paths are filled with this frame.
	shape_words:           [dynamic]u32,
	// Building the shapes of paths filled and stroked.
	scratch:               Shape_Scratch,
	// The canvas's images and their work since the last frame went
	// (image.odin).
	images:                Image_Table,
	// Per-frame internal targets and uploads handed to the backend on submit.
	frame_images:          [dynamic]Frame_Image_Desc,
	frame_pixels:          [dynamic]u8,
	// The canvas's programs, by slot (their backends' are the renderer's),
	// and their registrations and deletions since the last frame went, with
	// the code they carry.
	programs:              Slot_Map(Program_Record),
	program_ops:           [dynamic]Program_Op,
	program_bytes:         [dynamic]u8,
	gradients:             Gradient_Store,
	fringe_width:          f32,
	device_px_ratio:       f32,
	// Bounds on per-draw work (limits.odin); canvas_init sets
	// DEFAULT_LIMITS. Dashes use Dash_Segments.
	limits:                Limits,
	// The limits reached since init (clear it to watch again).
	limited:               bit_set[Limit],
	// Clips by path (clip.odin): the frame's clips and clip_seal's command
	// scratch.
	clips:                 [dynamic]Clip_Record,
	clip_contours:         Path,
	clip_body:             [dynamic]Command,
	// Motion blur (canvas_motion_blur): each shape instance's motion, row
	// for row with `shapes`, and the nearness of the frame's last surface.
	motion_blur:           bool,
	motions:               [dynamic]Shape_Motion,
	nearness:              f32,
	// The last saved state's State.serial.
	serial:                u32,
	// The generation of the paint rows Paint_Slots hold: a change of what
	// a row bakes in (state, target, an image's info, frame) starts the
	// next. Each canvas_init starts an epoch of its own (its high bits), so
	// a slot can't match a canvas made again at the same address.
	paint_gen:             u64,
}

// A canvas that records onto renderer target `target` (renderer_target),
// on any thread: drawing, images and programs become a frame a renderer
// draws (renderer_flush on the renderer's thread, or canvas_take to hand it
// over).
canvas_init :: proc(c: ^Canvas, target: Target, allocator := context.allocator) {
	c.build = {}
	c.rec = {
		allocator       = allocator,
		target          = target,
		states          = make([dynamic]State, allocator),
		commands        = make([dynamic]Command, allocator),
		paints          = make([dynamic][5][4]f32, allocator),
		draw_states     = make([dynamic]Draw_State, allocator),
		shapes          = make([dynamic]Shape_Instance, allocator),
		shape_words     = make([dynamic]u32, allocator),
		motions         = make([dynamic]Shape_Motion, allocator),
		bytes           = make([dynamic]u8, allocator),
		filters         = make([dynamic]Image_Filter, allocator),
		runs            = make([dynamic]Program_Run, allocator),
		clips           = make([dynamic]Clip_Record, allocator),
		clip_body       = make([dynamic]Command, allocator),
		frame_images    = make([dynamic]Frame_Image_Desc, allocator),
		frame_pixels    = make([dynamic]u8, allocator),
		program_ops     = make([dynamic]Program_Op, allocator),
		program_bytes   = make([dynamic]u8, allocator),
		limits          = DEFAULT_LIMITS,
		fringe_width    = 1,
		device_px_ratio = 1,
		nearness        = 1,
		paint_gen       = (sync.atomic_add(&paint_epochs, 1) + 1) << 40,
	}
	shape_scratch_init(&c.scratch, allocator)
	path_init(&c.clip_contours, allocator)
	image_table_init(&c.images, target.owner, allocator)
	gradient_store_init(&c.gradients, allocator)
	slot_map_init(&c.programs, allocator)
	append(&c.states, default_state())
	append(&c.draw_states, NO_DRAW_STATE)
	builder_init(&c.build, allocator)
}

canvas_destroy :: proc(c: ^Canvas) {
	builder_destroy(&c.build, c)
	delete(c.states)
	delete(c.commands)
	delete(c.paints)
	delete(c.draw_states)
	delete(c.bytes)
	delete(c.filters)
	delete(c.runs)
	delete(c.shapes)
	delete(c.shape_words)
	delete(c.motions)
	delete(c.clips)
	path_destroy(&c.clip_contours)
	delete(c.clip_body)
	delete(c.frame_images)
	delete(c.frame_pixels)
	shape_scratch_destroy(&c.scratch)
	slot_map_destroy(&c.programs)
	delete(c.program_ops)
	delete(c.program_bytes)
	image_table_destroy(&c.images)
	gradient_store_destroy(&c.gradients)
	c^ = {}
}

// ---- state ------------------------------------------------------------------

state :: #force_inline proc "contextless" (c: ^Canvas) -> ^State {
	return &c.states[len(c.states) - 1]
}

save :: proc(c: ^Canvas) {
	s := state(c)^
	c.serial += 1
	s.serial = c.serial
	append(&c.states, s)
}

restore :: proc(c: ^Canvas) {
	paint_rows_stale(c)
	was := state(c).motion.nearness
	if len(c.states) > 1 {
		pop(&c.states)
	} else {
		reset(c)
	}
	// What is drawn after a surface that moved its own way lies over it: a
	// surface nearer than it.
	if s := state(c); s.motion.nearness != was && s.motion.nearness != 0 {
		c.nearness += 1
		s.motion.nearness = c.nearness
	}
}

// Resets the current state to defaults.
reset :: proc "contextless" (c: ^Canvas) {
	state(c)^ = default_state()
	paint_rows_stale(c)
}

@(private = "file")
paint_epochs: u64

// The paint rows slots hold stop serving: what they bake in changed.
@(private)
paint_rows_stale :: #force_inline proc "contextless" (c: ^Canvas) {
	c.paint_gen += 1
}

// Sets the screen size in device pixels and starts a frame on the screen;
// the renderer sets its backend's size when it draws the frame.
set_size :: proc(c: ^Canvas, width, height: u32, dpi: f32 = 1) {
	c.width = width
	c.height = height
	c.fringe_width = 1.0 / dpi
	c.device_px_ratio = dpi
	paint_rows_stale(c)
	c.current_render_target = nil
	c.current_render_origin = {}
	c.current_render_velocity = c.motion_blur
	append(&c.commands, Command{type = Cmd_Set_Render_Target{velocity = c.motion_blur}})
}

render_target_size :: proc(c: ^Canvas) -> (w, h: u32) {
	switch id in c.current_render_target {
	case Image_Id:
		if info, ok := image_info(id); ok {
			return info.width, info.height
		}
		return 0, 0
	}
	return c.width, c.height
}

set_global_alpha :: proc "contextless" (c: ^Canvas, alpha: f32) {
	state(c).alpha = alpha
	paint_rows_stale(c)
}

set_composite_operation :: proc "contextless" (c: ^Canvas, op: Composite_Operation) {
	state(c).composite_operation = composite_state_from_op(op)
	state(c).operation = op
	paint_rows_stale(c)
}

@(private)
canvas_frame_target :: proc(c: ^Canvas, w, h: u32, format: Pixel_Format, flags: Image_Flags = {.Premultiplied}) -> Image_Id {
	idx := u32(len(c.frame_images))
	info := Image_Info{flags - {.Transient}, w, h, format}
	append(&c.frame_images, Frame_Image_Desc{kind = .Target, info = info})
	return frame_image_id(idx, info)
}

@(private)
canvas_frame_upload :: proc(c: ^Canvas, src: Image_Source, flags: Image_Flags = {}) -> Image_Id {
	info := Image_Info{flags - {.Transient}, src.width, src.height, src.format}
	row := int(src.width * bytes_per_pixel(src.format))
	stride := int(image_source_stride(src))
	start := len(c.frame_pixels)
	count := row * int(src.height)
	if need := start + count; need > cap(c.frame_pixels) {
		reserve(&c.frame_pixels, max(need, 2 * cap(c.frame_pixels)))
	}
	resize(&c.frame_pixels, start + count)
	for y in 0 ..< int(src.height) {
		copy(c.frame_pixels[start + y * row:][:row], src.data[y * stride:][:row])
	}
	idx := u32(len(c.frame_images))
	append(&c.frame_images, Frame_Image_Desc{kind = .Upload, info = info, pixels = {u32(start), u32(count)}})
	return frame_image_id(idx, info)
}

// set_render_target, an image keeping a velocity twin with `velocity` (a
// layer's content, whose motion the layer stack composites).
@(private)
render_target_set :: proc(c: ^Canvas, target: Render_Target, origin: [2]i32, velocity: bool) {
	if id, is_image := target.(Image_Id); is_image {
		info, _ := image_info(id)
		assert(.Generate_Mipmaps not_in info.flags, "an image with mip levels is never a render target")
	}
	twin := velocity && c.motion_blur
	if c.current_render_target != target || c.current_render_origin != origin || c.current_render_velocity != twin {
		append(&c.commands, Command{type = Cmd_Set_Render_Target{target, origin, twin}})
		c.current_render_target = target
		c.current_render_origin = origin
		c.current_render_velocity = twin
		paint_rows_stale(c)
	}
}

// ---- motion blur ------------------------------------------------------------------

// Records each frame's velocity and nearness from here on, for a motion
// blur pass (o3d's): the screen's, which a backend gives with the frame
// (software_backend_velocity, ovg/gpu's velocity_textures).
// Switch it between frames.
canvas_motion_blur :: proc(c: ^Canvas, on: bool) {
	assert(len(c.shapes) == 0, "motion blur is switched between frames")
	c.motion_blur = on
	if c.current_render_target == nil {
		c.current_render_velocity = on
	}
	for &cmd in c.commands {
		if rt, ok := &cmd.type.(Cmd_Set_Render_Target); ok && rt.target == nil {
			rt.velocity = on
		}
	}
}

// Motion blur: what is drawn from here on (until a restore) moves as
// `opened` says. It maps where a point is at the middle of the shutter, in
// drawing coordinates (where the current transform puts it), to where it
// was when the shutter opened: for a node drawn with transform `mid` that
// had `open` at the opening, transform_multiply(transform_inverse(mid),
// open). Each call starts a surface nearer than everything drawn before
// it; call it for every node, still ones too (TRANSFORM_IDENTITY), so each
// hides the motion of what it covers.
@(private)
rec_set_motion :: proc "contextless" (c: ^Canvas, opened: Transform2D) {
	c.nearness += 1
	m := opened
	state(c).motion = {{1 - m[0], -m[1], -m[2], 1 - m[3], -m[4], -m[5]}, c.nearness}
}

// The current motion for the last `n` shape instances appended.
@(private)
push_motions :: proc(c: ^Canvas, n: int) {
	if !c.motion_blur {
		return
	}
	at := len(c.motions)
	scratch_size(&c.motions, at + n)
	m := state(c).motion
	for &row in c.motions[at:] {
		row = m
	}
}

// ---- transforms ---------------------------------------------------------------

reset_transform :: proc "contextless" (c: ^Canvas) {
	state(c).transform = TRANSFORM_IDENTITY
	paint_rows_stale(c)
}

// Replaces the current transform.
set_transform :: proc "contextless" (c: ^Canvas, t: Transform2D) {
	state(c).transform = t
	paint_rows_stale(c)
}

// Applies `t` before the current transform (femtovg's `set_transform`).
apply_transform :: proc "contextless" (c: ^Canvas, t: Transform2D) {
	transform_premultiply(&state(c).transform, t)
	paint_rows_stale(c)
}

translate :: proc "contextless" (c: ^Canvas, x, y: f32) {
	apply_transform(c, transform_translation(x, y))
}

rotate :: proc "contextless" (c: ^Canvas, angle: f32) {
	apply_transform(c, transform_rotation(angle))
}

scale :: proc "contextless" (c: ^Canvas, x, y: f32) {
	apply_transform(c, transform_scaling(x, y))
}

skew_x :: proc "contextless" (c: ^Canvas, angle: f32) {
	apply_transform(c, transform_skew_x(angle))
}

skew_y :: proc "contextless" (c: ^Canvas, angle: f32) {
	apply_transform(c, transform_skew_y(angle))
}

current_transform :: proc "contextless" (c: ^Canvas) -> Transform2D {
	return state(c).transform
}

// ---- scissor ------------------------------------------------------------------

// Clips drawing to a rectangle in current coordinates.
scissor :: proc "contextless" (c: ^Canvas, x, y, width, height: f32) {
	w, h := max(width, 0), max(height, 0)
	st := state(c)
	st.scissor.transform = transform_multiply(transform_translation(x + w * 0.5, y + h * 0.5), st.transform)
	st.scissor.extent = {w * 0.5, h * 0.5}
	st.scissor.has_extent = true
	paint_rows_stale(c)
}

// Intersects the current scissor with a rectangle. With a rotated transform
// the result is the bounding box of the intersection, as in femtovg.
intersect_scissor :: proc "contextless" (c: ^Canvas, x, y, w, h: f32) {
	st := state(c)
	if !st.scissor.has_extent {
		scissor(c, x, y, w, h)
		return
	}
	m := transform_multiply(st.scissor.transform, transform_inverse(st.transform))
	ex, ey := st.scissor.extent[0], st.scissor.extent[1]
	tex := ex * abs(m[0]) + ey * abs(m[2])
	tey := ex * abs(m[1]) + ey * abs(m[3])
	r := rect_intersect({m[4] - tex, m[5] - tey, tex * 2, tey * 2}, {x, y, w, h})
	scissor(c, r.x, r.y, r.w, r.h)
}

reset_scissor :: proc "contextless" (c: ^Canvas) {
	state(c).scissor = {transform = TRANSFORM_IDENTITY}
	paint_rows_stale(c)
}

@(private)
current_scissor_rect :: proc(c: ^Canvas) -> Maybe(Rect) {
	return scissor_rect_of(c, state(c).scissor)
}

@(private)
scissor_rect_of :: proc(c: ^Canvas, s: Scissor) -> Maybe(Rect) {
	w, h := render_target_size(c)
	if r, ok := scissor_as_rect(s, f32(w), f32(h)); ok {
		if !s.has_extent {
			// The whole target, in drawing coordinates.
			r.x, r.y = f32(c.current_render_origin.x), f32(c.current_render_origin.y)
		}
		return r
	}
	return nil
}

// Overwrites a rectangle of the current target with `color`, ignoring the
// transform and composite state but honouring an axis-aligned scissor.
@(private)
rec_clear_rect :: proc(c: ^Canvas, x, y, width, height: u32, color: Color) {
	append(
		&c.commands,
		Command {
			type = Cmd_Clear_Rect{x, y, width, height, color},
			composite_operation = composite_state_from_op(.Copy),
			scissor_rect = current_scissor_rect(c),
		},
	)
}

// ---- images -------------------------------------------------------------------

// An image of `width x height` texels of `format`, its contents undefined
// until written. Its backing is made when the frame naming it is applied
// (renderer_apply); a failure there leaves the id unbacked, reported by
// the render.
create_image_empty :: proc(c: ^Canvas, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> (Image_Id, Error) {
	return image_table_alloc(&c.images, {flags, width, height, format}), nil
}

// A keyed image: the renderer backs `key` once for every canvas that names
// it, from `src` (whichever canvas's frame applies first). `stable`:
// `src.data` stays valid and unchanged until every frame naming the key has
// rendered, so it is borrowed, not copied (unless the image builds mips or
// its rows have a stride). The renderer frees the backing on
// renderer_release; delete_image drops only this canvas's id for it, and
// realloc_image on it is .Unsupported_Operation (a new size or format is a
// new key).
create_image_shared :: proc(c: ^Canvas, src: Image_Source, key: u64, stable := false, flags: Image_Flags = {}) -> (Image_Id, Error) {
	return image_table_keyed(&c.images, {flags, src.width, src.height, src.format}, src, key, stable)
}

// An empty keyed image (create_image_shared without a source): state
// canvases share and the render writes, such as a feedback buffer or a
// caller's texture (vgg.borrow_texture binds one under its key).
create_image_shared_empty :: proc(c: ^Canvas, key: u64, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> (Image_Id, Error) {
	return image_table_keyed(&c.images, {flags, width, height, format}, nil, key, false)
}

create_image :: proc(c: ^Canvas, src: Image_Source, flags: Image_Flags = {}) -> (id: Image_Id, err: Error) {
	id = create_image_empty(c, src.width, src.height, src.format, flags) or_return
	if update_err := image_table_update(&c.images, id, src, 0, 0); update_err != nil {
		image_table_remove(&c.images, id)
		return {}, update_err
	}
	return id, nil
}

// Writes `src` into image `id` at (x, y) when the frame is applied; the
// pixels are copied now. A renderer's thread may write at once instead
// (renderer_update_image).
update_image :: proc(c: ^Canvas, id: Image_Id, src: Image_Source, x, y: u32) -> Error {
	return image_table_update(&c.images, id, src, x, y)
}

delete_image :: proc(c: ^Canvas, id: Image_Id) {
	image_table_remove(&c.images, id)
	paint_rows_stale(c)
}

image_info :: proc "contextless" (id: Image_Id) -> (Image_Info, bool) {
	if !image_id_valid(id) {
		return {}, false
	}
	return id.info, true
}

realloc_image :: proc(c: ^Canvas, id: Image_Id, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> Error {
	// An image paint's row bakes in its flags and format.
	paint_rows_stale(c)
	return image_table_realloc(&c.images, id, {flags, width, height, format})
}

// Writes `filter(source)` into `target` when the frame is flushed. Both
// images must have the same size and format. Transforms, scissor and the
// current render target do not apply.
@(private)
rec_filter_image :: proc(c: ^Canvas, target: Image_Id, filter: Image_Filter, source: Image_Id) {
	append(&c.filters, filter)
	append(&c.commands, Command{type = Cmd_Filter_Image{target, u32(len(c.filters) - 1)}, image = source})
}

// ---- paths ----------------------------------------------------------------------

// Whether drawing coordinates (x, y) are inside `p` (under the current
// transform) by `rule`: the winding of the point about the path's exact
// curves.
contains_point :: proc(c: ^Canvas, p: ^Path, x, y: f32, rule: Fill_Rule) -> bool {
	h := &c.scratch.hit
	path_reset(h)
	path_append(h, p, state(c).transform)
	w, _ := cv.contours_winding(h, 0, len(h.contours), {f64(x), f64(y)})
	return cv.fill_inside(w, rule)
}

// Bounds of the path under the current transform.
path_bounds :: proc(c: ^Canvas, p: ^Path) -> Bounds {
	return path_contours_bounds(p, 0, len(p.contours), state(c).transform)
}

@(private)
outside_target :: proc(c: ^Canvas, b: Bounds) -> bool {
	w, h := render_target_size(c)
	x, y := f32(c.current_render_origin.x), f32(c.current_render_origin.y)
	return b.maxx < x || b.minx > x + f32(w) || b.maxy < y || b.miny > y + f32(h)
}

// Fills `p` (non-zero, under the current transform and state) with a
// prepared paint row, anti-aliased or not: the layer stack's and the
// filters' own draws (an image laid over a rectangle, a flood).
@(private)
fill_path_row :: proc(c: ^Canvas, p: ^Path, anti_alias: bool, row: Paint_Row) {
	t := state(c).transform
	b := &c.scratch.builder
	shape_builder_reset(b)
	b.tol = 1.0 / 256
	shape_add_path(b, p, t)
	inst, ok := built_instance(c, paint_instance({anti_alias = anti_alias}, t))
	if !ok {
		return
	}
	inst.paint = row.row
	push_shape(c, paint_command(c, row), inst)
}

// Strokes `p` (under the current transform and state) with a prepared
// paint row: the stroke's outline filled by coverage, each pixel once.
@(private)
stroke_path_row :: proc(c: ^Canvas, p: ^Path, stroke: Stroke_Settings, row: Paint_Row) {
	t := state(c).transform
	if !stroke_build(c, p, stroke, t) {
		return
	}
	inst, ok := built_instance(c, paint_instance({anti_alias = true}, t))
	if !ok {
		return
	}
	inst.paint = row.row
	push_shape(c, paint_command(c, row), inst)
}

// The row of image `id` spanning `size` from `at` (under the current
// transform), its tint white at `alpha`, read as the recorder reads images
// now.
@(private)
image_row :: proc(
	c: ^Canvas,
	id: Image_Id,
	at, size: Vec2,
	alpha: f32 = 1,
	sampling := Image_Sampling.Linear,
	repeat := Image_Repeat{},
	flip_y := false,
) -> Paint_Row {
	p := params_image(id, at, size, 0, {1, 1, 1, alpha}, state(c).transform, sampling = sampling, flip_y = flip_y)
	params_image_read(c, &p)
	return {add_paint(c, p), id, true, sampling, repeat}
}

// The row of one colour.
@(private)
color_row :: proc(c: ^Canvas, color: Color) -> Paint_Row {
	return {row = add_paint(c, params_color(color)), made = true}
}

// The canvas's builder's curves as pieces of the frame's words, in an
// instance like `inst` (its rule, edge and widening): none when they are
// empty or lie outside the target.
@(private)
built_instance :: proc(c: ^Canvas, inst: Shape_Instance) -> (Shape_Instance, bool) {
	start := len(c.shape_words)
	// The pieces alone, on every backend: each builds what it reads from
	// them (the GPU's and the software shader's grids, cv.grid_append).
	origin, extent, ok := cv.pieces_append(&c.scratch.builder, &c.shape_words)
	if !ok {
		return {}, false
	}
	words := c.shape_words[start:]
	inst := inst
	inst.words = {u32(start), u32(len(words))}
	inst.transform = {extent, 0, 0, extent, origin.x, origin.y}
	if outside_target(c, device_bounds(words_bounds(words), inst.transform, 1 + inst.widen)) {
		resize(&c.shape_words, start)
		return {}, false
	}
	return inst, true
}

// An instance filling with `paint` drawn under `t` (path units to drawing
// coordinates): the paint's fill rule, anti-aliasing and feather.
@(private)
paint_instance :: proc "contextless" (paint: Paint, t: Transform2D) -> Shape_Instance {
	inst := Shape_Instance {
		rule = paint.fill_rule,
		edge = .Aliased if !paint.anti_alias else (.Smooth if paint.feather > 0 else .Exact),
	}
	if paint.feather > 0 {
		// femtovg's fringe for the feather, as the footprint's growth.
		scale := math.sqrt(abs(t[0] * t[3] - t[1] * t[2]))
		inst.widen = 1.5 * paint.feather * scale * math.SQRT_TWO * math.sqrt(f32(math.PI))
	}
	return inst
}

// A paint's row in the frame, kept by a caller that draws many shapes in
// a few paints (a map's or a document's appearances) beside each paint,
// zero to start: fill_shape, fill_shapes, hairline_shape and
// hairline_shapes given it add the paint's row once and reuse it, fills
// and hairlines alike, until what the row bakes in changes: the
// transform, scissor, alpha or blend (save and restore included), the
// render target or the frame. A slot serves one paint on one canvas;
// clear it when its paint changes.
Paint_Slot :: struct {
	canvas: ^Canvas,
	gen:    u64,
	row:    u32,
}

// A paint's row in the frame and the image or gradient ramp it samples
// (Command.image), made by rec_paint_row and named by every draw of the
// paint, whatever state each is drawn under (its Draw_State).
Paint_Row :: struct {
	row:      u32,
	image:    Image_Id,
	made:     bool,
	sampling: Image_Sampling,
	repeat:   Image_Repeat,
}

// Markers `radius` pixels (half a square's side, a circle's radius) at each
// of `points` (current units), whatever the transform scales or turns: an
// editor's anchors and handles. Filled with `fill` and outlined `outline`
// pixels wide on their edge with `stroke` (either nil for none), every
// outline over every fill. One batch: the markers are a group, so a pixel
// takes the fills' union and the outlines' once each, the outlines' over
// the fills', and stops once nothing more could change it; each marker
// costs its pixels' closed-form coverage (cv.marker) where a shape costs
// its curves. A fill and a stroke both drawing images take two batches (a
// draw binds one image).
@(private)
rec_draw_markers :: proc(c: ^Canvas, kind: Marker_Kind, radius, outline: f32, fill, stroke: Maybe(Paint_Row), points: []Vec2) {
	fr, filled := fill.?
	sr, stroked := stroke.?
	stroked &&= outline > 0
	if kind == .None || !(radius > 0) || !(filled || stroked) {
		return
	}
	// A draw binds one image (an image paint's, a gradient's ramp): a fill
	// and a stroke drawing two take two batches.
	if filled && stroked && image_id_valid(fr.image) && image_id_valid(sr.image) {
		rec_draw_markers(c, kind, radius, outline, fr, nil, points)
		rec_draw_markers(c, kind, radius, outline, nil, sr, points)
		return
	}
	cmd: Command
	row, tint := max(u32), max(u32)
	t := state(c).transform
	// The target, grown by what a marker's coverage reaches past its center.
	w, h := render_target_size(c)
	reach := radius + 1 + (0.5 * outline if stroked else 0)
	x0, y0 := f32(c.current_render_origin.x) - reach, f32(c.current_render_origin.y) - reach
	x1, y1 := x0 + f32(w) + 2 * reach, y0 + f32(h) + 2 * reach
	start := len(c.shapes)
	for q in points {
		at := transform_point(t, q.x, q.y)
		if at.x < x0 || at.x > x1 || at.y < y0 || at.y > y1 {
			continue
		}
		if row == max(u32) {
			// The fill's row on each marker, the stroke's the group's tint;
			// the command binds the image one of them draws.
			if filled {
				cmd, row = paint_command(c, fr), fr.row
			}
			if stroked {
				scmd := paint_command(c, sr)
				tint = sr.row
				if !filled || image_id_valid(sr.image) {
					cmd = scmd
				}
			}
			row = row if filled else tint
			tint = tint if stroked else row
		}
		append(&c.shapes, Shape_Instance{transform = {radius, 0, 0, radius, at.x, at.y}, paint = row, marker = kind, marker_fill = filled,
			hairline = outline if stroked else 0})
	}
	if n := len(c.shapes) - start; n > 0 {
		push_instances(c, cmd, n, tint + 1)
	}
}

// An image paint read as the recorder reads images now: covering only
// where it isn't transparent (a bounded composite), or as luminance (a
// mask's read).
@(private)
params_image_read :: proc "contextless" (c: ^Canvas, p: ^Params) {
	if c.image_bounded && p.shader_type == .Fill_Image {
		p.shader_type = .Fill_Image_Bounded
	}
	if l, read := c.image_luminance.?; read && p.shader_type == .Fill_Image {
		p.shader_type = .Fill_Image_Luminance
		p.tex_type = 1 if l == .Pdf else 0
	}
}

// The ramp image a gradient's colours sample (more than two stops), or
// none.
@(private)
gradient_ramp :: proc(c: ^Canvas, colors: Gradient_Colors) -> Image_Id {
	if ms, ok := colors.(Multi_Stop_Gradient); ok {
		if id, err := gradient_store_lookup_or_add(&c.gradients, ms, c); err == nil {
			return id
		}
	}
	return {}
}

// Whether every colour of a gradient is opaque.
@(private)
gradient_opaque :: proc "contextless" (gc: Gradient_Colors) -> bool {
	switch g in gc {
	case Two_Stop_Gradient:
		return g.start_color.a >= 1 && g.end_color.a >= 1
	case Multi_Stop_Gradient:
		if g.tint < 1 {
			return false
		}
		for s in g.stops {
			if s.color.a < 1 {
				return false
			}
		}
		return true
	}
	return false
}

// The command a draw of paint row `p` takes under the current state: its
// blend and axis-aligned scissor, and the paint's image and sampling.
@(private)
paint_command :: proc(c: ^Canvas, p: Paint_Row) -> Command {
	draw_state_row(c)
	return {
		composite_operation = state(c).composite_operation,
		scissor_rect        = c.state_rect,
		image               = p.image,
		image_sampling      = p.sampling,
		image_repeat        = p.repeat,
	}
}

// The current state's row of the frame's draw states: its scissor, clip
// and global alpha, the last row again when that is the same.
@(private)
draw_state_row :: proc(c: ^Canvas) -> u32 {
	return draw_state_row_at(c, state(c).alpha)
}

// The state row of the current scissor and clip at opacity `alpha`: a
// Scene draw's, whose opacity is its look's, not the canvas's.
@(private)
draw_state_row_at :: proc(c: ^Canvas, alpha: f32) -> u32 {
	if c.state_gen == c.paint_gen && c.state_alpha == alpha && int(c.state_row) < len(c.draw_states) {
		return c.state_row
	}
	c.state_gen, c.state_alpha = c.paint_gen, alpha
	c.state_row, c.state_rect = draw_state_make(c, alpha)
	return c.state_row
}

@(private)
draw_state_make :: proc(c: ^Canvas, alpha: f32) -> (row: u32, rect: Maybe(Rect)) {
	sc, clip, exact := clip_scissor(c)
	rect = scissor_rect_of(c, sc)
	d := NO_DRAW_STATE
	d.clip, d.opacity = clip, alpha
	if sc.has_extent && sc.extent[0] >= -0.5 && sc.extent[1] >= -0.5 {
		m := sc.transform
		d.scissor_mat = transform_to_mat3x4(transform_inverse(m))
		d.scissor_ext = sc.extent
		d.scissor_scale = {math.hypot(m[0], m[2]) / c.fringe_width, math.hypot(m[1], m[3]) / c.fringe_width}
		if exact {
			d.scissor_scale = {1, 1}
		}
	}
	n := len(c.draw_states)
	if c.draw_states[n - 1] == d {
		return u32(n - 1), rect
	}
	append(&c.draw_states, d)
	return u32(n), rect
}

// The bounds shape words' header holds, in shape units (Shape.bounds).
@(private)
words_bounds :: proc "contextless" (words: []u32) -> Bounds {
	x0, y0, x1, y1 := cv.bounds(words)
	return {x0, y0, x1, y1}
}

// Device bounds of `sb` (shape units) under `t`, grown by `grow` pixels:
// the box's centre mapped, plus its half extents through the matrix's
// magnitudes (an affine map's image of a box, exactly).
@(private)
device_bounds :: proc "contextless" (sb: Bounds, t: Transform2D, grow: f32) -> Bounds {
	cx, cy := (sb.minx + sb.maxx) * 0.5, (sb.miny + sb.maxy) * 0.5
	ex, ey := (sb.maxx - sb.minx) * 0.5, (sb.maxy - sb.miny) * 0.5
	x := t[0] * cx + t[2] * cy + t[4]
	y := t[1] * cx + t[3] * cy + t[5]
	hx := abs(t[0]) * ex + abs(t[2]) * ey + grow
	hy := abs(t[1]) * ex + abs(t[3]) * ey + grow
	return {x - hx, y - hy, x + hx, y + hy}
}

// Appends a shape instance, extending the frame's last command when it is
// a shape draw with the same image, blend, scissor, group and clip (a
// command's clip image is one, and its lifetime is by command).
@(private)
push_shape :: proc(c: ^Canvas, base: Command, inst: Shape_Instance, group: u32 = 0) {
	push_shape_in(c, base, inst, draw_state_row(c), group)
}

// `push_shape` under state row `row`.
@(private)
push_shape_in :: proc(c: ^Canvas, base: Command, inst: Shape_Instance, row: u32, group: u32 = 0) {
	inst := inst
	inst.state = row
	clip_use(c, inst)
	append(&c.shapes, inst)
	push_motions(c, 1)
	at := u32(len(c.shapes) - 1)
	if n := len(c.commands); n > 0 {
		last := &c.commands[n - 1]
		if d, ok := &last.type.(Cmd_Draw_Shapes); ok && d.instances.start + d.instances.count == at && d.group == group && last.image.key == base.image.key && last.image_sampling == base.image_sampling && last.image_repeat == base.image_repeat && last.composite_operation == base.composite_operation && last.scissor_rect == base.scissor_rect && c.draw_states[c.shapes[at - 1].state].clip == c.draw_states[inst.state].clip {
			d.instances.count += 1
			return
		}
	}
	cmd := base
	cmd.type = Cmd_Draw_Shapes{{at, 1}, group}
	append(&c.commands, cmd)
}

// Commits the instances appended since `start`, their state rows and
// clips' used areas already set, as push_shape would one by one: their
// motions, and one command, extending the last when it matches (a glyph
// run's instances, pushed at once).
@(private)
commit_instances :: proc(c: ^Canvas, base: Command, start: int, group: u32 = 0) {
	n := len(c.shapes) - start
	if n <= 0 {
		return
	}
	push_motions(c, n)
	at := u32(start)
	if k := len(c.commands); k > 0 {
		last := &c.commands[k - 1]
		if d, ok := &last.type.(Cmd_Draw_Shapes); ok && d.instances.start + d.instances.count == at && d.group == group && last.image.key == base.image.key && last.image_sampling == base.image_sampling && last.image_repeat == base.image_repeat && last.composite_operation == base.composite_operation && last.scissor_rect == base.scissor_rect && c.draw_states[c.shapes[at - 1].state].clip == c.draw_states[c.shapes[at].state].clip {
			d.instances.count += u32(n)
			return
		}
	}
	cmd := base
	cmd.type = Cmd_Draw_Shapes{{at, u32(n)}, group}
	append(&c.commands, cmd)
}

// `push_shape` for the last `n` instances appended at once.
@(private)
push_instances :: proc(c: ^Canvas, base: Command, n: int, group: u32 = 0) {
	row := draw_state_row(c)
	for &inst in c.shapes[len(c.shapes) - n:] {
		inst.state = row
		clip_use(c, inst)
	}
	push_motions(c, n)
	at := u32(len(c.shapes) - n)
	// A group is one call's: never one with the last.
	if k := len(c.commands); k > 0 && group == 0 {
		last := &c.commands[k - 1]
		if d, ok := &last.type.(Cmd_Draw_Shapes); ok && d.instances.start + d.instances.count == at && d.group == group && last.image.key == base.image.key && last.image_sampling == base.image_sampling && last.image_repeat == base.image_repeat && last.composite_operation == base.composite_operation && last.scissor_rect == base.scissor_rect && c.draw_states[c.shapes[at - 1].state].clip == c.draw_states[c.shapes[at].state].clip {
			d.instances.count += u32(n)
			return
		}
	}
	cmd := base
	cmd.type = Cmd_Draw_Shapes{{at, u32(n)}, group}
	append(&c.commands, cmd)
}

// `p`'s stroke outline under `t` into the canvas's builder, false when
// the transform flattens it.
@(private)
stroke_build :: proc(c: ^Canvas, p: ^Path, stroke: Stroke_Settings, t: Transform2D) -> bool {
	scale := transform_average_scale(t)
	if scale <= 0 {
		return false
	}
	b := &c.scratch.builder
	shape_builder_reset(b)
	// Half fill_path's: the outline is within tol of the path's offset and
	// its quadratics within tol of that, so an edge pixel's coverage stays
	// within about one 8-bit level of the stroke's.
	b.tol = 1.0 / 512
	// Zero length: within a hundredth of a pixel.
	if !stroke_add(&c.scratch, p, t, stroke, b.tol / scale, 0.01 / scale, c.limits[.Dash_Segments]) {
		c.limited += {.Dash_Segments}
	}
	return true
}

// Adds a paint row to the frame and returns its index.
@(private)
add_paint :: proc(c: ^Canvas, params: Params) -> u32 {
	append(&c.paints, pack_paint_row(params))
	return u32(len(c.paints) - 1)
}

// A paint row of one premultiplied colour, unscissored: a group's white
// instances or its opacity.
@(private)
solid_paint :: proc(c: ^Canvas, color: [4]f32) -> u32 {
	params := default_params()
	params.shader_type = .Fill_Color
	params.inner_col = color
	params.outer_col = color
	return add_paint(c, params)
}

// ---- marks ----------------------------------------------------------------------

// The lengths of the frame being recorded: what was recorded after a mark
// can be found (layers size themselves from it) or dropped.
@(private)
Recorder_Mark :: struct {
	commands: int,
	paints:   int,
	draw_states: int,
	bytes:    int,
	filters:  int,
	runs:     int,
	shapes:   int,
	words:    int,
	clips:    int,
}

@(private)
rec_mark :: proc "contextless" (c: ^Canvas) -> Recorder_Mark {
	return {len(c.commands), len(c.paints), len(c.draw_states), len(c.bytes), len(c.filters), len(c.runs), len(c.shapes), len(c.shape_words), len(c.clips)}
}

// Drops everything recorded since `m`. The render target must be the one
// that was current at the mark.
@(private)
rec_truncate :: proc(c: ^Canvas, m: Recorder_Mark) {
	// Shrinking keeps the capacity.
	resize(&c.commands, m.commands)
	if m.commands > 0 {
		if d, ok := &c.commands[m.commands - 1].type.(Cmd_Draw_Shapes); ok {
			d.instances.count = min(d.instances.count, u32(max(m.shapes - int(d.instances.start), 0)))
		}
	}
	resize(&c.paints, m.paints)
	resize(&c.draw_states, max(m.draw_states, 1))
	paint_rows_stale(c)
	resize(&c.bytes, m.bytes)
	resize(&c.filters, m.filters)
	resize(&c.runs, m.runs)
	resize(&c.shapes, m.shapes)
	resize(&c.shape_words, m.words)
	resize(&c.clips, m.clips)
	for &s in c.states {
		if int(s.clip) > m.clips {
			// A clip dropped with what was drawn under it: none of it stays.
			s.clip = 0
		}
	}
	if c.motion_blur {
		resize(&c.motions, m.shapes)
	}
}

// ---- frames ---------------------------------------------------------------------

// A canvas's frame, as a renderer draws it (renderer_render): the tables a
// backend reads, and the image and program work logged since the last
// frame, which the renderer applies first. Flat arrays, reused frame after
// frame: canvas_take swaps a canvas's into one, so both keep their
// capacity.
Frame :: struct {
	width:       u32,
	height:      u32,
	dpi:         f32,
	paints:      [dynamic][5][4]f32,
	draw_states: [dynamic]Draw_State,
	commands:    [dynamic]Command,
	bytes:       [dynamic]u8,
	filters:     [dynamic]Image_Filter,
	runs:        [dynamic]Program_Run,
	shapes:      [dynamic]Shape_Instance,
	shape_words: [dynamic]u32,
	motion:      bool,
	motions:     [dynamic]Shape_Motion,
	image_ops    : [dynamic]Image_Op,
	pixels       : [dynamic]u8,
	frame_images : [dynamic]Frame_Image_Desc,
	frame_pixels : [dynamic]u8,
	program_ops  : [dynamic]Program_Op,
	// The code program_ops carry (Program_Op's ranges).
	program_bytes: [dynamic]u8,
}

frame_destroy :: proc(f: ^Frame) {
	delete(f.paints)
	delete(f.draw_states)
	delete(f.commands)
	delete(f.bytes)
	delete(f.filters)
	delete(f.runs)
	delete(f.shapes)
	delete(f.shape_words)
	delete(f.motions)
	delete(f.image_ops)
	delete(f.pixels)
	delete(f.frame_images)
	delete(f.frame_pixels)
	delete(f.program_ops)
	delete(f.program_bytes)
	f^ = {}
}

// What a backend reads of frame `f`, `programs` its runs' backend programs.
@(private)
frame_backend_view :: proc "contextless" (f: ^Frame, programs: []Backend_Program) -> Backend_Frame {
	return {paints = f.paints[:], draw_states = f.draw_states[:], commands = f.commands[:], bytes = f.bytes[:], filters = f.filters[:], runs = f.runs[:], programs = programs, shapes = f.shapes[:], shape_words = f.shape_words[:], motion = f.motion, motions = f.motions[:], frame_images = f.frame_images[:], frame_pixels = f.frame_pixels[:]}
}

@(private)
frame_end :: proc(c: ^Canvas) {
	gradient_store_end_frame(&c.gradients)
	paint_rows_stale(c)
	// The backend starts every frame on the screen; keep the canvas in sync.
	c.current_render_target = nil
	c.current_render_origin = {}
	c.current_render_velocity = c.motion_blur
	// Motion is a frame's: the next one starts still.
	c.nearness = 1
	for &s in c.states {
		s.motion = {nearness = 1}
	}
}

// The canvas's frame as it stands, its arrays lent (renderer_flush): the
// frame's own fields alias the canvas's until canvas_lent_done, which
// clears them. Nothing may draw on the canvas in between.
@(private)
canvas_lend :: proc(c: ^Canvas) -> Frame {
	canvas_prepare(c)
	clip_seal(c)
	return {
		width = c.width, height = c.height, dpi = c.device_px_ratio,
		paints = c.paints, draw_states = c.draw_states, commands = c.commands, bytes = c.bytes,
		filters = c.filters, runs = c.runs, shapes = c.shapes, shape_words = c.shape_words,
		motion = c.motion_blur, motions = c.motions,
		image_ops = c.images.ops, pixels = c.images.pixels,
		frame_images = c.frame_images, frame_pixels = c.frame_pixels,
		program_ops = c.program_ops, program_bytes = c.program_bytes,
	}
}

// After a lent frame rendered: the canvas's arrays cleared for the next.
@(private)
canvas_lent_done :: proc(c: ^Canvas) {
	carried := clip_carry(c)
	clear(&c.commands)
	clear(&c.bytes)
	clear(&c.filters)
	clear(&c.runs)
	clear(&c.paints)
	clear(&c.draw_states)
	append(&c.draw_states, NO_DRAW_STATE)
	clear(&c.shapes)
	clear(&c.shape_words)
	append(&c.shape_words, ..carried)
	path_reset(&c.clip_contours)
	clear(&c.motions)
	clear(&c.images.ops)
	clear(&c.images.pixels)
	clear(&c.frame_images)
	clear(&c.frame_pixels)
	clear(&c.program_ops)
	clear(&c.program_bytes)
	frame_end(c)
	canvas_frame_done(c)
}

// Ends the canvas's frame, moving it into `out` for a renderer to draw
// (renderer_render), on whatever thread owns the renderer. The arrays
// swap, so both keep their capacity.
canvas_take :: proc(c: ^Canvas, out: ^Frame) {
	canvas_prepare(c)
	out.width, out.height, out.dpi = c.width, c.height, c.device_px_ratio
	// A frame's arrays not yet made take the canvas's allocator, so the
	// canvas never draws into memory of whatever allocator its first frame
	// happened to run under.
	swap_clear :: proc(a, b: ^[dynamic]$T) {
		if b.allocator.procedure == nil {
			b.allocator = a.allocator
		}
		a^, b^ = b^, a^
		clear(a)
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	clip_seal(c)
	carried := clip_carry(c)
	swap_clear(&c.paints, &out.paints)
	swap_clear(&c.draw_states, &out.draw_states)
	append(&c.draw_states, NO_DRAW_STATE)
	swap_clear(&c.commands, &out.commands)
	swap_clear(&c.bytes, &out.bytes)
	swap_clear(&c.filters, &out.filters)
	swap_clear(&c.runs, &out.runs)
	swap_clear(&c.shapes, &out.shapes)
	swap_clear(&c.shape_words, &out.shape_words)
	append(&c.shape_words, ..carried)
	path_reset(&c.clip_contours)
	swap_clear(&c.motions, &out.motions)
	out.motion = c.motion_blur
	frame_end(c)
	swap_clear(&c.images.ops, &out.image_ops)
	swap_clear(&c.images.pixels, &out.pixels)
	swap_clear(&c.frame_images, &out.frame_images)
	swap_clear(&c.frame_pixels, &out.frame_pixels)
	swap_clear(&c.program_ops, &out.program_ops)
	swap_clear(&c.program_bytes, &out.program_bytes)
	canvas_frame_done(c)
}

// ---- shader parameters ------------------------------------------------------------

@(private)
params_color :: proc "contextless" (color: Color) -> Params {
	p := default_params()
	pm := color_to_array(premultiplied(color))
	p.inner_col = pm
	p.outer_col = pm
	p.shader_type = .Fill_Color
	p.paint_mat = TRANSFORM_IDENTITY
	return p
}

// An image spanning `size` with its top-left at `at`, turned by `angle`
// about it, tinted (straight alpha), under `global`. When `supersample` is
// true (supersampled pattern tiles only), minified axes select `Fill_Image_Pattern`
// with up to 4x4 sub-pixel taps over the pixel footprint.
@(private)
params_image :: proc(
	id: Image_Id,
	at, size: Vec2,
	angle: f32,
	tint: Color,
	global: Transform2D,
	supersample := false,
	sampling := Image_Sampling.Linear,
	flip_y := false,
) -> Params {
	p := default_params()
	info, ok := image_info(id)
	if !ok {
		return p
	}
	p.extent = size
	pm := color_to_array(premultiplied(tint))
	p.inner_col = pm
	p.outer_col = pm
	t := transform_rotation(angle)
	t[4] += at.x
	t[5] += at.y
	t = transform_multiply(t, global)
	inv: Transform2D
	if flip_y {
		m := transform_multiply(transform_translation(0, size.y * 0.5), t)
		m = transform_multiply(transform_scaling(1, -1), m)
		m = transform_multiply(transform_translation(0, -size.y * 0.5), m)
		inv = transform_inverse(m)
	} else {
		inv = transform_inverse(t)
	}
	p.shader_type = .Fill_Image
	p.tex_type = u8(tex_type_for(info))
	p.nearest = sampling == .Nearest
	// Level 0's texels a pixel's step moves by, along x and along y.
	sx, sy := f32(info.width) / size.x, f32(info.height) / size.y
	step := max(inv[0] * inv[0] * sx * sx + inv[1] * inv[1] * sy * sy, inv[2] * inv[2] * sx * sx + inv[3] * inv[3] * sy * sy)
	p.image_lod = 0.5 * math.log2(step) if step > 1 else 0
	if supersample && sampling != .Nearest && .Generate_Mipmaps not_in info.flags {
		tx_dx := inv[0] * sx if info.width > 1 else 0
		ty_dx := inv[1] * sy if info.height > 1 else 0
		tx_dy := inv[2] * sx if info.width > 1 else 0
		ty_dy := inv[3] * sy if info.height > 1 else 0
		sx_taps := u8(clamp(int(math.round(math.hypot(tx_dx, ty_dx))), 1, 4))
		sy_taps := u8(clamp(int(math.round(math.hypot(tx_dy, ty_dy))), 1, 4))
		if sx_taps > 1 || sy_taps > 1 {
			p.shader_type = .Fill_Image_Pattern
			p.samples_x, p.samples_y = sx_taps - 1, sy_taps - 1
		}
	}
	p.paint_mat = inv
	return p
}

// t = 0 at `start` and 1 at `end`, along the line between them: (q -
// start) . dir / d in paint units q. A gradient shorter than 1e-4 units
// steps across its start along y, its step at least 1e-6 units, so that no
// division is by 0.
@(private)
params_linear :: proc "contextless" (start, end: Vec2, colors: Gradient_Colors, global: Transform2D) -> Params {
	p := default_params()
	dx := end.x - start.x
	dy := end.y - start.y
	d := linalg.length(end - start)
	if d > 0.0001 {
		dx /= d
		dy /= d
	} else {
		dx, dy = 0, 1
	}
	step := max(d, 1e-6)
	to_t := Transform2D{dx / step, 0, dy / step, 0, 0.5 - (dx * start.x + dy * start.y + d * 0.5) / step, 0}
	p.paint_mat = transform_multiply(transform_inverse(global), to_t)
	apply_gradient_colors(&p, colors, false)
	return p
}

// About `center`: a two-point gradient when `focal` is off it or the inner
// radius passes the outer, else t = (|q| - in) / (out - in), the width at
// least 1e-6 units.
@(private)
params_radial :: proc "contextless" (center: Vec2, in_radius, out_radius: f32, focal: Vec2, colors: Gradient_Colors, global: Transform2D) -> Params {
	p := default_params()
	p.paint_mat = transform_inverse(transform_multiply(transform_translation(center.x, center.y), global))
	if focal != {} || in_radius > out_radius {
		p.focal = true
		p.radii = {out_radius, in_radius}
		p.focal_at = focal
	} else {
		width := max(out_radius - in_radius, 1e-6)
		p.radial = true
		p.radii = {(in_radius + out_radius) * 0.5 - width * 0.5, width}
	}
	apply_gradient_colors(&p, colors, false)
	return p
}

@(private)
params_conic :: proc "contextless" (center: Vec2, colors: Gradient_Colors, global: Transform2D) -> Params {
	p := default_params()
	p.paint_mat = transform_inverse(transform_multiply(transform_translation(center.x, center.y), global))
	apply_gradient_colors(&p, colors, true)
	return p
}

// How the shader converts a texel: 0 = premultiplied RGBA, 1 = straight
// RGBA, 2 = single channel replicated to all four.
tex_type_for :: proc "contextless" (info: Image_Info) -> f32 {
	switch info.format {
	case .RGBA8:
		return 0 if .Premultiplied in info.flags else 1
	case .Gray8, .Gray16:
		return 2
	case .RGBA16F:
		return 0
	}
	return 0
}

@(private)
apply_gradient_colors :: proc "contextless" (p: ^Params, gc: Gradient_Colors, conic: bool) {
	switch g in gc {
	case Two_Stop_Gradient:
		p.inner_col = color_to_array(premultiplied(g.start_color))
		p.outer_col = color_to_array(premultiplied(g.end_color))
		p.shader_type = .Fill_Gradient_Conic if conic else .Fill_Gradient
	case Multi_Stop_Gradient:
		// The ramp holds the stops alone (one per stop list, however the
		// paint fades); the alpha multiplies it here.
		p.inner_col = {g.tint, g.tint, g.tint, g.tint}
		p.outer_col = p.inner_col
		p.shader_type = .Fill_Image_Gradient_Conic if conic else .Fill_Image_Gradient
	}
}
