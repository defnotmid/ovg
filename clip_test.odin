package ovg

import "core:testing"

// A software canvas `w x h` for clip tests.
@(private = "file")
Clip_Target :: struct {
	backend: Software_Backend,
	renderer: Renderer,
	canvas:  Canvas,
}

@(private = "file")
clip_open :: proc(t: ^Clip_Target, w, h: u32) {
	software_backend_init(&t.backend)
	renderer_init(&t.renderer, software_backend(&t.backend))
	canvas_init(&t.canvas, renderer_target(&t.renderer))
	set_size(&t.canvas, w, h)
}

@(private = "file")
clip_close :: proc(t: ^Clip_Target) {
	canvas_destroy(&t.canvas)
	renderer_destroy(&t.renderer)
	software_backend_destroy(&t.backend)
}

@(private = "file")
clip_px :: proc(t: ^Clip_Target, x, y: int) -> [4]f32 {
	i := (y * int(t.backend.width) + x) * 4
	p := t.backend.pixels
	return {f32(p[i]), f32(p[i + 1]), f32(p[i + 2]), f32(p[i + 3])} / 255
}

@(private = "file")
clip_polygon :: proc(p: ^Path, pts: []Vec2) {
	path_reset(p)
	path_move_to(p, pts[0].x, pts[0].y)
	for q in pts[1:] {
		path_line_to(p, q.x, q.y)
	}
	path_close(p)
}

// The worst difference, in levels, between the target and white at
// `want(x, y)` coverage over black.
@(private = "file")
clip_worst :: proc(t: ^Clip_Target, w, h: int, want: proc(x, y: int) -> f32) -> f32 {
	worst: f32
	for y in 0 ..< h {
		for x in 0 ..< w {
			a := want(x, y)
			got := clip_px(t, x, y)
			worst = max(worst, abs(got.r - a), abs(got.g - a), abs(got.b - a), abs(got.a - 1))
		}
	}
	return worst * 255
}

@(private = "file")
CLIP_TRI :: [3]Vec2{{1.5, 2}, {21, 4.5}, {6, 20.5}}
@(private = "file")
CLIP_RECT :: [4]Vec2{{4.5, 3.25}, {17.75, 3.25}, {17.75, 22}, {4.5, 22}}

// Draws under a path clip take its exact coverage; nested, the product of
// each clip's; and `restore` drops them.
@(test)
test_clip_path_coverage :: proc(t: ^testing.T) {
	W, H :: 24, 24
	for nested in ([2]bool{false, true}) {
		tg: Clip_Target
		clip_open(&tg, W, H)
		c := &tg.canvas
		p: Path
		path_init(&p)
		clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
		save(c)
		tri := CLIP_TRI
		clip_polygon(&p, tri[:])
		clip_path(c, &p)
		if nested {
			rect := CLIP_RECT
			clip_polygon(&p, rect[:])
			clip_path(c, &p)
		}
		path_reset(&p)
		path_rect(&p, 0, 0, W, H)
		fill_path(c, &p, paint_color({1, 1, 1, 1}))
		restore(c)
		// Unclipped after the restore: a rectangle off the clips.
		path_reset(&p)
		path_rect(&p, 22, 22, 2, 2)
		fill_path(c, &p, paint_color({1, 1, 1, 1}))
		renderer_flush(&tg.renderer, c)
		want := proc(x, y: int) -> f32 {
			if x >= 22 && y >= 22 {
				return 1
			}
			tri := CLIP_TRI
			return pixel_area(tri[:], x, y)
		}
		if nested {
			want = proc(x, y: int) -> f32 {
				if x >= 22 && y >= 22 {
					return 1
				}
				tri, rect := CLIP_TRI, CLIP_RECT
				return pixel_area(tri[:], x, y) * pixel_area(rect[:], x, y)
			}
		}
		worst := clip_worst(&tg, W, H, want)
		testing.expectf(t, worst <= 1, "clip (nested %v) is %.2f levels from exact", nested, worst)
		path_destroy(&p)
		clip_close(&tg)
	}
}

// A clip still held when the frame ends clips the next frame too.
@(test)
test_clip_path_across_flush :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	save(c)
	tri := CLIP_TRI
	clip_polygon(&p, tri[:])
	clip_path(c, &p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	renderer_flush(&tg.renderer, c)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	path_reset(&p)
	path_rect(&p, 0, 0, W, H)
	fill_path(c, &p, paint_color({1, 1, 1, 1}))
	renderer_flush(&tg.renderer, c)
	restore(c)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		tri := CLIP_TRI
		return pixel_area(tri[:], x, y)
	})
	testing.expectf(t, worst <= 1, "carried clip is %.2f levels from exact", worst)
}

// Clips one after another share their images by lifetime: where a
// backend's images are their own memory (the GPU's), a strip clip's image
// serves the next strip once the first is done; the outer clip's stays
// while its strips read it. Every draw is still cut exactly by its chain.
@(test)
test_clip_path_lifetimes :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	save(c)
	clip_polygon(&p, {{0, 0.5}, {20.5, 0.5}, {20.5, 24}, {0, 24}})
	clip_path(c, &p)
	for k in 0 ..< 6 {
		x := f32(k * 4) + 0.5
		save(c)
		clip_polygon(&p, {{x, 1}, {x + 3, 1.5}, {x + 3, 23}, {x, 23}})
		clip_path(c, &p)
		path_reset(&p)
		path_rect(&p, 0, 0, W, H)
		fill_path(c, &p, paint_color({1, 1, 1, 1}))
		restore(c)
	}
	restore(c)
	f: Frame
	canvas_take(c, &f)
	defer frame_destroy(&f)
	uses := make([dynamic][2]int)
	defer delete(uses)
	frame_target_lifetimes(frame_backend_view(&f, nil), &uses)
	// Verify at most 2 clip targets overlap at once (outer + 1 inner strip).
	peak := 0
	for k in 0 ..< len(f.commands) {
		live := 0
		for u in uses {
			if u[0] >= 0 && k >= u[0] && k <= u[1] {
				live += 1
			}
		}
		peak = max(peak, live)
	}
	testing.expect_value(t, len(uses), 7)
	testing.expectf(t, peak == 2, "%d live clip images for 7 clips", peak)
	renderer_render(&tg.renderer, &f)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		outer := [4]Vec2{{0, 0.5}, {20.5, 0.5}, {20.5, 24}, {0, 24}}
		a: f32
		for k in 0 ..< 6 {
			s := f32(k * 4) + 0.5
			strip := [4]Vec2{{s, 1}, {s + 3, 1.5}, {s + 3, 23}, {s, 23}}
			a += pixel_area(strip[:], x, y)
		}
		return a * pixel_area(outer[:], x, y)
	})
	testing.expectf(t, worst <= 1, "clips sharing images are %.2f levels from exact", worst)
}

// Draws one after another, each under its own clip (a stroke, then a
// fill, then a kept shape), each take theirs.
@(test)
test_clip_path_in_turn :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	q: Path
	path_init(&q)
	defer path_destroy(&q)
	path_rect(&q, 0, 18, W, 6)
	kept, built := shape_from_path(&q)
	testing.expect(t, built)
	defer shape_destroy(&kept)
	rect := CLIP_RECT
	for k in 0 ..< 3 {
		save(c)
		clip_polygon(&p, rect[:])
		clip_path(c, &p)
		path_reset(&p)
		switch k {
		case 0:
			path_move_to(&p, 0, 8)
			path_line_to(&p, W, 8)
			sp := paint_color({1, 1, 1, 1})
			sp.stroke.line_width = 2
			stroke_path(c, &p, sp)
		case 1:
			path_rect(&p, 0, 11, W, 5)
			fill_path(c, &p, paint_color({1, 1, 1, 1}))
		case 2:
			fill_shape(c, &kept, paint_color({1, 1, 1, 1}))
		}
		restore(c)
	}
	renderer_flush(&tg.renderer, c)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		rect := CLIP_RECT
		a := [4]Vec2{{0, 7}, {24, 7}, {24, 9}, {0, 9}}
		b := [4]Vec2{{0, 11}, {24, 11}, {24, 16}, {0, 16}}
		d := [4]Vec2{{0, 18}, {24, 18}, {24, 24}, {0, 24}}
		return (pixel_area(a[:], x, y) + pixel_area(b[:], x, y) + pixel_area(d[:], x, y)) * pixel_area(rect[:], x, y)
	})
	testing.expectf(t, worst <= 1, "clips in turn are %.2f levels from exact", worst)
}

// A clip that is a rectangle on whole pixels narrows its draws' scissor:
// no image.
@(test)
test_clip_path_whole_pixels :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	save(c)
	translate(c, 1, 2)
	clip_polygon(&p, {{2, 1}, {12, 1}, {12, 9}, {2, 9}})
	clip_path(c, &p)
	reset_transform(c)
	path_reset(&p)
	path_rect(&p, 0, 0, W, H)
	fill_path(c, &p, paint_color({1, 1, 1, 1}))
	restore(c)
	f: Frame
	canvas_take(c, &f)
	defer frame_destroy(&f)
	testing.expectf(t, len(f.frame_images) == 0, "%d clip images for a whole-pixel rectangle", len(f.frame_images))
	renderer_render(&tg.renderer, &f)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		return 1 if x >= 3 && x < 13 && y >= 3 && y < 11 else 0
	})
	testing.expectf(t, worst <= 0, "whole-pixel clip is %.2f levels off", worst)
}

// A 1:1 image under a clip (the software backend's direct copy can't cut
// it) takes the clip's coverage.
@(test)
test_clip_path_image :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	px := make([]u8, W * H * 4)
	defer delete(px)
	for i in 0 ..< W * H * 4 {
		px[i] = 255
	}
	img, err := renderer_make_image(&tg.renderer, {.RGBA8, px, W, H, 0}, {.Premultiplied})
	defer image_destroy(&tg.renderer, img)
	testing.expect_value(t, err, Error.None)
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	save(c)
	tri := CLIP_TRI
	clip_polygon(&p, tri[:])
	clip_path(c, &p)
	path_reset(&p)
	path_rect(&p, 0, 0, W, H)
	fill_path(c, &p, paint_image(img, 0, 0, W, H, 0))
	restore(c)
	renderer_flush(&tg.renderer, c)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		tri := CLIP_TRI
		return pixel_area(tri[:], x, y)
	})
	testing.expectf(t, worst <= 1, "clipped image is %.2f levels from exact", worst)
}

// A clip that is an axis-aligned rectangle off whole pixels narrows its
// draws' scissor, which covers each pixel by its overlap exactly (at any
// pixel ratio): no image.
@(test)
test_clip_path_rect :: proc(t: ^testing.T) {
	W, H :: 24, 24
	for dpi in ([2]f32{1, 2}) {
		tg: Clip_Target
		clip_open(&tg, W, H)
		defer clip_close(&tg)
		c := &tg.canvas
		set_size(c, W, H, dpi)
		p: Path
		path_init(&p)
		defer path_destroy(&p)
		clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
		save(c)
		rect := CLIP_RECT
		clip_polygon(&p, rect[:])
		clip_path(c, &p)
		path_reset(&p)
		path_rect(&p, 0, 0, W, H)
		fill_path(c, &p, paint_color({1, 1, 1, 1}))
		restore(c)
		f: Frame
		canvas_take(c, &f)
		defer frame_destroy(&f)
		testing.expectf(t, len(f.frame_images) == 0, "%d clip images for a rectangle", len(f.frame_images))
		renderer_render(&tg.renderer, &f)
		worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
			rect := CLIP_RECT
			return pixel_area(rect[:], x, y)
		})
		testing.expectf(t, worst <= 1, "rectangle clip at pixel ratio %v is %.2f levels from exact", dpi, worst)
	}
}

// An image drawn scaled and off whole pixels (not the software backend's
// direct copy, its texels interpolated) under a clip takes the clip's
// coverage.
@(test)
test_clip_path_image_scaled :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	px := make([]u8, 7 * 5 * 4)
	defer delete(px)
	for i in 0 ..< len(px) {
		px[i] = 255
	}
	img, err := renderer_make_image(&tg.renderer, {.RGBA8, px, 7, 5, 0}, {.Premultiplied})
	defer image_destroy(&tg.renderer, img)
	testing.expect_value(t, err, Error.None)
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	save(c)
	tri := CLIP_TRI
	clip_polygon(&p, tri[:])
	clip_path(c, &p)
	path_reset(&p)
	path_rect(&p, -0.5, -0.25, 25, 25)
	fill_path(c, &p, paint_image(img, -0.5, -0.25, 25, 25, 0))
	restore(c)
	renderer_flush(&tg.renderer, c)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		tri := CLIP_TRI
		return pixel_area(tri[:], x, y)
	})
	testing.expectf(t, worst <= 1, "clipped scaled image is %.2f levels from exact", worst)
}

// A layer is clipped as a whole: under a rectangle on whole pixels, what
// its blur spreads into the rectangle from outside it shows, and nothing
// outside the rectangle does.
@(test)
test_clip_path_layer_whole :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	save(c)
	path_rect(&p, 8, 0, 8, H)
	clip_path(c, &p)
	layer_push(c, {blur = 2})
	path_reset(&p)
	path_rect(&p, 0, 0, 8, H)
	fill_path(c, &p, paint_color({1, 1, 1, 1}))
	layer_pop(c)
	restore(c)
	renderer_flush(&tg.renderer, c)
	inside, outside := clip_px(&tg, 8, 12), clip_px(&tg, 6, 12)
	testing.expectf(t, inside.r > 0.3, "the blur inside the clip is %v", inside.r)
	testing.expectf(t, outside.r == 0, "outside the clip is %v", outside.r)
}

// A clip that covers whole everything drawn under it cuts nothing: no
// image, its draws unclipped (and still exact); one that cuts keeps its.
@(test)
test_clip_path_covering :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tg: Clip_Target
	clip_open(&tg, W, H)
	defer clip_close(&tg)
	c := &tg.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, {0, 0, 0, 1})
	save(c)
	// A big triangle around a small square drawn inside it.
	clip_polygon(&p, {{-10, -10.5}, {40, 0.5}, {0.5, 40}})
	clip_path(c, &p)
	path_reset(&p)
	path_rect(&p, 2.5, 2.5, 6, 6)
	fill_path(c, &p, paint_color({1, 1, 1, 1}))
	restore(c)
	f: Frame
	canvas_take(c, &f)
	defer frame_destroy(&f)
	testing.expectf(t, len(f.frame_images) == 0, "%d clip images for a covering clip", len(f.frame_images))
	renderer_render(&tg.renderer, &f)
	worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
		sq := [4]Vec2{{2.5, 2.5}, {8.5, 2.5}, {8.5, 8.5}, {2.5, 8.5}}
		return pixel_area(sq[:], x, y)
	})
	testing.expectf(t, worst <= 1, "covering clip is %.2f levels from exact", worst)
}

// Fractional axis-aligned clips and scissors intersect exact coverage over
// `pixel ∩ scissor` so shared fractional edges apply one coverage ramp
// instead of squaring it (including non-rectangular paths, kept shapes, and
// single-draw pass-through isolated layers, while multi-draw isolated layers
// still composite once without edge conflation).
@(test)
test_clip_rect_on_rect_no_double_coverage :: proc(t: ^testing.T) {
	W, H :: 24, 24
	// 1 & 3: Clip_Path [0, 0, 20.78, 20.78] over matching Scene_Fill [0, 0, 20.78, 20.78],
	// both directly and wrapped in an identity isolated Layer_Push.
	for with_layer in ([2]bool{false, true}) {
		tg: Clip_Target
		clip_open(&tg, W, H)
		defer clip_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		rect := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {20.78, 0}, {20.78, 20.78}, {0, 20.78}})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {1, 1, 1, 1}})
		scene_draw(&s, Clip_Push{shape = Clip_Path{path = rect, transform = id}})
		if with_layer {
			scene_draw(&s, Layer_Push{opacity = 1, isolated = true})
		}
		red := scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = rect, transform = id, look = scene_look(red)})
		if with_layer {
			scene_draw(&s, Layer_Pop{})
		}
		scene_draw(&s, Clip_Pop{})
		testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
		renderer_flush(&tg.renderer, &tg.canvas)
		edge := clip_px(&tg, 20, 10)
		corner := clip_px(&tg, 20, 20)
		// Exact coverage at (20, 10) is 0.78 -> green/blue = 0.22 (NOT 0.78^2 = 0.6084 -> 0.3916).
		// Exact coverage at (20, 20) is 0.78^2 = 0.6084 -> green/blue = 0.3916 (NOT 0.78^4).
		testing.expectf(t, abs(edge.g - 0.22) * 255 <= 1 && abs(edge.b - 0.22) * 255 <= 1, "shared edge (layer=%v) got %v, want gb=0.22", with_layer, edge)
		testing.expectf(t, abs(corner.g - (1 - 0.78 * 0.78)) * 255 <= 1, "shared corner (layer=%v) got %v, want gb=%.4f", with_layer, corner, 1 - 0.78 * 0.78)
	}
	// 2: Fractional Clip_Path [2.25, 2.25, 18.75, 18.75] inside larger Scene_Fill [0, 0, 24, 24].
	{
		tg: Clip_Target
		clip_open(&tg, W, H)
		defer clip_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		clip_r := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{2.25, 2.25}, {18.75, 2.25}, {18.75, 18.75}, {2.25, 18.75}})
		full_r := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {24, 0}, {24, 24}, {0, 24}})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Clip_Push{shape = Clip_Path{path = clip_r, transform = id}})
		scene_draw(&s, Scene_Fill{path = full_r, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))})
		scene_draw(&s, Clip_Pop{})
		testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
		renderer_flush(&tg.renderer, &tg.canvas)
		worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
			r := [4]Vec2{{2.25, 2.25}, {18.75, 2.25}, {18.75, 18.75}, {2.25, 18.75}}
			return pixel_area(r[:], x, y)
		})
		testing.expectf(t, worst <= 1, "inset fractional clip on rect fill is %.2f levels from exact", worst)
	}
	// 4: Canvas scissor [0, 0, 20.78, 20.78] with kept vg.fill_shape of [0, 0, 20.78, 20.78].
	{
		tg: Clip_Target
		clip_open(&tg, W, H)
		defer clip_close(&tg)
		c := &tg.canvas
		p: Path
		path_init(&p)
		defer path_destroy(&p)
		path_rect(&p, 0, 0, 20.78, 20.78)
		sh, ok := shape_from_path(&p)
		testing.expect(t, ok)
		defer shape_destroy(&sh)
		clear_rect(c, 0, 0, W, H, WHITE)
		save(c)
		scissor(c, 0, 0, 20.78, 20.78)
		fill_shape(c, &sh, paint_color({1, 0, 0, 1}))
		restore(c)
		renderer_flush(&tg.renderer, c)
		edge := clip_px(&tg, 20, 10)
		corner := clip_px(&tg, 20, 20)
		testing.expectf(t, abs(edge.g - 0.22) * 255 <= 1 && abs(edge.b - 0.22) * 255 <= 1, "kept rect under scissor edge got %v, want gb=0.22", edge)
		testing.expectf(t, abs(corner.g - (1 - 0.78 * 0.78)) * 255 <= 1, "kept rect under scissor corner got %v, want gb=%.4f", corner, 1 - 0.78 * 0.78)
	}
	// 5: Non-rectangular triangle {(0, 0), (22, 0), (0, 22)} under fractional Clip_Path [0, 0, 20.78, 20.78]
	// matches exact analytical `triangle ∩ scissor ∩ pixel` coverage everywhere.
	{
		tg: Clip_Target
		clip_open(&tg, W, H)
		defer clip_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		clip_r := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {20.78, 0}, {20.78, 20.78}, {0, 20.78}})
		tri := scene_add_path(&s, {.Move, .Line, .Line, .Close}, {{0, 0}, {22, 0}, {0, 22}})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Clip_Push{shape = Clip_Path{path = clip_r, transform = id}})
		scene_draw(&s, Scene_Fill{path = tri, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))})
		scene_draw(&s, Clip_Pop{})
		testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
		renderer_flush(&tg.renderer, &tg.canvas)
		worst := clip_worst(&tg, W, H, proc(x, y: int) -> f32 {
			poly := [5]Vec2{{0, 0}, {20.78, 0}, {20.78, 1.22}, {1.22, 20.78}, {0, 20.78}}
			return pixel_area(poly[:], x, y)
		})
		testing.expectf(t, worst <= 1, "clipped triangle under fractional rect clip is %.2f levels from exact", worst)
	}
	// 6: Two overlapping draws (red under green) in an isolated Layer_Push under a fractional Clip_Path
	// do not leak red along the fractional clip edge.
	{
		tg: Clip_Target
		clip_open(&tg, W, H)
		defer clip_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		clip_r := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {20.78, 0}, {20.78, 20.78}, {0, 20.78}})
		full := scene_add_path(&s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {24, 0}, {24, 24}, {0, 24}})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Clip_Push{shape = Clip_Path{path = clip_r, transform = id}})
		scene_draw(&s, Layer_Push{opacity = 1, isolated = true})
		scene_draw(&s, Scene_Fill{path = full, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))})
		scene_draw(&s, Scene_Fill{path = full, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))})
		scene_draw(&s, Layer_Pop{})
		scene_draw(&s, Clip_Pop{})
		testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
		renderer_flush(&tg.renderer, &tg.canvas)
		edge := clip_px(&tg, 20, 10)
		testing.expectf(t, edge.r == 0 && abs(edge.g - 0.78) * 255 <= 1, "multi-draw layer edge leaked red: %v", edge)
	}
}
