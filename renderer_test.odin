package ovg

import "core:testing"

import "deps:oksl"

// A canvas whose frames are taken and rendered later draws what the same
// canvas flushed draws: gradients (ramp images made across frames),
// device images, blurred layers.

@(private = "file")
Taken_Scene :: struct {
	path:   Path,
	image:  Image,
	pixels: [16 * 16 * 4]u8,
}

@(private = "file")
taken_scene_draw :: proc(s: ^Taken_Scene, r: ^Renderer, c: ^Canvas, frame: int) {
	set_size(c, 64, 48)
	reset(c)
	clear_rect(c, 0, 0, 64, 48, rgb(10, 20, 30))
	if !image_valid(s.image) {
		for &p, i in s.pixels {
			p = u8(i * 7)
		}
		s.image, _ = renderer_make_image(r, image_source_rgba(s.pixels[:], 16, 16), {.Premultiplied})
	}
	// A gradient whose stops change every other frame.
	// On the temp allocator, not the stack: the canvas outlives this proc, and
	// Odin warns that fill_path may keep the stops (it copies them, as
	// test_gradient_stops_not_retained shows).
	stops := new_clone([3]Gradient_Stop{{0, rgb(255, 0, 0)}, {0.5, rgba(0, 255, 0, 128)}, {1, rgb(0, u8(frame / 2 * 60), 255)}}, context.temp_allocator)
	path_reset(&s.path)
	path_rect(&s.path, 4, 4, 40, 30)
	fill_path(c, &s.path, paint_linear_gradient_stops(4, 4, 44, 34, stops[:]))
	// A blurred layer with the image in it.
	layer_push(c, {blur = 2, opacity = 0.8})
	path_reset(&s.path)
	path_rect(&s.path, f32(20 + frame), 10, 24, 24)
	fill_path(c, &s.path, paint_image(s.image, f32(20 + frame), 10, 24, 24, 0))
	layer_pop(c)
}

@(test)
test_taken_matches_flushed :: proc(t: ^testing.T) {
	direct: Software_Backend
	software_backend_init(&direct)
	defer software_backend_destroy(&direct)
	r_direct: Renderer
	renderer_init(&r_direct, software_backend(&direct))
	defer renderer_destroy(&r_direct)
	dc: Canvas
	canvas_init(&dc, renderer_target(&r_direct))
	defer canvas_destroy(&dc)
	ds: Taken_Scene
	defer path_destroy(&ds.path)
	defer image_destroy(&r_direct, ds.image)

	played: Software_Backend
	software_backend_init(&played)
	defer software_backend_destroy(&played)
	r_played: Renderer
	renderer_init(&r_played, software_backend(&played))
	defer renderer_destroy(&r_played)
	rc: Canvas
	canvas_init(&rc, renderer_target(&r_played))
	defer canvas_destroy(&rc)
	rs: Taken_Scene
	defer path_destroy(&rs.path)
	defer image_destroy(&r_played, rs.image)
	f: Frame
	defer frame_destroy(&f)

	for frame in 0 ..< 6 {
		taken_scene_draw(&ds, &r_direct, &dc, frame)
		renderer_flush(&r_direct, &dc)
		taken_scene_draw(&rs, &r_played, &rc, frame)
		canvas_take(&rc, &f)
		renderer_render(&r_played, &f)
		testing.expect_value(t, len(played.pixels), len(direct.pixels))
		testing.expectf(t, string(played.pixels) == string(direct.pixels), "frame %d differs", frame)
	}
}

// Two canvases of a renderer, each image id carrying its canvas's owner.
@(private = "file")
Two_Canvases :: struct {
	backend: Software_Backend,
	r:       Renderer,
	a, b:    Canvas,
	ta, tb:  Target,
}

@(private = "file")
two_open :: proc(s: ^Two_Canvases) {
	software_backend_init(&s.backend)
	renderer_init(&s.r, software_backend(&s.backend))
	s.ta, s.tb = renderer_target(&s.r), renderer_target(&s.r)
	canvas_init(&s.a, s.ta)
	canvas_init(&s.b, s.tb)
	set_size(&s.a, 4, 4)
	set_size(&s.b, 4, 4)
}

@(private = "file")
two_close :: proc(s: ^Two_Canvases) {
	canvas_destroy(&s.a)
	canvas_destroy(&s.b)
	renderer_destroy(&s.r)
	software_backend_destroy(&s.backend)
}

// renderer_release_canvas frees what a canvas made (its own programs),
// not shared programs or device images; a later canvas gets a new
// owner so released program ids name nothing.
@(test)
test_renderer_release_canvas :: proc(t: ^testing.T) {
	s: Two_Canvases
	two_open(&s)
	defer two_close(&s)
	fill := test_fill_module({1, 0, 0, 1})
	defer oksl.destroy(fill)
	pa, _ := create_program(&s.a, {cpu = fill})
	img, _ := renderer_create_target(&s.r, 2, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&s.r, img)
	renderer_flush(&s.r, &s.a)
	testing.expect(t, renderer_program(&s.r, pa) != {})

	renderer_release_canvas(&s.r, s.ta.owner)
	testing.expect_value(t, renderer_program(&s.r, pa), Backend_Program{})
	_, kept := image_store_get(&s.r.images, img)
	testing.expect(t, kept)
	next := renderer_target(&s.r)
	testing.expect(t, next.owner > s.tb.owner, "owners aren't reused")
}

// Canvases registering one key share one backend program, which outlives a
// canvas's delete and release.
@(test)
test_renderer_shared_program :: proc(t: ^testing.T) {
	s: Two_Canvases
	two_open(&s)
	defer two_close(&s)
	fill := test_fill_module({1, 0, 0, 1})
	defer oksl.destroy(fill)
	pa, _ := create_program_shared(&s.a, {cpu = fill}, 3)
	pb, _ := create_program_shared(&s.b, {cpu = fill}, 3)
	ia, _ := renderer_create_target(&s.r, 2, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&s.r, ia)
	ib, _ := renderer_create_target(&s.r, 2, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&s.r, ib)
	run_program(&s.a, pa, ia, nil)
	run_program(&s.b, pb, ib, nil)
	renderer_flush(&s.r, &s.a)
	renderer_flush(&s.r, &s.b)
	ba, bb := renderer_program(&s.r, pa), renderer_program(&s.r, pb)
	testing.expect(t, ba != {} && ba == bb, "both name one backend program")
	testing.expect_value(t, len(s.r.program_keys), 1)

	delete_program(&s.a, pa)
	renderer_flush(&s.r, &s.a)
	renderer_release_canvas(&s.r, s.ta.owner)
	run_program(&s.b, pb, ib, nil)
	renderer_flush(&s.r, &s.b)
	px, ok := renderer_image_pixels(&s.r, ib)
	testing.expect(t, ok && px.data[0] == 255 && px.data[3] == 255, "the shared program still runs")
}

// renderer_apply_canvas applies a direct canvas's programs before its frame
// draws, reporting backend program creation failures.
@(test)
test_renderer_apply_canvas :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 4, 4)
	blue: [4 * 4 * 4]u8
	for i := 0; i < len(blue); i += 4 {
		blue[i + 2], blue[i + 3] = 255, 255
	}
	id, err := renderer_make_image(&r, image_source_rgba(blue[:], 4, 4), {.Premultiplied})
	defer image_destroy(&r, id)
	testing.expect_value(t, err, Error.None)
	prog, _ := create_program(&c, {spirv = {1, 2, 3, 4}})
	failures: [dynamic]Render_Failure
	defer delete(failures)
	testing.expect_value(t, renderer_apply_canvas(&r, &c, &failures), Error.Unsupported_Operation)
	testing.expect(t, len(failures) == 1 && failures[0].program == prog)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(&c, &p, paint_image(id, 0, 0, 4, 4, 0))
	testing.expect_value(t, renderer_flush(&r, &c), Error.None)
	testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, [4]u8{0, 0, 255, 255})
}

// renderer_make_image makes an image on the render thread directly
// without storing pixels on the canvas's frame.
@(test)
test_renderer_make_image :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 4, 4)
	green: [4 * 4 * 4]u8
	for i := 0; i < len(green); i += 4 {
		green[i + 1], green[i + 3] = 200, 255
	}
	id, err := renderer_make_image(&r, image_source_rgba(green[:], 4, 4), {.Premultiplied})
	defer image_destroy(&r, id)
	testing.expect_value(t, err, Error.None)
	src, made := renderer_image_pixels(&r, id)
	testing.expect(t, made && src.data[1] == 200)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(&c, &p, paint_image(id, 0, 0, 4, 4, 0))
	testing.expect_value(t, renderer_flush(&r, &c), Error.None)
	testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, [4]u8{0, 200, 0, 255})
}
