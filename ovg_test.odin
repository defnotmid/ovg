package ovg

import "core:log"
import "core:math"
import "core:mem"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"

import cv "deps:ocurves"
import ft "deps:oglyph/font"
import work "deps:oplat/work"

// ---- helpers ------------------------------------------------------------------

@(private = "file")
Sw :: struct {
	backend: Software_Backend,
	renderer: Renderer,
	canvas:  Canvas,
}

@(private = "file")
sw_open :: proc(s: ^Sw, w, h: u32) {
	software_backend_init(&s.backend)
	renderer_init(&s.renderer, software_backend(&s.backend))
	canvas_init(&s.canvas, renderer_target(&s.renderer))
	set_size(&s.canvas, w, h)
}

@(private = "file")
sw_close :: proc(s: ^Sw) {
	canvas_destroy(&s.canvas)
	renderer_destroy(&s.renderer)
	software_backend_destroy(&s.backend)
}

@(private = "file")
px :: proc(s: ^Sw, x, y: u32) -> [4]u8 {
	i := (y * s.backend.width + x) * 4
	p := s.backend.pixels
	return {p[i], p[i + 1], p[i + 2], p[i + 3]}
}

// ---- geometry / color / containers --------------------------------------------------

@(test)
test_transform :: proc(t: ^testing.T) {
	p := transform_point(transform_translation(10, 20), 5, 7)
	testing.expect_value(t, p, Vec2{15, 27})

	m := transform_rotation(0.73)
	m[4] += 4
	m[5] -= 2
	m = transform_multiply(m, transform_scaling(1.5, 2))
	id := transform_multiply(m, transform_inverse(m))
	for v, i in TRANSFORM_IDENTITY {
		testing.expect(t, abs(id[i] - v) < 1e-4)
	}
}

@(test)
test_vector_math :: proc(t: ^testing.T) {
	v := Vec2{3, 4}
	testing.expect(t, abs(normalize(&v) - 5) < 1e-6)
	testing.expect(t, abs(v.x - 0.6) < 1e-6 && abs(v.y - 0.8) < 1e-6)
	// femtovg's sign convention: negated standard cross product.
	testing.expect_value(t, cross({1, 0}, {0, 1}), -1)
}

@(test)
test_rect_intersect :: proc(t: ^testing.T) {
	testing.expect_value(t, rect_intersect({0, 0, 10, 10}, {5, 5, 10, 10}), Rect{5, 5, 5, 5})
}

@(test)
test_color :: proc(t: ^testing.T) {
	c := hex_color("#ff8000")
	testing.expect(t, c.r == 1 && abs(c.g - 128.0 / 255) < 1e-6 && c.b == 0)
	c = hex_color("00ff00cc")
	testing.expect(t, abs(c.a - 204.0 / 255) < 1e-6)
	testing.expect_value(t, hex_color("zzz"), BLACK)
	testing.expect_value(t, hex_color("#F90"), rgb(255, 153, 0))
	testing.expect_value(t, hex_color("f90"), rgb(255, 153, 0))
	testing.expect_value(t, hex_color("#F90A"), rgba(255, 153, 0, 170))
	testing.expect_value(t, hex_color("#000"), BLACK)
	_, ok := hex_color_parse("#12345")
	testing.expect(t, !ok)
	_, ok = hex_color_parse("#12G")
	testing.expect(t, !ok)
	_, ok = hex_color_parse("")
	testing.expect(t, !ok)
	c, ok = hex_color_parse("#11223344")
	testing.expect(t, ok && c == rgba(0x11, 0x22, 0x33, 0x44))
	testing.expect_value(t, premultiplied({0.5, 0.5, 0.5, 0.5}), Color{0.25, 0.25, 0.25, 0.5})
	g := hsl(1.0 / 3.0, 1, 0.5)
	testing.expect(t, abs(g.g - 1) < 1e-4 && abs(g.r) < 1e-4)
}

@(test)
test_slot_map :: proc(t: ^testing.T) {
	m: Slot_Map(u32)
	slot_map_init(&m)
	defer slot_map_destroy(&m)
	a := slot_map_insert(&m, 42)
	testing.expect_value(t, slot_map_get(&m, a)^, 42)
	v, ok := slot_map_remove(&m, a)
	testing.expect(t, ok && v == 42)
	testing.expect(t, slot_map_get(&m, a) == nil)
	b := slot_map_insert(&m, 99)
	testing.expect(t, b.idx == a.idx && b.gen != a.gen)
	testing.expect(t, slot_map_get(&m, a) == nil)
	testing.expect_value(t, slot_map_get(&m, b)^, 99)
}

// ---- paths -----------------------------------------------------------------------------

@(test)
test_path_shapes :: proc(t: ^testing.T) {
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 1, 2, 10, 20)
	// Four sides, the last the close's line back to the start.
	testing.expect(t, len(p.contours) == 1 && p.contours[0].closed && p.contours[0].segs == 4)
	testing.expect_value(t, p.pts[2], Vec2{11, 22})
	testing.expect_value(t, path_pen(&p), Vec2{1, 2})

	path_reset(&p)
	path_circle(&p, 0, 0, 10)
	// Four cubics, ending where they start, so no closing line.
	testing.expect(t, len(p.contours) == 1 && p.contours[0].closed && p.contours[0].segs == 4)
	testing.expect_value(t, len(p.pts), 13)
}

@(test)
test_path_queries :: proc(t: ^testing.T) {
	vb: Void_Backend
	c: Canvas
	r: Renderer
	renderer_init(&r, void_backend(&vb))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 100, 100)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 10, 20)
	testing.expect_value(t, path_bounds(&c, &p), Bounds{0, 0, 10, 20})
	testing.expect(t, contains_point(&c, &p, 5, 5, .Even_Odd))
	testing.expect(t, !contains_point(&c, &p, 20, 20, .Even_Odd))
	// Queries leave nothing in the frame.
	testing.expect_value(t, len(c.shape_words), 0)
	// A circle's bounds are exact (its turning points, not its controls).
	path_reset(&p)
	path_circle(&p, 50, 50, 10)
	testing.expect_value(t, path_bounds(&c, &p), Bounds{40, 40, 60, 60})
	// Two squares both drawn the Solid way round, the inner marked Hole:
	// Hole winds it the other way, so the middle is out under either rule.
	path_reset(&p)
	path_move_to(&p, 0, 0)
	path_line_to(&p, 0, 30)
	path_line_to(&p, 30, 30)
	path_line_to(&p, 30, 0)
	path_close(&p)
	path_move_to(&p, 10, 10)
	path_line_to(&p, 10, 20)
	path_line_to(&p, 20, 20)
	path_line_to(&p, 20, 10)
	path_close(&p)
	path_solidity(&p, .Hole)
	for rule in Fill_Rule {
		testing.expect(t, contains_point(&c, &p, 5, 5, rule))
		testing.expect(t, !contains_point(&c, &p, 15, 15, rule))
	}
	// Under the transform.
	translate(&c, 100, 0)
	testing.expect(t, contains_point(&c, &p, 105, 5, .Non_Zero))
	testing.expect(t, !contains_point(&c, &p, 5, 5, .Non_Zero))
}

@(test)
test_gradient_synthesize :: proc(t: ^testing.T) {
	stops := []Gradient_Stop{{0, {1, 0, 0, 1}}, {1, {0, 0, 1, 1}}}
	ramp: [GRADIENT_RAMP_WIDTH][4]f16
	gradient_synthesize({stops, 1}, &ramp)
	testing.expect(t, ramp[0] == {1, 0, 0, 1})
	testing.expect(t, ramp[255][2] >= 0.99 && ramp[255][0] <= 0.01)

	// A last stop before 1.0 pads to the end.
	short := []Gradient_Stop{{0, {1, 0, 0, 1}}, {0.5, {0, 1, 0, 1}}}
	gradient_synthesize({short, 1}, &ramp)
	testing.expect(t, ramp[255][1] == 1 && ramp[255][3] == 1)
}

// ---- canvas recording -------------------------------------------------------------------

@(test)
test_canvas_void :: proc(t: ^testing.T) {
	vb: Void_Backend
	c: Canvas
	r: Renderer
	renderer_init(&r, void_backend(&vb))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 200, 200)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 10, 10, 50, 50)
	fill_path(&c, &p, paint_color(rgb(255, 0, 0)))
	sp := paint_color(BLACK)
	sp.stroke.line_width = 2
	stroke_path(&c, &p, sp)
	clear_rect(&c, 0, 0, 10, 10, WHITE)
	renderer_flush(&r, &c)
	// The fill and the stroke are shapes in one draw (after the frame's
	// render target), then the clear.
	testing.expect_value(t, vb.last_frame_commands, 3)

	save(&c)
	translate(&c, 10, 20)
	scale(&c, 2, 2)
	testing.expect_value(t, current_transform(&c)[0], 2)
	restore(&c)
	testing.expect_value(t, current_transform(&c)[0], 1)
}

// ---- software rasterizer -----------------------------------------------------------------

@(test)
test_sw_clear :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 16, 16, rgb(255, 0, 0))
	clear_rect(&s.canvas, 4, 4, 2, 2, rgb(0, 0, 255))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 0, 0), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 15, 15), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 5, 5), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, px(&s, 6, 6), [4]u8{255, 0, 0, 255})
}

@(test)
test_sw_fill_rect :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 32, 32, WHITE)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 8, 8, 16, 16)
	fill_path(&s.canvas, &p, paint_color(rgb(0, 0, 255)))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 16, 16), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, px(&s, 8, 8), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, px(&s, 23, 23), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, px(&s, 7, 16), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 24, 16), [4]u8{255, 255, 255, 255})
}

// Translucent fills must not double-blend along the shared diagonal of their
// triangles (top-left rule).
@(test)
test_sw_no_seams :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 4, 4, 24, 24)
	fp := paint_color({0, 0, 0, 0.5})
	fp.anti_alias = false
	fill_path(&s.canvas, &p, fp)
	renderer_flush(&s.renderer, &s.canvas)
	want := px(&s, 6, 20)
	for i in u32(4) ..< 28 {
		testing.expectf(t, px(&s, i, i) == want, "diagonal pixel %d: %v != %v", i, px(&s, i, i), want)
	}
}

@(test)
test_sw_rounded_rect_aa :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	p: Path
	defer path_destroy(&p)
	path_rounded_rect(&p, 8, 8, 48, 48, 12)
	fill_path(&s.canvas, &p, paint_color(rgb(0, 0, 255)))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, px(&s, 2, 2), [4]u8{255, 255, 255, 255})
	testing.expect(t, px(&s, 8, 8).r > 200)
	// Antialiased corner: some pixel along the corner diagonal is a blend.
	partial := false
	for i in u32(8) ..< 16 {
		r := px(&s, i, i).r
		if r > 20 && r < 235 {
			partial = true
		}
	}
	testing.expect(t, partial)
}

@(test)
test_sw_concave_star :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	p: Path
	defer path_destroy(&p)
	pts := [?]Vec2{{32, 6}, {40, 26}, {60, 26}, {44, 38}, {50, 58}, {32, 46}, {14, 58}, {20, 38}, {4, 26}, {24, 26}}
	path_move_to(&p, pts[0].x, pts[0].y)
	for q in pts[1:] {
		path_line_to(&p, q.x, q.y)
	}
	path_close(&p)
	fill_path(&s.canvas, &p, paint_color(BLACK))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, px(&s, 1, 1), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 32, 56), [4]u8{255, 255, 255, 255})
}

@(test)
test_sw_fill_rules :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	p: Path
	defer path_destroy(&p)
	// Two same-direction squares, one inside the other.
	path_rect(&p, 4, 4, 56, 56)
	path_rect(&p, 20, 20, 24, 24)
	eo := paint_color(BLACK)
	eo.fill_rule = .Even_Odd
	fill_path(&s.canvas, &p, eo)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 10, 10), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, px(&s, 32, 32), [4]u8{255, 255, 255, 255})

	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	fill_path(&s.canvas, &p, paint_color(BLACK))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{0, 0, 0, 255})

	// A hole contour cuts out under non-zero.
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	path_reset(&p)
	path_rect(&p, 4, 4, 56, 56)
	path_rect(&p, 20, 20, 24, 24)
	path_solidity(&p, .Hole)
	fill_path(&s.canvas, &p, paint_color(BLACK))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 10, 10), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, px(&s, 32, 32), [4]u8{255, 255, 255, 255})
}

@(test)
test_sw_scissor :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 32, 32, WHITE)
	scissor(&s.canvas, 0, 0, 16, 32)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 32, 32)
	fill_path(&s.canvas, &p, paint_color(rgb(255, 0, 0)))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 4, 16), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 24, 16), [4]u8{255, 255, 255, 255})
}

@(test)
test_sw_rotated_scissor :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	save(&s.canvas)
	translate(&s.canvas, 32, 32)
	rotate(&s.canvas, math.PI / 4)
	scissor(&s.canvas, -10, -10, 20, 20)
	restore(&s.canvas)
	scissor_state := s.canvas.states[len(s.canvas.states) - 1].scissor
	testing.expect(t, !scissor_state.has_extent)

	translate(&s.canvas, 32, 32)
	rotate(&s.canvas, math.PI / 4)
	scissor(&s.canvas, -10, -10, 20, 20)
	reset_transform(&s.canvas)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 64, 64)
	fill_path(&s.canvas, &p, paint_color(BLACK))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{0, 0, 0, 255})
	// Inside the axis-aligned bounds of the diamond but outside the diamond.
	testing.expect_value(t, px(&s, 21, 21), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 32, 20), [4]u8{0, 0, 0, 255})
}

@(test)
test_sw_image_paint :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 32, 32, WHITE)
	pix := [?]u8{255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255}
	id, err := renderer_make_image(&s.renderer, image_source_rgba(pix[:], 2, 2))
	testing.expect_value(t, err, Error.None)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 32, 32)
	ip := paint_image(id, 0, 0, 32, 32, 0, sampling = .Nearest)
	ip.anti_alias = false
	fill_path(&s.canvas, &p, ip)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 4, 4), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 24, 4), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 4, 24), [4]u8{0, 0, 255, 255})
	testing.expect_value(t, px(&s, 24, 24), [4]u8{255, 255, 0, 255})
}

@(test)
test_sw_multi_stop_gradient :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 16)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 64, 16, WHITE)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 64, 16)
	stops := []Gradient_Stop{{0, rgb(255, 0, 0)}, {0.5, rgb(0, 255, 0)}, {1, rgb(0, 0, 255)}}
	fill_path(&s.canvas, &p, paint_linear_gradient_stops(0, 0, 64, 0, stops))
	renderer_flush(&s.renderer, &s.canvas)
	l, m, r := px(&s, 4, 8), px(&s, 32, 8), px(&s, 60, 8)
	testing.expect(t, l.r > 200 && l.g < 64 && l.b < 64)
	testing.expect(t, m.g > 150 && m.r < 128)
	testing.expect(t, r.b > 200 && r.r < 64)
	// Per-frame ramp upload index is cleared at the end of each frame.
	testing.expect_value(t, len(s.canvas.gradients.this_frame), 0)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, len(s.canvas.gradients.this_frame), 0)
}

@(test)
test_sw_radial_gradient :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 64, 64)
	fill_path(&s.canvas, &p, paint_radial_gradient(32, 32, 8, 24, WHITE, BLACK))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 2, 2), [4]u8{0, 0, 0, 255})
	// Halfway between the radii is mid grey.
	mid := px(&s, 32 + 16, 32).r
	testing.expectf(t, mid > 110 && mid < 145, "mid %d", mid)
}

// Each gradient's t against its exact value at every pixel centre, black
// to white: a linear gradient one unit long scaled up 200 times (an SVG
// objectBoundingBox gradient: t is the paint space's x, not a distance
// from far away), and a one-centre radial with radii 0.2 and 0.9 alike.
@(test)
test_sw_gradient_t_exact :: proc(t: ^testing.T) {
	W :: 200
	for radial in ([2]bool{false, true}) {
		s: Sw
		sw_open(&s, W, W)
		p: Path
		path_rect(&p, 0, 0, 1, 1)
		set_transform(&s.canvas, transform_scaling(W, W))
		paint := paint_radial_gradient(0.5, 0.5, 0.2, 0.9, BLACK, WHITE) if radial else paint_linear_gradient(0, 0, 1, 0, BLACK, WHITE)
		fill_path(&s.canvas, &p, paint)
		renderer_flush(&s.renderer, &s.canvas)
		worst: f32
		for y in 0 ..< W {
			for x in 0 ..< W {
				q := Vec2{(f32(x) + 0.5) / W, (f32(y) + 0.5) / W}
				g := (math.hypot(q.x - 0.5, q.y - 0.5) - 0.2) / 0.7 if radial else q.x
				want := clamp(g, 0, 1) * 255
				worst = max(worst, abs(f32(px(&s, u32(x), u32(y)).r) - want))
			}
		}
		testing.expectf(t, worst <= 1, "gradient (radial %v) is %.1f levels off its exact t", radial, worst)
		path_destroy(&p)
		sw_close(&s)
	}
}

// Gradient_Clip: nothing before the start, after the end, or outside a
// two-point radial's cone; the zero value pads, as before.
@(test)
test_sw_gradient_clip :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 64, 64)
	draw :: proc(s: ^Sw, p: ^Path, paint: Paint) {
		clear_rect(&s.canvas, 0, 0, 64, 64, TRANSPARENT)
		fill_path(&s.canvas, p, paint)
		renderer_flush(&s.renderer, &s.canvas)
	}
	lin := paint_linear_gradient(16, 0, 48, 0, rgb(255, 0, 0), rgb(0, 0, 255))
	draw(&s, &p, lin)
	testing.expect_value(t, px(&s, 4, 8), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 60, 8), [4]u8{0, 0, 255, 255})
	lin.gradient_clip = {.Before_Start}
	draw(&s, &p, lin)
	testing.expect_value(t, px(&s, 4, 8), [4]u8{})
	testing.expect_value(t, px(&s, 60, 8), [4]u8{0, 0, 255, 255})
	m := px(&s, 32, 8)
	testing.expectf(t, m.a == 255 && m.r > 100 && m.b > 100, "middle %v", m)
	lin.gradient_clip = {.After_End}
	draw(&s, &p, lin)
	testing.expect_value(t, px(&s, 4, 8), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 60, 8), [4]u8{})
	// A concentric radial without its ends paints only the ring.
	ring := paint_radial_gradient(32, 32, 8, 24, WHITE, BLACK)
	ring.gradient_clip = {.Before_Start, .After_End}
	draw(&s, &p, ring)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{})
	testing.expect_value(t, px(&s, 2, 2), [4]u8{})
	testing.expect_value(t, px(&s, 32 + 16, 32).a, 255)
	// The focal circle (8, 32) r 2 outside the outer circle (32, 32) r 12:
	// the circles between them sweep a cone whose apex is near x = 3.2.
	cone := paint_from_flavor(Paint_Radial_Gradient{center = {32, 32}, in_radius = 2, out_radius = 12, colors = Two_Stop_Gradient{WHITE, BLACK}, focal = {-24, 0}})
	draw(&s, &p, cone)
	testing.expect_value(t, px(&s, 1, 32).a, 255)
	testing.expect_value(t, px(&s, 8, 4).a, 255)
	cone.gradient_clip = {.Outside_Cone}
	draw(&s, &p, cone)
	testing.expect_value(t, px(&s, 1, 32), [4]u8{})
	testing.expect_value(t, px(&s, 8, 4), [4]u8{})
	testing.expect_value(t, px(&s, 32, 32).a, 255)
	testing.expect_value(t, px(&s, 60, 32), [4]u8{0, 0, 0, 255})
}

// A radial gradient may run inward: from in_radius 24 out to radius 8,
// t = (24 - d) / 16 at distance d, padded inside radius 8.
@(test)
test_sw_radial_inward :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 64, 64)
	fill_path(&s.canvas, &p, paint_radial_gradient(32, 32, 24, 8, WHITE, BLACK))
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 32, 32), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, px(&s, 2, 2), [4]u8{255, 255, 255, 255})
	// t = 0.47 at the pixel center 16.5 out (135), 0.84 at 10.5 (41).
	mid := px(&s, 32 + 16, 32).r
	testing.expectf(t, mid > 120 && mid < 150, "mid %d", mid)
	near := px(&s, 32 + 10, 32).r
	testing.expectf(t, near > 34 && near < 48, "near %d", near)
}

// Mask_Luminance: a pure green luminance mask lets through 0.7154 of the
// layer with Rec. 709's weights and 0.59 with PDF's.
@(test)
test_sw_mask_luminance :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 16)
	for want, weights in ([Mask_Luminance]u8{.Rec709 = 182, .Pdf = 150}) {
		clear_rect(c, 0, 0, 16, 16, TRANSPARENT)
		layer_push(c, {mask_luminance = weights})
		layer_mask_begin(c)
		fill_path(c, &p, paint_color(rgb(0, 255, 0)))
		layer_mask_end(c)
		fill_path(c, &p, paint_color(WHITE))
		layer_pop(c)
		renderer_flush(&s.renderer, c)
		a := px(&s, 8, 8).a
		testing.expectf(t, abs(int(a) - int(want)) <= 1, "%v: alpha %d want %d", weights, a, want)
	}
}

// A translucent luminance mask lets the layer through by its straight
// colour's luminance times its alpha (the premultiplied colour's
// luminance), within a level of the exact value, for either weights.
@(test)
test_sw_mask_luminance_translucent :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 16)
	weights_of := [Mask_Luminance][3]f64{.Rec709 = {0.2125, 0.7154, 0.0721}, .Pdf = {0.3, 0.59, 0.11}}
	masks := [?][4]u8{{200, 30, 90, 40}, {10, 250, 120, 200}, {255, 255, 255, 3}, {90, 90, 255, 128}}
	for weights in Mask_Luminance {
		for m in masks {
			clear_rect(c, 0, 0, 16, 16, TRANSPARENT)
			layer_push(c, {mask_luminance = weights})
			layer_mask_begin(c)
			fill_path(c, &p, paint_color(rgba(m.r, m.g, m.b, m.a)))
			layer_mask_end(c)
			fill_path(c, &p, paint_color(WHITE))
			layer_pop(c)
			renderer_flush(&s.renderer, c)
			w := weights_of[weights]
			lum := (w[0] * f64(m.r) + w[1] * f64(m.g) + w[2] * f64(m.b)) / 255
			want := lum * f64(m.a)
			a := px(&s, 8, 8).a
			testing.expectf(t, abs(f64(a) - want) <= 1, "%v %v: alpha %d want %.2f", weights, m, a, want)
		}
	}
}

// A Multiply layer drawn over part of the canvas (its window that part,
// not the canvas), alone and inside a layer that holds the backdrop (a
// layer is an isolated group: its children blend with what it holds):
// inside it, the backdrop times the source at the layer's opacity, within a
// level of the exact value; outside it, the backdrop unchanged.
@(test)
test_sw_blend_layer_window :: proc(t: ^testing.T) {
	W, H :: 64, 48
	s: Sw
	sw_open(&s, W, H)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	back := [2][3]u8{{200, 100, 50}, {40, 160, 220}}
	src := [3]u8{128, 255, 64}
	opacity :: 0.5
	for nested in ([2]bool{false, true}) {
		if nested {
			layer_push(c, {})
		}
		clear_rect(c, 0, 0, W / 2, H, rgb(back[0].r, back[0].g, back[0].b))
		clear_rect(c, W / 2, 0, W / 2, H, rgb(back[1].r, back[1].g, back[1].b))
		layer_push(c, {blend = .Multiply, opacity = opacity})
		path_reset(&p)
		path_rect(&p, 20, 12, 24, 16)
		fill_path(c, &p, paint_color(rgb(src.r, src.g, src.b)))
		layer_pop(c)
		if nested {
			layer_pop(c)
		}
		renderer_flush(&s.renderer, c)
		for y in 0 ..< H {
			for x in 0 ..< W {
				b := back[0] if x < W / 2 else back[1]
				got := px(&s, u32(x), u32(y))
				if x < 20 || x >= 44 || y < 12 || y >= 28 {
					testing.expectf(t, got == {b.r, b.g, b.b, 255}, "nested %v: (%d, %d) %v, backdrop %v", nested, x, y, got, b)
					continue
				}
				for k in 0 ..< 3 {
					want := (1 - opacity) * f64(b[k]) + opacity * f64(b[k]) * f64(src[k]) / 255
					testing.expectf(t, abs(f64(got[k]) - want) <= 1, "nested %v: (%d, %d)[%d] %d want %.2f", nested, x, y, k, got[k], want)
				}
			}
		}
	}
}

@(test)
test_sw_destination_over :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 16)
	defer sw_close(&s)
	left, full: Path
	defer path_destroy(&left)
	defer path_destroy(&full)
	path_rect(&left, 0, 0, 16, 16)
	path_rect(&full, 0, 0, 32, 16)
	wp := paint_color(WHITE)
	wp.anti_alias = false
	fill_path(&s.canvas, &left, wp)
	set_composite_operation(&s.canvas, .Destination_Over)
	rp := paint_color(rgb(255, 0, 0))
	rp.anti_alias = false
	fill_path(&s.canvas, &full, rp)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 4, 8), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 24, 8), [4]u8{255, 0, 0, 255})
}

@(test)
test_sw_stroke_once :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	p: Path
	defer path_destroy(&p)
	path_move_to(&p, 8, 8)
	path_line_to(&p, 56, 56)
	path_line_to(&p, 8, 56)
	path_line_to(&p, 56, 8)
	sp := paint_color(rgba(0, 0, 0, 128))
	sp.stroke.line_width = 6
	stroke_path(&s.canvas, &p, sp)
	renderer_flush(&s.renderer, &s.canvas)
	single, crossing := px(&s, 20, 20), px(&s, 32, 32)
	testing.expectf(t, abs(int(single.r) - int(crossing.r)) <= 2, "single %v crossing %v", single, crossing)
	testing.expect(t, single.r > 100 && single.r < 150)
}

@(test)
test_sw_conic :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 64, 64)
	stops := []Gradient_Stop{{0, rgb(255, 0, 0)}, {1, rgb(0, 0, 255)}}
	fill_path(&s.canvas, &p, paint_conic_gradient_stops(32, 32, stops))
	renderer_flush(&s.renderer, &s.canvas)
	top, bottom, left, right := px(&s, 32, 4), px(&s, 32, 60), px(&s, 4, 32), px(&s, 60, 32)
	testing.expect(t, top.r > 200 && top.b < 64)
	testing.expect(t, bottom.r > 80 && bottom.r < 180 && bottom.b > 80 && bottom.b < 180)
	testing.expect(t, left.b > left.r)
	testing.expect(t, right.r > right.b)
}

@(test)
test_sw_text :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 128, 48)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 128, 48, WHITE)

	fonts: Font_Collection
	font_collection_init(&fonts)
	defer font_collection_destroy(&fonts)
	l: Text_Layout
	defer text_layout_destroy(&l)
	text_layout(&fonts, {{text = "Hi!", style = {size = 32}}}, {x = 8, y = 38}, &l)
	testing.expect_value(t, len(l.glyphs), 3)
	testing.expect(t, l.max.x > 40 && l.max.x < 100)

	scratch: Path
	defer path_destroy(&scratch)
	run := l.runs[0]
	fill_glyph_outlines(&s.canvas, text_layout_font(&l, run), l.glyphs[:], run.em, paint_color(BLACK), &scratch)
	renderer_flush(&s.renderer, &s.canvas)
	// The stem of the "H" is solid; the counter between its stems is not.
	dark := 0
	for x in u32(8) ..< 40 {
		if px(&s, x, 30).r < 40 {
			dark += 1
		}
	}
	testing.expect(t, dark >= 4)
	testing.expect_value(t, px(&s, 120, 4), [4]u8{255, 255, 255, 255})
}

// Text at a variable font instance no face of the collection is: the
// layout makes it, its glyphs go into the frame (no shape kept), and it lays
// out and draws as the same instance added to the collection does, each
// distinct glyph built once a draw. Its
// characters the face lacks fall back as the face's do; settings that
// pick the face's own instance make none; two instances in a text get a
// row each, and a later text keeps the row holding its instance. Animating
// an axis changes the row in place, allocating nothing once warm.
@(test)
test_layout_instance :: proc(t: ^testing.T) {
	// A system variable font: Linux's Adwaita Sans, macOS's Skia.
	data: []u8
	for path in ([?]string{"/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf", "/System/Library/Fonts/Supplemental/Skia.ttf"}) {
		if d, err := os.read_entire_file(path, context.allocator); err == nil {
			data = d
			break
		}
	}
	if data == nil {
		log.info("no variable system font found: skipped")
		return
	}
	defer delete(data)
	probe, perr := font_load(data)
	testing.expect_value(t, perr, Error.None)
	family, _, _ := font_identity(&probe, context.temp_allocator)
	// Its weight axis, and settings off the default on every axis.
	wght: ft.Axis
	heavy_axes: [4]Font_Variation
	axes := min(probe.face.axis_count, len(heavy_axes))
	for i in 0 ..< axes {
		a, _ := ft.axis(&probe.face, i)
		if a.tag == "wght" {
			wght = a
		}
		heavy_axes[i] = {a.tag, a.min + 0.8 * (a.max - a.min)}
	}
	font_destroy(&probe)
	testing.expect_value(t, wght.tag, "wght")
	heavy := heavy_axes[:axes]
	files: Font_Files
	font_files_init(&files)
	defer font_files_destroy(&files)
	plain, added: Font_Collection
	font_collection_init(&plain, files = &files)
	defer font_collection_destroy(&plain)
	font_collection_init(&added, files = &files)
	defer font_collection_destroy(&added)
	font_collection_add(&plain, data)
	font_collection_add(&added, data)
	font_collection_add(&added, data, variations = heavy)
	testing.expect(t, font_collection_set_emoji(&plain, EMOJI_FONT_DATA) && font_collection_set_emoji(&added, EMOJI_FONT_DATA))

	pieces := []Text_Piece{{text = "Wave wave ffi \U0001F600", style = {family = family, size = 30, variations = heavy}}}
	l, la: Text_Layout
	defer text_layout_destroy(&l)
	defer text_layout_destroy(&la)
	text_layout(&plain, pieces, {x = 4, y = 44}, &l)
	text_layout(&added, pieces, {x = 4, y = 44}, &la)
	testing.expect(t, slice.equal(l.glyphs[:], la.glyphs[:]))
	testing.expect_value(t, len(l.runs), 2)
	testing.expect_value(t, len(la.runs), 2)
	if len(l.runs) != 2 || len(la.runs) != 2 {
		return
	}
	font := text_layout_font(&l, l.runs[0])
	testing.expect(t, font != nil && font.frame_shapes && font.instance == text_layout_font(&la, la.runs[0]).instance)
	testing.expect(t, font_collection_font(&plain, l.runs[0].face) == nil)
	testing.expect(t, font_glyph_shape(font, l.glyphs[0].glyph) == nil)
	// The emoji fell back to the emoji face, as from the added instance.
	testing.expect(t, l.runs[1].face == plain.emoji.id && la.runs[1].face == added.emoji.id)

	// Drawn: filled and as hairlines, against the added instance's shapes.
	draw :: proc(s: ^Sw, l: ^Text_Layout, hairline: bool) {
		clear_rect(&s.canvas, 0, 0, 260, 60, WHITE)
		scratch: Path
		defer path_destroy(&scratch)
		for run in l.runs {
			glyphs := l.glyphs[run.first:][:run.count]
			if hairline {
				hairline_glyph_outlines(&s.canvas, text_layout_font(l, run), glyphs, run.em, paint_color(BLACK), 1)
			} else {
				fill_glyph_outlines(&s.canvas, text_layout_font(l, run), glyphs, run.em, paint_color(BLACK), &scratch)
			}
		}
	}
	for hairline in ([?]bool{false, true}) {
		a, b: Sw
		sw_open(&a, 260, 60)
		defer sw_close(&a)
		sw_open(&b, 260, 60)
		defer sw_close(&b)
		draw(&a, &l, hairline)
		draw(&b, &la, hairline)
		canvas_prepare(&a.canvas)
		// Each glyph with an outline draws from frame words, built once
		// per distinct glyph.
		inked, unique, framed, built := 0, 0, 0, 0
		for g, i in l.glyphs[:l.runs[0].count] {
			x0, y0, x1, y1: i32
			if font_glyph_box(font, g.glyph, &x0, &y0, &x1, &y1) {
				inked += 1
				first := true
				for h in l.glyphs[:i] {
					first &&= h.glyph != g.glyph
				}
				unique += 1 if first else 0
			}
		}
		for inst, i in a.canvas.shapes {
			if inst.shape == nil && inst.words.count > 0 {
				framed += 1
				first := true
				for other in a.canvas.shapes[:i] {
					first &&= other.shape != nil || other.words != inst.words
				}
				built += 1 if first else 0
			}
		}
		testing.expect(t, unique < inked)
		testing.expectf(t, framed == inked && built == unique, "%d of %d glyphs drawn from frame words, %d of %d built", framed, inked, built, unique)
		testing.expect(t, font.shapes == nil || len(font.shapes.glyphs) == 0)
		renderer_flush(&a.renderer, &a.canvas)
		renderer_flush(&b.renderer, &b.canvas)
		differ, most := 0, 0
		for v, i in a.backend.pixels {
			if d := abs(int(v) - int(b.backend.pixels[i])); d > 0 {
				differ += 1
				most = max(most, d)
			}
		}
		// Frame words are built without grid search: a hairline's pieces
		// meet in other cells, moving a few pixels by a level or so.
		ok := most <= 1 if !hairline else most <= 3 && differ * 200 < len(a.backend.pixels)
		testing.expectf(t, ok, "hairline %v: %d bytes differ, by at most %d", hairline, differ, most)
	}

	// Settings picking the face's own instance make none.
	text_layout(&plain, {{text = "a", style = {family = family, size = 20, variations = {{"wght", wght.default}}}}}, {}, &l)
	testing.expect(t, l.instance_count == 0 && l.runs[0].face == plain.faces[0].id)

	// Two instances in one text, then the second alone: its row is kept.
	light, bold := []Font_Variation{{"wght", wght.min + 0.25 * (wght.max - wght.min)}}, []Font_Variation{{"wght", wght.min + 0.75 * (wght.max - wght.min)}}
	text_layout(&plain, {{text = "ab", style = {size = 20, variations = light}}, {text = "cd", style = {size = 20, variations = bold}}}, {}, &l)
	testing.expect(t, l.instance_count == 2 && len(l.runs) == 2)
	held := l.instances[1].font.shapes
	bold_key := l.instances[1].font.instance
	text_layout(&plain, {{text = "cd", style = {size = 20, variations = bold}}}, {}, &l)
	testing.expect(t, l.instance_count == 1 && l.instances[0].font.instance == bold_key && l.instances[0].font.shapes == held)
	testing.expect(t, text_layout_font(&l, l.runs[0]) == &l.instances[0].font)

	// An animated weight: one row changed in place, no allocation once warm.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	lt: Text_Layout
	text_layout_init(&lt, mem.tracking_allocator(&track))
	s: Sw
	sw_open(&s, 260, 60)
	defer sw_close(&s)
	scratch: Path
	defer path_destroy(&scratch)
	warm: i64
	for frame in 0 ..< 40 {
		if frame == 20 {
			warm = track.total_allocation_count
		}
		v := []Font_Variation{{"wght", wght.min + (wght.max - wght.min) * f32(frame % 10) / 9}}
		text_layout(&plain, {{text = "Wave wave ffi", style = {size = 30, variations = v}}}, {x = 4, y = 44}, &lt)
		testing.expect_value(t, len(lt.instances), 1)
		clear_rect(&s.canvas, 0, 0, 260, 60, WHITE)
		for run in lt.runs {
			fill_glyph_outlines(&s.canvas, text_layout_font(&lt, run), lt.glyphs[run.first:][:run.count], run.em, paint_color(BLACK), &scratch)
		}
		renderer_flush(&s.renderer, &s.canvas)
	}
	testing.expect_value(t, track.total_allocation_count, warm)
	text_layout_destroy(&lt)
	testing.expect_value(t, len(track.allocation_map), 0)
}

@(test)
test_sw_render_target_orientation :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	img, err := renderer_create_target(&s.renderer, 16, 16, .RGBA8, {.Premultiplied})
	testing.expect_value(t, err, Error.None)
	set_render_target(&s.canvas, img)
	clear_rect(&s.canvas, 0, 0, 16, 16, BLACK)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 4)
	fill_path(&s.canvas, &p, paint_color(rgb(255, 0, 0)))
	set_render_target(&s.canvas, nil)
	path_reset(&p)
	path_rect(&p, 0, 0, 16, 16)
	ip := paint_image(img, 0, 0, 16, 16, 0, sampling = .Nearest)
	ip.anti_alias = false
	fill_path(&s.canvas, &p, ip)
	renderer_flush(&s.renderer, &s.canvas)
	// The red band drawn at the top of the image shows up at the top.
	testing.expect_value(t, px(&s, 8, 1), [4]u8{255, 0, 0, 255})
	testing.expect_value(t, px(&s, 8, 12), [4]u8{0, 0, 0, 255})
}

// An inverted mask (a track matte's) is read as its layer composites, as
// alpha or luminance masks are: no pass of its own over the canvas. It was
// a transfer table (255 - v) once, which made two canvas-sized images and
// a filter pass per matte per frame.
@(test)
test_inverted_mask_no_pass :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	layer_push(c, {opacity = 1, mask_alpha = true, mask_invert = true})
	path_rect(&p, 0, 0, 64, 64)
	fill_path(c, &p, paint_color(rgb(255, 0, 0)))
	layer_mask_begin(c)
	path_reset(&p)
	path_rect(&p, 0, 0, 32, 64)
	fill_path(c, &p, paint_color(WHITE))
	layer_mask_end(c)
	layer_pop(c)
	canvas_prepare(c)
	passes := 0
	for cmd in c.commands {
		if _, filter := cmd.type.(Cmd_Filter_Image); filter {
			passes += 1
		}
	}
	testing.expect_value(t, passes, 0)
	renderer_flush(&s.renderer, c)
	// The left half is masked out, the right half shows.
	testing.expect_value(t, px(&s, 16, 32), [4]u8{0, 0, 0, 0})
	testing.expect_value(t, px(&s, 48, 32), [4]u8{255, 0, 0, 255})
}

// A backdrop blur and a blend layer drawn into a render target (a UI's
// frame image: oui's and onimite's frosted panels, an SVG's
// mix-blend-mode) read that image: the draws after them land in it, and
// nothing goes to the screen, which may have no texture (a caller's Output).
@(test)
test_backdrop_blur_in_render_target :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	c := &s.canvas
	img, err := renderer_create_target(&s.renderer, 32, 32, .RGBA8, {.Premultiplied})
	testing.expect_value(t, err, Error.None)
	clear_rect(c, 0, 0, 32, 32, BLACK)
	set_render_target(c, img)
	clear_rect(c, 0, 0, 32, 32, WHITE)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 4, 4, 12, 12)
	layer_backdrop_blur(c, &p, 2)
	layer_push(c, {opacity = 1, blend = .Multiply})
	path_reset(&p)
	path_rect(&p, 20, 20, 8, 8)
	fill_path(c, &p, paint_color(rgb(255, 0, 0)))
	layer_pop(c)
	set_render_target(c, nil)
	// Recorded, nothing after the clear draws to the screen: the blur reads
	// the image it is drawn into, so the frame needs no root layer there.
	canvas_prepare(c)
	on_screen, target, begun := 0, Render_Target(nil), false
	for cmd in c.commands {
		#partial switch v in cmd.type {
		case Cmd_Set_Render_Target:
			target = v.target
			begun ||= target != nil
		case:
			on_screen += int(begun && target == nil)
		}
	}
	testing.expectf(t, on_screen == 0, "%d commands draw to the screen", on_screen)
	renderer_flush(&s.renderer, c)
	pixels, rerr := renderer_read_image(&s.renderer, img, context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	at := (24 * 32 + 24) * 4
	testing.expect_value(t, [4]u8{pixels[at], pixels[at + 1], pixels[at + 2], pixels[at + 3]}, [4]u8{255, 0, 0, 255})
	// The screen keeps its black: nothing drawn after the blur reached it.
	testing.expect_value(t, px(&s, 24, 24), [4]u8{0, 0, 0, 255})
}

// An external call reads, by the id layer_image_begin returned, the image
// drawn into it earlier in the frame (onimite's 3D panels): the stand-in
// id resolves to the image recording made.
@(test)
test_external_reads_layer_image :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	c := &s.canvas
	Probe :: struct {
		id:    Image_Id,
		pixel: [4]u8,
		found: bool,
	}
	probe: Probe
	probe.id = layer_image_begin(c, 8, 8)
	clear_rect(c, 0, 0, 8, 8, rgb(32, 64, 128))
	layer_image_end(c)
	run_external(c, proc(user: rawptr, gpu: rawptr, images: ^Image_Store) {
		pr := (^Probe)(user)
		if e, ok := image_store_get(images, pr.id); ok && len(e.image.pixels) >= 4 {
			pr.pixel = {e.image.pixels[0], e.image.pixels[1], e.image.pixels[2], e.image.pixels[3]}
			pr.found = true
		}
	}, &probe)
	renderer_flush(&s.renderer, c)
	testing.expect(t, probe.found, "the external finds the layer image's pixels")
	testing.expect_value(t, probe.pixel, [4]u8{32, 64, 128, 255})
}

// A stand-in drawn with again after a mid-frame draw_scene (whose record
// resolved it) keeps standing for its image: the external after both
// still reads it, and the canvas draws it where it was asked to.
@(test)
test_layer_image_after_draw_scene :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	c := &s.canvas
	Probe :: struct {
		id:    Image_Id,
		pixel: [4]u8,
	}
	probe: Probe
	probe.id = layer_image_begin(c, 8, 8)
	clear_rect(c, 0, 0, 8, 8, rgb(32, 64, 128))
	layer_image_end(c)
	scene: Scene
	scene_init(&scene)
	defer scene_destroy(&scene)
	testing.expect_value(t, draw_scene(c, &scene), Scene_Problem{})
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 8, 8)
	ip := paint_image(probe.id, 0, 0, 8, 8, 0)
	ip.anti_alias = false
	fill_path(c, &p, ip)
	run_external(c, proc(user: rawptr, gpu: rawptr, images: ^Image_Store) {
		pr := (^Probe)(user)
		if e, ok := image_store_get(images, pr.id); ok && len(e.image.pixels) >= 4 {
			pr.pixel = {e.image.pixels[0], e.image.pixels[1], e.image.pixels[2], e.image.pixels[3]}
		}
	}, &probe)
	renderer_flush(&s.renderer, c)
	testing.expect_value(t, probe.pixel, [4]u8{32, 64, 128, 255})
	testing.expect_value(t, px(&s, 4, 4), [4]u8{32, 64, 128, 255})
}

// A taken frame rendered later resolves the same stand-in: the renderer's
// store learns what the id stands for from the frame's image ops, and the
// next frame's ops remove it (onimite renders every video this way).
@(test)
test_external_reads_layer_image_taken :: proc(t: ^testing.T) {
	Probe :: struct {
		id:    Image_Id,
		pixel: [4]u8,
		found: bool,
	}
	read :: proc(user: rawptr, gpu: rawptr, images: ^Image_Store) {
		pr := (^Probe)(user)
		if e, ok := image_store_get(images, pr.id); ok && len(e.image.pixels) >= 4 {
			pr.pixel = {e.image.pixels[0], e.image.pixels[1], e.image.pixels[2], e.image.pixels[3]}
			pr.found = true
		}
	}
	played: Software_Backend
	software_backend_init(&played)
	defer software_backend_destroy(&played)
	r: Renderer
	renderer_init(&r, software_backend(&played))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	ids: [2]Image_Id
	for frame in 0 ..< 2 {
		set_size(&c, 16, 16)
		probe: Probe
		probe.id = layer_image_begin(&c, 8, 8)
		ids[frame] = probe.id
		clear_rect(&c, 0, 0, 8, 8, rgb(32, 64, 128))
		layer_image_end(&c)
		run_external(&c, read, &probe)
		f: Frame
		canvas_take(&c, &f)
		renderer_render(&r, &f)
		frame_destroy(&f)
		testing.expectf(t, probe.found, "frame %d: the external finds the layer image", frame)
		testing.expect_value(t, probe.pixel, [4]u8{32, 64, 128, 255})
	}
	// Frame 0's stand-in went with frame 1's ops.
	if ids[0] != ids[1] {
		_, kept := image_store_get(&r.images, ids[0])
		testing.expect(t, !kept, "the renderer keeps a stand-in past its frame")
	}
}

@(test)
test_sw_blur :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	W :: 32
	src: [W * W * 4]u8
	c := (16 * W + 16) * 4
	src[c], src[c + 1], src[c + 2], src[c + 3] = 255, 255, 255, 255
	src_id, _ := renderer_make_image(&s.renderer, image_source_rgba(src[:], W, W), {.Premultiplied})
	dst_id, _ := renderer_create_target(&s.renderer, W, W, .RGBA8, {.Premultiplied})
	filter_image(&s.canvas, dst_id, Gaussian_Blur{2}, src_id)
	renderer_flush(&s.renderer, &s.canvas)
	d_src, _ := renderer_image_pixels(&s.renderer, dst_id)
	d := d_src.data
	testing.expect(t, d[c + 3] < 200 && d[c + 3] > 0)
	testing.expect(t, d[(16 * W + 18) * 4 + 3] > 0)
	testing.expect(t, d[(2 * W + 2) * 4 + 3] == 0)
}

// The global alpha applies once, to the draws in a layer, not again to the
// layer's mask, clip and composite.
@(test)
test_sw_layer_global_alpha :: proc(t: ^testing.T) {
	near :: proc(t: ^testing.T, got, want: [4]u8, loc := #caller_location) {
		for i in 0 ..< 4 {
			testing.expectf(t, abs(int(got[i]) - int(want[i])) <= 1, "got %v, want %v", got, want, loc = loc)
		}
	}
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 32)

	// Masked: alpha set after the mask is drawn, as lottie.draw does.
	clear_rect(c, 0, 0, 32, 32, TRANSPARENT)
	layer_push(c, {})
	layer_mask_begin(c)
	fill_path(c, &p, paint_color(WHITE))
	layer_mask_end(c)
	set_global_alpha(c, 0.5)
	fill_path(c, &p, paint_color(rgb(255, 0, 0)))
	layer_pop(c)
	set_global_alpha(c, 1)
	renderer_flush(&s.renderer, c)
	near(t, px(&s, 8, 8), {127, 0, 0, 127})

	// Blended: the rest of the backdrop is untouched.
	clear_rect(c, 0, 0, 32, 32, rgb(0, 0, 255))
	layer_push(c, {blend = .Multiply})
	set_global_alpha(c, 0.5)
	fill_path(c, &p, paint_color(rgb(255, 0, 0)))
	layer_pop(c)
	set_global_alpha(c, 1)
	renderer_flush(&s.renderer, c)
	near(t, px(&s, 8, 8), {0, 0, 128, 255})
	near(t, px(&s, 24, 8), {0, 0, 255, 255})
}

// A backdrop blur fills its path with what was drawn under it, blurred:
// one-pixel stripes turn grey inside a rounded rect, stay sharp outside it
// and in the corner its arc leaves out, and stay opaque at the target's
// edge (the blur repeats the edge). Without a root layer there is no
// backdrop to read and nothing is drawn.
@(test)
test_layer_backdrop_blur :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 40)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	stripes :: proc(c: ^Canvas, p: ^Path) {
		clear_rect(c, 0, 0, 64, 40, WHITE)
		path_reset(p)
		for x in 0 ..< 32 {
			path_rect(p, f32(2 * x), 0, 1, 40)
		}
		fill_path(c, p, paint_color(BLACK))
	}
	frame :: proc(r: ^Renderer, c: ^Canvas, p: ^Path, root: bool) {
		stripes(c, p)
		path_reset(p)
		path_rounded_rect(p, 16, 8, 32, 24, 6)
		layer_backdrop_blur(c, p, 2)
		path_reset(p)
		path_rect(p, 0, 30, 10, 10)
		layer_backdrop_blur(c, p, 2)
		renderer_flush(r, c)
	}
	frame(&s.renderer, c, &p, true)
	mid := px(&s, 32, 20)
	testing.expect(t, mid.r > 100 && mid.r < 156 && mid.a == 255)
	testing.expect_value(t, px(&s, 8, 20), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, px(&s, 9, 20), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 16, 8), [4]u8{0, 0, 0, 255})
	edge := px(&s, 0, 38)
	testing.expect(t, edge.r > 0 && edge.r < 200 && edge.a == 255)

	// Without root_layer too: the frame's Scene draws in a root layer
	// wherever a backdrop is read.
	frame(&s.renderer, c, &p, false)
	testing.expect_value(t, px(&s, 32, 20), mid)
}

// A layer with only an opacity over shapes draws as one group: the shapes
// composite, then fade once (the blue hides the red where they overlap);
// one whose shapes read too many curves draws offscreen, alike.
@(test)
test_layer_opacity_group :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	clear_rect(c, 0, 0, 32, 32, WHITE)
	layer_push(c, {opacity = 0.5})
	path_rect(&p, 0, 0, 20, 32)
	fill_path(c, &p, paint_color(rgb(255, 0, 0)))
	path_reset(&p)
	path_rect(&p, 12, 0, 20, 32)
	fill_path(c, &p, paint_color(rgb(0, 0, 255)))
	layer_pop(c)
	canvas_prepare(c)
	d, ok := c.commands[len(c.commands) - 1].type.(Cmd_Draw_Shapes)
	testing.expect(t, ok && d.group != 0 && d.instances.count == 2)
	renderer_flush(&s.renderer, c)
	for x in ([2]u32{4, 16}) {
		want := [4]u8{255, 128, 128, 255} if x == 4 else {128, 128, 255, 255}
		got := px(&s, x, 8)
		for i in 0 ..< 4 {
			testing.expectf(t, abs(int(got[i]) - int(want[i])) <= 1, "x %d: got %v, want %v", x, got, want)
		}
	}

	// Shapes reading more curves than LAYER_GROUP_MAX_WORDS composite from
	// a pass of their own, to the same look: the red, 20 px wide, its edges
	// cut into 8,192 lines zigzagging a pixel either side (no coarse level
	// takes that out at this size, so each copy reads all its words), drawn
	// over itself.
	path_reset(&p)
	path_move_to(&p, 0, 0)
	for side in 0 ..< 4 {
		for k in 1 ..= 2048 {
			f := f32(k) / 2048
			z: f32 = 1 if k % 2 == 1 && k < 2048 else 0
			switch side {
			case 0:
				path_line_to(&p, 20 * f, z)
			case 1:
				path_line_to(&p, 20 - z, 32 * f)
			case 2:
				path_line_to(&p, 20 - 20 * f, 32 - z)
			case 3:
				path_line_to(&p, z, 32 - 32 * f)
			}
		}
	}
	path_close(&p)
	red, built := shape_from_path(&p)
	testing.expect(t, built)
	defer shape_destroy(&red)
	words := len(instance_words({shape = &red, transform = shape_local(&red)}, nil))
	copies := LAYER_GROUP_MAX_WORDS / words + 1
	testing.expectf(t, copies <= 64, "%d copies of %d words", copies, words)
	draw :: proc(c: ^Canvas, red: ^Shape, copies: int) {
		clear_rect(c, 0, 0, 32, 32, WHITE)
		layer_push(c, {opacity = 0.5})
		for _ in 0 ..< copies {
			fill_shape(c, red, paint_color(rgb(255, 0, 0)))
		}
		layer_pop(c)
	}
	for n in ([2]int{copies - 1, copies}) {
		draw(c, &red, n)
		canvas_prepare(c)
		grouped := false
		for cmd in c.commands {
			if shapes, is_shapes := cmd.type.(Cmd_Draw_Shapes); is_shapes && shapes.group != 0 {
				grouped = true
			}
		}
		testing.expectf(t, grouped == (n * words <= LAYER_GROUP_MAX_WORDS), "%d copies: grouped %v", n, grouped)
		renderer_flush(&s.renderer, c)
		for v, i in ([4]u8{255, 128, 128, 255}) {
			testing.expectf(t, abs(int(px(&s, 4, 8)[i]) - int(v)) <= 1, "%d copies: got %v", n, px(&s, 4, 8))
		}
		testing.expect_value(t, px(&s, 26, 8), [4]u8{255, 255, 255, 255})
	}
}

// A layer composites under the scissor of its push: a blur spreading past
// it and a flood filling the filter region stop at its edge (a user's
// report: a box scissored to x < 50 showed alpha 26 at x 52 after a blur,
// and the flood covered the box's right half). At a fractional edge
// (x < 50.5) the pixel the edge cuts keeps the coverage its drawing had:
// the composite cuts at whole pixels, so the scissor applies once.
@(test)
test_layer_scissor :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 100, 100)
	defer sw_close(&s)
	c := &s.canvas
	p, all: Path
	defer path_destroy(&p)
	defer path_destroy(&all)
	path_rect(&p, 10, 10, 80, 80)
	path_rect(&all, 0, 0, 100, 100)
	prims := [?]Filter_Primitive{{op = .Flood, color = rgb(0, 0, 255)}}
	flood := Filter{primitives = prims[:], srgb = true}
	Case :: struct {
		name:   string,
		params: Layer_Params,
		inside: [4]u8,
	}
	white := [4]u8{255, 255, 255, 255}
	cases := [?]Case {
		{"opacity", {opacity = 0.5}, {128, 128, 128, 128}},
		{"blur", {blur = 2}, white},
		{"flood", {filter = &flood}, {0, 0, 255, 255}},
	}
	for k in cases {
		clear_rect(c, 0, 0, 100, 100, TRANSPARENT)
		save(c)
		intersect_scissor(c, 0, 0, 50, 100)
		layer_push(c, k.params)
		fill_path(c, &p, paint_color(WHITE))
		layer_pop(c)
		restore(c)
		renderer_flush(&s.renderer, c)
		got := px(&s, 25, 50)
		for i in 0 ..< 4 {
			testing.expectf(t, abs(int(got[i]) - int(k.inside[i])) <= 1, "%s inside: got %v, want %v", k.name, got, k.inside)
		}
		for x in ([2]u32{52, 75}) {
			testing.expectf(t, px(&s, x, 50) == {}, "%s at x %d: got %v, want nothing past the scissor", k.name, x, px(&s, x, 50))
		}
	}
	// A clipped layer (no group) drawn at a fractional scissor edge, then
	// the same fill without a layer.
	edge: [2][4]u8
	for layered, i in ([2]bool{true, false}) {
		clear_rect(c, 0, 0, 100, 100, TRANSPARENT)
		save(c)
		intersect_scissor(c, 0, 0, 50.5, 100)
		if layered {
			clip_path(c, &all)
			layer_push(c, {})
		}
		fill_path(c, &p, paint_color(WHITE))
		if layered {
			layer_pop(c)
		}
		restore(c)
		renderer_flush(&s.renderer, c)
		edge[i] = px(&s, 50, 50)
	}
	testing.expectf(t, edge[0] == edge[1] && edge[1][3] > 0 && edge[1][3] < 255, "the cut pixel: layered %v, drawn %v", edge[0], edge[1])
}

// An RGBA16F offscreen image keeps levels an RGBA8 one rounds away, in the
// layers and pattern tiles made inside it too: white at 0.4/255 alpha, its
// alpha then scaled by 64, shows at 13/255 through a clipped layer at half
// opacity and at 26/255 from a pattern tile (0 from RGBA8). Two adds of
// 0.75 (`.Lighter`) keep 1.5, which draws at half opacity as 0.75 (0.5
// from RGBA8, clamped at 1).
@(test)
test_layer_image_rgba16f :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	c := &s.canvas
	p, q: Path
	defer path_destroy(&p)
	defer path_destroy(&q)
	path_rect(&p, 0, 0, 16, 16)
	for format in ([2]Pixel_Format{.RGBA8, .RGBA16F}) {
		deep := format == .RGBA16F
		clear_rect(c, 0, 0, 16, 16, TRANSPARENT)
		faint := layer_image_begin(c, 16, 16, format)
		save(c)
		clip_path(c, &p)
		layer_push(c, {opacity = 0.5})
		path_reset(&q)
		path_rect(&q, 0, 0, 8, 16)
		fill_path(c, &q, paint_color({1, 1, 1, 0.4 / 255}))
		layer_pop(c)
		restore(c)
		pat, _ := pattern_begin(c, TRANSFORM_IDENTITY, {4, 4}, {0, 0, 4, 4})
		for pattern_next(&pat) {
			path_reset(&q)
			path_rect(&q, 0, 0, 4, 4)
			fill_path(c, &q, paint_color({1, 1, 1, 0.4 / 255}))
		}
		tp := pattern_end(&pat)
		path_reset(&q)
		path_rect(&q, 8, 0, 8, 16)
		fill_path(c, &q, tp)
		layer_image_end(c)
		scaled := layer_image_begin(c, 16, 16)
		layer_image_end(c)
		m := COLOR_MATRIX_IDENTITY
		m.m[18] = 64
		filter_image(c, scaled, m, faint)
		fill_path(c, &p, paint_image(scaled, 0, 0, 16, 16, 0))
		renderer_flush(&s.renderer, c)
		want: u8 = 13 if deep else 0
		got := px(&s, 4, 8)
		testing.expectf(t, got == {want, want, want, want}, "%v layer: got %v, want %d", format, got, want)
		want = 26 if deep else 0
		got = px(&s, 12, 8)
		testing.expectf(t, got == {want, want, want, want}, "%v tile: got %v, want %d", format, got, want)

		clear_rect(c, 0, 0, 16, 16, TRANSPARENT)
		sum := layer_image_begin(c, 16, 16, format)
		set_composite_operation(c, .Lighter)
		fill_path(c, &p, paint_color({1, 1, 1, 0.75}))
		fill_path(c, &p, paint_color({1, 1, 1, 0.75}))
		set_composite_operation(c, .Source_Over)
		layer_image_end(c)
		fill_path(c, &p, paint_image(sum, 0, 0, 16, 16, 0, 0.5))
		renderer_flush(&s.renderer, c)
		want = 191 if deep else 128
		got = px(&s, 8, 8)
		testing.expectf(t, got == {want, want, want, want}, "%v: got %v, want %d", format, got, want)
	}
}

// Paints keep more than 8 bits in an RGBA16F target: a gradient fading out
// from 0.12 alpha (its ramp is half floats) stores levels between 8-bit
// steps, and so do an antialiased edge's coverage and feTurbulence.
@(test)
test_rgba16f_target_levels :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 4)
	defer sw_close(&s)
	c := &s.canvas
	img, err := renderer_create_target(&s.renderer, 64, 4, .RGBA16F, {.Premultiplied})
	testing.expect_value(t, err, nil)
	p: Path
	defer path_destroy(&p)
	set_render_target(c, img)
	path_rect(&p, 0, 0, 64, 2)
	stops := []Gradient_Stop{{0, {1, 0.8, 0.55, 0.12}}, {1, {1, 0.8, 0.55, 0}}}
	fill_path(c, &p, paint_linear_gradient_stops(0, 0, 64, 0, stops))
	path_reset(&p)
	path_rect(&p, 0, 2, 10.3, 2)
	fill_path(c, &p, paint_color({1, 1, 1, 0.12}))
	set_render_target(c, nil)
	renderer_flush(&s.renderer, c)
	bytes, rerr := renderer_read_image(&s.renderer, img)
	defer delete(bytes)
	testing.expect_value(t, rerr, nil)
	texels := slice.reinterpret([][4]f16, bytes)
	between := 0
	for x in 0 ..< 64 {
		v := f32(texels[x][3]) * 255
		if abs(v - math.round(v)) > 0.01 {
			between += 1
		}
	}
	testing.expectf(t, between > 48, "%d of 64 gradient texels between 8-bit steps", between)
	edge := f32(texels[2 * 64 + 10][3])
	testing.expectf(t, abs(edge - 0.3 * 0.12) < 0.0005, "edge alpha %v, want %v", edge, 0.3 * 0.12)

	noise, nerr := renderer_create_target(&s.renderer, 64, 4, .RGBA16F, {.Premultiplied})
	testing.expect_value(t, nerr, nil)
	turbulence := Turbulence{{{0.05, 0.05}, 2, true, false}, {}, {1, 1}, {0, 0, 64, 4}}
	filter_image(c, noise, turbulence, layer_turbulence_lattice(&c.build.layers, c, 3))
	renderer_flush(&s.renderer, c)
	nbytes, nrerr := renderer_read_image(&s.renderer, noise)
	defer delete(nbytes)
	testing.expect_value(t, nrerr, nil)
	between = 0
	for texel in slice.reinterpret([][4]f16, nbytes) {
		v := f32(texel[3]) * 255
		if abs(v - math.round(v)) > 0.01 {
			between += 1
		}
	}
	testing.expectf(t, between > 200, "%d of 256 noise texels between 8-bit steps", between)
}

@(test)
test_sw_screenshot :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 4, 4)
	defer sw_close(&s)
	clear_rect(&s.canvas, 0, 0, 4, 4, rgb(12, 34, 56))
	renderer_flush(&s.renderer, &s.canvas)
	shot, err := renderer_screenshot(&s.renderer)
	defer delete(shot.pixels)
	testing.expect_value(t, err, Error.None)
	testing.expect(t, shot.width == 4 && len(shot.pixels) == 64)
	testing.expect(t, shot.pixels[0] == 12 && shot.pixels[1] == 34 && shot.pixels[2] == 56)
}

// ---- fill orientation ---------------------------------------------------------------

// Coverage of black drawn on white, in pixels, and the number of partly
// covered pixels.
@(private = "file")
ink :: proc(s: ^Sw) -> (covered: f32, partial: int) {
	for i := 0; i < len(s.backend.pixels); i += 4 {
		r := s.backend.pixels[i]
		covered += f32(255 - r) / 255
		if r != 0 && r != 255 {
			partial += 1
		}
	}
	return
}

@(private = "file")
add_square :: proc(p: ^Path, x0, y0, x1, y1: f32, clockwise: bool) {
	path_move_to(p, x0, y0)
	if clockwise {
		path_line_to(p, x1, y0)
		path_line_to(p, x1, y1)
		path_line_to(p, x0, y1)
	} else {
		path_line_to(p, x0, y1)
		path_line_to(p, x1, y1)
		path_line_to(p, x1, y0)
	}
	path_close(p)
}

@(private = "file")
fill_ink :: proc(s: ^Sw, p: ^Path, rule: Fill_Rule) -> (f32, int) {
	clear_rect(&s.canvas, 0, 0, s.canvas.width, s.canvas.height, WHITE)
	fp := paint_color(BLACK)
	fp.fill_rule = rule
	fill_path(&s.canvas, p, fp)
	renderer_flush(&s.renderer, &s.canvas)
	return ink(s)
}

// Clockwise and counter-clockwise squares cover the same pixels, exactly the
// square when it is pixel aligned (`M10 10 H200 V200 H10 Z` is 190x190).
@(test)
test_sw_fill_orientation :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 212, 212)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	for rule in Fill_Rule {
		for cw in ([]bool{true, false}) {
			path_reset(&p)
			add_square(&p, 10, 10, 200, 200, cw)
			covered, partial := fill_ink(&s, &p, rule)
			testing.expectf(t, covered == 190 * 190 && partial == 0, "%v cw=%v: %v px, %d partial", rule, cw, covered, partial)
			testing.expect_value(t, px(&s, 9, 100), [4]u8{255, 255, 255, 255})
			testing.expect_value(t, px(&s, 200, 100), [4]u8{255, 255, 255, 255})
			testing.expect_value(t, px(&s, 10, 10), [4]u8{0, 0, 0, 255})

			// Off the pixel grid: the area still matches.
			path_reset(&p)
			add_square(&p, 10.5, 10.25, 100.5, 120.75, cw)
			covered, _ = fill_ink(&s, &p, rule)
			testing.expectf(t, abs(covered - 90 * 110.5) < 1, "%v cw=%v: %v px off grid", rule, cw, covered)
		}
	}
}

// A donut cuts its hole exactly when the hole winds against the outer
// contour (both rules), and under even-odd when it winds the same way.
@(test)
test_sw_fill_orientation_holes :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	for cw in ([]bool{true, false}) {
		path_reset(&p)
		add_square(&p, 4, 4, 60, 60, cw)
		add_square(&p, 20, 20, 44, 44, !cw)
		for rule in Fill_Rule {
			covered, partial := fill_ink(&s, &p, rule)
			testing.expectf(t, covered == 56 * 56 - 24 * 24 && partial == 0, "opposite hole %v cw=%v: %v px", rule, cw, covered)
			testing.expect_value(t, px(&s, 32, 32), [4]u8{255, 255, 255, 255})
			testing.expect(t, contains_point(&s.canvas, &p, 10, 10, rule))
			testing.expect(t, !contains_point(&s.canvas, &p, 32, 32, rule))
		}

		path_reset(&p)
		add_square(&p, 4, 4, 60, 60, cw)
		add_square(&p, 20, 20, 44, 44, cw)
		_, _ = fill_ink(&s, &p, .Even_Odd)
		testing.expect_value(t, px(&s, 32, 32), [4]u8{255, 255, 255, 255})
		testing.expect_value(t, px(&s, 10, 10), [4]u8{0, 0, 0, 255})
		testing.expect_value(t, px(&s, 3, 32), [4]u8{255, 255, 255, 255})
		testing.expect(t, !contains_point(&s.canvas, &p, 32, 32, .Even_Odd))
		testing.expect(t, contains_point(&s.canvas, &p, 32, 32, .Non_Zero))
		covered, _ := fill_ink(&s, &p, .Non_Zero)
		testing.expectf(t, covered == 56 * 56, "same hole non-zero cw=%v: %v px", cw, covered)
	}
}

// Glyph outlines cover their own area: no dilation along the perimeter.
@(test)
test_sw_glyph_outline_area :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 160, 64)
	defer sw_close(&s)
	fonts: Font_Collection
	font_collection_init(&fonts)
	defer font_collection_destroy(&fonts)
	l: Text_Layout
	defer text_layout_destroy(&l)
	text_layout(&fonts, {{text = "lOB", style = {size = 48}}}, {x = 8, y = 52}, &l)
	font, sc, glyphs := text_layout_font(&l, l.runs[0]), l.runs[0].em, l.glyphs[:]
	p: Path
	defer path_destroy(&p)
	for g in glyphs {
		font_glyph_path(font, g.glyph, g.x, g.y, sc, &p)
	}
	covered, _ := fill_ink(&s, &p, .Non_Zero)

	// Exact area and perimeter of the flattened outline.
	f: Flat_Path
	defer flat_path_destroy(&f)
	path_flatten(&p, &f)
	area, perimeter: f32
	for ct in f.contours {
		pts := f.points[ct.first:][:ct.count]
		for i in 0 ..< len(pts) {
			p0 := pts[len(pts) - 1 if i == 0 else i - 1]
			area += (pts[i].x - p0.x) * (pts[i].y + p0.y) * 0.5
			perimeter += math.hypot(pts[i].x - p0.x, pts[i].y - p0.y)
		}
	}
	area = abs(area)
	testing.expectf(t, abs(covered - area) < 0.05 * perimeter, "glyph ink %v vs area %v (perimeter %v)", covered, area, perimeter)
}

// Once warm, a canvas frame allocates nothing: multi-stop gradients, dashed
// strokes, nested translucent and blurred layers, text outlines.
@(test)
test_sw_no_allocation_when_warm :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	fonts: Font_Collection
	font_collection_init(&fonts)
	defer font_collection_destroy(&fonts)
	l: Text_Layout
	defer text_layout_destroy(&l)
	frame :: proc(r: ^Renderer, c: ^Canvas, p: ^Path, fonts: ^Font_Collection, l: ^Text_Layout, i: int) {
		clear_rect(c, 0, 0, 64, 64, WHITE)
		// On the temp allocator, not the stack: the canvas outlives this proc, and
		// Odin warns that fill_path may keep the stops (it copies them, as
		// test_gradient_stops_not_retained shows).
		stops := new_clone([?]Gradient_Stop{{0, rgb(255, 0, 0)}, {0.5, rgba(0, 255, 0, 128)}, {1, rgb(0, 0, 255)}}, context.temp_allocator)
		layer_push(c, {opacity = 0.8})
		layer_push(c, {blur = 1})
		path_reset(p)
		path_rounded_rect(p, 4 + f32(i % 4), 4, 40, 30, 6)
		fill_path(c, p, paint_linear_gradient_stops(0, 0, 64, 0, stops[:]))
		st := paint_color(BLACK)
		st.stroke.line_width = 2
		dash := [?]f32{3, 2}
		st.stroke.dash = dash[:]
		stroke_path(c, p, st)
		layer_pop(c)
		layer_pop(c)
		text_layout(fonts, {{text = "warm frame", style = {size = 12}}}, {x = 4, y = 56}, l)
		for run in l.runs {
			fill_glyph_outlines(c, text_layout_font(l, run), l.glyphs[run.first:][:run.count], run.em, paint_color(BLACK), p)
		}
		renderer_flush(r, c)
	}
	for i in 0 ..< 30 {
		frame(&s.renderer, c, &p, &fonts, &l, i)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		for i in 0 ..< 30 {
			frame(&s.renderer, c, &p, &fonts, &l, i)
		}
	}
	testing.expect_value(t, track.total_allocation_count, 0)
}

// A zero-length subpath's dot is its start cap behind and its end cap
// ahead, each its own style: butt start + round end is half a disc.
@(test)
test_sw_zero_length_mixed_caps :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_move_to(&p, 32, 32)
	path_line_to(&p, 32, 32)
	st := paint_color(BLACK)
	st.stroke.line_width = 16
	st.stroke.line_cap_start, st.stroke.line_cap_end = .Butt, .Round
	clear_rect(&s.canvas, 0, 0, 64, 64, WHITE)
	stroke_path(&s.canvas, &p, st)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, px(&s, 36, 32), [4]u8{0, 0, 0, 255}) // ahead: the round end
	testing.expect_value(t, px(&s, 27, 32), [4]u8{255, 255, 255, 255}) // behind: butt
}

// A canvas allocates from its own allocator, whatever the context's is when
// it first fills, strokes, filters, runs a program or hands a frame over.
@(test)
test_canvas_uses_its_allocator :: proc(t: ^testing.T) {
	own, other: mem.Tracking_Allocator
	mem.tracking_allocator_init(&own, context.allocator)
	defer mem.tracking_allocator_destroy(&own)
	mem.tracking_allocator_init(&other, context.allocator)
	defer mem.tracking_allocator_destroy(&other)
	{
		// Void backend: frames are taken and dropped.
		vb: Void_Backend
		r: Renderer
		renderer_init(&r, void_backend(&vb), mem.tracking_allocator(&own))
		c: Canvas
		canvas_init(&c, renderer_target(&r), mem.tracking_allocator(&own))
		rec: Frame
		red := [4]u8{255, 0, 0, 255}
		prog, _ := create_program(&c, {cpu = test_program_fill, cpu_user = &red})
		src, _ := renderer_create_target(&r, 4, 4, .RGBA8, {.Premultiplied})
		dst, _ := renderer_create_target(&r, 4, 4, .RGBA8, {.Premultiplied})
		p: Path
		path_circle(&p, 16, 16, 8)
		stroke := paint_color(BLACK)
		stroke.stroke.line_width = 2
		dash := [?]f32{3, 1}
		stroke.stroke.dash = dash[:]
		context.allocator = mem.tracking_allocator(&other)
		for _ in 0 ..< 2 {
			fill_path(&c, &p, paint_color(BLACK))
			stroke_path(&c, &p, stroke)
			filter_image(&c, dst, Gaussian_Blur{sigma = 1}, src)
			run_program(&c, prog, dst, nil)
			canvas_take(&c, &rec)
		}
		testing.expect_value(t, other.total_allocation_count, 0)
		context.allocator = mem.tracking_allocator(&own)
		path_destroy(&p)
		frame_destroy(&rec)
		canvas_destroy(&c)
		renderer_destroy(&r)
	}
	testing.expect_value(t, len(own.allocation_map), 0)
}

// Small scales are invertible: only a singular matrix falls back to the
// identity.
@(test)
test_transform_inverse_small_scale :: proc(t: ^testing.T) {
	m := transform_scaling(0.001, 0.001)
	inv := transform_inverse(m)
	testing.expect(t, abs(inv[0] - 1000) < 0.01 && abs(inv[3] - 1000) < 0.01)
	testing.expect_value(t, transform_inverse(transform_scaling(0, 1)), TRANSFORM_IDENTITY)
}

// The round half of a mixed-cap dot is a smooth arc: at a large width its
// edge pixels sit on the circle.
@(test)
test_sw_zero_length_round_half_smooth :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 256, 256)
	defer sw_close(&s)
	p: Path
	defer path_destroy(&p)
	path_move_to(&p, 128, 128)
	path_line_to(&p, 128, 128)
	st := paint_color(BLACK)
	st.stroke.line_width = 200
	st.stroke.line_cap_start, st.stroke.line_cap_end = .Square, .Round
	clear_rect(&s.canvas, 0, 0, 256, 256, WHITE)
	stroke_path(&s.canvas, &p, st)
	renderer_flush(&s.renderer, &s.canvas)
	// On the round side (x > 128), points just inside / outside the radius
	// at 40 degrees, where a 16-sided polygon's chord would cut in.
	inside := Vec2{128, 128} + Vec2{math.cos(f32(0.7)), math.sin(f32(0.7))} * 97
	outside := Vec2{128, 128} + Vec2{math.cos(f32(0.7)), math.sin(f32(0.7))} * 103
	testing.expect_value(t, px(&s, u32(inside.x), u32(inside.y)), [4]u8{0, 0, 0, 255})
	testing.expect_value(t, px(&s, u32(outside.x), u32(outside.y)), [4]u8{255, 255, 255, 255})
	// The square side reaches the corner.
	testing.expect_value(t, px(&s, 35, 35), [4]u8{0, 0, 0, 255})
}

@(test)
test_path_svg_after_close_and_exponent :: proc(t: ^testing.T) {
	p: Path
	defer path_destroy(&p)
	// Numbers directly after Z (invalid per SVG grammar) must stop parsing
	// cleanly rather than looping forever.
	path_svg(&p, "M0 0 L10 10 Z 99 100")
	testing.expect(t, len(p.contours) == 1 && p.contours[0].closed)

	path_reset(&p)
	// A bare 'e' without exponent digits does not consume 'e' as part of the number.
	path_svg(&p, "M10 20 L30e 40")
	testing.expect_value(t, len(p.pts), 1)
}

@(test)
test_path_dash_zero_initial_and_extreme_phase :: proc(t: ^testing.T) {
	p, out: Path
	flat: Flat_Path
	defer path_destroy(&p)
	defer path_destroy(&out)
	defer flat_path_destroy(&flat)
	path_move_to(&p, 0, 0)
	path_line_to(&p, 20, 0)

	// A leading zero-length dash at phase 0 emits a tiny dash at the start (x = 0)
	// rather than skipping straight to x = 10.
	ok := path_dash(&p, []f32{0, 10}, 0, 0, &out, &flat)
	testing.expect(t, ok && len(out.contours) == 2)
	testing.expect_value(t, out.pts[0], Vec2{0, 0})
	testing.expect(t, out.pts[1].x < 1e-4)

	// Extreme negative phase terminates without hanging.
	path_reset(&out)
	ok = path_dash(&p, []f32{5, 5}, -1e12, 0, &out, &flat)
	testing.expect(t, ok && len(out.contours) > 0)
}

@(test)
test_scissor_as_rect_scaled :: proc(t: ^testing.T) {
	vb: Void_Backend
	c: Canvas
	r: Renderer
	renderer_init(&r, void_backend(&vb))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 200, 200)
	scale(&c, 2, 3)
	scissor(&c, 5, 4, 10, 8)
	rect, ok := current_scissor_rect(&c).?
	testing.expect(t, ok)
	testing.expect_value(t, rect, Rect{10, 12, 20, 24})
}

@(test)
test_morphology_erode_outside_valid :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 16, 16)
	defer sw_close(&s)
	c := &s.canvas
	src_px: [16 * 16 * 4]u8
	for &b in src_px {
		b = 255
	}
	src_id, _ := renderer_make_image(&s.renderer, image_source_rgba(src_px[:], 16, 16), {.Premultiplied})
	dst_id, _ := renderer_create_target(&s.renderer, 16, 16, .RGBA8, {.Premultiplied})
	filter_image(c, dst_id, Morphology{radius = {1, 1}, dilate = false, valid = {4, 4, 8, 8}}, src_id)
	renderer_flush(&s.renderer, c)
	d_src, _ := renderer_image_pixels(&s.renderer, dst_id)
	d := d_src.data
	// Inside valid and away from its boundary: opaque white.
	testing.expect_value(t, d[(8 * 16 + 8) * 4 + 3], 255)
	// Outside valid: eroded to transparent 0, not 1.
	testing.expect_value(t, d[(1 * 16 + 1) * 4 + 3], 0)
}

// The software backend's pixels are aligned whatever its allocator gives a
// []u8: oksl reads half and f32 texels in place and refuses them unaligned.
// An arena left at an odd address hands the next []u8 out odd.
@(test)
test_software_pixels_aligned :: proc(t: ^testing.T) {
	buf := make([]u8, 1 << 20)
	defer delete(buf)
	arena: mem.Arena
	mem.arena_init(&arena, buf)
	odd := mem.arena_allocator(&arena)
	b: Software_Backend
	software_backend_init(&b, odd)
	defer software_backend_destroy(&b)
	c: Canvas
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 8, 8)
	odd_next :: proc(a: mem.Allocator) {
		for {
			p, _ := mem.alloc(1, 1, a)
			if uintptr(p) & 1 == 0 {
				return
			}
		}
	}
	half: [8 * 8][4]f16
	for &h in half {
		h = {1, 0.5, 0.25, 1}
	}
	odd_next(odd)
	src, _ := renderer_make_image(&r, {.RGBA16F, slice.to_bytes(half[:]), 8, 8, 0})
	odd_next(odd)
	dst, _ := renderer_create_target(&r, 8, 8, .RGBA16F)
	filter_image(&c, dst, Gaussian_Blur{sigma = 1}, src)
	renderer_flush(&r, &c)
	for id in ([?]Image_Id{src, dst}) {
		e, _ := image_store_get(&r.images, id)
		testing.expect_value(t, uintptr(raw_data(e.image.pixels)) % 64, 0)
	}
	dst_e, _ := image_store_get(&r.images, dst)
	got := (^[4]f16)(&dst_e.image.pixels[(4 * 8 + 4) * 8])^
	testing.expect_value(t, got, [4]f16{1, 0.5, 0.25, 1})
}

// A gradient whose stops change every frame draws each frame as a fresh
// canvas would, its ramps taken from the spares of frames before rather
// than made anew, and the images kept stay few.
@(test)
test_animated_gradient_ramps :: proc(t: ^testing.T) {
	draw :: proc(c: ^Canvas, k: int) {
		clear_rect(c, 0, 0, 64, 16, WHITE)
		p: Path
		defer path_destroy(&p)
		for g in 0 ..< 3 {
			// On the temp allocator, not the stack: the canvas outlives this proc, and
			// Odin warns that fill_path may keep the stops (it copies them, as
			// test_gradient_stops_not_retained shows).
			stops := new_clone([?]Gradient_Stop{{0, rgb(255, 0, 0)}, {0.2 + 0.01 * f32(k) + 0.1 * f32(g), rgb(0, u8(80 * g), 255)}, {1, rgb(0, 0, 0)}}, context.temp_allocator)
			path_reset(&p)
			path_rect(&p, f32(g) * 21, 0, 21, 16)
			fill_path(c, &p, paint_linear_gradient_stops(f32(g) * 21, 0, f32(g) * 21 + 21, 0, stops[:]))
		}
	}
	s: Sw
	sw_open(&s, 64, 16)
	defer sw_close(&s)
	frame: Frame
	defer frame_destroy(&frame)
	for k in 0 ..< 20 {
		draw(&s.canvas, k)
		canvas_take(&s.canvas, &frame)
		// Each frame declares its three gradient ramps as per-frame uploads
		// rather than accumulating retained entries.
		testing.expect_value(t, len(frame.frame_images), 3)
		for desc in frame.frame_images {
			testing.expect_value(t, desc.kind, Frame_Image_Kind.Upload)
		}
		renderer_render(&s.renderer, &frame)
		testing.expect_value(t, len(s.canvas.gradients.this_frame), 0)
	}
	fresh: Sw
	sw_open(&fresh, 64, 16)
	defer sw_close(&fresh)
	draw(&fresh.canvas, 19)
	renderer_flush(&fresh.renderer, &fresh.canvas)
	testing.expect(t, slice.equal(s.backend.pixels, fresh.backend.pixels))
	// Drawing the same stops twice in one frame deduplicates the three ramps.
	draw(&fresh.canvas, 19)
	draw(&fresh.canvas, 19)
	canvas_take(&fresh.canvas, &frame)
	testing.expect_value(t, len(frame.frame_images), 3)
	renderer_render(&fresh.renderer, &frame)
	// With no gradients drawn, no uploads are emitted.
	clear_rect(&s.canvas, 0, 0, 64, 16, WHITE)
	canvas_take(&s.canvas, &frame)
	testing.expect_value(t, len(frame.frame_images), 0)
	renderer_render(&s.renderer, &frame)
}

// A feathered fill keeps its soft edge on software, as the shape shader does.
@(test)
test_sw_feather :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	c := &s.canvas
	clear_rect(c, 0, 0, 64, 64, TRANSPARENT)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 20, 20, 24, 24)
	shape, ok := shape_from_path(&p)
	testing.expect(t, ok)
	defer shape_destroy(&shape)
	paint := paint_color(WHITE)
	paint.feather = 4
	fill_shape(c, &shape, paint)
	renderer_flush(&s.renderer, c)
	testing.expectf(t, px(&s, 16, 32)[3] > 10, "outside the edge: %v", px(&s, 16, 32))
	testing.expectf(t, abs(int(px(&s, 20, 32)[3]) - 128) < 40, "on the edge: %v", px(&s, 20, 32))
	testing.expectf(t, px(&s, 24, 32)[3] < 250 && px(&s, 24, 32)[3] > 128, "inside the edge: %v", px(&s, 24, 32))
}

// A feathered fill's coverage eases across its widened edge: each pixel
// takes the smoothstep of its widened footprint's exact coverage. A
// hairline in the same paint takes its band's, neither widened nor eased.
@(test)
test_sw_feather_eases :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	c := &s.canvas
	clear_rect(c, 0, 0, 64, 64, TRANSPARENT)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 20, 20, 24, 24)
	shape, ok := shape_from_path(&p, outline = true)
	testing.expect(t, ok)
	defer shape_destroy(&shape)
	paint := paint_color(WHITE)
	paint.feather = 4
	fill_shape(c, &shape, paint)
	canvas_prepare(c)
	inst := c.shapes[0]
	renderer_flush(&s.renderer, c)
	u, v := instance_footprint(inst)
	inv := transform_inverse(inst.transform)
	for x in u32(12) ..< 30 {
		cov := shape_coverage(shape.data, transform_point(inv, f32(x) + 0.5, 32.5), u, v, .Non_Zero)
		want := cov * cov * (3 - 2 * cov)
		got := f32(px(&s, x, 32)[3]) / 255
		testing.expectf(t, abs(got - want) <= 1.0 / 255, "x %d: %v, want %v (straight %v)", x, got, want, cov)
	}
	clear_rect(c, 0, 0, 64, 64, TRANSPARENT)
	hairline_shape(c, &shape, paint, 1.5)
	canvas_prepare(c)
	hl := c.shapes[0]
	renderer_flush(&s.renderer, c)
	hu, hv := instance_footprint(hl)
	for x in u32(16) ..< 25 {
		want := cv.hairline(shape.data, transform_point(inv, f32(x) + 0.5, 32.5), hu, hv, 1.5)
		got := f32(px(&s, x, 32)[3]) / 255
		testing.expectf(t, abs(got - want) <= 1.0 / 255, "hairline x %d: %v, want %v", x, got, want)
	}
}

// A layer of hairlines isn't a group (the group shader draws fills); a layer
// of fills is.
@(test)
test_layer_group_hairlines :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 64, 64)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 10, 10, 40, 40)
	shape, ok := shape_from_path(&p, outline = true)
	testing.expect(t, ok)
	defer shape_destroy(&shape)
	groups :: proc(c: ^Canvas) -> (n: int) {
		for cmd in c.commands {
			if d, is_draw := cmd.type.(Cmd_Draw_Shapes); is_draw && d.group != 0 {
				n += 1
			}
		}
		return
	}
	layer_push(c, {opacity = 0.5})
	hairline_shape(c, &shape, paint_color(WHITE), 1)
	layer_pop(c)
	canvas_prepare(c)
	testing.expect_value(t, groups(c), 0)
	layer_push(c, {opacity = 0.5})
	fill_shape(c, &shape, paint_color(WHITE))
	fill_shape(c, &shape, paint_color(WHITE), transform_translation(4, 4))
	layer_pop(c)
	canvas_prepare(c)
	testing.expect_value(t, groups(c), 1)
	renderer_flush(&s.renderer, c)
}

// A font collection says when its fallback isn't a font.
@(test)
test_font_collection_bad_fallback :: proc(t: ^testing.T) {
	fonts: Font_Collection
	testing.expect(t, !font_collection_init(&fonts, []u8{1, 2, 3, 4}))
	font_collection_destroy(&fonts)
	testing.expect(t, font_collection_init(&fonts))
	font_collection_destroy(&fonts)
}

// Software accumulation handles off-screen coordinates, curved y/x-turns,
// even-odd winding, Copy blend below 1/510, and aliased pixel-center slivers.
@(test)
test_sw_coverage_edge_cases :: proc(t: ^testing.T) {
	s: Sw
	sw_open(&s, 32, 32)
	defer sw_close(&s)
	c := &s.canvas

	// Huge off-screen coordinates overlapping the canvas must clip cleanly.
	p: Path
	defer path_destroy(&p)
	path_rect(&p, -1e4, -1e4, 2e4, 2e4)
	clear_rect(c, 0, 0, 32, 32, BLACK)
	fill_path(c, &p, paint_color(WHITE))
	renderer_flush(&s.renderer, c)
	testing.expect_value(t, px(&s, 0, 0), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 31, 31), [4]u8{255, 255, 255, 255})

	// Quadratic curves turning in y and x under even-odd fill match exact shape_coverage.
	path_reset(&p)
	path_move_to(&p, 4, 16)
	path_quad_to(&p, 16, 1, 28, 16)
	path_quad_to(&p, 16, 31, 4, 16)
	path_close(&p)
	path_move_to(&p, 10, 16)
	path_quad_to(&p, 16, 8, 22, 16)
	path_quad_to(&p, 16, 24, 10, 16)
	path_close(&p)
	shape, ok := shape_from_path(&p)
	testing.expect(t, ok)
	defer shape_destroy(&shape)
	ep := paint_color(WHITE)
	ep.fill_rule = .Even_Odd
	clear_rect(c, 0, 0, 32, 32, BLACK)
	fill_shape(c, &shape, ep)
	canvas_prepare(c)
	inst := c.shapes[0]
	renderer_flush(&s.renderer, c)
	u, v := instance_footprint(inst)
	inv := transform_inverse(inst.transform)
	worst := 0
	for y in u32(0) ..< 32 {
		for x in u32(0) ..< 32 {
			want := u8(shape_coverage(shape.data, transform_point(inv, f32(x) + 0.5, f32(y) + 0.5), u, v, .Even_Odd) * 255 + 0.5)
			worst = max(worst, abs(int(px(&s, x, y)[0]) - int(want)))
		}
	}
	testing.expectf(t, worst <= 2, "even-odd quadratic curve mismatch: worst %d", worst)

	// Copy blend leaves background pixels untouched where coverage < 1/510.
	clear_rect(c, 0, 0, 32, 32, rgb(40, 80, 120))
	save(c)
	set_composite_operation(c, .Copy)
	path_reset(&p)
	path_rect(&p, 10, 10, 12, 12)
	fill_path(c, &p, paint_color(WHITE))
	restore(c)
	renderer_flush(&s.renderer, c)
	testing.expect_value(t, px(&s, 2, 2), [4]u8{40, 80, 120, 255})
	testing.expect_value(t, px(&s, 15, 15), [4]u8{255, 255, 255, 255})

	// Aliased partial-row strip across the +1/64 px sample center fills via winding test.
	clear_rect(c, 0, 0, 32, 32, BLACK)
	path_reset(&p)
	path_rect(&p, 8, 16.5, 16, 0.25)
	ap := paint_color(WHITE)
	ap.anti_alias = false
	fill_path(c, &p, ap)
	renderer_flush(&s.renderer, c)
	testing.expect_value(t, px(&s, 15, 16), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 15, 17), [4]u8{0, 0, 0, 255})
}

// Direct software fill and 1:1 image-blit fast paths match oksl shader output
// across blends, fill rules, axis-aligned scissors, layer compositing and motion.
@(test)
test_sw_fast_paths_match_shader :: proc(t: ^testing.T) {
	// Rows 64 and down hold the widened blits, under nothing drawn later.
	W, H :: 64, 128
	render_scene :: proc(no_fast_paths: bool) -> (pixels: [W * H * 4]u8, vel: [W * H][2]f32, compiled_inside: bool) {
		s: Sw
		sw_open(&s, W, H)
		defer sw_close(&s)
		s.backend.no_fast_paths = no_fast_paths
		c := &s.canvas

		p: Path
		path_init(&p)
		defer path_destroy(&p)

		// Background + opaque & translucent Source_Over fills (curves, even-odd & non-zero).
		clear_rect(c, 0, 0, W, H, rgb(24, 48, 72))
		path_move_to(&p, 6, 30)
		path_quad_to(&p, 26, 2, 46, 30)
		path_quad_to(&p, 26, 58, 6, 30)
		path_close(&p)
		path_move_to(&p, 16, 30)
		path_quad_to(&p, 26, 14, 36, 30)
		path_quad_to(&p, 26, 46, 16, 30)
		path_close(&p)
		eo := paint_color(rgba(230, 90, 40, 255))
		eo.fill_rule = .Even_Odd
		fill_path(c, &p, eo)

		save(c)
		scissor(c, 12.25, 10.5, 36.5, 32.25)
		path_reset(&p)
		path_circle(&p, 32, 32, 22)
		fill_path(c, &p, paint_color(rgba(40, 190, 140, 160)))
		// Completely outside scissor must leave pixels unchanged.
		intersect_scissor(c, 0, 0, 4, 4)
		path_reset(&p)
		path_rect(&p, 20, 20, 20, 20)
		fill_path(c, &p, paint_color(WHITE))
		restore(c)

		// Opaque and translucent Copy blend under axis-aligned scissor.
		save(c)
		set_composite_operation(c, .Copy)
		scissor(c, 4, 40, 28, 20)
		path_reset(&p)
		path_rect(&p, 2, 38, 14, 16)
		fill_path(c, &p, paint_color(rgba(200, 120, 60, 140)))
		path_reset(&p)
		path_rect(&p, 14, 44, 14, 14)
		fill_path(c, &p, paint_color(rgb(10, 200, 220)))
		restore(c)

		// 1:1 RGBA8 image blits (premultiplied & unpremultiplied, with & without tint).
		src_pre: [16 * 16 * 4]u8
		src_raw: [16 * 16 * 4]u8
		for y in 0 ..< 16 {
			for x in 0 ..< 16 {
				i := (y * 16 + x) * 4
				a := u8(64 + x * 12)
				src_raw[i + 0] = u8(20 + x * 14)
				src_raw[i + 1] = u8(220 - y * 10)
				src_raw[i + 2] = u8(40 + ((x + y) & 7) * 24)
				src_raw[i + 3] = a
				src_pre[i + 0] = u8((u16(src_raw[i + 0]) * u16(a) + 127) / 255)
				src_pre[i + 1] = u8((u16(src_raw[i + 1]) * u16(a) + 127) / 255)
				src_pre[i + 2] = u8((u16(src_raw[i + 2]) * u16(a) + 127) / 255)
				src_pre[i + 3] = a
			}
		}
		img_pre, _ := renderer_make_image(&s.renderer, image_source_rgba(src_pre[:], 16, 16), {.Premultiplied})
		img_raw, _ := renderer_make_image(&s.renderer, image_source_rgba(src_raw[:], 16, 16), {})

		for op, k in ([4]Composite_Operation{.Source_Over, .Copy, .Source_In, .Destination_Out}) {
			save(c)
			set_composite_operation(c, op)
			ox := f32((k % 2) * 18 + 26)
			oy := f32((k / 2) * 18 + 6)
			scissor(c, ox + 1.25, oy + 1.25, 13.5, 13.5)
			ip := paint_image_tint(img_pre, ox, oy, 16, 16, 0, rgba(220, 180, 240, 190))
			ip.anti_alias = false
			path_reset(&p)
			path_rect(&p, ox, oy, 16, 16)
			fill_path(c, &p, ip)
			restore(c)
		}

		// Also blitted: straight alpha, rows bottom-up (Flip_Y) and exact
		// (anti-aliased) edges on whole pixels, each with and without the
		// others, under the four blits' operations, over a translucent ground.
		clear_rect(c, 0, 64, W, 64, rgba(200, 40, 90, 140))
		img_raw_flip, _ := renderer_make_image(&s.renderer, image_source_rgba(src_raw[:], 16, 16))
		img_pre_flip, _ := renderer_make_image(&s.renderer, image_source_rgba(src_pre[:], 16, 16), {.Premultiplied})
		for op, k in ([4]Composite_Operation{.Source_Over, .Copy, .Source_In, .Destination_Out}) {
			for img, j in ([3]Image_Id{img_raw, img_raw_flip, img_pre_flip}) {
				save(c)
				set_composite_operation(c, op)
				ox := f32(j * 20 + 2)
				oy := f32(64 + k * 16)
				if k == 3 {
					scissor(c, ox + 2.5, oy + 1.75, 11, 12.5)
				}
				tint := rgba(255, 255, 255, 255) if j != 1 else rgba(200, 230, 160, 210)
				ip := paint_image_tint(img, ox, oy, 16, 16, 0, tint, flip_y = j > 0)
				ip.anti_alias = j != 2
				path_reset(&p)
				path_rect(&p, ox, oy, 16, 16)
				fill_path(c, &p, ip)
				restore(c)
			}
		}

		// Curved paths filled with a 1:1 image (a clip layer's one-pass
		// composite): straight and premultiplied, flipped, a translucent
		// tint, under a scissor.
		for img, j in ([3]Image_Id{img_raw, img_pre_flip, img_pre}) {
			save(c)
			if j == 2 {
				scissor(c, 44.5, 66.25, 13, 11.5)
			}
			path_reset(&p)
			path_circle(&p, f32(j) * 20 + 9.5, 72.25, 7.3)
			tint := rgba(255, 255, 255, 255) if j != 1 else rgba(230, 210, 255, 170)
			ip := paint_image_tint(img, f32(j) * 20 + 2, 64, 16, 16, 0, tint, flip_y = j == 1)
			ip.fill_rule = .Even_Odd if j == 1 else .Non_Zero
			fill_path(c, &p, ip)
			restore(c)
		}

		renderer_flush(&s.renderer, c)
		compiled_inside = s.backend.programs[.Shape_Inside][0].module != nil

		// A 1:1 image off whole pixels (shaded) + clipped opacity layer
		// exercises the fallback & layer_blit.
		ir := paint_image(img_raw, 4.5, 4, 16, 16, 0, 0.75)
		path_reset(&p)
		path_rect(&p, 4.5, 4, 16, 16)
		fill_path(c, &p, ir)

		clip: Path
		path_init(&clip)
		defer path_destroy(&clip)
		path_circle(&clip, 48, 48, 12)
		save(c)
		clip_path(c, &clip)
		layer_push(c, {opacity = 0.65})
		path_reset(&p)
		path_rect(&p, 38, 38, 20, 20)
		fill_path(c, &p, paint_color(rgb(255, 220, 40)))
		layer_pop(c)
		restore(c)
		// Luminance masks (read by Fill_Image_Luminance): alone (the mask
		// blit Source_Over), in a clip (Source_In) and inverted
		// (Destination_Out), over a translucent image and colour.
		path_reset(&clip)
		path_circle(&clip, 20, 48, 11)
		for params, k in ([3]Layer_Params{{mask_luminance = .Pdf}, {}, {mask_invert = true}}) {
			ox := f32(k * 20 + 2)
			save(c)
			if k == 1 {
				clip_path(c, &clip)
			}
			layer_push(c, params)
			path_reset(&p)
			path_rect(&p, ox, 36, 18, 22)
			fill_path(c, &p, paint_color(rgb(250, 250, 250)))
			layer_mask_begin(c)
			lp := paint_image(img_pre, ox, 38, 16, 16, 0)
			lp.anti_alias = false
			path_reset(&p)
			path_rect(&p, ox, 38, 16, 16)
			fill_path(c, &p, lp)
			path_reset(&p)
			path_rect(&p, ox + 2, 50, 14, 7)
			fill_path(c, &p, paint_color(rgba(90, 200, 30, 120)))
			layer_mask_end(c)
			layer_pop(c)
			restore(c)
		}

		renderer_flush(&s.renderer, c)
		copy(pixels[:], s.backend.pixels)

		// Motion blur solid-fill parity (RGBA8 + velocity buffer).
		canvas_motion_blur(c, true)
		clear_rect(c, 0, 0, W, H, BLACK)
		save(c)
		set_motion(c, transform_translation(3.5, -2.0))
		path_reset(&p)
		path_circle(&p, 32, 32, 16)
		fill_path(c, &p, paint_color(rgba(180, 90, 210, 200)))
		restore(c)
		renderer_flush(&s.renderer, c)
		sv, _ := software_backend_velocity(&s.backend)
		copy(vel[:], sv)
		return
	}

	fast_px, fast_vel, compiled_inside := render_scene(false)
	slow_px, slow_vel, _ := render_scene(true)
	testing.expect(t, !compiled_inside)

	max_px_diff := 0
	for i in 0 ..< len(fast_px) {
		max_px_diff = max(max_px_diff, abs(int(fast_px[i]) - int(slow_px[i])))
	}
	testing.expectf(t, max_px_diff <= 1, "fast path pixel diff %d > 1", max_px_diff)

	max_vel_diff: f32 = 0
	for i in 0 ..< len(fast_vel) {
		max_vel_diff = max(max_vel_diff, abs(fast_vel[i].x - slow_vel[i].x), abs(fast_vel[i].y - slow_vel[i].y))
	}
	testing.expectf(t, max_vel_diff <= 1e-3, "fast path velocity diff %v > 1e-3", max_vel_diff)
}

// A straight-alpha image stored bottom-up (Flip_Y), drawn 1:1 at whole pixels
// with anti-aliased edges (the blit), lands each texel on its pixel: row y
// shows the image's row h - 1 - y, premultiplied and composited over the
// ground, within one level of the exact formula; outside, the ground stays.
@(test)
test_sw_blit_straight_flipped :: proc(t: ^testing.T) {
	W, H :: 24, 16
	IW, IH :: 10, 6
	s: Sw
	sw_open(&s, W, H)
	defer sw_close(&s)
	c := &s.canvas
	src: [IW * IH * 4]u8
	for y in 0 ..< IH {
		for x in 0 ..< IW {
			i := (y * IW + x) * 4
			src[i + 0] = u8(25 * x)
			src[i + 1] = u8(40 * y)
			src[i + 2] = u8(200 - 15 * x)
			src[i + 3] = u8(30 + 37 * y + 3 * x)
		}
	}
	img, _ := renderer_make_image(&s.renderer, image_source_rgba(src[:], IW, IH))
	ground := [4]f32{30, 90, 160, 255}
	clear_rect(c, 0, 0, W, H, rgb(30, 90, 160))
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	path_rect(&p, 7, 5, IW, IH)
	fill_path(c, &p, paint_image(img, 7, 5, IW, IH, 0, flip_y = true))
	renderer_flush(&s.renderer, c)
	worst: f64
	for y in 0 ..< H {
		for x in 0 ..< W {
			want := ground
			if x >= 7 && x < 7 + IW && y >= 5 && y < 5 + IH {
				i := ((IH - 1 - (y - 5)) * IW + (x - 7)) * 4
				a := f32(src[i + 3]) / 255
				for ch in 0 ..< 3 {
					want[ch] = f32(src[i + ch]) * a + ground[ch] * (1 - a)
				}
			}
			for ch in 0 ..< 4 {
				worst = max(worst, abs(f64(s.backend.pixels[(y * W + x) * 4 + ch]) - f64(want[ch])))
			}
		}
	}
	testing.expectf(t, worst <= 1, "straight flipped blit is %.2f levels off the formula", worst)
}

// Image_Flag.Generate_Mipmaps: an image drawn seven times smaller averages what
// each pixel covers instead of aliasing, and its levels average area, with
// straight alpha weighting colour by alpha and odd sizes weighting fractions.
@(test)
test_sw_image_mipmaps :: proc(t: ^testing.T) {
	// A one-texel checkerboard 112 x 112 drawn at 16 x 16: each pixel
	// covers 7 x 7 texels, about half black, half white, and its centre
	// lands on one texel, which level 0 alone returns.
	N :: 112
	pix := make([]u8, N * N * 4)
	defer delete(pix)
	for y in 0 ..< N {
		for x in 0 ..< N {
			v: u8 = 255 if (x + y) % 2 == 0 else 0
			pix[(y * N + x) * 4 + 0], pix[(y * N + x) * 4 + 1], pix[(y * N + x) * 4 + 2], pix[(y * N + x) * 4 + 3] = v, v, v, 255
		}
	}
	worst :: proc(t: ^testing.T, pix: []u8, flags: Image_Flags) -> int {
		s: Sw
		sw_open(&s, 16, 16)
		defer sw_close(&s)
		c := &s.canvas
		id, err := renderer_make_image(&s.renderer, image_source_rgba(pix, N, N), flags)
		testing.expect_value(t, err, nil)
		p: Path
		defer path_destroy(&p)
		path_rect(&p, 0, 0, 16, 16)
		clear_rect(c, 0, 0, 16, 16, BLACK)
		fill_path(c, &p, paint_image(id, 0, 0, 16, 16, 0))
		renderer_flush(&s.renderer, c)
		w := 0
		for y in u32(0) ..< 16 {
			for x in u32(0) ..< 16 {
				w = max(w, abs(int(px(&s, x, y)[0]) - 128))
			}
		}
		return w
	}
	mipped := worst(t, pix, {.Generate_Mipmaps})
	testing.expectf(t, mipped <= 4, "mipmapped checkerboard: worst %d from mid gray", mipped)
	aliased := worst(t, pix, {})
	testing.expectf(t, aliased > 32, "level 0 alone should alias: worst %d", aliased)

	// Straight alpha: transparent red beside opaque white averages to white
	// at half alpha, not pink.
	chain := make([]u8, image_chain_bytes({{.Generate_Mipmaps}, 2, 2, .RGBA8}))
	defer delete(chain)
	copy(chain, []u8{255, 0, 0, 0, 255, 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255})
	image_levels_build({{.Generate_Mipmaps}, 2, 2, .RGBA8}, chain)
	testing.expect_value(t, [4]u8{chain[16], chain[17], chain[18], chain[19]}, [4]u8{255, 255, 255, 128})

	// Odd and straight: 3 x 1 RGBA8 becomes 1 x 1, a third of each; the
	// transparent red adds no colour.
	odd_rgba := Image_Info{{.Generate_Mipmaps}, 3, 1, .RGBA8}
	c3 := make([]u8, image_chain_bytes(odd_rgba))
	defer delete(c3)
	copy(c3, []u8{255, 0, 0, 0, 255, 255, 255, 255, 0, 0, 255, 255})
	image_levels_build(odd_rgba, c3)
	testing.expect_value(t, [4]u8{c3[12], c3[13], c3[14], c3[15]}, [4]u8{128, 128, 255, 170})

	// Odd: 5 x 1 Gray8 becomes 2 x 1, each texel 2.5 of the level below.
	odd := Image_Info{{.Generate_Mipmaps}, 5, 1, .Gray8}
	g := make([]u8, image_chain_bytes(odd))
	defer delete(g)
	copy(g, []u8{0, 100, 200, 50, 250})
	image_levels_build(odd, g)
	// (0 + 100 + 0.5 * 200) / 2.5 = 80; (0.5 * 200 + 50 + 250) / 2.5 = 160.
	testing.expect_value(t, [2]u8{g[5], g[6]}, [2]u8{80, 160})
	testing.expect_value(t, image_level_count(odd), 3)
}

// The layer pool keeps images two frames: a layer that moves and resizes
// every frame leaves no trail of image sizes behind it, and a layer missing
// for one frame finds its image again when it comes back.
@(test)
test_layer_pool_trim :: proc(t: ^testing.T) {
	W, H :: 256, 256
	s: Sw
	sw_open(&s, W, H)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	frame :: proc(r: ^Renderer, c: ^Canvas, p: ^Path, x, y, w, h: f32) {
		if w > 0 {
			layer_push(c, {opacity = 0.5, blur = 1.5})
			path_reset(p)
			path_rect(p, x, y, w, h)
			fill_path(c, p, paint_color(rgb(200, 90, 30)))
			layer_pop(c)
		}
		renderer_flush(r, c)
	}
	// Bytes kept in the backend's transient target arena across 40 moving layers
	// stay bounded by the largest frame rather than growing per layer size.
	most_used := 0
	for f in 0 ..< 40 {
		if 20 + f32(f) * 4 > 0 {
			layer_push(c, {opacity = 0.5, blur = 1.5})
			path_reset(&p)
			path_rect(&p, f32(f) * 2, f32(f), 20 + f32(f) * 4, 16 + f32(f) * 3)
			fill_path(c, &p, paint_color(rgb(200, 90, 30)))
			layer_pop(c)
		}
		taken: Frame
		canvas_take(c, &taken)
		for desc in taken.frame_images {
			if desc.kind == .Target {
				most_used = max(most_used, int(desc.info.width * desc.info.height * 4))
			}
		}
		renderer_render(&s.renderer, &taken)
		frame_destroy(&taken)
	}
	testing.expectf(t, len(s.backend.transient) <= 4 * most_used, "a moving layer left %d transient bytes; single target at most %d", len(s.backend.transient), most_used)

	frame(&s.renderer, c, &p, 10, 10, 60, 40)
	frame(&s.renderer, c, &p, 0, 0, 0, 0)
	testing.expect_value(t, len(c.frame_images), 0)
}

// The frame's glyph table: a kept shape's draws at one phase (to 1/1024 px)
// are covered once and copied, landing within a level of the shader's
// exact coverage (no fast paths: neither table nor solid fill). A caller
// placing glyphs on a quarter-pixel grid gets one entry per phase although
// the shape's origin, folded into each transform, leaves noise in its last
// bits.
@(test)
test_sw_glyph_table :: proc(t: ^testing.T) {
	W, H :: 160, 96
	// Returns the table's entries; `exact` draws through the shader.
	render :: proc(offsets: []Vec2, exact: bool, out: []u8) -> int {
		s: Sw
		sw_open(&s, W, H)
		defer sw_close(&s)
		s.backend.no_fast_paths = exact
		c := &s.canvas
		p: Path
		path_init(&p)
		defer path_destroy(&p)
		path_move_to(&p, 0, 0)
		path_quad_to(&p, 9, -3, 11, 7)
		path_line_to(&p, 6, 13.5)
		path_quad_to(&p, 1, 9, 3.5, 5)
		path_close(&p)
		path_rect(&p, 2.2, 1.3, 1.1, 9.7)
		shape, _ := shape_from_path(&p)
		defer shape_destroy(&shape)
		clear_rect(c, 0, 0, W, H, rgb(250, 248, 240))
		for o in offsets {
			save(c)
			translate(c, o.x, o.y)
			fill_shape(c, &shape, paint_color(rgba(20, 30, 60, 230)))
			restore(c)
		}
		renderer_flush(&s.renderer, c)
		copy(out, s.backend.pixels)
		return len(s.backend.glyph_rects)
	}
	worst :: proc(a, b: []u8) -> int {
		w := 0
		for i in 0 ..< len(a) {
			w = max(w, abs(int(a[i]) - int(b[i])))
		}
		return w
	}
	quarters, anywhere: [dynamic]Vec2
	defer delete(quarters)
	defer delete(anywhere)
	for k in 0 ..< 60 {
		q := Vec2{f32(k % 10) * 15.25 + 2, f32(k / 10) * 15.5 + 1.75}
		append(&quarters, q)
		append(&anywhere, q + {f32(k % 7) * 0.061, f32(k % 5) * 0.047})
	}
	a := make([]u8, W * H * 4)
	defer delete(a)
	b := make([]u8, W * H * 4)
	defer delete(b)
	for offs in ([2][]Vec2{quarters[:], anywhere[:]}) {
		render(offs, false, a)
		render(offs, true, b)
		testing.expectf(t, worst(a, b) <= 1, "drawn from the table, %d levels off exact coverage", worst(a, b))
	}
	// Quarter-pixel origins: 4 phases in x, 2 in y.
	entries := render(quarters[:], false, a)
	testing.expectf(t, entries >= 1 && entries <= 8, "60 draws at 8 phases made %d entries", entries)
}

// The software backend lends transient images their bytes by lifetime:
// layers drawn one after another, each of its own size, share the block,
// which holds what is live at once rather than every layer the frame made.
@(test)
test_sw_transient_by_lifetime :: proc(t: ^testing.T) {
	W, H :: 256, 256
	s: Sw
	sw_open(&s, W, H)
	defer sw_close(&s)
	c := &s.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	clear_rect(c, 0, 0, W, H, rgb(255, 255, 255))
	for k in 0 ..< 24 {
		layer_push(c, {opacity = 0.5, blur = 1.5})
		path_reset(&p)
		path_rect(&p, f32(k * 9), f32(k * 7), 20 + f32(k) * 7, 16 + f32(k) * 5)
		fill_path(c, &p, paint_color(rgb(200, 90, 30)))
		layer_pop(c)
	}
	frame: Frame
	defer frame_destroy(&frame)
	canvas_take(c, &frame)
	apart, largest := 0, 0
	for desc in frame.frame_images {
		if desc.kind == .Target {
			n := int(desc.info.width * desc.info.height * bytes_per_pixel(desc.info.format))
			apart += n
			largest = max(largest, n)
		}
	}
	renderer_render(&s.renderer, &frame)
	testing.expect(t, apart > 0)
	testing.expectf(t, len(s.backend.transient) < apart / 4, "the block holds %d bytes of %d apart", len(s.backend.transient), apart)
	testing.expectf(t, len(s.backend.transient) >= largest, "the block (%d) is smaller than its largest image (%d)", len(s.backend.transient), largest)
}

// pattern_tile_plan trims large repeating periods down to a narrow painted reach.
@(test)
test_pattern_tile_plan_trims_reach :: proc(t: ^testing.T) {
	plan := pattern_tile_plan(TRANSFORM_IDENTITY, 1, {500, 500}, {0, 0}, {500, 500}, {490.25, 490.25, 510.25, 510.25}, true)
	testing.expect(t, !plan.repeat.x && !plan.repeat.y, "expected repeating axes trimmed to false")
	testing.expectf(t, plan.size.x < 100 && plan.size.y < 100, "expected trimmed tile << 1500, got %v", plan.size)
	testing.expect_value(t, plan.first, [2]i32{0, 0})
	testing.expect_value(t, plan.last, [2]i32{1, 1})
}

// Canvas pattern_begin / pattern_next / pattern_end handles fractional periods,
// rotated patterns, non-zero cell origins, sparse steps, and overlapping cells.
@(test)
test_pattern_canvas_fractional_and_rotated :: proc(t: ^testing.T) {
	W, H :: 64, 64
	s, s_ref: Sw
	sw_open(&s, W, H)
	defer sw_close(&s)
	sw_open(&s_ref, W, H)
	defer sw_close(&s_ref)
	c, cr := &s.canvas, &s_ref.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)

	// Fractional period filled solid green across a whole rect: must match solid green without seams.
	clear_rect(c, 0, 0, W, H, TRANSPARENT)
	if pat, ok := pattern_begin(c, TRANSFORM_IDENTITY, {7.25, 9.75}, {0, 0, 7.25, 9.75}, {4, 4, 56, 56}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 0, 0, 7.25, 9.75)
			fill_path(c, &p, paint_color({0, 1, 0, 1}))
		}
		tp := pattern_end(&pat)
		path_reset(&p)
		path_rect(&p, 4, 4, 56, 56)
		fill_path(c, &p, tp)
	}
	clear_rect(cr, 0, 0, W, H, TRANSPARENT)
	path_reset(&p)
	path_rect(&p, 4, 4, 56, 56)
	fill_path(cr, &p, paint_color({0, 1, 0, 1}))
	renderer_flush(&s.renderer, c)
	renderer_flush(&s_ref.renderer, cr)
	for i in 0 ..< len(s.backend.pixels) {
		testing.expectf(t, s.backend.pixels[i] == s_ref.backend.pixels[i], "fractional solid mismatch at byte %d: got %d want %d", i, s.backend.pixels[i], s_ref.backend.pixels[i])
	}

	// Rotated single-copy cell with non-zero clip origin and overlapping multi-copy cell render without error.
	clear_rect(c, 0, 0, W, H, TRANSPARENT)
	rot := transform_rotation(0.35)
	if pat, ok := pattern_begin(c, rot, {40, 40}, {2, 3, 40, 40}, {8, 8, 30, 30}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 2, 3, 20, 20)
			fill_path(c, &p, paint_color({1, 0, 0, 1}))
		}
		tp := pattern_end(&pat)
		path_reset(&p)
		path_rect(&p, 8, 8, 30, 30)
		fill_path(c, &p, tp)
	}
	if pat, ok := pattern_begin(c, TRANSFORM_IDENTITY, {6, 6}, {0, 0, 10, 10}, {40, 40, 16, 16}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 0, 0, 10, 10)
			fill_path(c, &p, paint_color({0, 0, 1, 0.5}))
		}
		tp := pattern_end(&pat)
		path_reset(&p)
		path_rect(&p, 40, 40, 16, 16)
		fill_path(c, &p, tp)
	}
	if pat, ok := pattern_begin(c, TRANSFORM_IDENTITY, {12, 12}, {0, 0, 6, 6}, {40, 8, 16, 16}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 0, 0, 6, 6)
			fill_path(c, &p, paint_color({1, 1, 0, 1}))
		}
		tp := pattern_end(&pat)
		path_reset(&p)
		path_rect(&p, 40, 8, 16, 16)
		fill_path(c, &p, tp)
	}
	renderer_flush(&s.renderer, c)
	testing.expect_value(t, px(&s, 12, 16), [4]u8{255, 0, 0, 255})
	testing.expect(t, px(&s, 48, 48).b > 128, "overlapping cell pixel empty")
	testing.expect_value(t, px(&s, 50, 14), [4]u8{255, 255, 0, 255})
	testing.expect_value(t, px(&s, 44, 14), [4]u8{0, 0, 0, 0})
}

// Large repeating supersampled pattern tiles pre-filter into a single
// bilinear fill (Fill_Image) on both Canvas and Scene, matching direct
// tiled drawing in flat interiors and keeping edges within 1/3-px tolerance.
@(test)
test_pattern_prefilter_repeating :: proc(t: ^testing.T) {
	W, H :: 192, 192
	cell := Vec2{10.33, 10.33}
	fill_rect := Rect{8, 8, 176, 176}
	frame_has_shader :: proc(f: ^Frame, st: Shader_Type) -> (has_pf: bool, has_st: bool) {
		for flt in f.filters {
			if _, ok := flt.(Pattern_Prefilter); ok {
				has_pf = true
				break
			}
		}
		for row in f.paints {
			if Shader_Type(int(row[1].z) & 31) == st {
				has_st = true
				break
			}
		}
		return
	}

	for rot_idx in 0 ..< 2 {
		rot := TRANSFORM_IDENTITY if rot_idx == 0 else transform_rotation(0.52)

		// Canvas path.
		sw_c: Sw
		sw_open(&sw_c, W, H)
		c := &sw_c.canvas
		clear_rect(c, 0, 0, W, H, WHITE)
		p: Path
		path_init(&p)
		if pat, ok := pattern_begin(c, rot, cell, {0, 0, cell.x, cell.y}, fill_rect); ok {
			for pattern_next(&pat) {
				path_reset(&p)
				path_rect(&p, 0, 0, cell.x * 0.5, cell.y * 0.5)
				fill_path(c, &p, paint_color({51.0 / 255, 178.0 / 255, 77.0 / 255, 1}))
				path_reset(&p)
				path_rect(&p, cell.x * 0.5, cell.y * 0.5, cell.x * 0.5, cell.y * 0.5)
				fill_path(c, &p, paint_color({26.0 / 255, 77.0 / 255, 204.0 / 255, 1}))
			}
			tp := pattern_end(&pat)
			path_reset(&p)
			path_rect(&p, fill_rect.x, fill_rect.y, fill_rect.w, fill_rect.h)
			fill_path(c, &p, tp)
		}
		fc: Frame
		canvas_take(c, &fc)
		has_pf_c, has_img_c := frame_has_shader(&fc, .Fill_Image)
		testing.expectf(t, has_pf_c && has_img_c, "rot=%d Canvas expected Pattern_Prefilter + Fill_Image (pf=%v img=%v)", rot_idx, has_pf_c, has_img_c)
		renderer_render(&sw_c.renderer, &fc)
		frame_destroy(&fc)

		// Scene path with matching geometry.
		sw_s: Sw
		sw_open(&sw_s, W, H)
		cs := &sw_s.canvas
		sc: Scene
		scene_init(&sc)
		c_path := scene_add_path(&sc, {.Move, .Line, .Line, .Line, .Close}, {{0, 0}, {cell.x * 0.5, 0}, {cell.x * 0.5, cell.y * 0.5}, {0, cell.y * 0.5}})
		c_path2 := scene_add_path(&sc, {.Move, .Line, .Line, .Line, .Close}, {{cell.x * 0.5, cell.y * 0.5}, {cell.x, cell.y * 0.5}, {cell.x, cell.y}, {cell.x * 0.5, cell.y}})
		id_t := scene_add_transform(&sc, TRANSFORM_IDENTITY)
		p1 := scene_add_paint(&sc, Scene_Solid{{51.0 / 255, 178.0 / 255, 77.0 / 255, 1}})
		p2 := scene_add_paint(&sc, Scene_Solid{{26.0 / 255, 77.0 / 255, 204.0 / 255, 1}})
		cell_draws := scene_add_draws(&sc, {
			Scene_Fill{path = c_path, transform = id_t, look = scene_look(p1)},
			Scene_Fill{path = c_path2, transform = id_t, look = scene_look(p2)},
		})
		pat_id := Pattern_Id(len(sc.patterns) + 1)
		append(&sc.patterns, Pattern_Cell{draws = cell_draws, transform = scene_add_transform(&sc, rot), step = cell, clip = {0, 0, cell.x, cell.y}})
		scene_draw(&sc, Scene_Clear{{0, 0, W, H}, {1, 1, 1, 1}})
		r_path := scene_add_path(&sc, {.Move, .Line, .Line, .Line, .Close}, {{fill_rect.x, fill_rect.y}, {fill_rect.x + fill_rect.w, fill_rect.y}, {fill_rect.x + fill_rect.w, fill_rect.y + fill_rect.h}, {fill_rect.x, fill_rect.y + fill_rect.h}})
		pp := scene_add_paint(&sc, Scene_Pattern_Paint{pattern = pat_id})
		scene_draw(&sc, Scene_Fill{path = r_path, transform = id_t, look = scene_look(pp)})
		prob := draw_scene(cs, &sc)
		testing.expect_value(t, prob.error, Scene_Error.None)
		fs: Frame
		canvas_take(cs, &fs)
		has_pf_s, has_img_s := frame_has_shader(&fs, .Fill_Image)
		testing.expectf(t, has_pf_s && has_img_s, "rot=%d Scene expected Pattern_Prefilter + Fill_Image (pf=%v img=%v)", rot_idx, has_pf_s, has_img_s)
		renderer_render(&sw_s.renderer, &fs)
		frame_destroy(&fs)

		// Canvas and Scene pre-filtered renders match each other everywhere.
		for i in 0 ..< len(sw_c.backend.pixels) {
			d := abs(int(sw_c.backend.pixels[i]) - int(sw_s.backend.pixels[i]))
			testing.expectf(t, d <= 1, "rot=%d Canvas vs Scene mismatch at byte %d: %d vs %d", rot_idx, i, sw_c.backend.pixels[i], sw_s.backend.pixels[i])
		}
		if rot_idx == 0 {
			// Flat tile sub-quadrant interiors away from cell transitions match exact fill colors.
			testing.expect_value(t, px(&sw_c, 12, 12), [4]u8{51, 178, 77, 255})
			testing.expect_value(t, px(&sw_c, 17, 17), [4]u8{26, 77, 204, 255})
		}

		scene_destroy(&sc)
		path_destroy(&p)
		sw_close(&sw_s)
		sw_close(&sw_c)
	}
}

// Small painted areas (< 3x tile texels) skip pre-filtering; multiple
// transforms sharing one tile pre-filter once per distinct transform; and
// large patterns inside filtered layers hoist and apply pre-filtering cleanly.
@(test)
test_pattern_prefilter_gate :: proc(t: ^testing.T) {
	count_pf_and_pat :: proc(f: ^Frame) -> (pf_count, pat_count, img_count: int) {
		for flt in f.filters {
			if _, ok := flt.(Pattern_Prefilter); ok {
				pf_count += 1
			}
		}
		for row in f.paints {
			switch Shader_Type(int(row[1].z) & 31) {
			case .Fill_Image_Pattern:
				pat_count += 1
			case .Fill_Image:
				img_count += 1
			case .Fill_Gradient, .Fill_Image_Luminance, .Fill_Image_Gradient, .Filter_Image, .Fill_Color, .Fill_Gradient_Conic, .Fill_Image_Gradient_Conic, .Filter_Color_Matrix, .Filter_Blend, .Filter_Composite, .Filter_Color_Space, .Filter_Component_Transfer, .Filter_Morphology, .Filter_Lighting, .Filter_Tile, .Filter_Displacement, .Filter_Convolve, .Filter_Turbulence, .Filter_Bloom_Bright, .Filter_Bloom_Add, .Fill_Image_Bounded, .Filter_Pattern_Prefilter:
			}
		}
		return
	}

	// 1. Small fill (40x40 = 1,600 px < 3 * 5,776 texels) skips pre-filtering and keeps Fill_Image_Pattern.
	sw: Sw
	sw_open(&sw, 128, 128)
	defer sw_close(&sw)
	c := &sw.canvas
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	if pat, ok := pattern_begin(c, TRANSFORM_IDENTITY, {25.33, 25.33}, {0, 0, 25.33, 25.33}, {8, 8, 40, 40}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 0, 0, 12, 12)
			fill_path(c, &p, paint_color({1, 0, 0, 1}))
		}
		tp := pattern_end(&pat)
		path_reset(&p)
		path_rect(&p, 8, 8, 40, 40)
		fill_path(c, &p, tp)
	}
	f1: Frame
	canvas_take(c, &f1)
	pf1, pat1, _ := count_pf_and_pat(&f1)
	testing.expectf(t, pf1 == 0 && pat1 > 0, "small area expected 0 prefilters and Fill_Image_Pattern (pf=%d pat=%d)", pf1, pat1)
	renderer_render(&sw.renderer, &f1)
	frame_destroy(&f1)

	// 2. Same tile painted under two distinct transforms (2 draws at 0 deg, 2 draws at 30 deg)
	// emits exactly 2 Pattern_Prefilter passes (one cached per distinct transform).
	set_size(c, 256, 256)
	if pat, ok := pattern_begin(c, TRANSFORM_IDENTITY, {10.33, 10.33}, {0, 0, 10.33, 10.33}, {0, 0, 256, 256}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 0, 0, 5, 5)
			fill_path(c, &p, paint_color({0.2, 0.7, 0.3, 1}))
		}
		tp := pattern_end(&pat)
		for i in 0 ..< 2 {
			path_reset(&p)
			path_rect(&p, f32(i * 64), 0, 60, 60)
			fill_path(c, &p, tp)
		}
		save(c)
		set_transform(c, transform_rotation(0.52))
		for i in 0 ..< 2 {
			path_reset(&p)
			path_rect(&p, f32(60 + i * 64), 60, 60, 60)
			fill_path(c, &p, tp)
		}
		restore(c)
	}
	f2: Frame
	canvas_take(c, &f2)
	pf2, pat2, img2 := count_pf_and_pat(&f2)
	testing.expectf(t, pf2 == 2 && pat2 == 0 && img2 == 4, "two transforms x2 expected 2 prefilters + 4 Fill_Image rows (pf=%d pat=%d img=%d)", pf2, pat2, img2)
	renderer_render(&sw.renderer, &f2)
	frame_destroy(&f2)

	// 3. Large repeating pattern inside a filtered layer pre-filters and composites cleanly.
	set_size(c, 256, 256)
	clear_rect(c, 0, 0, 256, 256, WHITE)
	prims := [1]Filter_Primitive{{op = .Color_Matrix, color_matrix = COLOR_MATRIX_IDENTITY.m}}
	fl := Filter{primitives = prims[:], region = {units = .None}}
	layer_push(c, {filter = &fl})
	if pat, ok := pattern_begin(c, TRANSFORM_IDENTITY, {10.33, 10.33}, {0, 0, 10.33, 10.33}, {0, 0, 200, 200}); ok {
		for pattern_next(&pat) {
			path_reset(&p)
			path_rect(&p, 0, 0, 5, 5)
			fill_path(c, &p, paint_color({0, 1, 0, 1}))
		}
		tp := pattern_end(&pat)
		path_reset(&p)
		path_rect(&p, 0, 0, 200, 200)
		fill_path(c, &p, tp)
	}
	layer_pop(c)
	f3: Frame
	canvas_take(c, &f3)
	pf3, _, img3 := count_pf_and_pat(&f3)
	testing.expectf(t, pf3 == 1 && img3 > 0, "filtered layer expected 1 Pattern_Prefilter + Fill_Image (pf=%d img=%d)", pf3, img3)
	renderer_render(&sw.renderer, &f3)
	frame_destroy(&f3)
	testing.expect_value(t, px(&sw, 12, 12), [4]u8{0, 255, 0, 255})
}

// Multi-stop gradients copy their stops during fill_path / stroke_path; mutating
// or overwriting the stack-local stops slice before renderer_flush never affects
// the rendered output.
@(test)
test_gradient_stops_not_retained :: proc(t: ^testing.T) {
	W, H :: 64, 64
	render_case :: proc(kind: int, overwrite: bool) -> [W * H * 4]u8 {
		sw: Sw
		sw_open(&sw, W, H)
		defer sw_close(&sw)
		c := &sw.canvas
		p: Path
		path_init(&p)
		defer path_destroy(&p)
		path_rect(&p, 0, 0, W, H)
		stops := [?]Gradient_Stop{
			{0, rgb(255, 20, 20)},
			{0.5, rgb(20, 220, 40)},
			{1, rgb(20, 60, 255)},
		}
		paint: Paint
		switch kind {
		case 0:
			paint = paint_linear_gradient_stops(0, 0, W, 0, stops[:])
		case 1:
			paint = paint_radial_gradient_stops(W * 0.5, H * 0.5, 2, W * 0.5, stops[:])
		case:
			paint = paint_conic_gradient_stops(W * 0.5, H * 0.5, stops[:])
		}
		clear_rect(c, 0, 0, W, H, BLACK)
		fill_path(c, &p, paint)
		if overwrite {
			for &s in stops {
				s = {0, BLACK}
			}
		}
		renderer_flush(&sw.renderer, c)
		out: [W * H * 4]u8
		copy(out[:], sw.backend.pixels[:len(out)])
		return out
	}
	for kind in 0 ..< 3 {
		ref := render_case(kind, false)
		mutated := render_case(kind, true)
		testing.expect(t, ref == mutated, "overwriting stack stops after fill_path changed rendered output")
		// Verify the gradient actually rendered distinct colors (not all black).
		has_color := false
		for i := 0; i < len(ref); i += 4 {
			if ref[i] > 100 || ref[i + 1] > 100 || ref[i + 2] > 100 {
				has_color = true
				break
			}
		}
		testing.expectf(t, has_color, "gradient kind=%d rendered blank", kind)
	}
}

// Rendering inside a stopped work.Job skips remaining stages without leaking,
// releases per-frame state, and leaves the backend clean for the next frame.
@(test)
test_sw_stopped_render :: proc(t: ^testing.T) {
	W, H :: 128, 128
	pool: work.Pool
	testing.expect(t, work.pool_init(&pool, 2))
	defer work.pool_destroy(&pool)

	sw: Sw
	sw_open(&sw, W, H)
	sw.backend.pool = &pool
	defer sw_close(&sw)

	fonts: Font_Collection
	font_collection_init(&fonts)
	defer font_collection_destroy(&fonts)
	testing.expect(t, font_collection_add(&fonts, #load("demo/media/JetBrainsMono-Regular.ttf")) > 0)

	ext_probe :: proc(user: rawptr, encoder: rawptr, images: ^Image_Store) {
		flag := (^int)(user)
		flag^ += 1
	}
	stop_on_ext :: proc(user: rawptr, encoder: rawptr, images: ^Image_Store) {
		S :: struct {
			stop:  ^bool,
			calls: int,
		}
		s := (^S)(user)
		s.calls += 1
		sync.atomic_store_explicit(s.stop, true, .Relaxed)
	}
	prog_probe :: proc(user: rawptr, uniforms: []u8, width, height: int, pixels: []u8, stride: int, format: Pixel_Format, sampler: Program_Sampler) {
		count := (^int)(user)
		count^ += 1
	}

	build_rich_frame :: proc(c: ^Canvas, fonts: ^Font_Collection, out: ^Frame) {
		set_size(c, W, H)
		canvas_motion_blur(c, true)
		clear_rect(c, 0, 0, W, H, WHITE)
		prims := [1]Filter_Primitive{{op = .Gaussian_Blur, std = {3, 3}}}
		fl := Filter{primitives = prims[:], region = {units = .None}}
		layer_push(c, {filter = &fl, opacity = 0.85})
		p: Path
		path_init(&p)
		defer path_destroy(&p)
		path_rounded_rect(&p, 16, 16, 80, 64, 10)
		set_motion(c, transform_translation(6, -4))
		fill_path(c, &p, paint_color(rgb(40, 120, 220)))
		set_motion(c, TRANSFORM_IDENTITY)
		layout: Text_Layout
		defer text_layout_destroy(&layout)
		pieces := [1]Text_Piece{{text = "Stop", style = {family = "JetBrains Mono", size = 24}}}
		text_layout(fonts, pieces[:], {x = 24, y = 96}, &layout)
		scratch: Path
		defer path_destroy(&scratch)
		for run in layout.runs {
			fill_glyph_outlines(c, text_layout_font(&layout, run), layout.glyphs[run.first:][:run.count], run.em, paint_color(rgb(220, 50, 50)), &scratch)
		}
		layer_pop(c)
		canvas_take(c, out)
	}

	prog_calls := 0
	prog_id, prog_err := create_program(&sw.canvas, {cpu = prog_probe, cpu_user = &prog_calls})
	testing.expect_value(t, prog_err, Error.None)
	prog_img, img_err := renderer_create_target(&sw.renderer, 16, 16, .RGBA8, {.Premultiplied})
	testing.expect_value(t, img_err, Error.None)
	defer image_destroy(&sw.renderer, prog_img)

	Render_Job :: struct {
		r:       ^Renderer,
		f:       ^Frame,
		stopped: bool,
	}
	render_proc :: proc(data: rawptr) {
		rj := (^Render_Job)(data)
		renderer_render(rj.r, rj.f)
		rj.stopped = work.stopped()
	}

	// 1. Pre-stopped job: skips all rendering work and releases frame bookkeeping.
	f1: Frame
	defer frame_destroy(&f1)
	ext_pre := 0
	clear_rect(&sw.canvas, 0, 0, W, H, WHITE)
	run_program(&sw.canvas, prog_id, prog_img, nil)
	run_external(&sw.canvas, ext_probe, &ext_pre)
	p: Path
	path_init(&p)
	defer path_destroy(&p)
	path_rect(&p, 0, 0, W, H)
	fill_path(&sw.canvas, &p, paint_color(rgb(10, 200, 30)))
	canvas_take(&sw.canvas, &f1)
	renderer_apply(&sw.renderer, &f1)

	stop1 := true
	rj1 := Render_Job{r = &sw.renderer, f = &f1}
	j1 := work.Job{procedure = render_proc, data = &rj1, stop = &stop1}
	work.spawn(&pool, &j1, .High)
	work.join(&j1)
	testing.expect(t, rj1.stopped)
	testing.expect_value(t, ext_pre, 0)
	testing.expect_value(t, prog_calls, 0)
	testing.expect(t, sw.renderer.images.frame == nil)

	// 2. Stopped mid-render: first external sets stop, later stages are skipped.
	Stop_State :: struct {
		stop:  ^bool,
		calls: int,
	}
	stop2 := false
	ss := Stop_State{stop = &stop2}
	ext_after := 0
	f2: Frame
	defer frame_destroy(&f2)
	set_size(&sw.canvas, W, H)
	canvas_motion_blur(&sw.canvas, true)
	clear_rect(&sw.canvas, 0, 0, W, H, WHITE)
	run_external(&sw.canvas, stop_on_ext, &ss)
	fill_path(&sw.canvas, &p, paint_color(rgb(200, 30, 40)))
	run_program(&sw.canvas, prog_id, prog_img, nil)
	run_external(&sw.canvas, ext_probe, &ext_after)
	canvas_take(&sw.canvas, &f2)
	renderer_apply(&sw.renderer, &f2)

	rj2 := Render_Job{r = &sw.renderer, f = &f2}
	j2 := work.Job{procedure = render_proc, data = &rj2, stop = &stop2}
	work.spawn(&pool, &j2, .High)
	work.join(&j2)
	testing.expect(t, rj2.stopped)
	testing.expect_value(t, ss.calls, 1)
	testing.expect_value(t, prog_calls, 0)
	testing.expect_value(t, ext_after, 0)
	testing.expect(t, sw.renderer.images.frame == nil)

	// 3. Next unstopped render on the reused backend matches a fresh backend byte-for-byte.
	f3: Frame
	defer frame_destroy(&f3)
	build_rich_frame(&sw.canvas, &fonts, &f3)
	renderer_render(&sw.renderer, &f3)

	fresh_pool: work.Pool
	testing.expect(t, work.pool_init(&fresh_pool, 2))
	defer work.pool_destroy(&fresh_pool)
	fresh: Sw
	sw_open(&fresh, W, H)
	fresh.backend.pool = &fresh_pool
	defer sw_close(&fresh)
	ff: Frame
	defer frame_destroy(&ff)
	build_rich_frame(&fresh.canvas, &fonts, &ff)
	renderer_render(&fresh.renderer, &ff)

	testing.expect(t, slice.equal(sw.backend.pixels, fresh.backend.pixels), "next unstopped render pixels differ from fresh backend")
	v1, n1 := software_backend_velocity(&sw.backend)
	v2, n2 := software_backend_velocity(&fresh.backend)
	testing.expect(t, slice.equal(v1, v2), "next unstopped render velocity differs from fresh backend")
	testing.expect(t, slice.equal(n1, n2), "next unstopped render nearness differs from fresh backend")
	testing.expect(t, len(v1) == W * H && v1[40 * W + 40] != [2]f32{}, "expected non-empty velocity output")
}
