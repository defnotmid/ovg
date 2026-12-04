package ovg

import "core:math"
import "core:testing"

// A small scene using every table the check reads: a square path, a solid
// paint, a mask drawn from a fill, main drawing a clipped fill and a masked
// layer.
@(private = "file")
scene_sample :: proc(s: ^Scene) -> (square: Path_Id, t: Transform_Id, paint: Paint_Id, mask: Mask_Id) {
	scene_init(s)
	t = scene_add_transform(s, TRANSFORM_IDENTITY)
	square = scene_add_path(s, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {10, 0}, {10, 10}, {0, 10}})
	paint = scene_add_paint(s, Scene_Solid{{1, 0, 0, 1}})
	// The mask's draws first, outside main.
	at := u32(len(s.draws))
	append(&s.draws, Scene_Fill{path = square, transform = t, look = scene_look(paint)})
	append(&s.masks, Scene_Mask{draws = {at, 1}, read = .Luminance})
	mask = Mask_Id(len(s.masks))
	scene_draw(s, Clip_Push{Clip_Rect{0, 0, 8, 8}})
	scene_draw(s, Scene_Fill{path = square, transform = t, look = scene_look(paint)})
	scene_draw(s, Clip_Pop{})
	scene_draw(s, Layer_Push{opacity = 0.5, mask = mask})
	scene_draw(s, Clip_Push{Clip_Path{square, t, .Even_Odd}})
	scene_draw(s, Scene_Fill{path = square, transform = t, look = scene_look(paint)})
	scene_draw(s, Clip_Pop{})
	scene_draw(s, Layer_Pop{})
	return
}

@(test)
test_scene_check_accepts :: proc(t: ^testing.T) {
	s: Scene
	scene_sample(&s)
	defer scene_destroy(&s)
	p := scene_check(&s)
	testing.expectf(t, p.error == .None, "a well-formed scene: %v", p)
	testing.expect_value(t, s.main, Range{1, 8})
	testing.expect_value(t, s.paths[0].bounds, Bounds{0, 0, 10, 10})
}

// Zero is never a row: a draw left at its zero value names no path, so the
// check rejects it rather than drawing row 0; an optional handle at zero is
// none. A look's zero opacity is transparent; scene_look's is 1.
@(test)
test_scene_zero_handles :: proc(t: ^testing.T) {
	s: Scene
	_, _, paint, _ := scene_sample(&s)
	defer scene_destroy(&s)
	scene_draw(&s, Scene_Fill{})
	p := scene_check(&s)
	testing.expect_value(t, p, Scene_Problem{.Missing_Handle, .Draws, len(s.draws) - 1})
	look := scene_look(paint)
	testing.expect(t, look.mask == 0 && look.motion == 0 && look.opacity == 1)
	testing.expect_value(t, Scene_Look{}.opacity, 0)
}

@(test)
test_scene_check_rejects :: proc(t: ^testing.T) {
	Case :: enum {
		Handle_Past_Table,
		Path_Points,
		Mask_Range,
		Pop_Without_Push,
		Crossed_Nesting,
		Unclosed_In_Mask,
		Image_Handle,
	}
	for c in Case {
		s: Scene
		square, tr, paint, _ := scene_sample(&s)
		want: Scene_Problem
		switch c {
		case .Handle_Past_Table:
			scene_draw(&s, Scene_Fill{path = square, transform = tr, look = scene_look(paint + 5)})
			want = {.Handle_Out_Of_Range, .Draws, len(s.draws) - 1}
		case .Path_Points:
			append(&s.verbs, Path_Verb.Quad)
			append(&s.paths, Scene_Path{verbs = {u32(len(s.verbs) - 1), 1}, points = {0, 1}})
			want = {.Path_Points_Mismatch, .Paths, len(s.paths) - 1}
		case .Mask_Range:
			append(&s.masks, Scene_Mask{draws = {0, 100}})
			want = {.Range_Out_Of_Bounds, .Masks, len(s.masks) - 1}
		case .Pop_Without_Push:
			scene_draw(&s, Clip_Pop{})
			want = {.Unbalanced, .Draws, len(s.draws) - 1}
		case .Crossed_Nesting:
			scene_draw(&s, Clip_Push{Clip_Rect{0, 0, 4, 4}})
			scene_draw(&s, Layer_Push{opacity = 1})
			scene_draw(&s, Clip_Pop{})
			scene_draw(&s, Layer_Pop{})
			want = {.Unbalanced, .Draws, len(s.draws) - 2}
		case .Unclosed_In_Mask:
			// Balanced in main is not enough: each range on its own.
			at := u32(len(s.draws))
			append(&s.draws, Clip_Push{Clip_Rect{0, 0, 2, 2}})
			append(&s.masks, Scene_Mask{draws = {at, 1}})
			s.main = {1, 8}
			want = {.Unbalanced, .Draws, int(at)}
		case .Image_Handle:
			scene_add_paint(&s, Scene_Image_Paint{image = 0, transform = tr})
			want = {.Missing_Handle, .Paints, len(s.paints) - 1}
		}
		testing.expectf(t, scene_check(&s) == want, "%v: %v, wanted %v", c, scene_check(&s), want)
		scene_destroy(&s)
	}
}

// A mask's draws may name only masks and patterns whose draws come before
// its own in `draws`: itself, a later one, or a cycle through a pattern is
// rejected; main may name any.
@(test)
test_scene_dependency_order :: proc(t: ^testing.T) {
	{
		// A mask whose draw names itself.
		s: Scene
		square, tr, paint, _ := scene_sample(&s)
		at := u32(len(s.draws))
		self := Mask_Id(len(s.masks) + 1)
		look := scene_look(paint)
		look.mask = self
		append(&s.draws, Scene_Fill{path = square, transform = tr, look = look})
		append(&s.masks, Scene_Mask{draws = {at, 1}})
		s.main = {1, 8}
		testing.expect_value(t, scene_check(&s), Scene_Problem{.Dependency_Order, .Draws, int(at)})
		scene_destroy(&s)
	}
	{
		// A pattern cell under a mask whose draws paint with that pattern:
		// a cycle through both tables.
		s: Scene
		square, tr, paint, _ := scene_sample(&s)
		cell_at := u32(len(s.draws))
		mask := Mask_Id(len(s.masks) + 1)
		look := scene_look(paint)
		look.mask = mask
		append(&s.draws, Scene_Fill{path = square, transform = tr, look = look})
		append(&s.patterns, Pattern_Cell{draws = {cell_at, 1}, transform = tr, step = {10, 10}})
		pattern_paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		mask_at := u32(len(s.draws))
		append(&s.draws, Scene_Fill{path = square, transform = tr, look = scene_look(pattern_paint)})
		append(&s.masks, Scene_Mask{draws = {mask_at, 1}})
		s.main = {1, 8}
		testing.expect_value(t, scene_check(&s), Scene_Problem{.Dependency_Order, .Draws, int(cell_at)})
		scene_destroy(&s)
	}
	{
		// The same pattern without the mask: its draws come before the
		// draw that paints with it, so it's accepted, and main may name a
		// mask defined after it.
		s: Scene
		square, tr, paint, _ := scene_sample(&s)
		cell_at := u32(len(s.draws))
		append(&s.draws, Scene_Fill{path = square, transform = tr, look = scene_look(paint)})
		append(&s.patterns, Pattern_Cell{draws = {cell_at, 1}, transform = tr, step = {10, 10}})
		pattern_paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		mask_at := u32(len(s.draws))
		append(&s.draws, Scene_Fill{path = square, transform = tr, look = scene_look(pattern_paint)})
		append(&s.masks, Scene_Mask{draws = {mask_at, 1}})
		s.main = {1, 8}
		testing.expect_value(t, scene_check(&s), Scene_Problem{})
		scene_destroy(&s)
	}
}

// Clearing keeps the tables' room, so a scene rebuilt each frame allocates
// nothing once warm.
@(test)
test_scene_clear_keeps_room :: proc(t: ^testing.T) {
	s: Scene
	scene_sample(&s)
	defer scene_destroy(&s)
	room := cap(s.draws)
	scene_clear(&s)
	testing.expect_value(t, len(s.draws), 0)
	testing.expect_value(t, cap(s.draws), room)
	testing.expect_value(t, s.main, Range{})
}

// ---- exact truth, drawn through scene_record on the software backend ---------------

@(private = "file")
Scene_Target :: struct {
	backend: Software_Backend,
	renderer: Renderer,
	canvas:  Canvas,
}

@(private = "file")
target_open :: proc(t: ^Scene_Target, w, h: u32) {
	software_backend_init(&t.backend)
	renderer_init(&t.renderer, software_backend(&t.backend))
	canvas_init(&t.canvas, renderer_target(&t.renderer))
	set_size(&t.canvas, w, h)
}

@(private = "file")
target_close :: proc(t: ^Scene_Target) {
	canvas_destroy(&t.canvas)
	renderer_destroy(&t.renderer)
	software_backend_destroy(&t.backend)
}

// Records and flushes `s`; the pixels as floats (premultiplied, 0..1).
@(private = "file")
target_draw :: proc(t: ^Scene_Target, s: ^Scene) -> Scene_Problem {
	p := draw_scene(&t.canvas, s)
	renderer_flush(&t.renderer, &t.canvas)
	return p
}

@(private = "file")
target_px :: proc(t: ^Scene_Target, x, y: int) -> [4]f32 {
	i := (y * int(t.backend.width) + x) * 4
	p := t.backend.pixels
	return {f32(p[i]), f32(p[i + 1]), f32(p[i + 2]), f32(p[i + 3])} / 255
}

// The area of convex polygon `poly` inside pixel (x, y): the polygon clipped
// to the pixel's square (Sutherland-Hodgman), then its shoelace area.
@(private)
pixel_area :: proc(poly: []Vec2, x, y: int) -> f32 {
	buf_a, buf_b: [32]Vec2
	n := len(poly)
	copy(buf_a[:], poly)
	src, dst := buf_a[:], buf_b[:]
	edges := [4][3]f32{{1, 0, -f32(x)}, {-1, 0, f32(x + 1)}, {0, 1, -f32(y)}, {0, -1, f32(y + 1)}}
	for e in edges {
		m := 0
		for i in 0 ..< n {
			a, b := src[i], src[(i + 1) % n]
			da, db := e[0] * a.x + e[1] * a.y + e[2], e[0] * b.x + e[1] * b.y + e[2]
			if da >= 0 {
				dst[m] = a
				m += 1
			}
			if (da >= 0) != (db >= 0) {
				dst[m] = a + (b - a) * (da / (da - db))
				m += 1
			}
		}
		n = m
		src, dst = dst, src
	}
	area: f32
	for i in 0 ..< n {
		a, b := src[i], src[(i + 1) % n]
		area += a.x * b.y - b.x * a.y
	}
	return abs(area) * 0.5
}

@(private = "file")
scene_polygon :: proc(s: ^Scene, pts: []Vec2) -> Path_Id {
	verbs := make([]Path_Verb, len(pts) + 1, context.temp_allocator)
	verbs[0] = .Move
	for i in 1 ..< len(pts) {
		verbs[i] = .Line
	}
	verbs[len(pts)] = .Close
	return scene_add_path(s, verbs, pts)
}

// Fills with exact areas: white over black, each pixel the area of the
// shape it holds, within one 8-bit level.
@(test)
test_scene_truth_coverage :: proc(t: ^testing.T) {
	W, H :: 24, 24
	shapes := [2][]Vec2{{{2.25, 3.5}, {17.5, 3.5}, {17.5, 9.75}, {2.25, 9.75}}, {{3.1, 12.2}, {21.7, 14.9}, {8.4, 22.6}}}
	for poly in shapes {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, poly), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				worst = max(worst, abs(target_px(&tg, x, y)[0] - pixel_area(poly, x, y)))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "a fill is %.2f levels off its exact areas", worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// Draws against their formulas: source-over at an opacity, Multiply and
// Screen over an opaque backdrop, and an opacity of 0 drawing nothing.
@(test)
test_scene_truth_blends :: proc(t: ^testing.T) {
	W, H :: 8, 8
	back := [4]f32{0.2, 0.6, 0.9, 1}
	src := [3]f32{0.9, 0.3, 0.5}
	Case :: struct {
		mode:    Blend_Mode,
		opacity: f32,
		want:    [3]f32,
	}
	over := back.rgb * 0.5 + src * 0.5
	cases := [4]Case{
		{.Normal, 0.5, over},
		{.Multiply, 1, src * back.rgb},
		{.Screen, 1, src + back.rgb - src * back.rgb},
		{.Normal, 0, back.rgb},
	}
	for cs in cases {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, back})
		look := scene_look(scene_add_paint(&s, Scene_Solid{{src.r, src.g, src.b, 1}}))
		look.opacity = cs.opacity
		look.blend.mode = cs.mode
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = look})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		got := target_px(&tg, 4, 4)
		d := max(abs(got.r - cs.want.r), abs(got.g - cs.want.g), abs(got.b - cs.want.b))
		testing.expectf(t, d * 255 <= 1, "%v at %v: %v, wanted %v", cs.mode, cs.opacity, got, cs.want)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// A luminance mask on a translucent colour: what it lets through is the
// straight colour's luminance times its alpha, by Rec. 709's weights or
// PDF's; an alpha mask lets through the alpha.
@(test)
test_scene_truth_masks :: proc(t: ^testing.T) {
	W, H :: 8, 8
	straight := [3]f32{0.2, 0.7, 0.4}
	a: f32 = 0.6
	Case :: struct {
		read: Scene_Mask_Read,
		want: f32,
	}
	cases := [3]Case{
		{.Luminance, (0.2125 * straight.r + 0.7154 * straight.g + 0.0721 * straight.b) * a},
		{.Luminance_Pdf, (0.3 * straight.r + 0.59 * straight.g + 0.11 * straight.b) * a},
		{.Alpha, a},
	}
	for cs in cases {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		square := scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}})
		at := u32(len(s.draws))
		append(&s.draws, Scene_Fill{path = square, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{straight.r * a, straight.g * a, straight.b * a, a}}))})
		append(&s.masks, Scene_Mask{draws = {at, 1}, read = cs.read})
		look := scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))
		look.mask = Mask_Id(len(s.masks))
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = square, transform = id, look = look})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		got := target_px(&tg, 3, 3)[0]
		testing.expectf(t, abs(got - cs.want) * 255 <= 1, "%v mask: %v, wanted %v", cs.read, got, cs.want)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// A luminance mask over its backdrop colour (PDF's /BC): where its group
// draws, the group over the backdrop; elsewhere the backdrop's luminance.
// Two readers of one mask see the same mask, rendered once.
@(test)
test_scene_truth_mask_backdrop :: proc(t: ^testing.T) {
	W, H :: 8, 8
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	at := u32(len(s.draws))
	append(&s.draws, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {4, 0}, {4, H}, {0, H}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))})
	append(&s.masks, Scene_Mask{draws = {at, 1}, read = .Luminance, backdrop = {0.5, 0.5, 0.5, 1}})
	look := scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))
	look.mask = Mask_Id(len(s.masks))
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, 4}, {0, 4}}), transform = id, look = look})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 4}, {W, 4}, {W, H}, {0, H}}), transform = id, look = look})
	testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
	testing.expect(t, image_id_valid(tg.canvas.build.render.mask_images[0]), "the mask was rendered")
	renderer_flush(&tg.renderer, &tg.canvas)
	for y in ([2]int{1, 6}) {
		red, back := target_px(&tg, 1, y)[0], target_px(&tg, 6, y)[0]
		testing.expectf(t, abs(red - 0.2125) * 255 <= 1 && abs(back - 0.5) * 255 <= 1, "row %d: %v under the group, %v under the backdrop", y, red, back)
	}
}

// A mask's first reader drawing nothing (its layer clipped off the canvas)
// leaves the mask whole for the next.
@(test)
test_scene_mask_first_reader_culled :: proc(t: ^testing.T) {
	W, H :: 8, 8
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	square := scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}})
	at := u32(len(s.draws))
	append(&s.draws, Scene_Fill{path = square, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0.6, 0.6, 0.6, 0.6}}))})
	append(&s.masks, Scene_Mask{draws = {at, 1}, read = .Alpha})
	look := scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))
	look.mask = Mask_Id(len(s.masks))
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Clip_Push{Clip_Rect{100, 100, 104, 104}})
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = look})
	scene_draw(&s, Clip_Pop{})
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = look})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	got := target_px(&tg, 4, 4)[0]
	testing.expectf(t, abs(got - 0.6) * 255 <= 1, "the second reader sees %v through the mask, wanted 0.6", got)
}

// A transfer table (PDF's /TR) maps the mask's 8-bit value: the inverting
// table on a luminance mask lets through one minus it.
@(test)
test_scene_truth_mask_transfer :: proc(t: ^testing.T) {
	W, H :: 8, 8
	straight := [3]f32{0.2, 0.7, 0.4}
	a: f32 = 0.6
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	square := scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}})
	at := u32(len(s.draws))
	append(&s.draws, Scene_Fill{path = square, transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{straight.r * a, straight.g * a, straight.b * a, a}}))})
	table: [256]u8
	for i in 0 ..< 256 {
		table[i] = u8(255 - i)
	}
	append(&s.luts, table)
	append(&s.masks, Scene_Mask{draws = {at, 1}, read = .Luminance_Pdf, lut = Lut_Id(len(s.luts))})
	look := scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))
	look.mask = Mask_Id(len(s.masks))
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = look})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	v := (0.3 * straight.r + 0.59 * straight.g + 0.11 * straight.b) * a
	want := f32(255 - int(v * 255 + 0.5)) / 255
	got := target_px(&tg, 3, 3)[0]
	testing.expectf(t, abs(got - want) * 255 <= 1, "through the inverting table: %v, wanted %v", got, want)
}

// Nested clips: a whole-pixel rectangle and a path, white over black, each
// pixel the product of their exact coverages.
@(test)
test_scene_truth_clips :: proc(t: ^testing.T) {
	W, H :: 24, 24
	tri := []Vec2{{2.6, 1.3}, {22.4, 6.8}, {9.1, 21.5}}
	rect := Clip_Rect{5, 4, 18, 20}
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Clip_Push{rect})
	scene_draw(&s, Clip_Push{Clip_Path{scene_polygon(&s, tri), id, .Non_Zero}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))})
	scene_draw(&s, Clip_Pop{})
	scene_draw(&s, Clip_Pop{})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	worst: f32
	for y in 0 ..< H {
		for x in 0 ..< W {
			in_rect: f32 = 1 if x >= int(rect[0]) && x < int(rect[2]) && y >= int(rect[1]) && y < int(rect[3]) else 0
			worst = max(worst, abs(target_px(&tg, x, y)[0] - in_rect * pixel_area(tri, x, y)))
		}
	}
	testing.expectf(t, worst * 255 <= 1, "nested clips are %.2f levels off the product of their coverages", worst * 255)
}

// A glyph run's coverage is its glyphs' union: two overlapping glyphs in
// one translucent colour paint the overlap once, not twice.
@(test)
test_scene_truth_run_union :: proc(t: ^testing.T) {
	W, H :: 16, 8
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	square := scene_polygon(&s, {{0, 0}, {8, 0}, {8, 8}, {0, 8}})
	shift := scene_add_transform(&s, transform_translation(4, 0))
	g0 := u32(len(s.glyphs))
	append(&s.glyphs, Scene_Glyph{square, id}, Scene_Glyph{square, shift})
	append(&s.runs, Scene_Run{{g0, 2}, id})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Glyphs{run = Run_Id(len(s.runs)), look = scene_look(scene_add_paint(&s, Scene_Solid{{0.5, 0.5, 0.5, 0.5}}))})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	alone, overlap := target_px(&tg, 2, 4)[0], target_px(&tg, 6, 4)[0]
	testing.expectf(t, abs(alone - 0.5) * 255 <= 1 && abs(overlap - 0.5) * 255 <= 1, "a run's glyphs: %v alone, %v where they overlap; both should be 0.5", alone, overlap)
}

// What this recording can't draw exactly is rejected whole, not drawn
// approximately.
@(test)
test_scene_record_rejects_unsupported :: proc(t: ^testing.T) {
	tg: Scene_Target
	target_open(&tg, 8, 8)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	// A clip directly inside a knockout group (its elements are draws and
	// layers).
	scene_draw(&s, Layer_Push{opacity = 1, isolated = true, knockout = true})
	scene_draw(&s, Clip_Push{Clip_Rect{0, 0, 4, 4}})
	scene_draw(&s, Clip_Pop{})
	scene_draw(&s, Layer_Pop{})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{.Unsupported, .Draws, 1})

	// A Porter-Duff operation on a draw that goes through a layer (its
	// mask's or blend mode's).
	scene_clear(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	square := scene_polygon(&s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}})
	paint := scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}})
	look := scene_look(paint)
	look.blend = {op = .Source_In, mode = .Multiply}
	scene_draw(&s, Scene_Fill{path = square, transform = id, look = look})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{.Unsupported, .Draws, 0})

	// A stroke of a kept shape: only fills read kept shapes so far.
	scene_clear(&s)
	id = scene_add_transform(&s, TRANSFORM_IDENTITY)
	square = scene_polygon(&s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}})
	paint = scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}})
	kept: Shape
	s.paths[square - 1].shape = &kept
	scene_draw(&s, Scene_Stroke{path = square, transform = id, style = scene_add_stroke(&s, {width = 1, miter_limit = 4}), look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{.Unsupported, .Draws, 0})

	// Inside a path clip (coverage each draw takes), what reads its
	// backdrop is accepted: a blend mode, a Porter-Duff operation, a
	// non-isolated group, or with an isolated layer between. A clear inside
	// a non-isolated group is not.
	for reader in 0 ..< 5 {
		scene_clear(&s)
		id = scene_add_transform(&s, TRANSFORM_IDENTITY)
		tri := scene_polygon(&s, {{0, 0}, {4, 0}, {4, 4}})
		rlook := scene_look(scene_add_paint(&s, Scene_Solid{{1, 1, 1, 1}}))
		want := Scene_Problem{}
		switch reader {
		case 0:
			rlook.blend.mode = .Multiply
			scene_draw(&s, Clip_Push{Clip_Path{tri, id, .Non_Zero}})
			scene_draw(&s, Scene_Fill{path = tri, transform = id, look = rlook})
			scene_draw(&s, Clip_Pop{})
		case 1:
			rlook.blend.op = .Copy
			scene_draw(&s, Clip_Push{Clip_Path{tri, id, .Non_Zero}})
			scene_draw(&s, Scene_Fill{path = tri, transform = id, look = rlook})
			scene_draw(&s, Clip_Pop{})
		case 2:
			scene_draw(&s, Clip_Push{Clip_Path{tri, id, .Non_Zero}})
			scene_draw(&s, Layer_Push{opacity = 1})
			scene_draw(&s, Layer_Pop{})
			scene_draw(&s, Clip_Pop{})
		case 3:
			scene_draw(&s, Layer_Push{opacity = 1})
			scene_draw(&s, Scene_Clear{{0, 0, 4, 4}, {1, 1, 1, 1}})
			scene_draw(&s, Layer_Pop{})
			want = {.Unsupported, .Draws, 1}
		case 4:
			// Accepted: an isolated layer between the clip and the blend.
			rlook.blend.mode = .Multiply
			scene_draw(&s, Clip_Push{Clip_Path{tri, id, .Non_Zero}})
			scene_draw(&s, Layer_Push{opacity = 1, isolated = true})
			scene_draw(&s, Scene_Fill{path = tri, transform = id, look = rlook})
			scene_draw(&s, Layer_Pop{})
			scene_draw(&s, Clip_Pop{})
		}
		got := target_draw(&tg, &s)
		testing.expectf(t, got == want, "reader %d: %v", reader, got)
	}

	// One image sampled two ways (.Linear and .Nearest) in the same Scene succeeds.
	scene_clear(&s)
	id = scene_add_transform(&s, TRANSFORM_IDENTITY)
	px := [8]u8{255, 0, 0, 255, 0, 0, 255, 255}
	id_img, _ := renderer_make_image(&tg.renderer, image_source_rgba(px[:], 2, 1), {.Premultiplied})
	defer image_destroy(&tg.renderer, id_img)
	img := scene_add_image(&s, id_img)
	near_p := scene_add_paint(&s, Scene_Image_Paint{image = img, transform = scene_add_transform(&s, transform_scaling(4, 1)), sampling = .Nearest, tint = {1, 1, 1, 1}})
	lin_p := scene_add_paint(&s, Scene_Image_Paint{image = img, transform = scene_add_transform(&s, transform_multiply(transform_scaling(4, 1), transform_translation(0, 1))), sampling = .Linear, tint = {1, 1, 1, 1}})
	scene_draw(&s, Scene_Clear{{0, 0, 8, 2}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {8, 0}, {8, 1}, {0, 1}}), transform = id, look = scene_look(near_p)})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 1}, {8, 1}, {8, 2}, {0, 2}}), transform = id, look = scene_look(lin_p)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	near_px := target_px(&tg, 3, 0)
	lin_px := target_px(&tg, 3, 1)
	testing.expectf(t, near_px.r > 0.99 && near_px.b < 0.01, "nearest should hold crisp red texel: %v", near_px)
	testing.expectf(t, lin_px.r > 0.2 && lin_px.b > 0.2, "linear should interpolate red and blue texels: %v", lin_px)
}


// A pattern cell clipped to (1, 1)..(5, 5) in cell space, stepping 4, put
// at (2, 3): its 2 x 2 square lands on device (3 + 4i, 4 + 4j), exactly.
// Uncoloured, the cell's blue is ignored and the use site's red tints its
// coverage.
@(test)
test_scene_truth_patterns :: proc(t: ^testing.T) {
	W, H :: 24, 24
	for uncoloured in ([2]bool{false, true}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		cell_space := scene_add_transform(&s, TRANSFORM_IDENTITY)
		cell_t := scene_add_transform(&s, transform_translation(2, 3))
		draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{1, 1}, {3, 1}, {3, 3}, {1, 3}}), transform = cell_space, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = cell_t, step = {4, 4}, clip = {1, 1, 5, 5}, uncoloured = uncoloured})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns)), color = {1, 0, 0, 1}})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = cell_space, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		color := [3]f32{1, 0, 0} if uncoloured else {0, 0, 1}
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				on := (x - 3 + 400) % 4 < 2 && (y - 4 + 400) % 4 < 2
				want := color if on else {0, 0, 0}
				got := target_px(&tg, x, y)
				worst = max(worst, abs(got.r - want.r), abs(got.g - want.g), abs(got.b - want.b))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "pattern (uncoloured %v) is %.1f levels off", uncoloured, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// Overlapping copies (PDF 8.7.3.1: a step shorter than the clip
// rectangle): a cell clipped to 0..6 across, red over 0..3 and blue over
// 3..6, stepping 4. Each copy paints over the one before it, so over a
// period the next copy's red covers the last one's blue: red, red, red,
// blue, from x = 0.
@(test)
test_scene_truth_pattern_overlap :: proc(t: ^testing.T) {
	W, H :: 24, 12
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	draws := scene_add_draws(&s, {
		Scene_Fill{path = scene_polygon(&s, {{0, 0}, {3, 0}, {3, 6}, {0, 6}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))},
		Scene_Fill{path = scene_polygon(&s, {{3, 0}, {6, 0}, {6, 6}, {3, 6}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))},
	})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {4, 6}, clip = {0, 0, 6, 6}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	worst: f32
	for y in 0 ..< H {
		for x in 0 ..< W {
			want := [4]f32{0, 0, 1, 1} if x % 4 == 3 else {1, 0, 0, 1}
			d := target_px(&tg, x, y) - want
			worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
		}
	}
	testing.expectf(t, worst * 255 <= 1, "overlapping copies are %.1f levels off", worst * 255)
}

// Copies overlapping along both axes: a cell clipped to 0..4 each way,
// stepping 2, with a green square at 0..1 across and 2..3 down and a
// half-transparent blue one at 2..3 across and 0..1 down. On each even
// pixel the green comes from the copy a row up, the blue from the next
// row's copy a step left; rows go in order, so the blue is over the green.
// Black elsewhere.
@(test)
test_scene_truth_pattern_overlap_rows :: proc(t: ^testing.T) {
	W, H :: 12, 12
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	draws := scene_add_draws(&s, {
		Scene_Fill{path = scene_polygon(&s, {{0, 2}, {1, 2}, {1, 3}, {0, 3}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))},
		Scene_Fill{path = scene_polygon(&s, {{2, 0}, {3, 0}, {3, 1}, {2, 1}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 0.5, 0.5}}))},
	})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {2, 2}, clip = {0, 0, 4, 4}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	worst: f32
	for y in 0 ..< H {
		for x in 0 ..< W {
			want := [4]f32{0, 0.5, 0.5, 1} if x % 2 == 0 && y % 2 == 0 else {0, 0, 0, 1}
			d := target_px(&tg, x, y) - want
			worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
		}
	}
	testing.expectf(t, worst * 255 <= 1, "copies overlapping both ways are %.1f levels off", worst * 255)
}

// Overlapping copies of a cell that blends: a half-grey square filling the
// cell's 0..4 clip under Multiply, stepping 2, so four copies cover each
// pixel. A cell not painting in Normal is drawn for each copy, over the
// copies under it (PDF 11.6.7), not drawn once and replicated: half grey
// four times over is a sixteenth, where one copy over the others would
// leave half.
@(test)
test_scene_truth_pattern_overlap_blend :: proc(t: ^testing.T) {
	W, H :: 8, 8
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	look := scene_look(scene_add_paint(&s, Scene_Solid{{0.5, 0.5, 0.5, 1}}))
	look.blend = {op = .Source_Over, mode = .Multiply}
	draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}}), transform = id, look = look}})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {2, 2}, clip = {0, 0, 4, 4}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 1, 1, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	worst: f32
	for y in 0 ..< H {
		for x in 0 ..< W {
			d := target_px(&tg, x, y) - {0.0625, 0.0625, 0.0625, 1}
			worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
		}
	}
	testing.expectf(t, worst * 255 <= 1, "overlapping Multiply copies are %.1f levels off", worst * 255)
}

// Steps far under a pixel (pdf.js's tiling-pattern-tiny-steps files): a
// cell 10 across stepping 0.001, all filled, and one 100 across that fills
// only its square at 90..100. Copies that dense cover every point, so the
// fill is solid. The copies go a pixel apart into a 1-pixel tile, folded
// from one drawing of the cell at the device's scale, not 10,000 or
// 100,000 recordings across a cell drawn 1000 times its size.
@(test)
test_scene_truth_pattern_dense_steps :: proc(t: ^testing.T) {
	W, H :: 24, 12
	for size in ([2]f32{10, 100}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		defer target_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		lo := size - 10
		draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{lo, lo}, {size, lo}, {size, size}, {lo, size}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {0.001, 0.001}, clip = {0, 0, size, size}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
		testing.expect_value(t, tg.canvas.build.render.tiles[0].plan.size, [2]u32{1, 1})
		renderer_flush(&tg.renderer, &tg.canvas)
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				d := target_px(&tg, x, y) - {0, 0, 1, 1}
				worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "a cell %v across stepping 0.001 is %.1f levels off", size, worst * 255)
	}
}

// Cells under a pixel stepping under a pixel: clipped to 0.5 square and
// stepping 0.5, one filling the clip is solid and one filling a 0.25
// square in it covers a quarter. The cell is drawn larger until its step
// spans a pixel; copies a pixel apart at the device's scale would leave the
// first only a quarter covered.
@(test)
test_scene_truth_pattern_subpixel_cells :: proc(t: ^testing.T) {
	W, H :: 8, 8
	for size in ([2]f32{0.5, 0.25}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		defer target_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {size, 0}, {size, size}, {0, size}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {0.5, 0.5}, clip = {0, 0, 0.5, 0.5}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		cover := (size / 0.5) * (size / 0.5)
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				d := target_px(&tg, x, y) - {0, 0, cover, 1}
				worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "a %v square stepping 0.5 is %.1f levels off", size, worst * 255)
	}
}

// A step far past the canvas: the tile holds only the part of the lattice
// the canvas reaches, not a 1000-pixel step. The cell's square at 2..10
// lands on 12..20 across from its second copy.
@(test)
test_scene_truth_pattern_long_step :: proc(t: ^testing.T) {
	W, H :: 24, 12
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{2, 2}, {10, 2}, {10, 10}, {2, 10}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_translation(-990, 0)), step = {1000, 1000}, clip = {0, 0, 1000, 1000}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
	tile := tg.canvas.build.render.tiles[0].plan.size
	testing.expectf(t, tile.x <= W && tile.y <= H, "a long step's tile is %v pixels", tile)
	renderer_flush(&tg.renderer, &tg.canvas)
	worst: f32
	for y in 0 ..< H {
		for x in 0 ..< W {
			want := [4]f32{0, 0, 1, 1} if x >= 12 && x < 20 && y >= 2 && y < 10 else {0, 0, 0, 1}
			d := target_px(&tg, x, y) - want
			worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
		}
	}
	testing.expectf(t, worst * 255 <= 1, "a long step is %.1f levels off", worst * 255)
}

// A pattern painted inside a pattern cell, its tile at the device's pixels:
// an outer cell stepping 4 under a scale of 2 fills itself with an inner
// pattern stepping 2 in outer cell units, whose triangle (0, 0), (1, 0),
// (0, 1) lands on (0, 0), (2, 0), (0, 2) every 4 device pixels; its edge's
// coverage is the device's, not a coarser tile's stretched.
@(test)
test_scene_truth_pattern_nested :: proc(t: ^testing.T) {
	W, H :: 16, 16
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	inner := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {1, 0}, {0, 1}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
	append(&s.patterns, Pattern_Cell{draws = inner, transform = id, step = {2, 2}, clip = {0, 0, 2, 2}})
	inner_paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	outer := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}}), transform = id, look = scene_look(inner_paint)}})
	append(&s.patterns, Pattern_Cell{draws = outer, transform = scene_add_transform(&s, transform_scaling(2, 2)), step = {4, 4}, clip = {0, 0, 4, 4}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	worst: f32
	for y in 0 ..< H {
		for x in 0 ..< W {
			ox, oy := f32(x / 4 * 4), f32(y / 4 * 4)
			f := pixel_area({{ox, oy}, {ox + 2, oy}, {ox, oy + 2}}, x, y)
			d := target_px(&tg, x, y) - [4]f32{0, 0, f, 1}
			worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
		}
	}
	testing.expectf(t, worst * 255 <= 1, "a nested pattern is %.1f levels off", worst * 255)
}

// A mask read inside a pattern cell, drawn in cell space: the cell's red
// square stepping 4, masked by half of it in grey (luminance 0.5), drawn
// in place or, over a backdrop colour of luminance 0.2, in a pass of its
// own; in an uncoloured cell the mask keeps its grey (only the cell's own
// paints go white). Red at half alpha over x mod 4 < 2, and at the
// backdrop's 0.2 (or none) over the rest.
@(test)
test_scene_truth_pattern_masked :: proc(t: ^testing.T) {
	W, H :: 16, 8
	for combo in 0 ..< 4 {
		own_pass, uncoloured := combo & 1 != 0, combo & 2 != 0
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		square := scene_polygon(&s, {{0, 0}, {4, 0}, {4, 4}, {0, 4}})
		mask_draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {2, 0}, {2, 4}, {0, 4}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0.5, 0.5, 0.5, 1}}))}})
		append(&s.masks, Scene_Mask{draws = mask_draws, read = .Luminance, backdrop = {0.2, 0.2, 0.2, 1} if own_pass else {0, 0, 0, 1}})
		look := scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))
		look.mask = Mask_Id(len(s.masks))
		draws := scene_add_draws(&s, {Scene_Fill{path = square, transform = id, look = look}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {4, 4}, clip = {0, 0, 4, 4}, uncoloured = uncoloured})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns)), color = {1, 0, 0, 1}})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				want := [4]f32{0.5, 0, 0, 1} if x % 4 < 2 else {0.2 if own_pass else 0, 0, 0, 1}
				d := target_px(&tg, x, y) - want
				worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
			}
		}
		testing.expectf(t, worst * 255 <= 1.5, "a mask in a cell (own pass %v, uncoloured %v) is %.1f levels off", own_pass, uncoloured, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// A Porter-Duff operation on a layer or a run is bounded: Copy of a
// translucent blue rectangle over red replaces the red where the content
// covers (its half-covered edge column included, with its coverage once)
// and leaves the red everywhere else.
@(test)
test_scene_truth_bounded_ops :: proc(t: ^testing.T) {
	W, H :: 24, 24
	rect := [4]Vec2{{4.5, 4}, {14, 4}, {14, 14}, {4.5, 14}}
	blue := [4]f32{0, 0, 0.5, 0.5}
	for as_run in ([2]bool{false, true}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {1, 0, 0, 1}})
		look := scene_look(scene_add_paint(&s, Scene_Solid{blue}))
		if as_run {
			left := scene_polygon(&s, {{4.5, 4}, {10, 4}, {10, 14}, {4.5, 14}})
			shift := scene_add_transform(&s, transform_translation(4, 0))
			g0 := u32(len(s.glyphs))
			append(&s.glyphs, Scene_Glyph{left, id}, Scene_Glyph{left, shift})
			append(&s.runs, Scene_Run{{g0, 2}, id})
			look.blend.op = .Copy
			scene_draw(&s, Scene_Glyphs{run = Run_Id(len(s.runs)), look = look})
		} else {
			scene_draw(&s, Layer_Push{opacity = 1, isolated = true, blend = {op = .Copy}})
			scene_draw(&s, Scene_Fill{path = scene_polygon(&s, rect[:]), transform = id, look = look})
			scene_draw(&s, Layer_Pop{})
		}
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				f := pixel_area(rect[:], x, y)
				want := blue * f if blue[3] * f * 255 >= 0.5 else [4]f32{1, 0, 0, 1}
				d := target_px(&tg, x, y) - want
				worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "bounded Copy (run %v) is %.1f levels off", as_run, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// A non-isolated group over an opaque backdrop B (PDF 11.4.4): red at 0.5
// over (2, 2)..(14, 14), green at 0.5 Multiply over (8, 8)..(20, 20), which
// blends with B. G is the two drawn straight onto B, a_g their alphas'
// union, the group's colour G - (1 - a_g) B. At opacity 0.5 the result is
// (G + B) / 2; screened, (1 - a_g) B + a_g Screen(B, colour), which only
// a_g tracked apart from G (always 1 over B) gets right.
@(test)
test_scene_truth_groups :: proc(t: ^testing.T) {
	W, H :: 24, 24
	back := [3]f32{0.2, 0.4, 0.8}
	for screen in ([2]bool{false, true}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {back.r, back.g, back.b, 1}})
		red := scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))
		red.opacity = 0.5
		green := scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))
		green.opacity = 0.5
		green.blend.mode = .Multiply
		scene_draw(&s, Layer_Push{opacity = 1 if screen else 0.5, blend = {mode = .Screen if screen else .Normal}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{2, 2}, {14, 2}, {14, 14}, {2, 14}}), transform = id, look = red})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{8, 8}, {20, 8}, {20, 20}, {8, 20}}), transform = id, look = green})
		scene_draw(&s, Layer_Pop{})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				g := back
				a: f32
				if x >= 2 && x < 14 && y >= 2 && y < 14 {
					g = 0.5 * g + 0.5 * [3]f32{1, 0, 0}
					a = 0.5
				}
				if x >= 8 && x < 20 && y >= 8 && y < 20 {
					g = 0.5 * g + 0.5 * ([3]f32{0, 1, 0} * g)
					a = a + 0.5 - a * 0.5
				}
				want := (g + back) * 0.5
				if screen {
					own := (g - (1 - a) * back) / a if a > 0 else 0
					want = (1 - a) * back + a * (back + own - back * own)
				}
				got := target_px(&tg, x, y)
				worst = max(worst, abs(got.r - want.r), abs(got.g - want.g), abs(got.b - want.b), abs(got.a - 1))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "non-isolated group (screen %v) is %.1f levels off", screen, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// The four (isolated, knockout) groups of PDF 11.4 over an opaque backdrop
// B, and a non-isolated knockout group with an opaque first element,
// screened (a Normal group's result doesn't depend on its alpha): red at
// opacity q1 over (2, 2)..(14, 14), then green at 0.5 Multiply over
// (8.5, 8)..(20, 20), shape 0.5 in its left column. The truth follows
// 11.4's compositing per pixel (tools/scene_truth has the same cases).
// With green Normal, the non-isolated groups read nothing of B and are
// drawn as isolated ones (scene_backdrop_groups): the truth, still
// composited over B, says that is the same.
@(test)
test_scene_truth_knockout :: proc(t: ^testing.T) {
	W, H :: 24, 24
	back := [3]f32{0.2, 0.4, 0.8}
	over :: proc(pb: [3]f32, ab: f32, cs: [3]f32, as: f32, multiply: bool) -> ([3]f32, f32) {
		cb := pb / ab if ab > 0 else 0
		mixed := (1 - ab) * cs + ab * (cb * cs if multiply else cs)
		return as * mixed + (1 - as) * pb, ab + as - ab * as
	}
	Combo :: struct {
		isolated, knockout, screen: bool,
		q1:                         f32,
		normal:                     bool,
	}
	for combo in ([8]Combo{{false, false, false, 0.5, false}, {true, false, false, 0.5, false}, {false, true, false, 0.5, false}, {true, true, false, 0.5, false}, {false, true, true, 1, false}, {false, false, false, 0.5, true}, {false, true, false, 0.5, true}, {false, false, true, 0.5, true}}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {back.r, back.g, back.b, 1}})
		red := scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))
		red.opacity = combo.q1
		green := scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))
		green.opacity = 0.5
		green.blend.mode = .Normal if combo.normal else .Multiply
		rect2 := [4]Vec2{{8.5, 8}, {20, 8}, {20, 20}, {8.5, 20}}
		scene_draw(&s, Layer_Push{opacity = 1, isolated = combo.isolated, knockout = combo.knockout, blend = {mode = .Screen if combo.screen else .Normal}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{2, 2}, {14, 2}, {14, 14}, {2, 14}}), transform = id, look = red})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, rect2[:]), transform = id, look = green})
		scene_draw(&s, Layer_Pop{})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				pz := [3]f32{} if combo.isolated else back
				az: f32 = 0 if combo.isolated else 1
				p, a := pz, az
				ag: f32
				f1: f32 = 1 if x >= 2 && x < 14 && y >= 2 && y < 14 else 0
				fs := [2]f32{f1, pixel_area(rect2[:], x, y)}
				qs := [2]f32{combo.q1, 0.5}
				cs := [2][3]f32{{1, 0, 0}, {0, 1, 0}}
				for i in 0 ..< 2 {
					f, q := fs[i], qs[i]
					if combo.knockout {
						pt, at := over(pz, az, cs[i], q, i == 1 && !combo.normal)
						p, a = (1 - f) * p + f * pt, (1 - f) * a + f * at
						ag = (1 - f) * ag + f * q
					} else {
						p, a = over(p, a, cs[i], f * q, i == 1 && !combo.normal)
						ag = ag + f * q - ag * f * q
					}
				}
				own := p if combo.isolated else p - (1 - ag) * pz
				want := own + (1 - ag) * back
				if combo.screen {
					c := own / ag if ag > 0 else 0
					want = (1 - ag) * back + ag * (back + c - back * c)
				}
				got := target_px(&tg, x, y)
				worst = max(worst, abs(got.r - want.r), abs(got.g - want.g), abs(got.b - want.b), abs(got.a - 1))
			}
		}
		testing.expectf(t, worst * 255 <= 1, "group %v is %.1f levels off", combo, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// Interval [a, b] exact overlap fraction over a 1D pixel [x, x+1] under
// periodic tiling of period `p` (shifted by `off`), assuming intervals fit
// within one period without overlap.
@(private = "file")
interval_periodic_cov :: proc(x: int, p, off, a, b: f32) -> f32 {
	x0, x1 := f32(x), f32(x + 1)
	k0 := int(math.floor((x0 - off - b) / p))
	k1 := int(math.ceil((x1 - off - a) / p))
	cov: f32
	for k in k0 ..= k1 {
		base := off + f32(k) * p
		lo := max(x0, base + a)
		hi := min(x1, base + b)
		if hi > lo {
			cov += hi - lo
		}
	}
	return clamp(cov, 0, 1)
}

// Fractional vertical seam (1.5 px stroke on a 40x25 cell scaled 1.5x to a
// 60x37.5 px device period): the exact area across y = 36, 37, 38 is
// 0.25, 1.0, 0.25 (64/255/64), not 0/194/0 from 1x nearest rounding.
@(test)
test_scene_truth_pattern_fractional_seam :: proc(t: ^testing.T) {
	W, H :: 64, 96
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	green := scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))
	border := scene_add_stroke(&s, {width = 1, miter_limit = 4})
	draws := scene_add_draws(&s, {Scene_Stroke{path = scene_polygon(&s, {{0, 0}, {40, 0}, {40, 25}, {0, 25}}), transform = id, style = border, look = green}})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_scaling(1.5, 1.5)), step = {40, 25}, clip = {0, 0, 40, 25}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	// Interior x = 30 sees only the horizontal seam stripes y mod 37.5 in [0, 0.75) U [36.75, 37.5).
	for pair in ([3][2]f32{{36, 0.25}, {37, 1.0}, {38, 0.25}}) {
		got := target_px(&tg, 30, int(pair[0])).g
		testing.expectf(t, abs(got - pair[1]) * 255 <= 1.5, "seam y=%d: got %.1f/255, want %.1f/255", int(pair[0]), got * 255, pair[1] * 255)
	}
	worst: f32
	for y in 0 ..< H {
		want := clamp(interval_periodic_cov(y, 37.5, 0, 0, 0.75) + interval_periodic_cov(y, 37.5, 0, 36.75, 37.5), 0, 1)
		for x in 2 ..< 58 {
			d := abs(target_px(&tg, x, y).g - want)
			worst = max(worst, d)
		}
	}
	testing.expectf(t, worst * 255 <= 1.5, "fractional seam row coverage is %.1f levels off", worst * 255)
}

// Fractional tile sizes (15.495, 11.25 overlapping, and 100/72 dpi = 16.667)
// match exact periodic rectangle coverage within 2 levels at thirds of a pixel
// and ~22 levels at arbitrary positions.
@(test)
test_scene_truth_pattern_fractional_size :: proc(t: ^testing.T) {
	W, H :: 64, 64
	Rect_Case :: struct {
		label:               string,
		scale, step, r, max: f32,
	}
	for c in ([2]Rect_Case{{"10.33@1.5", 1.5, 10.33, 5.165, 22}, {"12@100/72", 100.0 / 72.0, 12, 6, 2}}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {c.r, 0}, {c.r, c.r}, {0, c.r}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_scaling(c.scale, c.scale)), step = {c.step, c.step}, clip = {0, 0, c.step, c.step}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		p_dev := c.step * c.scale
		r_dev := c.r * c.scale
		worst: f32
		for y in 0 ..< H {
			cy := interval_periodic_cov(y, p_dev, 0, 0, r_dev)
			for x in 0 ..< W {
				want := interval_periodic_cov(x, p_dev, 0, 0, r_dev) * cy
				worst = max(worst, abs(target_px(&tg, x, y).b - want))
			}
		}
		testing.expectf(t, worst * 255 <= c.max, "%s fractional size is %.1f levels off", c.label, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}

	// Overlapping translucent copies at a fractional device step (11.25 px):
	// four 10x10 squares scaled by 0.75 inside a 15x15 step (same geometry
	// as scene_pattern_resampled), folded and sampled cleanly without seams.
	// Per-subregion exact colour in [0, 11.25)^2 (where cell is [0, 15)^2):
	// Each copy covers [0, 15) x [0, 15), so [0, 3.75) in x gets two copies
	// (right half [7.5, 11.25) under left half [0, 3.75)).
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	c00 := [4]f32{0.5, 0, 0, 0.5}
	c10 := [4]f32{0, 0.5, 0, 0.5}
	c01 := [4]f32{0, 0, 0.5, 0.5}
	c11 := [4]f32{0.5, 0.5, 0, 0.5}
	draws := scene_add_draws(&s, {
		Scene_Fill{path = scene_polygon(&s, {{0, 0}, {10, 0}, {10, 10}, {0, 10}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{c00}))},
		Scene_Fill{path = scene_polygon(&s, {{10, 0}, {20, 0}, {20, 10}, {10, 10}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{c10}))},
		Scene_Fill{path = scene_polygon(&s, {{0, 10}, {10, 10}, {10, 20}, {0, 20}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{c01}))},
		Scene_Fill{path = scene_polygon(&s, {{10, 10}, {20, 10}, {20, 20}, {10, 20}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{c11}))},
	})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_scaling(0.75, 0.75)), step = {15, 15}, clip = {0, 0, 20, 20}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	// Subregions across one 11.25 period along an axis:
	//   [0, 3.75): overlap of prior copy [11.25, 15) (quadrant 1) UNDER current copy [0, 3.75) (quadrant 0)
	//   [3.75, 7.5): single copy [3.75, 7.5) (quadrant 0)
	//   [7.5, 11.25): single copy [7.5, 11.25) (quadrant 1)
	over :: proc(top, bot: [4]f32) -> [4]f32 {return top + bot * (1 - top.a)}
	bands := [3][2]f32{{0, 3.75}, {3.75, 7.5}, {7.5, 11.25}}
	worst: f32
	for y in 0 ..< H {
		wy: [3]f32
		for j in 0 ..< 3 {
			wy[j] = interval_periodic_cov(y, 11.25, 0, bands[j][0], bands[j][1])
		}
		for x in 0 ..< W {
			wx: [3]f32
			for i in 0 ..< 3 {
				wx[i] = interval_periodic_cov(x, 11.25, 0, bands[i][0], bands[i][1])
			}
			want: [4]f32
			for j in 0 ..< 3 {
				for i in 0 ..< 3 {
					w := wx[i] * wy[j]
					if w == 0 {
						continue
					}
					c: [4]f32
					switch {
					case i == 0 && j == 0:
						c = over(c00, over(c10, over(c01, c11)))
					case i == 0:
						top := c00 if j == 1 else c01
						bot := c10 if j == 1 else c11
						c = over(top, bot)
					case j == 0:
						top := c00 if i == 1 else c10
						bot := c01 if i == 1 else c11
						c = over(top, bot)
					case:
						c = c00 if i == 1 && j == 1 else c10 if i == 2 && j == 1 else c01 if i == 1 && j == 2 else c11
					}
					want += over(c, {0, 0, 0, 1}) * w
				}
			}
			d := target_px(&tg, x, y) - want
			worst = max(worst, abs(d[0]), abs(d[1]), abs(d[2]), abs(d[3]))
		}
	}
	testing.expectf(t, worst * 255 <= 24, "overlapping 11.25 tile is %.1f levels off", worst * 255)
}

// Fractional tile phase and 30-degree rotation match exact replicated polygon
// coverage.
@(test)
test_scene_truth_pattern_phase_and_rotation :: proc(t: ^testing.T) {
	W, H :: 64, 64
	// 1. Fractional phase on an integer 30x30 tile.
	{
		tg: Scene_Target
		target_open(&tg, W, H)
		defer target_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {10, 0}, {10, 10}, {0, 10}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_translation(-0.394, 0.567)), step = {30, 30}, clip = {0, 0, 30, 30}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for y in 0 ..< H {
			cy := interval_periodic_cov(y, 30, 0.567, 0, 10)
			for x in 0 ..< W {
				want := interval_periodic_cov(x, 30, -0.394, 0, 10) * cy
				worst = max(worst, abs(target_px(&tg, x, y).g - want))
			}
		}
		testing.expectf(t, worst * 255 <= 22, "fractional phase is %.1f levels off", worst * 255)
	}
	// 2. 30-degree rotated 20x20 checkerboard.
	{
		tg: Scene_Target
		target_open(&tg, W, H)
		defer target_close(&tg)
		s: Scene
		scene_init(&s)
		defer scene_destroy(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		xf := transform_rotation(30 * math.PI / 180)
		draws := scene_add_draws(&s, {
			Scene_Fill{path = scene_polygon(&s, {{0, 0}, {10, 0}, {10, 10}, {0, 10}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))},
			Scene_Fill{path = scene_polygon(&s, {{10, 10}, {20, 10}, {20, 20}, {10, 20}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))},
		})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, xf), step = {20, 20}, clip = {0, 0, 20, 20}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		inv := transform_inverse(xf)
		// Map canvas corners into pattern space to bound covering copies.
		lo, hi := Vec2{max(f32), max(f32)}, Vec2{min(f32), min(f32)}
		for q in ([4]Vec2{{0, 0}, {W, 0}, {0, H}, {W, H}}) {
			v := transform_point(inv, q.x, q.y)
			lo = {min(lo.x, v.x), min(lo.y, v.y)}
			hi = {max(hi.x, v.x), max(hi.y, v.y)}
		}
		i0, i1 := int(math.floor(lo.x / 20)) - 1, int(math.ceil(hi.x / 20)) + 1
		j0, j1 := int(math.floor(lo.y / 20)) - 1, int(math.ceil(hi.y / 20)) + 1
		worst: f32
		for y in 0 ..< H {
			for x in 0 ..< W {
				want: f32
				for j in j0 ..= j1 {
					for i in i0 ..= i1 {
						ox, oy := f32(i * 20), f32(j * 20)
						for sub in ([2][2]f32{{0, 0}, {10, 10}}) {
							sx, sy := ox + sub[0], oy + sub[1]
							poly := [4]Vec2{
								transform_point(xf, sx, sy),
								transform_point(xf, sx + 10, sy),
								transform_point(xf, sx + 10, sy + 10),
								transform_point(xf, sx, sy + 10),
							}
							want += pixel_area(poly[:], x, y)
						}
					}
				}
				worst = max(worst, abs(target_px(&tg, x, y).g - clamp(want, 0, 1)))
			}
		}
		testing.expectf(t, worst * 255 <= 22, "30-deg rotated checkerboard is %.1f levels off", worst * 255)
	}
}

// A long step (100x100) at a fractional phase (-89.5, 0) stays reach-clipped
// close to the canvas while its 0.5-texel padding prevents edge wrap.
@(test)
test_scene_truth_pattern_long_step_fractional :: proc(t: ^testing.T) {
	W, H :: 24, 12
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 2}, {8, 2}, {8, 10}, {0, 10}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))}})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_translation(-89.5, 0)), step = {100, 100}, clip = {0, 0, 100, 100}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
	tile := tg.canvas.build.render.tiles[0].plan.size
	testing.expectf(t, tile.x <= W * 3 + 4 && tile.y <= H, "fractional long step tile is %v", tile)
	renderer_flush(&tg.renderer, &tg.canvas)
	// Visible copy lands at x in [10.5, 18.5], y in [2, 10).
	worst: f32
	for y in 0 ..< H {
		cy: f32 = 1 if y >= 2 && y < 10 else 0
		for x in 0 ..< W {
			cx := clamp(min(f32(x + 1), 18.5) - max(f32(x), 10.5), 0, 1)
			worst = max(worst, abs(target_px(&tg, x, y).b - cx * cy))
		}
	}
	testing.expectf(t, worst * 255 <= 2, "fractional long step is %.1f levels off", worst * 255)
}

// A host Scene_Image_Paint with sampling=.Linear and Repeat stays 1-tap bilinear
// when minified rather than triggering supersampled box averaging.
@(test)
test_scene_image_linear_repeat_stays_bilinear :: proc(t: ^testing.T) {
	W, H :: 4, 4
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	tex := [4][4]u8 {
		{255, 0, 0, 255},
		{0, 0, 0, 255},
		{0, 0, 0, 255},
		{0, 0, 0, 255},
	}
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	id_img, _ := renderer_make_image(&tg.renderer, image_source_rgba((cast([^]u8)&tex[0][0])[:16], 4, 1), {.Premultiplied})
	defer image_destroy(&tg.renderer, id_img)
	img := scene_add_image(&s, id_img)
	paint := scene_add_paint(&s, Scene_Image_Paint {
		image     = img,
		transform = scene_add_transform(&s, transform_scaling(0.25, 1)),
		sampling  = .Linear,
		repeat    = {.X, .Y},
		tint      = {1, 1, 1, 1},
	})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
	testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
	// Pixel x=0 samples u=0.5*4=2.0 (between texels 1 and 2, both black) under
	// 1-tap bilinear, whereas a 4-tap box filter would average in texel 0's red.
	px := target_px(&tg, 0, 0)
	testing.expectf(t, px.r < 0.05 && px.a > 0.99, "host linear repeat sampled box filter: %v", px)
}

// A fractional 277.78 px shading pattern (matching large PDF shadings) renders
// cleanly through a 3x tile (whole pixel bounds detect boundary wrap without
// double-coverage darkening): interior gradient matches within 1 level,
// edge/corner green avoids double coverage within 2 levels, and RGB stays
// within 24 levels.
@(test)
test_scene_truth_pattern_large_single_copy_shading :: proc(t: ^testing.T) {
	W, H :: 278, 278
	tg: Scene_Target
	target_open(&tg, W, H)
	defer target_close(&tg)
	s: Scene
	scene_init(&s)
	defer scene_destroy(&s)
	id := scene_add_transform(&s, TRANSFORM_IDENTITY)
	scale :: f32(0.75 * 100.0 / 72.0)
	cell_w :: f32(266.667)
	stops := [2]Gradient_Stop{{0, {0, 0, 1, 1}}, {1, {1, 0, 0, 1}}}
	sr := Range{u32(len(s.stops)), 2}
	append(&s.stops, stops[0], stops[1])
	grad := scene_add_paint(&s, Scene_Linear{transform = id, start = {0, 0}, end = {cell_w, cell_w}, stops = sr})
	draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {cell_w, 0}, {cell_w, cell_w}, {0, cell_w}}), transform = id, look = scene_look(grad)}})
	append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_scaling(scale, scale)), step = {cell_w, cell_w}, clip = {0, 0, cell_w, cell_w}})
	paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
	scene_draw(&s, Scene_Clear{{0, 0, W, H}, {1, 1, 1, 1}})
	scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {cell_w, 0}, {cell_w, cell_w}, {0, cell_w}}), transform = scene_add_transform(&s, transform_scaling(scale, scale)), look = scene_look(paint)})
	testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
	tile := tg.canvas.build.render.tiles[0]
	testing.expect(t, image_id_valid(tile.image) && tile.plan.size == {834, 834} && !tile.plan.repeat.x && !tile.plan.repeat.y)
	renderer_flush(&tg.renderer, &tg.canvas)
	// Interior (139, 139): exact gradient.
	mid := target_px(&tg, 139, 139)
	mgrad_t := (139.5 + 139.5) / (2 * cell_w * scale)
	testing.expectf(t, abs(mid.r - mgrad_t) * 255 <= 1 && abs(mid.g) * 255 <= 1 && abs(mid.b - (1 - mgrad_t)) * 255 <= 1,
		"interior (139, 139) got %v, want {%.4f, 0, %.4f, 1}", mid, mgrad_t, 1 - mgrad_t)
	// Edge (277, 100): cov = 0.778 -> no double-coverage darkening or neighbor wrap.
	px := target_px(&tg, 277, 100)
	cov := cell_w * scale - 277
	grad_t := (277 + cov * 0.5 + 100.5) / (2 * cell_w * scale)
	want_r := cov * grad_t + (1 - cov)
	want_g := 1 - cov
	want_b := cov * (1 - grad_t) + (1 - cov)
	testing.expectf(t, abs(px.r - want_r) * 255 <= 2 && abs(px.g - want_g) * 255 <= 2 && abs(px.b - want_b) * 255 <= 2,
		"edge (277, 100) got %v, want {%.4f, %.4f, %.4f, 1}", px, want_r, want_g, want_b)
	// Corner (277, 277): cov = 0.778^2 = 0.605 -> no quadruple-coverage darkening.
	cn := target_px(&tg, 277, 277)
	ccov := cov * cov
	cgrad_t := (277 + cov * 0.5 + 277 + cov * 0.5) / (2 * cell_w * scale)
	cw_r := ccov * cgrad_t + (1 - ccov)
	cw_g := 1 - ccov
	cw_b := ccov * (1 - cgrad_t) + (1 - ccov)
	testing.expectf(t, abs(cn.r - cw_r) * 255 <= 2 && abs(cn.g - cw_g) * 255 <= 2 && abs(cn.b - cw_b) * 255 <= 2,
		"corner (277, 277) got %v, want {%.4f, %.4f, %.4f, 1}", cn, cw_r, cw_g, cw_b)
}

// Fractional cells larger than 256px across multiple copies (both 300.5 and
// 300.3 px periods, without 2x span downscaling) supersample cleanly at 3x.
@(test)
test_scene_truth_pattern_large_multi_copy_no_cliff :: proc(t: ^testing.T) {
	W, H :: 700, 32
	for period in ([2]f32{300.5, 300.3}) {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		edge := period * 0.5
		draws := scene_add_draws(&s, {
			Scene_Fill{path = scene_polygon(&s, {{0, 0}, {edge, 0}, {edge, period}, {0, period}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 0, 1, 1}}))},
			Scene_Fill{path = scene_polygon(&s, {{edge, 0}, {period, 0}, {period, period}, {edge, period}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{1, 0, 0, 1}}))},
		})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = id, step = {period, period}, clip = {0, 0, period, period}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, draw_scene(&tg.canvas, &s), Scene_Problem{})
		testing.expect(t, tg.canvas.build.render.tiles[0].plan.supersampled.x)
		// Period keeps s=3 without dropping to 2x on few-copy spans.
		testing.expect_value(t, tg.canvas.build.render.tiles[0].plan.size.x, u32(math.ceil(period * 3 - 1e-3)))
		renderer_flush(&tg.renderer, &tg.canvas)
		worst: f32
		for x in 0 ..< W {
			want_r := interval_periodic_cov(x, period, 0, edge, period)
			worst = max(worst, abs(target_px(&tg, x, 16).r - want_r))
		}
		testing.expectf(t, worst * 255 <= 22, "period=%.1f worst=%.1f levels > 22", period, worst * 255)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// Arbitrary non-quarter-pixel edge positions and fractional phases stay bounded
// within ~1/(4s) (~21.25/255 at 3x) with no 2x regression.
@(test)
test_scene_truth_pattern_arbitrary_phase_accuracy :: proc(t: ^testing.T) {
	W, H :: 64, 16
	Phase_Case :: struct {
		label:      string,
		period, ox: f32,
		edge_frac:  f32,
		max_levels: f32,
	}
	cases := [3]Phase_Case{
		{"3x phase 0.13", 10.33, 0.13, 0.37, 22},
		{"3x phase 0.61", 10.33, 0.61, 0.19, 22},
		{"3x exact period 10.3333", 31.0 / 3.0, 0.13, 0.41, 22},
	}
	for c in cases {
		tg: Scene_Target
		target_open(&tg, W, H)
		s: Scene
		scene_init(&s)
		id := scene_add_transform(&s, TRANSFORM_IDENTITY)
		rw := c.period * 0.5 + c.edge_frac
		draws := scene_add_draws(&s, {Scene_Fill{path = scene_polygon(&s, {{0, 0}, {rw, 0}, {rw, c.period}, {0, c.period}}), transform = id, look = scene_look(scene_add_paint(&s, Scene_Solid{{0, 1, 0, 1}}))}})
		append(&s.patterns, Pattern_Cell{draws = draws, transform = scene_add_transform(&s, transform_translation(c.ox, 0)), step = {c.period, c.period}, clip = {0, 0, c.period, c.period}})
		paint := scene_add_paint(&s, Scene_Pattern_Paint{pattern = Pattern_Id(len(s.patterns))})
		scene_draw(&s, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 1}})
		scene_draw(&s, Scene_Fill{path = scene_polygon(&s, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id, look = scene_look(paint)})
		testing.expect_value(t, target_draw(&tg, &s), Scene_Problem{})
		worst: f32
		for x in 0 ..< W {
			want := interval_periodic_cov(x, c.period, c.ox, 0, rw)
			worst = max(worst, abs(target_px(&tg, x, 8).g - want))
		}
		testing.expectf(t, worst * 255 <= c.max_levels, "%s worst %.2f > %.0f levels", c.label, worst * 255, c.max_levels)
		scene_destroy(&s)
		target_close(&tg)
	}
}

// A single-copy pattern with opaque overlapping layers (red under green)
// isolates its cell in a tile rather than drawing directly through the outer
// anti-aliased shape, which would leak red on soft edges.
@(test)
test_scene_truth_pattern_single_copy_layered_no_conflation :: proc(t: ^testing.T) {
	W, H :: 64, 64
	circle_poly :: proc(cx, cy, r: f32) -> [64]Vec2 {
		pts: [64]Vec2
		for i in 0 ..< 64 {
			a := f32(i) * (2 * math.PI / 64)
			pts[i] = {cx + r * math.cos(a), cy + r * math.sin(a)}
		}
		return pts
	}
	pts := circle_poly(32, 32, 24)
	tg_pat, tg_ref: Scene_Target
	target_open(&tg_pat, W, H)
	defer target_close(&tg_pat)
	target_open(&tg_ref, W, H)
	defer target_close(&tg_ref)
	s_pat, s_ref: Scene
	scene_init(&s_pat)
	defer scene_destroy(&s_pat)
	scene_init(&s_ref)
	defer scene_destroy(&s_ref)

	id_pat := scene_add_transform(&s_pat, TRANSFORM_IDENTITY)
	draws := scene_add_draws(&s_pat, {
		Scene_Fill{path = scene_polygon(&s_pat, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id_pat, look = scene_look(scene_add_paint(&s_pat, Scene_Solid{{1, 0, 0, 1}}))},
		Scene_Fill{path = scene_polygon(&s_pat, {{0, 0}, {W, 0}, {W, H}, {0, H}}), transform = id_pat, look = scene_look(scene_add_paint(&s_pat, Scene_Solid{{0, 1, 0, 1}}))},
	})
	append(&s_pat.patterns, Pattern_Cell{draws = draws, transform = id_pat, step = {W, H}, clip = {0, 0, W, H}})
	pp := scene_add_paint(&s_pat, Scene_Pattern_Paint{pattern = Pattern_Id(len(s_pat.patterns))})
	scene_draw(&s_pat, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 0}})
	scene_draw(&s_pat, Scene_Fill{path = scene_polygon(&s_pat, pts[:]), transform = id_pat, look = scene_look(pp)})
	testing.expect_value(t, target_draw(&tg_pat, &s_pat), Scene_Problem{})

	id_ref := scene_add_transform(&s_ref, TRANSFORM_IDENTITY)
	scene_draw(&s_ref, Scene_Clear{{0, 0, W, H}, {0, 0, 0, 0}})
	scene_draw(&s_ref, Scene_Fill{path = scene_polygon(&s_ref, pts[:]), transform = id_ref, look = scene_look(scene_add_paint(&s_ref, Scene_Solid{{0, 1, 0, 1}}))})
	testing.expect_value(t, target_draw(&tg_ref, &s_ref), Scene_Problem{})

	max_diff := 0
	for i in 0 ..< len(tg_pat.backend.pixels) {
		max_diff = max(max_diff, abs(int(tg_pat.backend.pixels[i]) - int(tg_ref.backend.pixels[i])))
	}
	testing.expectf(t, max_diff == 0, "layered single-copy pattern leaked bottom layer: max diff %d", max_diff)
}
