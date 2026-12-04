package ovg

import "core:math"
import "core:slice"
import "core:testing"

// feComponentTransfer, feMorphology, feTurbulence and lighting. Expected
// values are worked out by hand from the Filter Effects spec (and resvg,
// the reference renderer, where the spec leaves rounding open).

@(private = "file")
Fx2 :: struct {
	backend: Software_Backend,
	renderer: Renderer,
	canvas:  Canvas,
	// The images its helpers made, destroyed with it.
	images:  [dynamic]Image,
}

@(private = "file")
fx2_open :: proc(s: ^Fx2) {
	software_backend_init(&s.backend)
	renderer_init(&s.renderer, software_backend(&s.backend))
	canvas_init(&s.canvas, renderer_target(&s.renderer))
	set_size(&s.canvas, 8, 8)
}

@(private = "file")
fx2_close :: proc(s: ^Fx2) {
	for img in s.images {
		image_destroy(&s.renderer, img)
	}
	delete(s.images)
	canvas_destroy(&s.canvas)
	renderer_destroy(&s.renderer)
	software_backend_destroy(&s.backend)
}

@(private = "file")
row_image :: proc(s: ^Fx2, px: [][4]u8) -> Image {
	id, _ := renderer_make_image(&s.renderer, image_source_rgba(slice.to_bytes(px), u32(len(px)), 1), {.Premultiplied})
	append(&s.images, id)
	return id
}

@(private = "file")
row_pixels :: proc(s: ^Fx2, id: Image, n: int) -> [][4]u8 {
	src, _ := renderer_image_pixels(&s.renderer, id)
	return slice.reinterpret([][4]u8, src.data)[:n]
}

@(test)
test_transfer_functions :: proc(t: ^testing.T) {
	values := []f32{0, 1, 0, 0.5, 1}
	tab := Transfer_Function{kind = .Table, first = 0, count = 2}
	disc := Transfer_Function{kind = .Discrete, first = 2, count = 3}
	lin := Transfer_Function{kind = .Linear, slope = 0.5, intercept = 0.25}
	gam := Transfer_Function{kind = .Gamma, amplitude = 2, exponent = 2, offset = 0.1}
	// Results are truncated to 8 bits (resvg).
	testing.expect_value(t, transfer_value(TRANSFER_IDENTITY, values, 0.5), 127)
	testing.expect_value(t, transfer_value(tab, values, 0.5), 127)
	testing.expect_value(t, transfer_value(tab, values, 1), 255)
	// Discrete [0, 0.5, 1]: 0.4 falls in the second step.
	testing.expect_value(t, transfer_value(disc, values, 0.4), 127)
	testing.expect_value(t, transfer_value(disc, values, 1), 255)
	testing.expect_value(t, transfer_value(lin, values, 1), 191)
	testing.expect_value(t, transfer_value(lin, values, 0), 63)
	// 2 * 0.5^2 + 0.1 = 0.6.
	testing.expect_value(t, transfer_value(gam, values, 0.5), 153)
	// Clamped.
	testing.expect_value(t, transfer_value(Transfer_Function{kind = .Linear, slope = 4}, values, 0.5), 255)
	// An empty table is the identity.
	testing.expect_value(t, transfer_value(Transfer_Function{kind = .Table}, values, 0.2), 51)

	// Through the filter: straight color in, premultiplied out.
	s: Fx2
	fx2_open(&s)
	defer fx2_close(&s)
	funcs := [4]Transfer_Function{lin, TRANSFER_IDENTITY, Transfer_Function{kind = .Linear, slope = 0, intercept = 1}, TRANSFER_IDENTITY}
	lut := component_transfer_lut(funcs, values)
	lut_id, _ := renderer_make_image(&s.renderer, image_source_rgba(lut[:], 256, 1), {.Premultiplied})
	defer image_destroy(&s.renderer, lut_id)
	// Straight (200, 100, 50) at alpha 0.5.
	src := row_image(&s, {{100, 50, 25, 128}})
	dst := row_image(&s, {{}})
	filter_image(&s.canvas, dst, Component_Transfer{lut_id}, src)
	renderer_flush(&s.renderer, &s.canvas)
	got := row_pixels(&s, dst, 1)[0]
	// R: 0.5 * 200/255 + 0.25 -> 163 straight; B -> 255; then * 128/255.
	want := [4]u8{82, 50, 128, 128}
	for k in 0 ..< 4 {
		testing.expectf(t, abs(int(got[k]) - int(want[k])) <= 1, "channel %d: got %v want %v", k, got, want)
	}
}

@(test)
test_morphology_radius :: proc(t: ^testing.T) {
	s: Fx2
	fx2_open(&s)
	defer fx2_close(&s)
	O :: [4]u8{255, 255, 255, 255}
	Z :: [4]u8{}
	dot := row_image(&s, {Z, Z, Z, O, Z, Z, Z, Z})
	dst := row_image(&s, make([][4]u8, 8, context.temp_allocator))
	filter_image(&s.canvas, dst, Morphology{{2, 0}, true, {0, 0, 8, 1}}, dot)
	renderer_flush(&s.renderer, &s.canvas)
	got := row_pixels(&s, dst, 8)
	for x in 0 ..< 8 {
		want := O if x >= 1 && x <= 5 else Z
		testing.expectf(t, got[x] == want, "dilate x=%d: %v", x, got[x])
	}
	// Erode: pixels outside the valid rectangle don't count, so the
	// edges of a full row stay; the hole spreads by the radius.
	holed := row_image(&s, {O, O, O, O, O, O, Z, O})
	filter_image(&s.canvas, dst, Morphology{{1, 0}, false, {0, 0, 8, 1}}, holed)
	renderer_flush(&s.renderer, &s.canvas)
	got = row_pixels(&s, dst, 8)
	for x in 0 ..< 8 {
		want := Z if x >= 5 else O
		testing.expectf(t, got[x] == want, "erode x=%d: %v", x, got[x])
	}
	// Radius 0 copies.
	filter_image(&s.canvas, dst, Morphology{{0, 0}, false, {0, 0, 8, 1}}, holed)
	renderer_flush(&s.renderer, &s.canvas)
	got = row_pixels(&s, dst, 8)
	testing.expect(t, got[6] == Z && got[5] == O && got[7] == O)
}

@(test)
test_turbulence_reference :: proc(t: ^testing.T) {
	l := new(Turbulence_Lattice)
	defer free(l)
	// seed 0 becomes 1; random(1) = 16807, random(16807) = 282475249.
	turbulence_init(l, 0)
	g := [2]f64{f64(16807 % 512 - 256) / 256, f64(282475249 % 512 - 256) / 256}
	n := math.sqrt(g.x * g.x + g.y * g.y)
	testing.expect(t, abs(l.gradient[0][0][0] - g.x / n) < 1e-12 && abs(l.gradient[0][0][1] - g.y / n) < 1e-12)
	// The lattice is a permutation of 0..255, repeated.
	seen: [256]bool
	for i in 0 ..< 256 {
		seen[l.selector[i]] = true
		testing.expect(t, l.selector[i] == l.selector[i + 256])
	}
	for v in seen {
		testing.expect(t, v)
	}
}

// Lighting through the filter unit on the software backend: the normal is
// the spec's Sobel kernels, its edge kernels where a neighbour is outside
// the valid rectangle, and colours round to 8 bits as resvg rounds them.
@(test)
test_lighting_normals :: proc(t: ^testing.T) {
	s: Fx2
	fx2_open(&s)
	defer fx2_close(&s)
	lit :: proc(s: ^Fx2, l: Lighting, alphas: []u8) -> [][4]u8 {
		px := make([][4]u8, len(alphas), context.temp_allocator)
		for a, i in alphas {
			px[i] = {0, 0, 0, a}
		}
		src := row_image(s, px)
		dst := row_image(s, make([][4]u8, len(alphas), context.temp_allocator))
		l := l
		l.valid = {0, 0, f32(len(alphas)), 1}
		filter_image(&s.canvas, dst, l, src)
		renderer_flush(&s.renderer, &s.canvas)
		return row_pixels(s, dst, len(alphas))
	}
	// A flat surface lit from straight above: full diffuse and specular.
	l := Lighting{light = .Distant, color = {1, 0.5, 0}, surface_scale = 1, constant = 1, specular_exponent = 1, position = {0, 0, 1}, cone_cos = -2}
	flat := []u8{0, 0, 0}
	testing.expect_value(t, lit(&s, l, flat)[1], [4]u8{255, 128, 0, 255})
	l.specular = true
	testing.expect_value(t, lit(&s, l, flat)[1], [4]u8{255, 128, 0, 255})
	// A ramp of 26/255 a pixel, lit from above: the interior kernel and
	// both edge kernels give the slope twice over, so every pixel is
	// 255 / sqrt(1 + (52/255)^2), 250.
	l.specular = false
	l.color = 1
	ramp := lit(&s, l, {0, 26, 52})
	for p, x in ramp {
		testing.expectf(t, p == {250, 250, 250, 255}, "ramp x=%d: %v", x, p)
	}
	// At 60 degrees elevation diffuse is sin(60).
	el := f32(math.PI / 3)
	l.position = {math.cos(el), 0, math.sin(el)}
	testing.expect_value(t, lit(&s, l, flat)[1].r, u8(math.floor(255 * math.sin(el) + 0.5)))
	// A spot light pointing away leaves the surface black.
	l.light = .Spot
	l.position = {0, 0, 10}
	l.points_at = {0, 0, 20}
	l.spot_exponent = 1
	testing.expect_value(t, lit(&s, l, flat)[1], [4]u8{0, 0, 0, 255})
}

@(private = "file")
render_filter_layer :: proc(prims: []Filter_Primitive, values: []f32 = nil, srgb := true, region := Filter_Region{units = .None}) -> [32 * 32 * 4]u8 {
	sw: Software_Backend
	software_backend_init(&sw)
	defer software_backend_destroy(&sw)
	r: Renderer
	renderer_init(&r, software_backend(&sw))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 32, 32)
	clear_rect(&c, 0, 0, 32, 32, TRANSPARENT)
	f := Filter {
		primitives = prims,
		srgb       = srgb,
		region     = region,
		values     = values,
	}
	if len(prims) > 0 {
		layer_push(&c, {filter = &f})
	}
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 10, 10, 12, 12)
	fill_path(&c, &p, paint_color(rgba(200, 100, 50, 220)))
	if len(prims) > 0 {
		layer_pop(&c)
	}
	renderer_flush(&r, &c)
	out: [32 * 32 * 4]u8
	copy(out[:], sw.pixels)
	return out
}

@(test)
test_filter_morphology_passthrough :: proc(t: ^testing.T) {
	want := render_filter_layer(nil)
	for radius in ([3][2]f32{{0, 0}, {-2, 3}, {4, 0}}) {
		for dilate in ([2]bool{false, true}) {
			for srgb in ([2]bool{true, false}) {
				prims := [1]Filter_Primitive{{op = .Morphology, radius = radius, dilate = dilate}}
				got := render_filter_layer(prims[:], srgb = srgb)
				testing.expectf(t, got == want, "morphology pass-through radius=%v dilate=%v srgb=%v", radius, dilate, srgb)
				f := Filter{primitives = prims[:]}
				reach, bounded := filter_reach(&f, TRANSFORM_IDENTITY)
				testing.expect_value(t, reach, Vec2{0, 0})
				testing.expect(t, bounded)
			}
		}
	}
}

@(test)
test_filter_convolve_passthrough_and_divisor :: proc(t: ^testing.T) {
	want := render_filter_layer(nil)
	vals: [49]f32
	for &v in vals {
		v = 0.1
	}
	invalid_cases := [?]Filter_Primitive {
		{op = .Convolve_Matrix, order = {0, 0}, edge = .Wrap, bias = 1},
		{op = .Convolve_Matrix, order = {3, 3}, target = {1, 1}, kernel_count = 5, edge = .Wrap, bias = 1},
		{op = .Convolve_Matrix, order = {3, 3}, target = {3, 1}, kernel_count = 9, edge = .Wrap, bias = 1},
		{op = .Convolve_Matrix, order = {7, 7}, target = {3, 3}, kernel_count = 49, edge = .Wrap, bias = 1},
	}
	for prim in invalid_cases {
		prims := [1]Filter_Primitive{prim}
		got := render_filter_layer(prims[:], vals[:], srgb = true)
		testing.expectf(t, got == want, "convolve pass-through srgb=true order=%v count=%d target=%v", prim.order, prim.kernel_count, prim.target)
		got_lin := render_filter_layer(prims[:], vals[:], srgb = false)
		testing.expectf(t, got_lin == want, "convolve pass-through srgb=false order=%v", prim.order)
		f := Filter{primitives = prims[:], values = vals[:]}
		reach, bounded := filter_reach(&f, TRANSFORM_IDENTITY)
		testing.expect_value(t, reach, Vec2{0, 0})
		testing.expect(t, bounded)
	}

	// Chained invalid convolution passes in1 through (not SourceGraphic).
	region := Filter_Region{units = .User_Space_On_Use, x = 4, y = 4, w = 16, h = 16}
	flood_only := [1]Filter_Primitive{{op = .Flood, color = rgba(40, 180, 90, 255)}}
	flood_chained := [2]Filter_Primitive {
		{op = .Flood, color = rgba(40, 180, 90, 255)},
		{op = .Convolve_Matrix, order = {0, 0}, in1 = {kind = .Previous}},
	}
	testing.expect(t, render_filter_layer(flood_chained[:], region = region) == render_filter_layer(flood_only[:], region = region))

	// divisor == 0 uses the kernel's sum, or 1 when the sum is 0.
	k_pos := [9]f32{0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1}
	c_auto := [1]Filter_Primitive{{op = .Convolve_Matrix, order = {3, 3}, target = {1, 1}, kernel_count = 9, divisor = 0}}
	c_exp := [1]Filter_Primitive{{op = .Convolve_Matrix, order = {3, 3}, target = {1, 1}, kernel_count = 9, divisor = 0.9}}
	testing.expect(t, render_filter_layer(c_auto[:], k_pos[:]) == render_filter_layer(c_exp[:], k_pos[:]))

	k_zero := [9]f32{-1, 0, 1, 0, 0, 0, 0, 0, 0}
	c_zero := [1]Filter_Primitive{{op = .Convolve_Matrix, order = {3, 3}, target = {1, 1}, kernel_count = 9, divisor = 0}}
	c_one := [1]Filter_Primitive{{op = .Convolve_Matrix, order = {3, 3}, target = {1, 1}, kernel_count = 9, divisor = 1}}
	testing.expect(t, render_filter_layer(c_zero[:], k_zero[:]) == render_filter_layer(c_one[:], k_zero[:]))

	// Cancellation near-zero sum uses divisor = 1, while small genuine
	// non-zero sums keep their exact sum instead of rounding at 1e-6.
	k_cancel := [9]f32{0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.1, -0.8}
	testing.expect(t, render_filter_layer(c_zero[:], k_cancel[:]) == render_filter_layer(c_one[:], k_cancel[:]))

	k_small := [9]f32{1e-7, 1e-7, 1e-7, 1e-7, 1e-7, 1e-7, 1e-7, 1e-7, 1e-7}
	c_small_exp := [1]Filter_Primitive{{op = .Convolve_Matrix, order = {3, 3}, target = {1, 1}, kernel_count = 9, divisor = 9e-7}}
	testing.expect(t, render_filter_layer(c_zero[:], k_small[:]) == render_filter_layer(c_small_exp[:], k_small[:]))
}
