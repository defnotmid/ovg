package ovg

import "core:testing"

// A canvas whose frames are taken and rendered later draws what the same
// canvas flushed draws: gradients (ramp images made and released across
// frames), shared and updated images, blurred layers from the pool.

@(private = "file")
Taken_Scene :: struct {
	path:   Path,
	image:  Image_Id,
	pixels: [16 * 16 * 4]u8,
}

@(private = "file")
taken_scene_draw :: proc(s: ^Taken_Scene, c: ^Canvas, frame: int) {
	set_size(c, 64, 48)
	reset(c)
	clear_rect(c, 0, 0, 64, 48, rgb(10, 20, 30))
	if !image_id_valid(s.image) {
		for &p, i in s.pixels {
			p = u8(i * 7)
		}
		s.image, _ = create_image_shared(c, image_source_rgba(s.pixels[:], 16, 16), 1, stable = true, flags = {.Premultiplied})
	}
	// A gradient whose stops change every other frame (new ramps, old
	// ones released).
	stops := [3]Gradient_Stop{{0, rgb(255, 0, 0)}, {0.5, rgba(0, 255, 0, 128)}, {1, rgb(0, u8(frame / 2 * 60), 255)}}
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
	f: Frame
	defer frame_destroy(&f)

	for frame in 0 ..< 6 {
		taken_scene_draw(&ds, &dc, frame)
		renderer_flush(&r_direct, &dc)
		taken_scene_draw(&rs, &rc, frame)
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

// Canvases naming one key share one backing: each holds an id of its own
// owner, deleting one drops only that canvas's name for it, and
// renderer_release frees the backing at once. A keyed id can't be
// reallocated.
@(test)
test_renderer_keyed_shared :: proc(t: ^testing.T) {
	s: Two_Canvases
	two_open(&s)
	defer two_close(&s)
	pixels: [4 * 4 * 4]u8
	for &p, i in pixels {
		p = u8(i * 3)
	}
	src := image_source_rgba(pixels[:], 4, 4)
	ia, _ := create_image_shared(&s.a, src, 7, stable = true)
	ib, _ := create_image_shared(&s.b, src, 7, stable = true, flags = {.Nearest})
	testing.expect_value(t, image_id_owner(ia), s.ta.owner)
	testing.expect_value(t, image_id_owner(ib), s.tb.owner)
	testing.expect_value(t, realloc_image(&s.a, ia, 8, 8, .RGBA8), Error.Unsupported_Operation)
	testing.expect_value(t, renderer_flush(&s.r, &s.a), Error.None)
	testing.expect_value(t, renderer_flush(&s.r, &s.b), Error.None)
	ea, a_ok := image_store_get(&s.r.images, ia)
	eb, b_ok := image_store_get(&s.r.images, ib)
	testing.expect(t, a_ok && b_ok)
	testing.expect(t, raw_data(ea.image.pixels) == raw_data(eb.image.pixels), "both name one backing")
	// Each canvas samples it by its own flags.
	testing.expect(t, .Nearest not_in ea.info.flags && .Nearest in eb.info.flags)
	testing.expect_value(t, len(s.r.images.keys), 1)

	delete_image(&s.a, ia)
	renderer_flush(&s.r, &s.a)
	_, a_kept := image_store_get(&s.r.images, ia)
	_, b_kept := image_store_get(&s.r.images, ib)
	testing.expect(t, !a_kept && b_kept, "deleting a keyed id drops only that canvas's name")

	renderer_release(&s.r, 7)
	_, b_after := image_store_get(&s.r.images, ib)
	testing.expect(t, !b_after, "renderer_release frees the backing")
	testing.expect_value(t, len(s.r.images.keys), 0)
}

// A key made at one size can't be named at another: the frame's apply
// reports it, and the id draws nothing.
@(test)
test_renderer_keyed_mismatch :: proc(t: ^testing.T) {
	s: Two_Canvases
	two_open(&s)
	defer two_close(&s)
	ia, _ := create_image_shared_empty(&s.a, 9, 4, 4, .RGBA8)
	testing.expect_value(t, renderer_flush(&s.r, &s.a), Error.None)
	ib, _ := create_image_shared_empty(&s.b, 9, 2, 2, .RGBA8)
	failures: [dynamic]Render_Failure
	defer delete(failures)
	testing.expect_value(t, renderer_flush(&s.r, &s.b, 0, &failures), Error.Image_Update_With_Different_Format)
	testing.expect(t, len(failures) == 1 && failures[0].image == ib)
	_, a_ok := image_store_get(&s.r.images, ia)
	_, b_ok := image_store_get(&s.r.images, ib)
	testing.expect(t, a_ok && !b_ok)
}

// renderer_release_canvas frees what a canvas made, not the keyed backings
// other canvases name; a later canvas gets a new owner, so the released
// ids name nothing.
@(test)
test_renderer_release_canvas :: proc(t: ^testing.T) {
	s: Two_Canvases
	two_open(&s)
	defer two_close(&s)
	plain, _ := create_image_empty(&s.a, 2, 2, .RGBA8)
	_, _ = create_image_shared_empty(&s.a, 5, 2, 2, .RGBA8)
	kb, _ := create_image_shared_empty(&s.b, 5, 2, 2, .RGBA8)
	renderer_flush(&s.r, &s.a)
	renderer_flush(&s.r, &s.b)
	_, made := image_store_get(&s.r.images, plain)
	testing.expect(t, made)

	renderer_release_canvas(&s.r, s.ta.owner)
	_, plain_kept := image_store_get(&s.r.images, plain)
	_, kb_kept := image_store_get(&s.r.images, kb)
	testing.expect(t, !plain_kept && kb_kept)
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
	red := [4]u8{255, 0, 0, 255}
	pa, _ := create_program_shared(&s.a, {cpu = test_program_fill, cpu_user = &red}, 3)
	pb, _ := create_program_shared(&s.b, {cpu = test_program_fill, cpu_user = &red}, 3)
	ia, _ := create_image_empty(&s.a, 2, 2, .RGBA8, {.Premultiplied})
	ib, _ := create_image_empty(&s.b, 2, 2, .RGBA8, {.Premultiplied})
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

// renderer_apply_canvas makes a direct canvas's images and programs before
// its frame draws: an image made empty is written once on the render side
// and drawn, the canvas's frame holding none of its pixels, and a program
// the backend can't make fails there. A mipmapped image takes only whole
// updates.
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
	id, _ := create_image_empty(&c, 4, 4, .RGBA8, {.Premultiplied})
	_, made := renderer_image_pixels(&r, id)
	testing.expect(t, !made, "nothing is made before the apply")
	prog, _ := create_program(&c, {spirv = {1, 2, 3, 4}})
	failures: [dynamic]Render_Failure
	defer delete(failures)
	testing.expect_value(t, renderer_apply_canvas(&r, &c, &failures), Error.Unsupported_Operation)
	testing.expect(t, len(failures) == 1 && failures[0].program == prog)
	testing.expect_value(t, renderer_update_image(&r, id, image_source_rgba(blue[:], 4, 4), 0, 0), Error.None)
	testing.expect_value(t, len(c.images.pixels), 0)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(&c, &p, paint_image(id, 0, 0, 4, 4, 0))
	testing.expect_value(t, renderer_flush(&r, &c), Error.None)
	testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, [4]u8{0, 0, 255, 255})

	mips, _ := create_image_empty(&c, 4, 4, .RGBA8, {.Premultiplied, .Generate_Mipmaps})
	renderer_apply_canvas(&r, &c)
	testing.expect_value(t, renderer_update_image(&r, mips, image_source_rgba(blue[:16], 2, 2), 1, 1), Error.Unsupported_Operation)
	testing.expect_value(t, renderer_update_image(&r, mips, image_source_rgba(blue[:], 4, 4), 0, 0), Error.None)
}

// renderer_create_image makes a direct canvas's image now, written once:
// the canvas's frame never holds its pixels, and it draws as create_image's
// does.
@(test)
test_renderer_create_image :: proc(t: ^testing.T) {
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
	id, err := renderer_create_image(&r, &c, image_source_rgba(green[:], 4, 4), {.Premultiplied})
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, cap(c.images.pixels), 0)
	src, made := renderer_image_pixels(&r, id)
	testing.expect(t, made && src.data[1] == 200)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(&c, &p, paint_image(id, 0, 0, 4, 4, 0))
	testing.expect_value(t, renderer_flush(&r, &c), Error.None)
	testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, [4]u8{0, 200, 0, 255})
	testing.expect_value(t, cap(c.images.pixels), 0)
}
