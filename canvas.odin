package ovg

import "base:runtime"
import "core:math"
import "core:mem"
import "core:sync"

import cv "deps:ocurves"

// The 2D drawing context callers draw on. It records onto its Recorder
// (docs/scene.md, step 2: it becomes a builder of Scenes); a ^Canvas
// passes wherever a ^Recorder is taken.
Canvas :: struct {
	using rec: Recorder,
	// The frame's Scene as it is built (builder.odin).
	build:     Builder,
}

// What a canvas records for a frame: commands, paint rows, shape words,
// clips, and the state they are recorded under, which `flush` hands to the
// backend. Port of femtovg's `Canvas`.
Recorder :: struct {
	allocator:             mem.Allocator,
	backend:               Backend,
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
	// The glyphs a text draw call built into `shape_words`, for a font that
	// keeps no shapes (frame_glyph); each call clears it.
	frame_glyphs:          [dynamic]Frame_Glyph,
	images:                Image_Store,
	programs:              Slot_Map(Backend_Program),
	gradients:             Gradient_Store,
	fringe_width:          f32,
	device_px_ratio:       f32,
	// Bounds on per-draw work (limits.odin); canvas_init sets
	// DEFAULT_LIMITS. Dashes use Dash_Segments.
	limits:                Limits,
	// The limits reached since init (clear it to watch again).
	limited:               bit_set[Limit],
	// Programs registered on a recording canvas, for the player to create.
	program_ops:           [dynamic]Program_Op,
	// Clips by path (clip.odin): the frame's clips, clip_seal's command
	// scratch, and the clip images kept from frame to frame.
	clips:                 [dynamic]Clip_Record,
	clip_contours:         Path,
	clip_body:             [dynamic]Command,
	clip_pool:             [dynamic]Clip_Image,
	clip_frame:            u32,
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

canvas_init :: proc(c: ^Canvas, backend: Backend, allocator := context.allocator) {
	c.build = {}
	c.rec = {
		allocator       = allocator,
		backend         = backend,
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
		frame_glyphs    = make([dynamic]Frame_Glyph, allocator),
		clips           = make([dynamic]Clip_Record, allocator),
		clip_body       = make([dynamic]Command, allocator),
		clip_pool       = make([dynamic]Clip_Image, allocator),
		limits          = DEFAULT_LIMITS,
		fringe_width    = 1,
		device_px_ratio = 1,
		nearness        = 1,
		paint_gen       = (sync.atomic_add(&paint_epochs, 1) + 1) << 40,
	}
	shape_scratch_init(&c.scratch, allocator)
	path_init(&c.clip_contours, allocator)
	image_store_init(&c.images, backend, allocator)
	gradient_store_init(&c.gradients, allocator)
	slot_map_init(&c.programs, allocator)
	append(&c.states, default_state())
	append(&c.draw_states, NO_DRAW_STATE)
	builder_init(&c.build, allocator)
}

// A canvas that records frames for another thread to play (`canvas_take`,
// `Player`): drawing works as on any canvas, but nothing reaches a backend,
// so it can run on any thread. Images and programs get their ids here and
// are made by the player. Drawing is identical to a canvas on the player's
// backend.
canvas_init_recording :: proc(c: ^Canvas, allocator := context.allocator) {
	canvas_init(c, {set_size = proc(data: rawptr, width, height: u32, dpi: f32) {}}, allocator)
	c.images.recording = true
	c.program_ops = make([dynamic]Program_Op, allocator)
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
	delete(c.frame_glyphs)
	delete(c.clips)
	path_destroy(&c.clip_contours)
	delete(c.clip_body)
	delete(c.clip_pool)
	shape_scratch_destroy(&c.scratch)
	programs_destroy(c)
	image_store_destroy(&c.images)
	gradient_store_destroy(&c.gradients)
	delete(c.program_ops)
	c^ = {}
}

// ---- state ------------------------------------------------------------------

state :: #force_inline proc "contextless" (c: ^Recorder) -> ^State {
	return &c.states[len(c.states) - 1]
}

save :: proc(c: ^Recorder) {
	s := state(c)^
	c.serial += 1
	s.serial = c.serial
	append(&c.states, s)
}

restore :: proc(c: ^Recorder) {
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
reset :: proc "contextless" (c: ^Recorder) {
	state(c)^ = default_state()
	paint_rows_stale(c)
}

@(private = "file")
paint_epochs: u64

// The paint rows slots hold stop serving: what they bake in changed.
@(private)
paint_rows_stale :: #force_inline proc "contextless" (c: ^Recorder) {
	c.paint_gen += 1
}

// Sets the screen size in device pixels and starts a frame on the screen.
set_size :: proc(c: ^Recorder, width, height: u32, dpi: f32 = 1) {
	c.width = width
	c.height = height
	c.fringe_width = 1.0 / dpi
	c.device_px_ratio = dpi
	paint_rows_stale(c)
	c.backend.set_size(c.backend.data, width, height, dpi)
	c.current_render_target = nil
	c.current_render_origin = {}
	c.current_render_velocity = c.motion_blur
	append(&c.commands, Command{type = Cmd_Set_Render_Target{velocity = c.motion_blur}})
}

render_target_size :: proc(c: ^Recorder) -> (w, h: u32) {
	switch id in c.current_render_target {
	case Image_Id:
		if info, ok := image_store_info(&c.images, id); ok {
			return info.width, info.height
		}
		return 0, 0
	}
	return c.width, c.height
}

set_global_alpha :: proc "contextless" (c: ^Recorder, alpha: f32) {
	state(c).alpha = alpha
	paint_rows_stale(c)
}

set_composite_operation :: proc "contextless" (c: ^Recorder, op: Composite_Operation) {
	state(c).composite_operation = composite_state_from_op(op)
	state(c).operation = op
	paint_rows_stale(c)
}

// Directs subsequent drawing to `target` (`nil` = screen), whose top-left
// pixel is at `origin` in drawing coordinates. With motion blur the screen
// keeps the frame's velocity; an image keeps none.
rec_set_render_target :: proc(c: ^Recorder, target: Render_Target, origin := [2]i32{}) {
	render_target_set(c, target, origin, target == nil)
}

// set_render_target, an image keeping a velocity twin with `velocity` (a
// layer's content, whose motion the layer stack composites).
@(private)
render_target_set :: proc(c: ^Recorder, target: Render_Target, origin: [2]i32, velocity: bool) {
	if id, is_image := target.(Image_Id); is_image {
		info, _ := image_store_info(&c.images, id)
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
// (software_backend_velocity, the SDL_GPU backend's velocity textures).
// Switch it between frames.
canvas_motion_blur :: proc(c: ^Recorder, on: bool) {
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
rec_set_motion :: proc "contextless" (c: ^Recorder, opened: Transform2D) {
	c.nearness += 1
	m := opened
	state(c).motion = {{1 - m[0], -m[1], -m[2], 1 - m[3], -m[4], -m[5]}, c.nearness}
}

// The current motion for the last `n` shape instances appended.
@(private)
push_motions :: proc(c: ^Recorder, n: int) {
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

reset_transform :: proc "contextless" (c: ^Recorder) {
	state(c).transform = TRANSFORM_IDENTITY
	paint_rows_stale(c)
}

// Replaces the current transform.
set_transform :: proc "contextless" (c: ^Recorder, t: Transform2D) {
	state(c).transform = t
	paint_rows_stale(c)
}

// Applies `t` before the current transform (femtovg's `set_transform`).
apply_transform :: proc "contextless" (c: ^Recorder, t: Transform2D) {
	transform_premultiply(&state(c).transform, t)
	paint_rows_stale(c)
}

translate :: proc "contextless" (c: ^Recorder, x, y: f32) {
	apply_transform(c, transform_translation(x, y))
}

rotate :: proc "contextless" (c: ^Recorder, angle: f32) {
	apply_transform(c, transform_rotation(angle))
}

scale :: proc "contextless" (c: ^Recorder, x, y: f32) {
	apply_transform(c, transform_scaling(x, y))
}

skew_x :: proc "contextless" (c: ^Recorder, angle: f32) {
	apply_transform(c, transform_skew_x(angle))
}

skew_y :: proc "contextless" (c: ^Recorder, angle: f32) {
	apply_transform(c, transform_skew_y(angle))
}

current_transform :: proc "contextless" (c: ^Recorder) -> Transform2D {
	return state(c).transform
}

// ---- scissor ------------------------------------------------------------------

// Clips drawing to a rectangle in current coordinates.
scissor :: proc "contextless" (c: ^Recorder, x, y, width, height: f32) {
	w, h := max(width, 0), max(height, 0)
	st := state(c)
	st.scissor.transform = transform_multiply(transform_translation(x + w * 0.5, y + h * 0.5), st.transform)
	st.scissor.extent = {w * 0.5, h * 0.5}
	st.scissor.has_extent = true
	paint_rows_stale(c)
}

// Intersects the current scissor with a rectangle. With a rotated transform
// the result is the bounding box of the intersection, as in femtovg.
intersect_scissor :: proc "contextless" (c: ^Recorder, x, y, w, h: f32) {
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

reset_scissor :: proc "contextless" (c: ^Recorder) {
	state(c).scissor = {transform = TRANSFORM_IDENTITY}
	paint_rows_stale(c)
}

@(private)
current_scissor_rect :: proc(c: ^Recorder) -> Maybe(Rect) {
	return scissor_rect_of(c, state(c).scissor)
}

@(private)
scissor_rect_of :: proc(c: ^Recorder, s: Scissor) -> Maybe(Rect) {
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
rec_clear_rect :: proc(c: ^Recorder, x, y, width, height: u32, color: Color) {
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

create_image_empty :: proc(c: ^Recorder, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> (Image_Id, Error) {
	return image_store_alloc(&c.images, {flags, width, height, format})
}

// An image filled with `src` that players of this recording canvas's
// frames share under `key` (one texture for all of them, `Shared_Images`);
// `create_image` on other canvases. `stable`: `src.data` outlives the
// playing of every frame recorded with it, so it is borrowed, not copied.
create_image_shared :: proc(c: ^Recorder, src: Image_Source, key: u64, stable := false, flags: Image_Flags = {}) -> (Image_Id, Error) {
	return image_store_alloc_shared(&c.images, {flags, src.width, src.height, src.format}, src, key, stable)
}

create_image :: proc(c: ^Recorder, src: Image_Source, flags: Image_Flags = {}) -> (id: Image_Id, err: Error) {
	id = create_image_empty(c, src.width, src.height, src.format, flags) or_return
	if update_err := image_store_update(&c.images, id, src, 0, 0); update_err != nil {
		image_store_remove(&c.images, id)
		return {}, update_err
	}
	return id, nil
}

update_image :: proc(c: ^Recorder, id: Image_Id, src: Image_Source, x, y: u32) -> Error {
	return image_store_update(&c.images, id, src, x, y)
}

delete_image :: proc(c: ^Recorder, id: Image_Id) {
	image_store_remove(&c.images, id)
	paint_rows_stale(c)
}

image_info :: proc(c: ^Recorder, id: Image_Id) -> (Image_Info, bool) {
	return image_store_info(&c.images, id)
}

// Copies an image's texels back as stored, tightly packed (RGBA16F: four
// f16 per pixel), as of the last flush. Not on recording canvases.
read_image :: proc(c: ^Recorder, id: Image_Id, allocator := context.allocator) -> ([]u8, Error) {
	entry := image_store_get(&c.images, id)
	if entry == nil || entry.virtual {
		return nil, .Image_Id_Not_Found
	}
	if c.images.recording || c.backend.read_image == nil {
		return nil, .Unsupported_Operation
	}
	return c.backend.read_image(c.backend.data, entry.image, entry.info, allocator)
}

realloc_image :: proc(c: ^Recorder, id: Image_Id, width, height: u32, format: Pixel_Format, flags: Image_Flags = {}) -> Error {
	// An image paint's row bakes in its flags and format.
	paint_rows_stale(c)
	return image_store_realloc(&c.images, id, {flags, width, height, format})
}

// Replaces an existing image's info, for a backend whose image follows
// another texture (vgsdl.image_borrow_texture): paint rows made from it
// stop serving Paint_Slots. False when there is no such image.
image_set_info :: proc(c: ^Recorder, id: Image_Id, info: Image_Info) -> bool {
	entry := image_store_get(&c.images, id)
	if entry == nil {
		return false
	}
	entry.info = info
	paint_rows_stale(c)
	return true
}

// Writes `filter(source)` into `target` when the frame is flushed. Both
// images must have the same size and format. Transforms, scissor and the
// current render target do not apply.
rec_filter_image :: proc(c: ^Recorder, target: Image_Id, filter: Image_Filter, source: Image_Id) {
	append(&c.filters, filter)
	append(&c.commands, Command{type = Cmd_Filter_Image{target, u32(len(c.filters) - 1)}, image = source})
}

// ---- paths ----------------------------------------------------------------------

// Whether drawing coordinates (x, y) are inside `p` (under the current
// transform) by `rule`: the winding of the point about the path's exact
// curves.
contains_point :: proc(c: ^Recorder, p: ^Path, x, y: f32, rule: Fill_Rule) -> bool {
	h := &c.scratch.hit
	path_reset(h)
	path_append(h, p, state(c).transform)
	w, _ := cv.contours_winding(h, 0, len(h.contours), {f64(x), f64(y)})
	return cv.fill_inside(w, rule)
}

// Bounds of the path under the current transform.
path_bounds :: proc(c: ^Recorder, p: ^Path) -> Bounds {
	return path_contours_bounds(p, 0, len(p.contours), state(c).transform)
}

@(private)
outside_target :: proc(c: ^Recorder, b: Bounds) -> bool {
	w, h := render_target_size(c)
	x, y := f32(c.current_render_origin.x), f32(c.current_render_origin.y)
	return b.maxx < x || b.minx > x + f32(w) || b.maxy < y || b.miny > y + f32(h)
}

// Fills `p` by per-pixel coverage: the path becomes a shape for this frame
// (shape.odin), built in drawing coordinates, so its pixels' footprints
// are upright boxes. A feathered paint widens the footprint and eases the
// coverage in (Shape_Edge.Smooth); one without anti-aliasing takes each
// pixel center's winding.
rec_fill_path :: proc(c: ^Recorder, p: ^Path, paint: Paint) {
	t := state(c).transform
	b := &c.scratch.builder
	shape_builder_reset(b)
	// Quadratics within 1/256 px of the cubics: an edge pixel's coverage
	// within one 8-bit level of the path's.
	b.tol = 1.0 / 256
	shape_add_path(b, p, t)
	fill_built(c, paint, t)
}

// Fills the canvas's builder's curves (drawing coordinates) with `paint`,
// as a shape for this frame; `t` is the transform they were made under.
@(private)
fill_built :: proc(c: ^Recorder, paint: Paint, t: Transform2D, row := Paint_Row{}) {
	inst, ok := built_instance(c, paint_instance(paint, t))
	if !ok {
		return
	}
	cmd: Command
	cmd, inst.paint = draw_paint(c, paint, row)
	push_shape(c, cmd, inst)
}

// The canvas's builder's curves as pieces of the frame's words, in an
// instance like `inst` (its rule, edge and widening): none when they are
// empty or lie outside the target.
@(private)
built_instance :: proc(c: ^Recorder, inst: Shape_Instance) -> (Shape_Instance, bool) {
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

// Fills a shape (shape.odin) with `paint` under the current transform, by
// per-pixel coverage: no tessellation, so a shape built once draws at any
// transform for the cost of its bounds. `local` maps the shape's source
// units (its path's, or a glyph's font units, y down) to current units.
// The paint fills as with fill_path (fill rule, anti-aliasing, feather).
// The frame keeps `s`'s address: the shape must stay there, undestroyed,
// until the frame has been rendered. With a `row` made for the paint
// (rec_paint_row) the draw names it rather than making one.
rec_fill_shape :: proc(c: ^Recorder, s: ^Shape, paint: Paint, local := TRANSFORM_IDENTITY, row := Paint_Row{}) {
	r := row
	push_shape_instance(c, s, paint, 0, local, &r)
}

// `fill_shape` at each of `locals`, sharing one paint row: a shape drawn
// many times (an editor's anchors and handles) costs an instance each.
rec_fill_shapes :: proc(c: ^Recorder, s: ^Shape, paint: Paint, locals: []Transform2D, row := Paint_Row{}) {
	r := row
	for local in locals {
		push_shape_instance(c, s, paint, 0, local, &r)
	}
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
	canvas: ^Recorder,
	gen:    u64,
	row:    u32,
}

// A paint's row in the frame and the image or gradient ramp it samples
// (Command.image), made by rec_paint_row and named by every draw of the
// paint, whatever state each is drawn under (its Draw_State).
Paint_Row :: struct {
	row:   u32,
	image: Image_Id,
	made:  bool,
}

// Draws the outline of `s` (built with one: shape_from_path's `outline`)
// as a line `width` pixels wide under the current transform and `local`,
// whatever they scale or turn: a selection's or a handle's hairline, with
// no stroke to build. Contours the path leaves open stay open; ends and
// corners round. A pixel takes its share within width / 2 of the outline
// (cv.hairline); the paint's fill rule, anti-aliasing and feather do not
// apply. As with fill_shape, the frame keeps `s`'s address, and a `row`
// made for the paint is named rather than a new one made.
rec_hairline_shape :: proc(c: ^Recorder, s: ^Shape, paint: Paint, width: f32, local := TRANSFORM_IDENTITY, row := Paint_Row{}) {
	if width > 0 {
		r := row
		push_shape_instance(c, s, paint, width, local, &r)
	}
}

// `hairline_shape` at each of `locals`, sharing one paint row.
rec_hairline_shapes :: proc(c: ^Recorder, s: ^Shape, paint: Paint, width: f32, locals: []Transform2D, row := Paint_Row{}) {
	if width > 0 {
		r := row
		for local in locals {
			push_shape_instance(c, s, paint, width, local, &r)
		}
	}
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
rec_draw_markers :: proc(c: ^Recorder, kind: Marker_Kind, radius, outline: f32, fill, stroke: Maybe(Paint), points: []Vec2, fill_row := Paint_Row{}, stroke_row := Paint_Row{}) {
	fp, filled := fill.?
	sp, stroked := stroke.?
	stroked &&= outline > 0
	if kind == .None || !(radius > 0) || !(filled || stroked) {
		return
	}
	image :: proc(p: Paint) -> bool {
		if _, ok := p.flavor.(Paint_Image); ok {
			return true
		}
		fl := p.flavor
		if gc := flavor_gradient_colors(&fl); gc != nil {
			_, ok := gc.(Multi_Stop_Gradient)
			return ok
		}
		return false
	}
	if filled && stroked && image(fp) && image(sp) {
		rec_draw_markers(c, kind, radius, outline, fill, nil, points, fill_row)
		rec_draw_markers(c, kind, radius, outline, nil, stroke, points, {}, stroke_row)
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
				cmd, row = draw_paint(c, fp, fill_row)
			}
			if stroked {
				scmd: Command
				scmd, tint = draw_paint(c, sp, stroke_row)
				if !filled || image(sp) {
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

// `draw_markers` in one paint: filled, or with `outline` > 0 outlined that
// many pixels wide.
rec_fill_markers :: proc(c: ^Recorder, kind: Marker_Kind, radius, outline: f32, paint: Paint, points: []Vec2) {
	if outline > 0 {
		rec_draw_markers(c, kind, radius, outline, nil, paint, points)
	} else {
		rec_draw_markers(c, kind, radius, 0, paint, nil, points)
	}
}

// One instance of `s` at `local` (under the current transform), a fill or
// a hairline `hairline` pixels wide, unless it lies outside the target;
// the paint's row is `row`'s, made now when it has none (and kept there).
@(private)
push_shape_instance :: #force_inline proc(c: ^Recorder, s: ^Shape, paint: Paint, hairline: f32, local: Transform2D, row: ^Paint_Row) {
	to := transform_multiply(local, state(c).transform)
	inst := Shape_Instance{hairline = hairline} if hairline > 0 else paint_instance(paint, to)
	inst.transform = transform_multiply(shape_local(s), to)
	if outside_target(c, device_bounds(s.bounds, inst.transform, instance_reach(inst))) {
		return
	}
	inst.shape = s
	if !row.made {
		row^ = rec_paint_row(c, paint, state(c).transform)
	}
	inst.paint = row.row
	push_shape(c, paint_command(c, row^), inst)
}


// Whether shapes filled with `paint` under the current state can overlap
// without showing it: opaque colours blended source-over with no global
// alpha. Otherwise a run fills as one (a group, `Cmd_Draw_Shapes.group`).
@(private)
paint_opaque :: proc(c: ^Recorder, paint: Paint) -> bool {
	st := state(c)
	return st.alpha >= 1 && st.composite_operation == composite_state_from_op(.Source_Over) && flavor_opaque(paint)
}

// Whether every colour `paint` gives is opaque (an image's may not be).
@(private)
flavor_opaque :: proc(paint: Paint) -> bool {
	switch f in paint.flavor {
	case Paint_Color:
		return f.a >= 1
	case Paint_Image:
		return false
	case Paint_Linear_Gradient:
		return gradient_opaque(f.colors)
	case Paint_Radial_Gradient:
		return gradient_opaque(f.colors)
	case Paint_Conic_Gradient:
		return gradient_opaque(f.colors)
	}
	return false
}

// The command state and paint row for shapes filled with `paint` under the
// current state; several shapes may share them.
@(private)
shape_paint :: proc(c: ^Recorder, paint: Paint) -> (cmd: Command, row: u32) {
	return draw_paint(c, paint, {})
}

// The command and paint row a draw of `paint` takes under the current
// state: `prepared`'s row when it has one, else one made now.
@(private)
draw_paint :: proc(c: ^Recorder, paint: Paint, prepared: Paint_Row) -> (cmd: Command, row: u32) {
	pr := prepared if prepared.made else rec_paint_row(c, paint, state(c).transform)
	return paint_command(c, pr), pr.row
}

// `paint`'s row under `t` (its user units to drawing coordinates): made
// once and named by every draw of the paint, whatever each one's scissor,
// clip and opacity (its state row, push_shape).
@(private)
rec_paint_row :: proc(c: ^Recorder, paint: Paint, t: Transform2D) -> Paint_Row {
	flavor := paint.flavor
	cmd: Command
	attach_paint_image(c, &cmd, &flavor)
	params := params_from_paint(&c.images, paint_space(paint, t), &flavor)
	params_image_read(c, &params)
	params.spread = u8(paint.spread) | transmute(u8)paint.gradient_clip << 2
	return {add_paint(c, params), cmd.image, true}
}

// An image paint read as the recorder reads images now: covering only
// where it isn't transparent (a bounded composite), or as luminance (a
// mask's read).
@(private)
params_image_read :: proc "contextless" (c: ^Recorder, p: ^Params) {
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
gradient_ramp :: proc(c: ^Recorder, colors: Gradient_Colors) -> Image_Id {
	if ms, ok := colors.(Multi_Stop_Gradient); ok {
		if id, err := gradient_store_lookup_or_add(&c.gradients, ms, &c.images); err == nil {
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
// blend and axis-aligned scissor, and the paint's image.
@(private)
paint_command :: proc(c: ^Recorder, p: Paint_Row) -> Command {
	draw_state_row(c)
	return {composite_operation = state(c).composite_operation, scissor_rect = c.state_rect, image = p.image}
}

// The current state's row of the frame's draw states: its scissor, clip
// and global alpha, the last row again when that is the same.
@(private)
draw_state_row :: proc(c: ^Recorder) -> u32 {
	return draw_state_row_at(c, state(c).alpha)
}

// The state row of the current scissor and clip at opacity `alpha`: a
// Scene draw's, whose opacity is its look's, not the canvas's.
@(private)
draw_state_row_at :: proc(c: ^Recorder, alpha: f32) -> u32 {
	if c.state_gen == c.paint_gen && c.state_alpha == alpha && int(c.state_row) < len(c.draw_states) {
		return c.state_row
	}
	c.state_gen, c.state_alpha = c.paint_gen, alpha
	c.state_row, c.state_rect = draw_state_make(c, alpha)
	return c.state_row
}

@(private)
draw_state_make :: proc(c: ^Recorder, alpha: f32) -> (row: u32, rect: Maybe(Rect)) {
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

// `fill_shape` with a paint row from `shape_paint`.
@(private)
push_shape_at :: proc(c: ^Recorder, cmd: Command, s: ^Shape, local: Transform2D, row: u32, rule: Fill_Rule, group: u32 = 0) {
	t := transform_multiply(shape_local(s), transform_multiply(local, state(c).transform))
	if outside_target(c, shape_device_bounds(s, t)) {
		return
	}
	push_shape(c, cmd, {shape = s, transform = t, paint = row, rule = rule}, group)
}

// `push_shape_at` for a glyph built into the frame (frame_glyph).
@(private)
push_words_at :: proc(c: ^Recorder, cmd: Command, fg: Frame_Glyph, local: Transform2D, row: u32, rule: Fill_Rule, group: u32 = 0) {
	t := transform_multiply(fg.local, transform_multiply(local, state(c).transform))
	if outside_target(c, device_bounds(fg.bounds, t, 1)) {
		return
	}
	push_shape(c, cmd, {words = fg.words, transform = t, paint = row, rule = rule}, group)
}

// `push_shape_instance` for a glyph built into the frame (frame_glyph): a
// fill with `paint`, or a hairline `hairline` pixels wide.
@(private)
push_words_instance :: proc(c: ^Recorder, fg: Frame_Glyph, paint: Paint, hairline: f32, local: Transform2D, row := Paint_Row{}) {
	to := transform_multiply(local, state(c).transform)
	inst := Shape_Instance{hairline = hairline} if hairline > 0 else paint_instance(paint, to)
	inst.transform = transform_multiply(fg.local, to)
	if outside_target(c, device_bounds(fg.bounds, inst.transform, instance_reach(inst))) {
		return
	}
	inst.words = fg.words
	cmd: Command
	cmd, inst.paint = draw_paint(c, paint, row)
	push_shape(c, cmd, inst)
}

// Device bounds of a shape under `t` (shape units to drawing coordinates),
// grown by the pixel its edge coverage reaches.
shape_device_bounds :: proc "contextless" (s: ^Shape, t: Transform2D) -> Bounds {
	return device_bounds(s.bounds, t, 1)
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
push_shape :: proc(c: ^Recorder, base: Command, inst: Shape_Instance, group: u32 = 0) {
	push_shape_in(c, base, inst, draw_state_row(c), group)
}

// `push_shape` under state row `row`.
@(private)
push_shape_in :: proc(c: ^Recorder, base: Command, inst: Shape_Instance, row: u32, group: u32 = 0) {
	inst := inst
	inst.state = row
	clip_use(c, inst)
	append(&c.shapes, inst)
	push_motions(c, 1)
	at := u32(len(c.shapes) - 1)
	if n := len(c.commands); n > 0 {
		last := &c.commands[n - 1]
		if d, ok := &last.type.(Cmd_Draw_Shapes); ok && d.instances.start + d.instances.count == at && d.group == group && last.image == base.image && last.composite_operation == base.composite_operation && last.scissor_rect == base.scissor_rect && c.draw_states[c.shapes[at - 1].state].clip == c.draw_states[inst.state].clip {
			d.instances.count += 1
			return
		}
	}
	cmd := base
	cmd.type = Cmd_Draw_Shapes{{at, 1}, group}
	append(&c.commands, cmd)
}

// `push_shape` for the last `n` instances appended at once.
@(private)
push_instances :: proc(c: ^Recorder, base: Command, n: int, group: u32 = 0) {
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
		if d, ok := &last.type.(Cmd_Draw_Shapes); ok && d.instances.start + d.instances.count == at && d.group == group && last.image == base.image && last.composite_operation == base.composite_operation && last.scissor_rect == base.scissor_rect && c.draw_states[c.shapes[at - 1].state].clip == c.draw_states[c.shapes[at].state].clip {
			d.instances.count += u32(n)
			return
		}
	}
	cmd := base
	cmd.type = Cmd_Draw_Shapes{{at, u32(n)}, group}
	append(&c.commands, cmd)
}

// Strokes `p` with `paint`: the stroke's outline (stroke.odin) filled by
// coverage like fill_path, each pixel once however the stroke overlaps
// itself.
rec_stroke_path :: proc(c: ^Recorder, p: ^Path, paint: Paint, row := Paint_Row{}) {
	t := state(c).transform
	if stroke_build(c, p, paint.stroke, t) {
		fill := paint
		fill.fill_rule = .Non_Zero
		fill_built(c, fill, t, row)
	}
}

// `p`'s stroke outline under `t` into the canvas's builder, false when
// the transform flattens it.
@(private)
stroke_build :: proc(c: ^Recorder, p: ^Path, stroke: Stroke_Settings, t: Transform2D) -> bool {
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
add_paint :: proc(c: ^Recorder, params: Params) -> u32 {
	append(&c.paints, pack_paint_row(params))
	return u32(len(c.paints) - 1)
}

// A paint row of one premultiplied colour, unscissored: a group's white
// instances or its opacity.
@(private)
solid_paint :: proc(c: ^Recorder, color: [4]f32) -> u32 {
	params := default_params()
	params.shader_type = .Fill_Color
	params.inner_col = color
	params.outer_col = color
	return add_paint(c, params)
}

@(private)
attach_paint_image :: proc(c: ^Recorder, cmd: ^Command, flavor: ^Paint_Flavor) {
	if img, ok := flavor.(Paint_Image); ok {
		cmd.image = img.id
		return
	}
	if gc := flavor_gradient_colors(flavor); gc != nil {
		if ms, ok := gc.(Multi_Stop_Gradient); ok {
			if id, err := gradient_store_lookup_or_add(&c.gradients, ms, &c.images); err == nil {
				cmd.image = id
			}
		}
	}
}

// ---- marks ----------------------------------------------------------------------

// The lengths of the frame being recorded: what was recorded after a mark
// can be found (layers size themselves from it) or dropped.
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

rec_mark :: proc "contextless" (c: ^Recorder) -> Recorder_Mark {
	return {len(c.commands), len(c.paints), len(c.draw_states), len(c.bytes), len(c.filters), len(c.runs), len(c.shapes), len(c.shape_words), len(c.clips)}
}

// Drops everything recorded since `m`. The render target must be the one
// that was current at the mark.
rec_truncate :: proc(c: ^Recorder, m: Recorder_Mark) {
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

// ---- flush ----------------------------------------------------------------------

// Renders the recorded frame and clears it. `output` is backend-specific
// (for SDL_GPU, an `Output` texture; 0 renders offscreen).
rec_flush :: proc(c: ^Recorder, output: Render_Output = 0) {
	assert(!c.images.recording, "a recording canvas hands frames over with canvas_take")
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	clip_seal(c)
	c.backend.render(c.backend.data, output, &c.images, canvas_frame(c))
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
	frame_end(c)
}

// The frame recorded so far, as `flush` hands it over.
@(private)
canvas_frame :: proc "contextless" (c: ^Recorder) -> Frame {
	return {paints = c.paints[:], draw_states = c.draw_states[:], commands = c.commands[:], bytes = c.bytes[:], filters = c.filters[:], runs = c.runs[:], shapes = c.shapes[:], shape_words = c.shape_words[:], motion = c.motion_blur, motions = c.motions[:]}
}

@(private)
frame_end :: proc(c: ^Recorder) {
	gradient_store_release_old(&c.gradients, &c.images)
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

// A frame recorded on a recording canvas, handed whole to a `Player`: what
// `flush` gives a backend, plus the image and program work logged since the
// previous frame. Flat arrays, reused frame after frame.
Recorded_Frame :: struct {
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
	image_ops:   [dynamic]Image_Op,
	pixels:      [dynamic]u8,
	program_ops: [dynamic]Program_Op,
}

recorded_frame_destroy :: proc(f: ^Recorded_Frame) {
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
	delete(f.program_ops)
	f^ = {}
}

// Ends the frame on a recording canvas like `flush`, moving it into `out`
// instead of rendering it. The arrays swap, so both keep their capacity.
rec_canvas_take :: proc(c: ^Recorder, out: ^Recorded_Frame) {
	assert(c.images.recording)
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
	swap_clear(&c.program_ops, &out.program_ops)
}

// Copy of the screen as RGBA8, top-down. Call after `flush`.
screenshot :: proc(c: ^Recorder, allocator := context.allocator) -> (Screenshot, Error) {
	// A recording canvas renders nothing (its player does).
	if c.backend.screenshot == nil {
		return {}, .Unsupported_Operation
	}
	return c.backend.screenshot(c.backend.data, allocator)
}

// ---- shader parameters ------------------------------------------------------------

// A paint as its row's fields (Params), from the paint and the transform
// from its space to drawing coordinates (params_* by kind, which a Scene
// paint's row is made with too). Each kind's normalisation goes into the
// matrix where that is exact: a linear gradient's t is x. An image keeps
// its size apart, so a 1:1 image's matrix is whole numbers (sw_texel_map
// compares them).
params_from_paint :: proc(images: ^Image_Store, global_transform: Transform2D, flavor: ^Paint_Flavor) -> Params {
	switch f in flavor {
	case Paint_Color:
		return params_color(f)
	case Paint_Image:
		return params_image(images, f.id, {f.x, f.y}, {f.width, f.height}, f.angle, f.tint, global_transform)
	case Paint_Linear_Gradient:
		return params_linear(f.start, f.end, f.colors, global_transform)
	case Paint_Radial_Gradient:
		return params_radial(f.center, f.in_radius, f.out_radius, f.focal, f.colors, global_transform)
	case Paint_Conic_Gradient:
		return params_conic(f.center, f.colors, global_transform)
	}
	return default_params()
}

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
// about it, tinted (straight alpha), under `global`.
@(private)
params_image :: proc(images: ^Image_Store, id: Image_Id, at, size: Vec2, angle: f32, tint: Color, global: Transform2D) -> Params {
	p := default_params()
	info, ok := image_store_info(images, id)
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
	if .Flip_Y in info.flags {
		m := transform_multiply(transform_translation(0, size.y * 0.5), t)
		m = transform_multiply(transform_scaling(1, -1), m)
		m = transform_multiply(transform_translation(0, -size.y * 0.5), m)
		inv = transform_inverse(m)
	} else {
		inv = transform_inverse(t)
	}
	p.shader_type = .Fill_Image
	p.tex_type = u8(tex_type_for(info))
	// Level 0's texels a pixel's step moves by, along x and along y.
	sx, sy := f32(info.width) / size.x, f32(info.height) / size.y
	step := max(inv[0] * inv[0] * sx * sx + inv[1] * inv[1] * sy * sy, inv[2] * inv[2] * sx * sx + inv[3] * inv[3] * sy * sy)
	p.image_lod = 0.5 * math.log2(step) if step > 1 else 0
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
	d := math.hypot(dx, dy)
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
