package ovg

// The public canvas's drawing, layer and frame calls (docs/scene.md, step
// 2): each forwards to the Recorder's for now.

clip_path :: proc(c: ^Canvas, p: ^Path, rule := Fill_Rule.Non_Zero) {
	rec_clip_path(c, p, rule)
}

set_motion :: proc "contextless" (c: ^Canvas, opened: Transform2D) {
	rec_set_motion(c, opened)
}

set_render_target :: proc(c: ^Canvas, target: Render_Target, origin := [2]i32{}) {
	rec_set_render_target(c, target, origin)
}

clear_rect :: proc(c: ^Canvas, x, y, width, height: u32, color: Color) {
	rec_clear_rect(c, x, y, width, height, color)
}

fill_path :: proc(c: ^Canvas, p: ^Path, paint: Paint) {
	rec_fill_path(c, p, paint)
}

fill_shape :: proc(c: ^Canvas, s: ^Shape, paint: Paint, local := TRANSFORM_IDENTITY, slot: ^Paint_Slot = nil) {
	rec_fill_shape(c, s, paint, local, slot)
}

fill_shapes :: proc(c: ^Canvas, s: ^Shape, paint: Paint, locals: []Transform2D, slot: ^Paint_Slot = nil) {
	rec_fill_shapes(c, s, paint, locals, slot)
}

hairline_shape :: proc(c: ^Canvas, s: ^Shape, paint: Paint, width: f32, local := TRANSFORM_IDENTITY, slot: ^Paint_Slot = nil) {
	rec_hairline_shape(c, s, paint, width, local, slot)
}

hairline_shapes :: proc(c: ^Canvas, s: ^Shape, paint: Paint, width: f32, locals: []Transform2D, slot: ^Paint_Slot = nil) {
	rec_hairline_shapes(c, s, paint, width, locals, slot)
}

draw_markers :: proc(c: ^Canvas, kind: Marker_Kind, radius, outline: f32, fill, stroke: Maybe(Paint), points: []Vec2) {
	rec_draw_markers(c, kind, radius, outline, fill, stroke, points)
}

fill_markers :: proc(c: ^Canvas, kind: Marker_Kind, radius, outline: f32, paint: Paint, points: []Vec2) {
	rec_fill_markers(c, kind, radius, outline, paint, points)
}

stroke_path :: proc(c: ^Canvas, p: ^Path, paint: Paint) {
	rec_stroke_path(c, p, paint)
}

filter_image :: proc(c: ^Canvas, target: Image_Id, filter: Image_Filter, source: Image_Id) {
	rec_filter_image(c, target, filter, source)
}

run_program :: proc(c: ^Canvas, id: Program_Id, target: Image_Id, uniforms: []u8, channels: []Image_Id = nil, flags: Program_Flags = {}) -> Error {
	return rec_run_program(c, id, target, uniforms, channels, flags)
}

run_external :: proc(c: ^Canvas, fn: External_Proc, user: rawptr) {
	rec_run_external(c, fn, user)
}

layer_stack_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, width, height: u32, target: Render_Target = nil, root_layer := false) {
	rec_layer_stack_begin(ls, c, width, height, target, root_layer)
}

layer_stack_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	rec_layer_stack_end(ls, c)
}

layer_push :: proc(ls: ^Layer_Stack, c: ^Canvas, params: Layer_Params) {
	rec_layer_push(ls, c, params)
}

layer_pop :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	rec_layer_pop(ls, c)
}

layer_mask_begin :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	rec_layer_mask_begin(ls, c)
}

layer_mask_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	rec_layer_mask_end(ls, c)
}

layer_image_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, w, h: u32, format := Pixel_Format.RGBA8) -> Image_Id {
	return rec_layer_image_begin(ls, c, w, h, format)
}

layer_image_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	rec_layer_image_end(ls, c)
}

layer_pattern_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, w, h: u32) -> Image_Id {
	return rec_layer_pattern_begin(ls, c, w, h)
}

layer_pattern_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	rec_layer_pattern_end(ls, c)
}

layer_backdrop_blur :: proc(ls: ^Layer_Stack, c: ^Canvas, p: ^Path, sigma: f32) {
	rec_layer_backdrop_blur(ls, c, p, sigma)
}

flush :: proc(c: ^Canvas, output: Render_Output = 0) {
	rec_flush(c, output)
}

canvas_take :: proc(c: ^Canvas, out: ^Recorded_Frame) {
	rec_canvas_take(c, out)
}
