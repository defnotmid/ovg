package ovg

import "core:slice"
import "core:testing"

import cv "deps:ocurves"

// The Scene's effects (layer blur and filter graphs, motion, programs and
// external calls) drawn through scene_record against the same content drawn
// on a canvas directly: the same pixels, byte for byte, and under motion
// blur the same velocities.

@(private = "file")
Effects_Target :: struct {
	backend: Software_Backend,
	renderer: Renderer,
	canvas:  Canvas,
}

@(private = "file")
effects_open :: proc(t: ^Effects_Target, w, h: u32, motion := false) {
	software_backend_init(&t.backend)
	renderer_init(&t.renderer, software_backend(&t.backend))
	canvas_init(&t.canvas, renderer_target(&t.renderer))
	set_size(&t.canvas, w, h)
	canvas_motion_blur(&t.canvas, motion)
}

@(private = "file")
effects_close :: proc(t: ^Effects_Target) {
	canvas_destroy(&t.canvas)
	renderer_destroy(&t.renderer)
	software_backend_destroy(&t.backend)
}

@(private = "file")
effects_record :: proc(t: ^Effects_Target, s: ^Scene) -> Scene_Problem {
	p := draw_scene(&t.canvas, s)
	renderer_flush(&t.renderer, &t.canvas)
	return p
}

@(private = "file")
effects_polygon :: proc(s: ^Scene, pts: []Vec2) -> Path_Id {
	verbs := make([]Path_Verb, len(pts) + 1, context.temp_allocator)
	verbs[0] = .Move
	for i in 1 ..< len(pts) {
		verbs[i] = .Line
	}
	verbs[len(pts)] = .Close
	return scene_add_path(s, verbs, pts)
}

@(private = "file")
effects_path :: proc(p: ^Path, pts: []Vec2) {
	path_reset(p)
	path_move_to(p, pts[0].x, pts[0].y)
	for q in pts[1:] {
		path_line_to(p, q.x, q.y)
	}
	path_close(p)
}

// Two filter graphs: a blur, offset and colour matrix chained in linear
// RGB, and a merge of a flood under the source in sRGB, in a user-space
// region.
@(private = "file")
EFFECTS_TRI :: [3]Vec2{{3, 2}, {17, 5}, {7, 15}}

@(private = "file")
effects_filters :: proc() -> (a, b: Filter) {
	@(static) prims_a: [3]Filter_Primitive
	prims_a = {}
	prims_a[0] = {op = .Gaussian_Blur, std = {1.5, 0.75}}
	prims_a[1] = {op = .Offset, dx = 2, dy = 1}
	prims_a[2] = {op = .Color_Matrix, color_matrix = color_matrix_saturate(0.3).m}
	a = {primitives = prims_a[:], region = {units = .User_Space_On_Use, x = 0, y = 0, w = 22, h = 20}}
	@(static) prims_b: [2]Filter_Primitive
	@(static) refs_b: [2]Filter_Ref
	prims_b = {}
	prims_b[0] = {op = .Flood, color = {0.2, 0.4, 1, 0.5}, subregion = {2, 2, 10, 8}, has_subregion = true}
	prims_b[1] = {op = .Merge, merge_first = 0, merge_count = 2}
	refs_b = {{kind = .Result, index = 0}, {kind = .Source_Graphic}}
	b = {primitives = prims_b[:], merge_refs = refs_b[:], srgb = true, region = {units = .User_Space_On_Use, x = 1, y = 1, w = 20, h = 18}}
	return
}

// A layer's blur and filter graph from the Scene's tables draw what
// layer_push draws with them, under the layer's transform (scaled, so the
// lengths are in its units).
@(test)
test_scene_filters_match_canvas :: proc(t: ^testing.T) {
	W, H :: 48, 40
	scene_t, canvas_t: Effects_Target
	effects_open(&scene_t, W, H)
	defer effects_close(&scene_t)
	effects_open(&canvas_t, W, H)
	defer effects_close(&canvas_t)
	fa, fb := effects_filters()
	xf := Transform2D{2, 0, 0, 2, 1, 0}
	tri := EFFECTS_TRI

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, xf)
	path := effects_polygon(&s, tri[:])
	look := scene_look(scene_add_paint(&s, Scene_Solid{{0.9, 0.5, 0.1, 1}}))
	ga, gb := scene_add_filter(&s, fa), scene_add_filter(&s, fb)
	scene_draw(&s, Layer_Push{opacity = 0.8, isolated = true, blur = 1.25, transform = id})
	scene_draw(&s, Scene_Fill{path = path, transform = id, look = look})
	scene_draw(&s, Layer_Pop{})
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, filter = ga, transform = id})
	scene_draw(&s, Scene_Fill{path = path, transform = id, look = look})
	scene_draw(&s, Layer_Pop{})
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, blend = {mode = .Multiply}, filter = gb, transform = id})
	scene_draw(&s, Scene_Fill{path = path, transform = id, look = look})
	scene_draw(&s, Layer_Pop{})
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)

	c := &canvas_t.canvas
	q: Path
	path_init(&q)
	defer path_destroy(&q)
	effects_path(&q, tri[:])
	paint := paint_color({0.9, 0.5, 0.1, 1})
	save(c)
	set_transform(c, xf)
	layer_push(c, {opacity = 0.8, blur = 1.25})
	fill_path(c, &q, paint)
	layer_pop(c)
	layer_push(c, {filter = &fa})
	fill_path(c, &q, paint)
	layer_pop(c)
	layer_push(c, {blend = .Multiply, filter = &fb})
	fill_path(c, &q, paint)
	layer_pop(c)
	restore(c)
	renderer_flush(&canvas_t.renderer, c)
	testing.expect(t, slice.equal(scene_t.backend.pixels[:], canvas_t.backend.pixels[:]), "filtered layers differ from the canvas's")
	lit := 0
	for i := 3; i < len(scene_t.backend.pixels); i += 4 {
		lit += int(scene_t.backend.pixels[i] != 0)
	}
	testing.expect(t, lit > 100, "the filtered layers drew something")
}

// Motion from the Scene's rows draws the velocities set_motion draws: a
// still draw, a moving node of two draws, a child moving its own way inside
// a moving group, the group's draw after it (a surface of its own), and a
// still draw over part of it, which hides that motion.
@(test)
test_scene_motion_matches_canvas :: proc(t: ^testing.T) {
	W, H :: 40, 32
	scene_t, canvas_t: Effects_Target
	effects_open(&scene_t, W, H, motion = true)
	defer effects_close(&scene_t)
	effects_open(&canvas_t, W, H, motion = true)
	defer effects_close(&canvas_t)
	Shape_Of :: struct {
		pts:    [4]Vec2,
		motion: int,
		color:  [4]f32,
	}
	A := transform_translation(-3, 0)
	B := transform_translation(0, 2.5)
	shapes := [?]Shape_Of {
		{{{0, 0}, {40, 0}, {40, 32}, {0, 32}}, 0, {0, 0, 0, 1}},
		{{{2, 2}, {14, 2}, {14, 12}, {2, 12}}, 1, {1, 0, 0, 1}},
		{{{6, 8}, {18, 8}, {18, 18}, {6, 18}}, 1, {0, 1, 0, 1}},
		{{{20, 4}, {30, 4}, {30, 14}, {20, 14}}, 2, {0, 0, 1, 1}},
		{{{22, 16}, {36, 16}, {36, 28}, {22, 28}}, 1, {1, 1, 0, 1}},
		{{{10, 10}, {26, 10}, {26, 20}, {10, 20}}, 0, {1, 1, 1, 1}},
	}

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	ma, mb := scene_add_motion(&s, A), scene_add_motion(&s, B)
	for sh in shapes {
		pts := sh.pts
		look := scene_look(scene_add_paint(&s, Scene_Solid{sh.color}))
		look.motion = Motion_Id(0) if sh.motion == 0 else ma if sh.motion == 1 else mb
		scene_draw(&s, Scene_Fill{path = effects_polygon(&s, pts[:]), transform = id, look = look})
	}
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)

	// The canvas: a node per run of one motion, its children inside it.
	c := &canvas_t.canvas
	q: Path
	path_init(&q)
	defer path_destroy(&q)
	fill :: proc(c: ^Canvas, q: ^Path, sh: Shape_Of) {
		pts := sh.pts
		effects_path(q, pts[:])
		fill_path(c, q, paint_color({sh.color[0], sh.color[1], sh.color[2], sh.color[3]}))
	}
	save(c)
	set_motion(c, TRANSFORM_IDENTITY)
	fill(c, &q, shapes[0])
	restore(c)
	save(c)
	set_motion(c, A)
	fill(c, &q, shapes[1])
	fill(c, &q, shapes[2])
	save(c)
	set_motion(c, B)
	fill(c, &q, shapes[3])
	restore(c)
	fill(c, &q, shapes[4])
	restore(c)
	save(c)
	set_motion(c, TRANSFORM_IDENTITY)
	fill(c, &q, shapes[5])
	restore(c)
	renderer_flush(&canvas_t.renderer, c)

	testing.expect(t, slice.equal(scene_t.backend.pixels[:], canvas_t.backend.pixels[:]), "pixels differ from the canvas's")
	sv, _ := software_backend_velocity(&scene_t.backend)
	cv_, _ := software_backend_velocity(&canvas_t.backend)
	testing.expect(t, slice.equal(sv, cv_), "velocities differ from the canvas's")
	// The still draw over the moving ones hides their motion; the child's
	// own shows beside it.
	at :: proc(v: [][2]f32, x, y: int) -> [2]f32 {return v[y * W + x]}
	testing.expect_value(t, at(sv, 16, 15), [2]f32{0, 0})
	testing.expect_value(t, at(sv, 4, 4), [2]f32{3, 0})
	testing.expect_value(t, at(sv, 28, 6), [2]f32{0, -2.5})
	testing.expect_value(t, at(sv, 32, 24), [2]f32{3, 0})
}

// A uniform-coloured program: the first four uniform floats, premultiplied.
@(private = "file")
effects_program_cpu :: proc(user: rawptr, uniforms: []u8, width, height: int, out: []u8, stride: int, format: Pixel_Format, sampler: Program_Sampler) {
	col := slice.reinterpret([]f32, uniforms)
	for y in 0 ..< height {
		for x in 0 ..< width {
			p := out[y * stride + x * 4:]
			for k in 0 ..< 4 {
				p[k] = u8(col[k] * 255 + 0.5)
			}
		}
	}
}

@(private = "file")
Effects_Probe :: struct {
	image: Image_Id,
	seen:  [4]u8,
	calls: int,
}

// Sees the program's output, then paints the image's first row blue.
@(private = "file")
effects_external :: proc(user: rawptr, gpu: rawptr, images: ^Image_Store) {
	probe := (^Effects_Probe)(user)
	e, _ := image_store_get(images, probe.image)
	pixels := e.image.pixels
	probe.seen = (^[4]u8)(&pixels[0])^
	probe.calls += 1
	(^[4]u8)(&pixels[0])^ = {0, 0, 255, 255}
}

// A program runs into its target at its place, an external call after it
// sees its output, and a fill after both reads what they made.
@(test)
test_scene_program_external :: proc(t: ^testing.T) {
	W, H :: 4, 2
	scene_t: Effects_Target
	effects_open(&scene_t, W, H)
	defer effects_close(&scene_t)
	c := &scene_t.canvas
	prog, perr := create_program(c, {uniform_size = 16, cpu = effects_program_cpu})
	testing.expect_value(t, perr, Error.None)
	target, _ := create_image_empty(c, 2, 1, .RGBA8, {.Premultiplied, .Nearest})
	probe := Effects_Probe{image = target}

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	img := scene_add_image(&s, target)
	col := [4]f32{0, 1, 0, 1}
	scene_draw(&s, Scene_Program{program = prog, target = img, uniforms = scene_add_bytes(&s, slice.to_bytes(col[:]))})
	scene_draw(&s, Scene_External{effects_external, &probe})
	stretch := scene_add_transform(&s, {2, 0, 0, 2, 0, 0}) // 2 x 1 pixels onto 4 x 2
	paint := scene_add_paint(&s, Scene_Image_Paint{image = img, transform = stretch, tint = {1, 1, 1, 1}, sampling = .Nearest})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, {{0, 0}, {4, 0}, {4, 2}, {0, 2}}), transform = id, look = scene_look(paint)})
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)
	testing.expect_value(t, probe.calls, 1)
	testing.expect_value(t, probe.seen, [4]u8{0, 255, 0, 255})
	px := scene_t.backend.pixels
	testing.expect_value(t, (^[4]u8)(&px[0])^, [4]u8{0, 0, 255, 255})
	testing.expect_value(t, (^[4]u8)(&px[3 * 4])^, [4]u8{0, 255, 0, 255})
}

// What the check and scene_record refuse among the effects.
@(test)
test_scene_effects_rejected :: proc(t: ^testing.T) {
	tg: Effects_Target
	effects_open(&tg, 8, 8)
	defer effects_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	add :: proc(s: ^Scene) -> (id: Transform_Id, square: Path_Id, look: Scene_Look) {
		scene_clear(s)
		id = scene_add_transform(s, TRANSFORM_IDENTITY)
		square = effects_polygon(s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}})
		look = scene_look(scene_add_paint(s, Scene_Solid{{1, 1, 1, 1}}))
		return
	}

	// Motion in a mask's draws.
	id, square, look := add(&s)
	moving := look
	moving.motion = scene_add_motion(&s, transform_translation(1, 0))
	r := scene_add_draws(&s, {Scene_Fill{path = square, transform = id, look = moving}})
	append(&s.masks, Scene_Mask{draws = r})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})

	// A blurred layer without its transform.
	id, square, look = add(&s)
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, blur = 2})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Missing_Handle, .Draws, 0})

	// A filter graph whose feImage names no image.
	id, square, look = add(&s)
	fa, _ := effects_filters()
	scene_add_filter(&s, fa, {Scene_Image_Id(3)})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Handle_Out_Of_Range, .Filters, 0})

	// A program into a borrowed view, and one reading its own target.
	id, square, look = add(&s)
	px := [4]u8{}
	view := scene_add_image(&s, Pixel_View{format = .RGBA8_Premul, data = px[:], width = 1, height = 1})
	scene_draw(&s, Scene_Program{target = view})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})
	id, square, look = add(&s)
	stored, _ := create_image_empty(&tg.canvas, 1, 1, .RGBA8, {.Premultiplied})
	defer delete_image(&tg.canvas, stored)
	own := scene_add_image(&s, stored)
	scene_draw(&s, Scene_Program{target = own, channels = {own, 0, 0, 0}})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})

	// An external call with no procedure.
	id, square, look = add(&s)
	scene_draw(&s, Scene_External{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Missing_Handle, .Draws, 0})

	// Markers with neither fill nor stroke; an image filter into a view; a
	// backdrop blur in a mask's draws.
	id, square, look = add(&s)
	scene_draw(&s, Scene_Markers{kind = .Circle, radius = 2, transform = id, look = {opacity = 1}})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})
	id, square, look = add(&s)
	view = scene_add_image(&s, Pixel_View{format = .RGBA8_Premul, data = px[:], width = 1, height = 1})
	own = scene_add_image(&s, stored)
	scene_draw(&s, Scene_Image_Filter{target = view, source = own, filter = scene_add_image_filter(&s, Gaussian_Blur{1})})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})
	id, square, look = add(&s)
	r = scene_add_draws(&s, {Scene_Backdrop_Blur{path = square, transform = id, sigma = 1, opacity = 1}})
	append(&s.masks, Scene_Mask{draws = r})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})

	// scene_record: a filter on a non-isolated group that blends with its
	// backdrop, motion inside a knockout group, a program inside a layer.
	id, square, look = add(&s)
	multiply := look
	multiply.blend.mode = .Multiply
	scene_draw(&s, Layer_Push{opacity = 1, blur = 1, transform = id})
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = multiply})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, effects_record(&tg, &s), Scene_Problem{.Unsupported, .Draws, 0})
	id, square, look = add(&s)
	moving = look
	moving.motion = scene_add_motion(&s, transform_translation(1, 0))
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, knockout = true})
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = moving})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, effects_record(&tg, &s), Scene_Problem{.Unsupported, .Draws, 1})
	id, square, look = add(&s)
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true})
	scene_draw(&s, Scene_External{effects_external, nil})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, effects_record(&tg, &s), Scene_Problem{.Unsupported, .Draws, 1})
}

// Markers, a kept shape's hairline, a backdrop blur and an image filter from
// a Scene draw what draw_markers, hairline_shape, layer_backdrop_blur and
// filter_image draw.
@(test)
test_scene_canvas_draws_match :: proc(t: ^testing.T) {
	W, H :: 40, 32
	scene_t, canvas_t: Effects_Target
	effects_open(&scene_t, W, H)
	defer effects_close(&scene_t)
	effects_open(&canvas_t, W, H)
	defer effects_close(&canvas_t)
	tri := EFFECTS_TRI
	xf := Transform2D{1.5, 0.3, -0.2, 1.4, 4, 2}
	marks := [3]Vec2{{4, 4}, {10, 6}, {16, 12}}
	q: Path
	path_init(&q)
	defer path_destroy(&q)
	effects_path(&q, tri[:])
	kept, built := shape_from_path(&q, outline = true)
	testing.expect(t, built)
	defer shape_destroy(&kept)
	// The filter's source and the canvases' targets, one pair per canvas.
	stripes: [16 * 16 * 4]u8
	for i in 0 ..< 16 * 16 {
		v := u8(255) if (i % 16) / 4 % 2 == 0 else 0
		stripes[i * 4], stripes[i * 4 + 1], stripes[i * 4 + 2], stripes[i * 4 + 3] = v, v, v, 255
	}
	images :: proc(c: ^Canvas, stripes: []u8) -> (source, target: Image_Id) {
		source, _ = create_image(c, {.RGBA8, stripes, 16, 16, 0}, {.Premultiplied})
		target, _ = create_image_empty(c, 16, 16, .RGBA8, {.Premultiplied})
		return
	}
	s_src, s_dst := images(&scene_t.canvas, stripes[:])
	c_src, c_dst := images(&canvas_t.canvas, stripes[:])

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, xf)
	ident := scene_add_transform(&s, TRANSFORM_IDENTITY)
	src, dst := scene_add_image(&s, s_src), scene_add_image(&s, s_dst)
	scene_draw(&s, Scene_Image_Filter{dst, src, scene_add_image_filter(&s, Gaussian_Blur{1.5})})
	ground := scene_add_paint(&s, Scene_Image_Paint{image = dst, transform = scene_add_transform(&s, {W / 16.0, 0, 0, H / 16.0, 0, 0}), tint = {1, 1, 1, 1}})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = ident, look = scene_look(ground)})
	red := scene_add_paint(&s, Scene_Solid{{0.8, 0, 0, 0.8}})
	blue := scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}})
	at := u32(len(s.points))
	append(&s.points, ..marks[:])
	mlook := scene_look(red)
	mlook.opacity = 0.75
	scene_draw(&s, Scene_Markers{kind = .Circle, radius = 3, outline = 1, points = {at, 3}, transform = id, stroke = blue, look = mlook})
	scene_draw(&s, Scene_Markers{kind = .Square, radius = 2, points = {at, 2}, transform = ident, look = scene_look(blue)})
	kept_path := scene_add_path(&s, {}, {})
	s.paths[kept_path - 1].shape = &kept
	scene_draw(&s, Scene_Stroke{path = kept_path, transform = id, style = scene_add_stroke(&s, {width = 1.5, hairline = true}), look = scene_look(blue)})
	scene_draw(&s, Scene_Backdrop_Blur{path = effects_polygon(&s, {{18, 2}, {38, 2}, {38, 30}, {18, 30}}), transform = ident, sigma = 2, opacity = 0.9})
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)

	c := &canvas_t.canvas
	filter_image(c, c_dst, Gaussian_Blur{1.5}, c_src)
	save(c)
	path_rect(&q, 0, 0, W, H)
	path_reset(&q)
	path_rect(&q, 0, 0, W, H)
	gp := paint_image_tint(c_dst, 0, 0, W, H, 0, {1, 1, 1, 1})
	fill_path(c, &q, gp)
	save(c)
	set_global_alpha(c, 0.75)
	set_transform(c, xf)
	draw_markers(c, .Circle, 3, 1, paint_color({1, 0, 0, 0.8}), paint_color({0, 0, 1, 1}), marks[:])
	restore(c)
	draw_markers(c, .Square, 2, 0, paint_color({0, 0, 1, 1}), nil, marks[:2])
	save(c)
	set_transform(c, xf)
	hairline_shape(c, &kept, paint_color({0, 0, 1, 1}), 1.5)
	restore(c)
	effects_path(&q, {{18, 2}, {38, 2}, {38, 30}, {18, 30}})
	save(c)
	set_global_alpha(c, 0.9)
	layer_backdrop_blur(c, &q, 2)
	restore(c)
	restore(c)
	renderer_flush(&canvas_t.renderer, c)
	testing.expect(t, slice.equal(scene_t.backend.pixels[:], canvas_t.backend.pixels[:]), "differs from the canvas's")
}

// Target brackets: a frame image drawn, read repeating and nearest (as a
// pattern tile is), drawn into again and read again; a store image drawn
// into over what it holds and read between. The canvas draws the same into
// a pattern tile and through set_render_target.
@(test)
test_scene_targets_match_canvas :: proc(t: ^testing.T) {
	W, H :: 40, 32
	scene_t, canvas_t: Effects_Target
	effects_open(&scene_t, W, H)
	defer effects_close(&scene_t)
	effects_open(&canvas_t, W, H)
	defer effects_close(&canvas_t)
	grey: [12 * 12 * 4]u8
	for &b in grey {
		b = 128
	}
	s_store, _ := create_image(&scene_t.canvas, {.RGBA8, grey[:], 12, 12, 0}, {.Premultiplied})
	c_store, _ := create_image(&canvas_t.canvas, {.RGBA8, grey[:], 12, 12, 0}, {.Premultiplied})
	tri := [3]Vec2{{1, 1}, {7, 2}, {3, 7}}
	bar := [4]Vec2{{0, 5}, {8, 5}, {8, 6.5}, {0, 6.5}}
	disc := [4]Vec2{{2, 2}, {10, 3}, {9, 10}, {3, 9}}
	left := [4]Vec2{{0, 0}, {20, 0}, {20, 32}, {0, 32}}
	right := [4]Vec2{{20, 0}, {40, 0}, {40, 32}, {20, 32}}

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	tile := scene_add_image(&s, Frame_Image{8, 8, .RGBA8_Premul})
	store := scene_add_image(&s, s_store)
	red := scene_look(scene_add_paint(&s, Scene_Solid{{0.9, 0.1, 0.1, 0.9}}))
	green := scene_look(scene_add_paint(&s, Scene_Solid{{0, 0.6, 0, 0.6}}))
	tile_paint := scene_look(scene_add_paint(&s, Scene_Image_Paint{image = tile, transform = id, sampling = .Nearest, repeat = {.X, .Y}, tint = {1, 1, 1, 1}}))
	store_paint := scene_look(scene_add_paint(&s, Scene_Image_Paint{image = store, transform = scene_add_transform(&s, {2, 0, 0, 2, 20, 4}), tint = {1, 1, 1, 1}}))
	scene_draw(&s, Target_Push{tile})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, tri[:]), transform = id, look = red})
	scene_draw(&s, Target_Pop{})
	scene_draw(&s, Target_Push{store})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, disc[:]), transform = id, look = red})
	scene_draw(&s, Target_Pop{})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, left[:]), transform = id, look = tile_paint})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, right[:]), transform = id, look = store_paint})
	scene_draw(&s, Target_Push{tile})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, bar[:]), transform = id, look = green})
	scene_draw(&s, Target_Pop{})
	scene_draw(&s, Target_Push{store})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, bar[:]), transform = id, look = green})
	scene_draw(&s, Target_Pop{})
	half := scene_add_transform(&s, {1, 0, 0, 1, 0, 16})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, {{0, 0}, {20, 0}, {20, 16}, {0, 16}}), transform = half, look = tile_paint})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, {{20, 0}, {40, 0}, {40, 16}, {20, 16}}), transform = half, look = store_paint})
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)

	c := &canvas_t.canvas
	q: Path
	path_init(&q)
	defer path_destroy(&q)
	fill :: proc(c: ^Canvas, q: ^Path, pts: []Vec2, p: Paint) {
		effects_path(q, pts)
		fill_path(c, q, p)
	}
	redp, greenp := paint_color({1, 0.1 / 0.9, 0.1 / 0.9, 0.9}), paint_color({0, 1, 0, 0.6})
	pat, _ := pattern_begin(c, TRANSFORM_IDENTITY, {8, 8}, {0, 0, 8, 8})
	for pattern_next(&pat) {
		fill(c, &q, tri[:], redp)
	}
	tp := pattern_end(&pat)
	img := pat.tile
	set_render_target(c, c_store)
	fill(c, &q, disc[:], redp)
	set_render_target(c, nil)
	sp := paint_image_tint(c_store, 20, 4, 24, 24, 0, {1, 1, 1, 1})
	fill(c, &q, left[:], tp)
	fill(c, &q, right[:], sp)
	set_render_target(c, img)
	fill(c, &q, bar[:], greenp)
	set_render_target(c, nil)
	set_render_target(c, c_store)
	fill(c, &q, bar[:], greenp)
	set_render_target(c, nil)
	save(c)
	translate(c, 0, 16)
	tp.transform = transform_translation(0, -16)
	sp.transform = transform_translation(0, -16)
	fill(c, &q, {{0, 0}, {20, 0}, {20, 16}, {0, 16}}, tp)
	fill(c, &q, {{20, 0}, {40, 0}, {40, 16}, {20, 16}}, sp)
	restore(c)
	renderer_flush(&canvas_t.renderer, c)
	testing.expect(t, slice.equal(scene_t.backend.pixels[:], canvas_t.backend.pixels[:]), "differs from the canvas's")
	// The tile repeats: its first row's red at x 2 and again at x 10.
	at :: proc(px: []u8, x, y: int) -> [4]u8 {return (^[4]u8)(&px[(y * W + x) * 4])^}
	testing.expect_value(t, at(scene_t.backend.pixels[:], 10, 1), at(scene_t.backend.pixels[:], 2, 1))
}

// What the check and scene_record refuse among target brackets.
@(test)
test_scene_targets_rejected :: proc(t: ^testing.T) {
	tg: Effects_Target
	effects_open(&tg, 8, 8)
	defer effects_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	begin :: proc(s: ^Scene) -> (id: Transform_Id, square: Path_Id, frame: Scene_Image_Id, reader: Scene_Look) {
		scene_clear(s)
		id = scene_add_transform(s, TRANSFORM_IDENTITY)
		square = effects_polygon(s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}})
		frame = scene_add_image(s, Frame_Image{4, 4, .RGBA8_Premul})
		reader = scene_look(scene_add_paint(s, Scene_Image_Paint{image = frame, transform = id, tint = {1, 1, 1, 1}}))
		return
	}
	// A frame image read before it is drawn, and inside its own bracket.
	id, square, frame, reader := begin(&s)
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = reader})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Dependency_Order, .Draws, 0})
	id, square, frame, reader = begin(&s)
	scene_draw(&s, Target_Push{frame})
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = reader})
	scene_draw(&s, Target_Pop{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Dependency_Order, .Draws, 1})
	// A bracket into a view, one inside a bracket of the same image, one
	// in a mask's draws, and a layer closed by a Target_Pop.
	id, square, frame, reader = begin(&s)
	px := [4]u8{}
	view := scene_add_image(&s, Pixel_View{format = .RGBA8_Premul, data = px[:], width = 1, height = 1})
	scene_draw(&s, Target_Push{view})
	scene_draw(&s, Target_Pop{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})
	id, square, frame, reader = begin(&s)
	scene_draw(&s, Target_Push{frame})
	scene_draw(&s, Target_Push{frame})
	scene_draw(&s, Target_Pop{})
	scene_draw(&s, Target_Pop{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 1})
	id, square, frame, reader = begin(&s)
	r := scene_add_draws(&s, {Target_Push{frame}, Target_Pop{}})
	append(&s.masks, Scene_Mask{draws = r})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Misplaced, .Draws, 0})
	id, square, frame, reader = begin(&s)
	scene_draw(&s, Target_Push{frame})
	scene_draw(&s, Layer_Push{opacity = 1})
	scene_draw(&s, Target_Pop{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Unbalanced, .Draws, 2})
	// A frame image of no size.
	id, square, frame, reader = begin(&s)
	scene_add_image(&s, Frame_Image{0, 4, .RGBA8_Premul})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Invalid_Image, .Images, 1})
	// scene_record: a bracket inside a layer.
	id, square, frame, reader = begin(&s)
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true})
	scene_draw(&s, Target_Push{frame})
	scene_draw(&s, Target_Pop{})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, effects_record(&tg, &s), Scene_Problem{.Unsupported, .Draws, 1})
}

// A Frame_Image sampled with .Area records cleanly and box-averages its
// texels over the minified pixel footprint rather than sampling one texel.
@(test)
test_scene_frame_image_area_sampling :: proc(t: ^testing.T) {
	W, H :: 4, 4
	tg: Effects_Target
	effects_open(&tg, W, H)
	defer effects_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	down := scene_add_transform(&s, transform_scaling(0.25, 0.25))
	frame := scene_add_image(&s, Frame_Image{8, 8, .RGBA8_Premul})
	left := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {4, 0}, {4, 8}, {0, 8}})
	right := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{4, 0}, {8, 0}, {8, 8}, {4, 8}})
	dst := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {W, 0}, {W, H}, {0, H}})
	scene_draw(&s, Target_Push{frame})
	scene_draw(&s, Scene_Fill{path = left, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))})
	scene_draw(&s, Scene_Fill{path = right, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))})
	scene_draw(&s, Target_Pop{})
	paint := scene_add_paint(&s, Scene_Image_Paint{image = frame, transform = down, sampling = .Area, tint = {1, 1, 1, 1}})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = dst, transform = id, look = scene_look(paint)})
	testing.expect_value(t, effects_record(&tg, &s), Scene_Problem{})
	renderer_flush(&tg.renderer, &tg.canvas)
	// Pixel x=1 spans frame texels [4..8) (all blue); x=0 spans [0..4) (all red).
	p0, p1 := tg.backend.pixels[0:4], tg.backend.pixels[4:8]
	testing.expectf(t, p0[0] >= 253 && p0[2] <= 2, "x=0 got %v", p0)
	testing.expectf(t, p1[0] <= 2 && p1[2] >= 253, "x=1 got %v", p1)
	// Also verify fractional edge split inside one pixel: draw 4x4 frame with
	// left half x in [0, 2) red and right half x in [2, 4) blue, minified 4x -> 1x1.
	s2: Scene
	scene_init(&s2)
	defer scene_destroy(&s2)
	id2 := scene_add_transform(&s2, TRANSFORM_IDENTITY)
	frame2 := scene_add_image(&s2, Frame_Image{4, 4, .RGBA8_Premul})
	l2 := scene_add_path(&s2, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {2, 0}, {2, 4}, {0, 4}})
	r2 := scene_add_path(&s2, {.Move, .Line, .Line, .Line, .Close}, {{2, 0}, {4, 0}, {4, 4}, {2, 4}})
	dst2 := scene_add_path(&s2, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {1, 0}, {1, 1}, {0, 1}})
	scene_draw(&s2, Target_Push{frame2})
	scene_draw(&s2, Scene_Fill{path = l2, transform = id2, look = scene_look(scene_add_paint(&s2, Scene_Solid{{1, 0, 0, 1}}))})
	scene_draw(&s2, Scene_Fill{path = r2, transform = id2, look = scene_look(scene_add_paint(&s2, Scene_Solid{{0, 0, 1, 1}}))})
	scene_draw(&s2, Target_Pop{})
	p2 := scene_add_paint(&s2, Scene_Image_Paint{image = frame2, transform = scene_add_transform(&s2, transform_scaling(0.25, 0.25)), sampling = .Area, tint = {1, 1, 1, 1}})
	scene_draw(&s2, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s2, Scene_Fill{path = dst2, transform = id2, look = scene_look(p2)})
	testing.expect_value(t, effects_record(&tg, &s2), Scene_Problem{})
	renderer_flush(&tg.renderer, &tg.canvas)
	px := tg.backend.pixels[0:4]
	testing.expectf(t, abs(int(px[0]) - 128) <= 2 && px[1] == 0 && abs(int(px[2]) - 128) <= 2, "4x minified Area frame pixel got %v", px)
}

// A frame drawn in a root layer (a blend mode reads its backdrop) that
// starts by clearing all of its target replaces the screen: drawn twice, it
// shows the same pixels, not the second over the first.
@(test)
test_canvas_root_frame_replaces :: proc(t: ^testing.T) {
	W, H :: 24, 16
	tg: Effects_Target
	effects_open(&tg, W, H)
	defer effects_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	frames: [2][W * H * 4]u8
	for &f in frames {
		clear_rect(c, 0, 0, W, H, TRANSPARENT)
		path_reset(&p)
		path_rect(&p, 2, 2, 12, 10)
		fill_path(c, &p, paint_color({1, 0.5, 0, 0.5}))
		layer_push(c, {blend = .Multiply})
		path_reset(&p)
		path_rect(&p, 8, 4, 12, 10)
		fill_path(c, &p, paint_color({0, 0.5, 1, 0.75}))
		layer_pop(c)
		renderer_flush(&tg.renderer, c)
		copy(f[:], tg.backend.pixels)
	}
	testing.expect(t, frames[0] == frames[1], "the second frame drew over the first")
}

// A path filled on the canvas goes into the Scene as verbs and points and
// its words are built from those: the same words fill_path builds from the
// Path, contour for contour (lines, cubics, quadratics, arcs, an open
// contour, one closed and drawn on after).
@(test)
test_scene_path_words_match_path :: proc(t: ^testing.T) {
	tg: Effects_Target
	effects_open(&tg, 64, 64)
	defer effects_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	path_move_to(&p, 4, 4)
	path_line_to(&p, 40, 6.5)
	path_bezier_to(&p, 50, 20, 30, 40, 12, 30)
	path_close(&p)
	path_line_to(&p, 20, 50)
	path_quad_to(&p, 30, 60, 50, 45)
	path_move_to(&p, 44, 10)
	path_arc_to(&p, 58, 10, 58, 30, 6)
	path_line_to(&p, 50, 28)
	path_circle(&p, 20, 20, 7.3)
	xf := Transform2D{1.1, 0.2, -0.1, 0.95, 2.5, 1}
	set_transform(c, xf)
	fill_path(c, &p, paint_color({1, 1, 1, 1}))
	canvas_prepare(c)
	b: Shape_Builder
	defer shape_builder_destroy(&b)
	b.tol = 1.0 / 256
	shape_add_path(&b, &p, xf)
	want: [dynamic]u32
	defer delete(want)
	_, _, ok := cv.pieces_append(&b, &want)
	testing.expect(t, ok)
	testing.expect(t, slice.equal(c.shape_words[:], want[:]), "the Scene's words differ from the Path's")
	renderer_flush(&tg.renderer, c)
}

// A canvas radial paint whose focal circle lies outside its outer one (a
// PDF cone) reaches the Scene with its circles as they are, not with the
// focal point moved onto the outer circle (SVG's rule, its importer's):
// fill_path draws what a Scene_Radial with the same circles draws.
@(test)
test_scene_radial_focal_outside :: proc(t: ^testing.T) {
	stops := [2]Gradient_Stop{{0, {0, 1, 1, 1}}, {1, {1, 0, 0, 1}}}
	paint := paint_from_flavor(Paint_Radial_Gradient{center = {100, 100}, in_radius = 10, out_radius = 40, colors = gradient_colors_from_stops(stops[:]), focal = {-80, -80}})
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 128, 128)
	canvas_t, scene_t: Effects_Target
	effects_open(&canvas_t, 128, 128)
	defer effects_close(&canvas_t)
	effects_open(&scene_t, 128, 128)
	defer effects_close(&scene_t)
	fill_path(&canvas_t.canvas, &p, paint)
	renderer_flush(&canvas_t.renderer, &canvas_t.canvas)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	at := u32(len(s.stops))
	append(&s.stops, ..stops[:])
	radial := scene_add_paint(&s, Scene_Radial{transform = id, focal = {20, 20}, focal_r = 10, center = {100, 100}, radius = 40, stops = {at, 2}})
	scene_draw(&s, Scene_Fill{path = scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {128, 0}, {128, 128}, {0, 128}}), transform = id, look = scene_look(radial)})
	testing.expect_value(t, draw_scene(&scene_t.canvas, &s), Scene_Problem{})
	renderer_flush(&scene_t.renderer, &scene_t.canvas)
	testing.expect(t, slice.equal(canvas_t.backend.pixels[:], scene_t.backend.pixels[:]), "the canvas's radial differs from the Scene's")
}

// A Scene drawn with draw_scene lands between what the canvas drew before
// and after it: each over the last.
@(test)
test_draw_scene_in_order :: proc(t: ^testing.T) {
	tg: Effects_Target
	effects_open(&tg, 16, 4)
	defer effects_close(&tg)
	c := &tg.canvas
	clear_rect(c, 0, 0, 16, 4, {1, 0, 0, 1})
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	green := scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}})
	scene_draw(&s, Scene_Fill{path = effects_polygon(&s, {{0, 0}, {12, 0}, {12, 4}, {0, 4}}), transform = id, look = {paint = green, opacity = 1}})
	testing.expect_value(t, draw_scene(c, &s).error, Scene_Error.None)
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(c, &p, paint_color({0, 0, 1, 1}))
	renderer_flush(&tg.renderer, c)
	at :: proc(px: []u8, x: int) -> [4]u8 {return (^[4]u8)(&px[x * 4])^}
	px := tg.backend.pixels[:]
	testing.expect_value(t, at(px, 2), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, at(px, 8), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, at(px, 14), [4]u8{255, 0, 0, 255})
}

// Rotated and skewed filtered layers (including with opacity, blend mode, and
// mask) produce identical output from direct Scene and Canvas recording.
@(test)
test_scene_filters_rotated_match_canvas :: proc(t: ^testing.T) {
	W, H :: 96, 80
	scene_t, canvas_t: Effects_Target
	effects_open(&scene_t, W, H)
	defer effects_close(&scene_t)
	effects_open(&canvas_t, W, H)
	defer effects_close(&canvas_t)
	_, fb := effects_filters()
	prims_rot := [?]Filter_Primitive {
		{op = .Gaussian_Blur, std = {4, 0}},
		{op = .Drop_Shadow, dx = 4, dy = 2, std = {2, 2}, color = {0, 0, 0, 0.7}},
	}
	fa := Filter {
		primitives = prims_rot[:],
		srgb       = true,
		region     = {units = .User_Space_On_Use, x = -4, y = -4, w = 28, h = 24},
	}
	xf_rot := transform_multiply(transform_rotation(0.6), transform_translation(36, 20))
	xf_skew := transform_multiply(transform_skew_x(0.45), transform_translation(44, 42))
	tri := EFFECTS_TRI
	bg_rect := [4]Vec2{{0, 0}, {W, 0}, {W, H}, {0, H}}
	mask_rect := [4]Vec2{{2, 2}, {22, 2}, {22, 18}, {2, 18}}

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id_eye := scene_add_transform(&s, TRANSFORM_IDENTITY)
	id_rot := scene_add_transform(&s, xf_rot)
	id_skew := scene_add_transform(&s, xf_skew)
	tri_p := effects_polygon(&s, tri[:])
	bg_p := effects_polygon(&s, bg_rect[:])
	mask_p := effects_polygon(&s, mask_rect[:])
	look := scene_look(scene_add_paint(&s, Scene_Solid{{0.9, 0.5, 0.1, 1}}))
	bg_look := scene_look(scene_add_paint(&s, Scene_Solid{{0.85, 0.85, 0.9, 1}}))
	white_look := scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))
	mask_at := u32(len(s.draws))
	append(&s.draws, Scene_Fill{path = mask_p, transform = id_skew, look = white_look})
	append(&s.masks, Scene_Mask{draws = {mask_at, 1}, read = .Alpha})
	mask_id := Mask_Id(len(s.masks))
	ga, gb := scene_add_filter(&s, fa), scene_add_filter(&s, fb)
	scene_draw(&s, Scene_Fill{path = bg_p, transform = id_eye, look = bg_look})
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, filter = ga, transform = id_rot})
	scene_draw(&s, Scene_Fill{path = tri_p, transform = id_rot, look = look})
	scene_draw(&s, Layer_Pop{})
	scene_draw(&s, Layer_Push{opacity = 0.75, isolated = true, blend = {mode = .Multiply}, mask = mask_id, filter = gb, transform = id_skew})
	scene_draw(&s, Scene_Fill{path = tri_p, transform = id_skew, look = look})
	scene_draw(&s, Layer_Pop{})
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)

	c := &canvas_t.canvas
	q, bgq, mq: Path
	path_init(&q)
	path_init(&bgq)
	path_init(&mq)
	defer path_destroy(&q)
	defer path_destroy(&bgq)
	defer path_destroy(&mq)
	effects_path(&q, tri[:])
	effects_path(&bgq, bg_rect[:])
	effects_path(&mq, mask_rect[:])
	fill_path(c, &bgq, paint_color({0.85, 0.85, 0.9, 1}))
	save(c)
	set_transform(c, xf_rot)
	layer_push(c, {filter = &fa})
	fill_path(c, &q, paint_color({0.9, 0.5, 0.1, 1}))
	layer_pop(c)
	set_transform(c, xf_skew)
	layer_push(c, {opacity = 0.75, blend = .Multiply, mask_alpha = true, filter = &fb})
	fill_path(c, &q, paint_color({0.9, 0.5, 0.1, 1}))
	layer_mask_begin(c)
	fill_path(c, &mq, paint_color(WHITE))
	layer_mask_end(c)
	layer_pop(c)
	restore(c)
	renderer_flush(&canvas_t.renderer, c)
	testing.expect(t, slice.equal(scene_t.backend.pixels[:], canvas_t.backend.pixels[:]), "rotated filtered Scene differs from Canvas")
}

// Rotated similarity transforms with device-grid filters keep exact sharpness
// (max diff 0 against unfiltered) and cut rotated filter regions cleanly.
@(test)
test_rotated_device_grid_and_region_cut :: proc(t: ^testing.T) {
	W, H :: 80, 80
	plain_t, filt_t: Effects_Target
	effects_open(&plain_t, W, H)
	defer effects_close(&plain_t)
	effects_open(&filt_t, W, H)
	defer effects_close(&filt_t)

	draw_shapes :: proc(c: ^Canvas) {
		p: Path
		path_init(&p)
		defer path_destroy(&p)
		path_rect(&p, -20, -12, 40, 24)
		fill_path(c, &p, paint_color({0.1, 0.4, 0.8, 1}))
		path_reset(&p)
		path_circle(&p, 0, 8, 9)
		fill_path(c, &p, paint_color({0.8, 0.2, 0.15, 1}))
	}

	xf := transform_multiply(transform_rotation(0.5235988), transform_translation(40, 40))

	// Unfiltered vs identity feOffset(0,0) with wide region: must be bit-identical.
	{
		c := &plain_t.canvas
		save(c)
		set_transform(c, xf)
		draw_shapes(c)
		restore(c)
		renderer_flush(&plain_t.renderer, c)
	}
	{
		prims := [?]Filter_Primitive{{op = .Offset, dx = 0, dy = 0}}
		f := Filter{
			primitives = prims[:],
			srgb       = true,
			region     = {units = .User_Space_On_Use, x = -60, y = -60, w = 120, h = 120},
		}
		c := &filt_t.canvas
		save(c)
		set_transform(c, xf)
		layer_push(c, {filter = &f})
		draw_shapes(c)
		layer_pop(c)
		restore(c)
		renderer_flush(&filt_t.renderer, c)
	}
	max_diff := 0
	for a, i in plain_t.backend.pixels {
		max_diff = max(max_diff, abs(int(a) - int(filt_t.backend.pixels[i])))
	}
	testing.expect_value(t, max_diff, 0)

	// Tight rotated region cuts corners cleanly on the device grid.
	cut_t: Effects_Target
	effects_open(&cut_t, W, H)
	defer effects_close(&cut_t)
	{
		prims := [?]Filter_Primitive{{op = .Flood, color = {0, 0.8, 0.2, 1}}}
		f := Filter{
			primitives = prims[:],
			srgb       = true,
			region     = {units = .User_Space_On_Use, x = -10, y = -10, w = 20, h = 20},
		}
		c := &cut_t.canvas
		clear_rect(c, 0, 0, W, H, TRANSPARENT)
		save(c)
		set_transform(c, xf)
		layer_push(c, {filter = &f})
		draw_shapes(c)
		layer_pop(c)
		restore(c)
		renderer_flush(&cut_t.renderer, c)
	}
	center := cut_t.backend.pixels[(40 * W + 40) * 4:]
	testing.expect(t, center[1] > 180 && center[3] == 255)
	// Point at user (15, 0) -> outside [-10, 10]^2, inside old AABB!
	out_pt := transform_point(xf, 15, 0)
	ox, oy := int(out_pt.x), int(out_pt.y)
	outside := cut_t.backend.pixels[(oy * W + ox) * 4:]
	testing.expect_value(t, outside[3], u8(0))
}

// Blurred/filtered groups grow the off-screen cull box by their reach: shapes
// straddling the edge or just off-screen within blur reach stay (and bleed into
// the target in user-space buffers), while shapes beyond reach are culled.
@(test)
test_blurred_group_offscreen_culling :: proc(t: ^testing.T) {
	W, H :: 64, 64
	tgt: Effects_Target
	effects_open(&tgt, W, H)
	defer effects_close(&tgt)

	prims := [?]Filter_Primitive{{op = .Gaussian_Blur, std = {4, 1}}}
	f := Filter{primitives = prims[:], srgb = true}
	c := &tgt.canvas
	clear_rect(c, 0, 0, W, H, TRANSPARENT)
	save(c)
	set_transform(c, transform_skew_x(0.05))
	layer_push(c, {filter = &f})
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	// Straddles right edge (x = 58..70) + pure off-screen within reach (x = 66..76): both kept.
	path_rect(&p, 58, 16, 12, 32)
	fill_path(c, &p, paint_color({0.8, 0, 0, 1}))
	path_reset(&p)
	path_rect(&p, 66, 16, 10, 32)
	fill_path(c, &p, paint_color({0, 0, 1, 1}))
	// Far outside right edge (x = 120..140, beyond blur reach ~12 px): culled from scene draws.
	path_reset(&p)
	path_rect(&p, 120, 16, 20, 32)
	fill_path(c, &p, paint_color({0, 1, 0, 1}))
	layer_pop(c)
	restore(c)

	fills := 0
	for d in c.build.scene.draws {
		if _, is_fill := d.(Scene_Fill); is_fill {
			fills += 1
		}
	}
	testing.expect_value(t, fills, 2)

	renderer_flush(&tgt.renderer, c)
	// Edge pixel x=63 receives red from straddling shape + blue blur bleed from x=66..76, zero green.
	edge := tgt.backend.pixels[(32 * W + 63) * 4:]
	testing.expect(t, edge[0] > 0 && edge[1] == 0 && edge[2] > 0 && edge[3] > 0)
}

// Direct `Scene` construction with `Filter_Op.Draw` validates dependency order
// and rejects later-ordered filter draws or masks.
@(test)
test_scene_filter_draw :: proc(t: ^testing.T) {
	W, H :: 32, 32
	tg: Effects_Target
	effects_open(&tg, W, H)
	defer effects_close(&tg)

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	p_bg := effects_polygon(&s, {{0, 0}, {32, 0}, {32, 32}, {0, 32}})
	p_fg := effects_polygon(&s, {{8, 8}, {24, 8}, {24, 24}, {8, 24}})
	green := scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))
	red := scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))

	dr := scene_add_draws(&s, {Scene_Fill{path = p_fg, transform = id, look = green}})
	prims := [?]Filter_Primitive{{op = .Draw, image = 0}}
	fl := Filter{primitives = prims[:], srgb = true, region = {units = .User_Space_On_Use, x = 0, y = 0, w = 32, h = 32}}
	fid := scene_add_filter(&s, fl, draws = {dr})
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, filter = fid, transform = id})
	scene_draw(&s, Scene_Fill{path = p_bg, transform = id, look = red})
	scene_draw(&s, Layer_Pop{})
	p := effects_record(&tg, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)
	px := tg.backend.pixels[:]
	at :: proc(px: []u8, x, y: int) -> [4]u8 {
		i := (y * W + x) * 4
		return {px[i], px[i + 1], px[i + 2], px[i + 3]}
	}
	testing.expect_value(t, at(px, 16, 16), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, at(px, 4, 4).a, 0)

	// A mask's draw range naming a filter whose draw range starts after the mask's
	// range fails dependency checking.
	scene_clear(&s)
	id = scene_add_transform(&s, TRANSFORM_IDENTITY)
	p_bg = effects_polygon(&s, {{0, 0}, {32, 0}, {32, 32}, {0, 32}})
	red = scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))
	later_dr := scene_add_draws(&s, {Scene_Fill{path = p_bg, transform = id, look = red}})
	bad_fid := scene_add_filter(&s, fl, draws = {later_dr})
	mask_start := u32(len(s.draws))
	mk_draws := scene_add_draws(&s, {
		Layer_Push{opacity = 1, isolated = true, filter = bad_fid, transform = id},
		Scene_Fill{path = p_bg, transform = id, look = red},
		Layer_Pop{},
	})
	append(&s.masks, Scene_Mask{draws = mk_draws, read = .Alpha})
	// Put mask draws physically before later_dr? Here mk_draws starts at mask_start >= later_dr.end;
	// test the reverse order by placing bad_dr after mk_draws via manual Range.
	s.filter_draws[len(s.filter_draws) - 1] = {mk_draws.start + mk_draws.count, 0}
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Dependency_Order, .Draws, int(mask_start)})
}

// Multi-filter chain in direct `Scene` (`Layer_Push.filter_count`) matches
// `Canvas` `Layer_Params.filters` under both identity and rotation, and
// `scene_check` rejects an out-of-range `filter_count`.
@(test)
test_scene_filter_chain_match_canvas :: proc(t: ^testing.T) {
	W, H :: 64, 64
	scene_t, canvas_t: Effects_Target
	effects_open(&scene_t, W, H)
	defer effects_close(&scene_t)
	effects_open(&canvas_t, W, H)
	defer effects_close(&canvas_t)

	p0 := [?]Filter_Primitive{{op = .Color_Matrix, color_matrix = color_matrix_brightness(0.5).m}}
	p1 := [?]Filter_Primitive{{op = .Color_Matrix, color_matrix = color_matrix_invert(1).m}}
	fls := [2]Filter {
		{primitives = p0[:], srgb = true, region = {units = .User_Space_On_Use, x = 8, y = 8, w = 48, h = 48}},
		{primitives = p1[:], srgb = true, region = {units = .User_Space_On_Use, x = 0, y = 0, w = 64, h = 64}},
	}
	xf := transform_multiply(transform_rotation(0.4), transform_translation(32, 32))
	box := [4]Vec2{{-16, -16}, {16, -16}, {16, 16}, {-16, 16}}

	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, xf)
	poly := effects_polygon(&s, box[:])
	look := scene_look(scene_add_paint(&s, Scene_Solid{{0.2, 0.6, 0.4, 1}}))
	f0 := scene_add_filter(&s, fls[0])
	_ = scene_add_filter(&s, fls[1])
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, filter = f0, filter_count = 2, transform = id})
	scene_draw(&s, Scene_Fill{path = poly, transform = id, look = look})
	scene_draw(&s, Layer_Pop{})
	p := effects_record(&scene_t, &s)
	testing.expectf(t, p.error == .None, "scene: %v", p)

	c := &canvas_t.canvas
	q: Path
	path_init(&q)
	defer path_destroy(&q)
	effects_path(&q, box[:])
	save(c)
	set_transform(c, xf)
	layer_push(c, {filters = fls[:]})
	fill_path(c, &q, paint_color({0.2, 0.6, 0.4, 1}))
	layer_pop(c)
	restore(c)
	renderer_flush(&canvas_t.renderer, c)
	testing.expect(t, slice.equal(scene_t.backend.pixels[:], canvas_t.backend.pixels[:]), "multi-filter Scene differs from Canvas")

	// filter_count exceeding len(s.filters) is rejected by scene_check.
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, filter = f0, filter_count = 3, transform = id})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, scene_check(&s), Scene_Problem{.Handle_Out_Of_Range, .Draws, 3})
}
