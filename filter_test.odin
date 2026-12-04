package ovg

import "core:math"
import "core:slice"
import "core:testing"

// Expected pixels come from an independent transcription of the W3C
// Compositing and SVG Filter Effects formulas, rounded to 8 bits.

@(private = "file")
Fx :: struct {
	backend: Software_Backend,
	renderer: Renderer,
	canvas:  Canvas,
	// The images its helpers made, destroyed with it.
	images:  [dynamic]Image,
}

@(private = "file")
fx_open :: proc(s: ^Fx) {
	software_backend_init(&s.backend)
	renderer_init(&s.renderer, software_backend(&s.backend))
	canvas_init(&s.canvas, renderer_target(&s.renderer))
	set_size(&s.canvas, 4, 4)
}

@(private = "file")
fx_close :: proc(s: ^Fx) {
	for img in s.images {
		image_destroy(&s.renderer, img)
	}
	delete(s.images)
	canvas_destroy(&s.canvas)
	renderer_destroy(&s.renderer)
	software_backend_destroy(&s.backend)
}

// A 1x1 premultiplied image of `px`.
@(private = "file")
pixel_image :: proc(s: ^Fx, px: [4]u8) -> Image {
	px := px
	id, _ := renderer_make_image(&s.renderer, image_source_rgba(px[:], 1, 1), {.Premultiplied})
	append(&s.images, id)
	return id
}

@(private = "file")
pixel_of :: proc(s: ^Fx, id: Image) -> [4]u8 {
	src, _ := renderer_image_pixels(&s.renderer, id)
	p := src.data
	return {p[0], p[1], p[2], p[3]}
}

@(private = "file")
near :: proc(a, b: [4]u8) -> bool {
	for i in 0 ..< 4 {
		if abs(int(a[i]) - int(b[i])) > 1 {
			return false
		}
	}
	return true
}

@(private = "file")
run_filter :: proc(s: ^Fx, filter: Image_Filter, src: [4]u8) -> [4]u8 {
	a := pixel_image(s, src)
	dst := pixel_image(s, {})
	filter_image(&s.canvas, dst, filter, a)
	renderer_flush(&s.renderer, &s.canvas)
	return pixel_of(s, dst)
}

@(test)
test_filter_blend_modes :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	src := [4]u8{204, 102, 51, 255}
	back := [4]u8{77, 153, 230, 255}
	want := [Blend_Mode][4]u8 {
		.Normal      = {204, 102, 51, 255},
		.Multiply    = {62, 61, 46, 255},
		.Screen      = {219, 194, 235, 255},
		.Overlay     = {123, 133, 215, 255},
		.Darken      = {77, 102, 51, 255},
		.Lighten     = {204, 153, 230, 255},
		.Color_Dodge = {255, 255, 255, 255},
		.Color_Burn  = {33, 0, 130, 255},
		.Hard_Light  = {184, 122, 92, 255},
		.Soft_Light  = {115, 141, 216, 255},
		.Difference  = {127, 51, 179, 255},
		.Exclusion   = {158, 133, 189, 255},
		.Hue         = {216, 114, 63, 255},
		.Saturation  = {77, 153, 230, 255},
		.Color       = {216, 114, 63, 255},
		.Luminosity  = {65, 141, 218, 255},
	}
	for mode in Blend_Mode {
		b := pixel_image(&s, back)
		got := run_filter(&s, Blend{mode, b}, src)
		testing.expectf(t, near(got, want[mode]), "%v: got %v want %v", mode, got, want[mode])
	}
	// Translucent inputs exercise the compositing part.
	semi := [3]struct {
		mode: Blend_Mode,
		want: [4]u8,
	}{{.Normal, {130, 108, 112, 223}}, {.Multiply, {77, 93, 110, 223}}, {.Screen, {136, 143, 180, 223}}}
	for c in semi {
		b := pixel_image(&s, {57, 115, 172, 191})
		got := run_filter(&s, Blend{c.mode, b}, {102, 51, 26, 128})
		testing.expectf(t, near(got, c.want), "semi %v: got %v want %v", c.mode, got, c.want)
	}
}

@(test)
test_filter_composite :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	cases := [7]struct {
		op:   Composite_Operator,
		k:    [4]f32,
		want: [4]u8,
	} {
		{.Over, {}, {130, 108, 112, 223}},
		{.In, {}, {76, 38, 19, 96}},
		{.Out, {}, {26, 13, 7, 32}},
		{.Atop, {}, {105, 95, 105, 191}},
		{.Xor, {}, {54, 70, 92, 127}},
		{.Lighter, {}, {159, 166, 198, 255}},
		{.Arithmetic, {0.5, 0.5, 0.25, 0.1}, {102, 91, 90, 185}},
	}
	for c in cases {
		b := pixel_image(&s, {57, 115, 172, 191})
		got := run_filter(&s, Composite{c.op, c.k, b}, {102, 51, 26, 128})
		testing.expectf(t, near(got, c.want), "%v: got %v want %v", c.op, got, c.want)
	}
}

@(test)
test_filter_color_matrix :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	testing.expect_value(t, run_filter(&s, COLOR_MATRIX_IDENTITY, {10, 20, 30, 40}), [4]u8{10, 20, 30, 40})
	got := run_filter(&s, color_matrix_saturate(0), {255, 0, 0, 255})
	testing.expectf(t, near(got, {54, 54, 54, 255}), "saturate red %v", got)
	got = run_filter(&s, color_matrix_saturate(0), {128, 0, 0, 128})
	testing.expectf(t, near(got, {27, 27, 27, 128}), "saturate translucent red %v", got)
	got = run_filter(&s, color_matrix_hue_rotate(180), {255, 0, 0, 255})
	testing.expectf(t, near(got, {0, 109, 109, 255}), "hue 180 %v", got)
	got = run_filter(&s, color_matrix_luminance_to_alpha(), {255, 255, 255, 255})
	testing.expectf(t, near(got, {0, 0, 0, 255}), "l2a white %v", got)
	got = run_filter(&s, color_matrix_luminance_to_alpha(), {0, 255, 0, 255})
	testing.expectf(t, near(got, {0, 0, 0, 182}), "l2a green %v", got)
	// The fifth column is an offset in 0..1 units.
	m := COLOR_MATRIX_IDENTITY
	m.m[4] = 0.5
	got = run_filter(&s, m, {0, 0, 0, 255})
	testing.expectf(t, near(got, {128, 0, 0, 255}), "offset %v", got)
}

@(test)
test_filter_color_space :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	got := run_filter(&s, Color_Space_Convert{true}, {128, 128, 128, 255})
	testing.expectf(t, near(got, {55, 55, 55, 255}), "to linear %v", got)
	got = run_filter(&s, Color_Space_Convert{false}, {55, 55, 55, 255})
	testing.expectf(t, near(got, {128, 128, 128, 255}), "to sRGB %v", got)
	// Premultiplied input converts its straight color.
	got = run_filter(&s, Color_Space_Convert{true}, {64, 64, 64, 128})
	testing.expectf(t, near(got, {28, 28, 28, 128}), "translucent %v", got)
}

@(test)
test_filter_aliasing :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	a := pixel_image(&s, {204, 102, 51, 255})
	b := pixel_image(&s, {77, 153, 230, 255})
	// Blend in place onto the backdrop.
	filter_image(&s.canvas, b, Blend{.Multiply, b}, a)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect(t, near(pixel_of(&s, b), {62, 61, 46, 255}))
}

@(test)
test_filter_blur :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	W :: 16
	px: [W * W * 4]u8
	at :: proc(x, y: int) -> int {return (y * W + x) * 4}
	for k in 0 ..< 4 {px[at(8, 8) + k] = 255}
	src, _ := renderer_make_image(&s.renderer, image_source_rgba(px[:], W, W), {.Premultiplied})
	defer image_destroy(&s.renderer, src)
	read :: proc(s: ^Fx, id: Image, x, y: int) -> u8 {
		src, _ := renderer_image_pixels(&s.renderer, id)
		return src.data[at(x, y) + 3]
	}

	// Sigma 0 copies.
	dst, _ := renderer_create_target(&s.renderer, W, W, .RGBA8, {.Premultiplied})
	defer image_destroy(&s.renderer, dst)
	filter_image(&s.canvas, dst, Gaussian_Blur{0}, src)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, read(&s, dst, 8, 8), 255)
	testing.expect_value(t, read(&s, dst, 9, 8), 0)

	// Horizontal only: the row spreads, the column doesn't.
	filter_image(&s.canvas, dst, Blur_XY{2, 0, .Transparent}, src)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect(t, read(&s, dst, 10, 8) > 0)
	testing.expect_value(t, read(&s, dst, 8, 10), 0)
	testing.expect_value(t, read(&s, dst, 6, 8), read(&s, dst, 10, 8))

	// Isotropic: symmetric, and the weights sum to one (the dot keeps its
	// energy within rounding).
	filter_image(&s.canvas, dst, Gaussian_Blur{1.5}, src)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, read(&s, dst, 8, 6), read(&s, dst, 6, 8))
	total := 0
	for y in 0 ..< W {
		for x in 0 ..< W {
			total += int(read(&s, dst, x, y))
		}
	}
	testing.expectf(t, abs(total - 255) < 30, "blurred dot keeps its energy: %d", total)

	// Edges: a full-alpha image blurred stays opaque with clamped edges and
	// loses alpha at the border with transparent ones.
	full: [W * W * 4]u8 = 255
	solid, _ := renderer_make_image(&s.renderer, image_source_rgba(full[:], W, W), {.Premultiplied})
	defer image_destroy(&s.renderer, solid)
	filter_image(&s.canvas, dst, Blur_XY{2, 2, .Clamp}, solid)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, read(&s, dst, 0, 0), 255)
	filter_image(&s.canvas, dst, Gaussian_Blur{2}, solid)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect(t, read(&s, dst, 0, 0) < 200)
	testing.expect_value(t, read(&s, dst, 8, 8), 255)
}

@(test)
test_gradient_spread :: proc(t: ^testing.T) {
	s: Fx
	software_backend_init(&s.backend)
	renderer_init(&s.renderer, software_backend(&s.backend))
	canvas_init(&s.canvas, renderer_target(&s.renderer))
	defer fx_close(&s)
	set_size(&s.canvas, 40, 1)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 40, 1)
	red_at :: proc(s: ^Fx, x: int) -> u8 {return s.backend.pixels[x * 4]}
	for spread in Gradient_Spread {
		// Black to red over x = 0..10; beyond it the spread decides.
		paint := paint_linear_gradient(0, 0, 10, 0, BLACK, rgb(255, 0, 0))
		paint.spread = spread
		paint.anti_alias = false
		fill_path(&s.canvas, &p, paint)
		renderer_flush(&s.renderer, &s.canvas)
		x := 15 // t = 1.55
		switch spread {
		case .Pad:
			testing.expect_value(t, red_at(&s, x), 255)
		case .Reflect:
			testing.expectf(t, abs(int(red_at(&s, x)) - 115) <= 2, "reflect %d", red_at(&s, x))
		case .Repeat:
			testing.expectf(t, abs(int(red_at(&s, x)) - 140) <= 2, "repeat %d", red_at(&s, x))
		}
		// Multi-stop gradients use the ramp texture with the same spread.
		stops := []Gradient_Stop{{0, BLACK}, {0.5, rgb(255, 0, 0)}, {1, BLACK}}
		multi := paint_linear_gradient_stops(0, 0, 10, 0, stops)
		multi.spread = spread
		multi.anti_alias = false
		fill_path(&s.canvas, &p, multi)
		renderer_flush(&s.renderer, &s.canvas)
		x = 17 // t = 1.75
		switch spread {
		case .Pad:
			testing.expectf(t, red_at(&s, x) <= 2, "multi pad %d", red_at(&s, x))
		case .Reflect:
			// t reflects to 0.25: halfway up to red.
			testing.expectf(t, abs(int(red_at(&s, x)) - 127) <= 4, "multi reflect %d", red_at(&s, x))
		case .Repeat:
			testing.expectf(t, abs(int(red_at(&s, x)) - 127) <= 4, "multi repeat %d", red_at(&s, x))
		}
	}
}

@(test)
test_paint_transform :: proc(t: ^testing.T) {
	s: Fx
	software_backend_init(&s.backend)
	renderer_init(&s.renderer, software_backend(&s.backend))
	canvas_init(&s.canvas, renderer_target(&s.renderer))
	defer fx_close(&s)
	set_size(&s.canvas, 40, 1)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 40, 1)
	// A 0..1 gradient stretched to 0..20 by its transform (objectBoundingBox
	// style).
	paint := paint_linear_gradient(0, 0, 1, 0, BLACK, rgb(255, 0, 0))
	paint.transform = transform_scaling(20, 1)
	paint.anti_alias = false
	fill_path(&s.canvas, &p, paint)
	renderer_flush(&s.renderer, &s.canvas)
	r := s.backend.pixels[10 * 4]
	testing.expectf(t, abs(int(r) - 134) <= 3, "midway %d", r)
	testing.expect_value(t, s.backend.pixels[30 * 4], 255)

	// Image paints: the transform moves the image in paint space.
	img_px := [?]u8{255, 0, 0, 255, 0, 0, 255, 255}
	img, _ := renderer_make_image(&s.renderer, image_source_rgba(img_px[:], 2, 1))
	defer image_destroy(&s.renderer, img)
	ip := paint_image(img, 0, 0, 20, 1, 0, sampling = .Nearest)
	ip.transform = transform_translation(20, 0)
	ip.anti_alias = false
	fill_path(&s.canvas, &p, ip)
	renderer_flush(&s.renderer, &s.canvas)
	testing.expect_value(t, s.backend.pixels[25 * 4], 255) // red half, moved right
	testing.expect_value(t, s.backend.pixels[35 * 4 + 2], 255) // blue half
}

// Linear-light intermediates keep sRGB's dark levels: a black to #303030
// ramp through a linearRGB bloom (onimite's recipe) keeps every level it
// had, and a filter that passes the source through returns it unchanged.
@(test)
test_filter_linear_keeps_darks :: proc(t: ^testing.T) {
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	c := &s.canvas
	W :: 256
	set_size(c, W, 2)
	ramp := paint_linear_gradient(0, 0, W, 0, BLACK, rgb(0x30, 0x30, 0x30))
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, W, 2)
	slope := f32(1 / (1 - 0.75))
	bloom := [?]Filter_Primitive {
		{op = .Composite, composite = .Arithmetic, in1 = {kind = .Source_Graphic}, in2 = {kind = .Source_Graphic}, k = {0, slope, 0, -0.75 * slope}},
		{op = .Gaussian_Blur, in1 = {kind = .Previous}, std = {8, 8}},
		{op = .Composite, composite = .Arithmetic, in1 = {kind = .Source_Graphic}, in2 = {kind = .Previous}, k = {0, 1, 0.7, 0}},
	}
	levels :: proc(px: []u8) -> (n: int) {
		seen: [256]bool
		for x in 0 ..< W {
			n += int(!seen[px[x * 4]])
			seen[px[x * 4]] = true
		}
		return
	}
	plain: [W * 4]u8
	for filtered in ([2]bool{false, true}) {
		clear_rect(c, 0, 0, W, 2, BLACK)
		f := Filter{primitives = bloom[:]}
		if filtered {
			layer_push(c, {filter = &f})
		}
		fill_path(c, &p, ramp)
		if filtered {
			layer_pop(c)
		}
		renderer_flush(&s.renderer, c)
		px := s.backend.pixels[:W * 4]
		if !filtered {
			copy(plain[:], px)
			continue
		}
		testing.expectf(t, levels(px) == levels(plain[:]), "bloom keeps %d of %d levels", levels(px), levels(plain[:]))
		testing.expect(t, string(px) == string(plain[:]), "nothing passes the threshold, so the ramp is unchanged")
	}
}

@(test)
test_filter_region_layer :: proc(t: ^testing.T) {
	// The canvas API: a userSpaceOnUse region under a scale.
	sw: Software_Backend
	software_backend_init(&sw)
	defer software_backend_destroy(&sw)
	c: Canvas
	r: Renderer
	renderer_init(&r, software_backend(&sw))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 64, 64)
	clear_rect(&c, 0, 0, 64, 64, TRANSPARENT)
	scale(&c, 2, 2)
	prims := [?]Filter_Primitive{{op = .Flood, color = WHITE}}
	f := Filter {
		primitives = prims[:],
		srgb       = true,
		region     = {units = .User_Space_On_Use, x = 4, y = 4, w = 8, h = 8},
	}
	layer_push(&c, {filter = &f})
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 1, 1)
	fill_path(&c, &p, paint_color(BLACK))
	layer_pop(&c)
	renderer_flush(&r, &c)
	at :: proc(sw: ^Software_Backend, x, y: int) -> u8 {
		return sw.pixels[(y * 64 + x) * 4 + 3]
	}
	testing.expect_value(t, at(&sw, 8, 8), 255)
	testing.expect_value(t, at(&sw, 23, 23), 255)
	testing.expect_value(t, at(&sw, 7, 8), 0)
	testing.expect_value(t, at(&sw, 24, 24), 0)
	testing.expect_value(t, at(&sw, 40, 40), 0)
}

// A bloom is what its parts spelled out give: the light above the threshold, a
// Gaussian, an add, in linear light; a thin line glows though its average at half
// size wouldn't pass the threshold; and light below it adds nothing.
@(test)
test_filter_bloom :: proc(t: ^testing.T) {
	SIZE :: 128
	draw :: proc(prims: []Filter_Primitive, line: bool, out: []u8) {
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		c: Canvas
		r: Renderer
		renderer_init(&r, software_backend(&sw))
		defer renderer_destroy(&r)
		canvas_init(&c, renderer_target(&r))
		defer canvas_destroy(&c)
		set_size(&c, SIZE, SIZE)
		clear_rect(&c, 0, 0, SIZE, SIZE, BLACK)
		f := Filter {
			primitives = prims,
		}
		layer_push(&c, {filter = &f})
		p: Path
		defer path_destroy(&p)
		if line {
			path_rect(&p, 64, 8, 1, 112)
		} else {
			path_rect(&p, 48, 48, 32, 32)
		}
		fill_path(&c, &p, paint_color(WHITE))
		layer_pop(&c)
		renderer_flush(&r, &c)
		copy(out, sw.pixels)
	}
	bloom := [?]Filter_Primitive{{op = .Bloom, in1 = {kind = .Source_Graphic}, threshold = 0.5, intensity = 0.6, std = {6, 6}}}
	spelled := [?]Filter_Primitive {
		{op = .Composite, in1 = {kind = .Source_Graphic}, in2 = {kind = .Source_Graphic}, composite = .Arithmetic, k = {0, 1, 0, -0.5}},
		{op = .Gaussian_Blur, in1 = {kind = .Previous}, std = {6, 6}},
		{op = .Composite, in1 = {kind = .Source_Graphic}, in2 = {kind = .Previous}, composite = .Arithmetic, k = {0, 1, 0.6, 0}},
	}
	a, b: [SIZE * SIZE * 4]u8
	draw(bloom[:], false, a[:])
	draw(spelled[:], false, b[:])
	worst := 0
	sum := 0
	for i in 0 ..< len(a) {
		d := abs(int(a[i]) - int(b[i]))
		worst = max(worst, d)
		sum += d * d
	}
	testing.expectf(t, worst <= 12, "bloom against its parts: %d levels at worst", worst)
	testing.expectf(t, sum / len(a) <= 2, "bloom against its parts: mean square %d", sum / len(a))
	testing.expect(t, a[(64 * SIZE + 88) * 4] > 0, "it glows past the square")
	draw(bloom[:], true, a[:])
	testing.expect(t, a[(64 * SIZE + 72) * 4] > 0, "a thin line glows")
	dim := [?]Filter_Primitive{{op = .Bloom, in1 = {kind = .Source_Graphic}, threshold = 1, intensity = 1, std = {6, 6}}}
	draw(dim[:], false, a[:])
	testing.expect_value(t, a[(64 * SIZE + 88) * 4], 0)
	testing.expect_value(t, a[(64 * SIZE + 64) * 4], 255)
}

// blend_pixel is filter.frag's blend on the CPU: for every mode, over
// premultiplied pairs whose straight channels hit each formula's branch edges
// (0, 0.25, 0.5, 1) and alphas 0, partial and 1, the Blend filter's RGBA16F
// output equals blend_pixel of the same half inputs, rounded to half.
@(test)
test_blend_pixel_matches_filter :: proc(t: ^testing.T) {
	V :: [?]f32{0, 0.125, 0.25, 0.5, 0.625, 1}
	A :: [?]f32{0, 0.375, 1}
	N :: len(V) * len(V) * len(V) * len(A)
	colors := make([][4]f16, N)
	defer delete(colors)
	for &c, i in colors {
		v, a := V, A
		k := i / len(A)
		al := a[i % len(A)]
		c = {f16(v[k % len(V)] * al), f16(v[k / len(V) % len(V)] * al), f16(v[k / (len(V) * len(V))] * al), f16(al)}
	}
	// Pixel (x, y) blends source colors[x] onto backdrop colors[y].
	src_px := make([][4]f16, N * N)
	back_px := make([][4]f16, N * N)
	defer delete(src_px)
	defer delete(back_px)
	for y in 0 ..< N {
		for x in 0 ..< N {
			src_px[y * N + x] = colors[x]
			back_px[y * N + x] = colors[y]
		}
	}
	s: Fx
	fx_open(&s)
	defer fx_close(&s)
	c := &s.canvas
	src, _ := renderer_make_image(&s.renderer, {.RGBA16F, slice.to_bytes(src_px), N, N, 0})
	defer image_destroy(&s.renderer, src)
	back, _ := renderer_make_image(&s.renderer, {.RGBA16F, slice.to_bytes(back_px), N, N, 0})
	defer image_destroy(&s.renderer, back)
	dst, _ := renderer_create_target(&s.renderer, N, N, .RGBA16F)
	defer image_destroy(&s.renderer, dst)
	for mode in Blend_Mode {
		filter_image(c, dst, Blend{mode, back}, src)
		renderer_flush(&s.renderer, c)
		dst_px, _ := renderer_image_pixels(&s.renderer, dst)
		out := slice.reinterpret([][4]f16, dst_px.data[:N * N * 8])
		bad := 0
		for y in 0 ..< N {
			for x in 0 ..< N {
				sx, bx := colors[x], colors[y]
				w := blend_pixel(mode, {f32(sx.r), f32(sx.g), f32(sx.b), f32(sx.a)}, {f32(bx.r), f32(bx.g), f32(bx.b), f32(bx.a)})
				want := [4]f16{f16(w.r), f16(w.g), f16(w.b), f16(w.a)}
				if out[y * N + x] != want {
					if bad < 4 {
						testing.expectf(t, false, "%v: source %v backdrop %v: filter %v blend_pixel %v", mode, sx, bx, out[y * N + x], want)
					}
					bad += 1
				}
			}
		}
		testing.expectf(t, bad == 0, "%v: %d of %d pixels differ", mode, bad, N * N)
	}
}

@(test)
test_filter_user_space_transforms :: proc(t: ^testing.T) {
	px_at :: proc(sw: ^Software_Backend, w, x, y: int) -> [4]u8 {
		i := (y * w + x) * 4
		return {sw.pixels[i], sw.pixels[i + 1], sw.pixels[i + 2], sw.pixels[i + 3]}
	}
	render :: proc(w, h: u32, xf: Transform2D, f: ^Filter, rect: Rect, color: Color, sw: ^Software_Backend) {
		r: Renderer
		renderer_init(&r, software_backend(sw))
		defer renderer_destroy(&r)
		c: Canvas
		canvas_init(&c, renderer_target(&r))
		defer canvas_destroy(&c)
		set_size(&c, w, h)
		clear_rect(&c, 0, 0, w, h, TRANSPARENT)
		set_transform(&c, xf)
		layer_push(&c, {filter = f})
		p: Path
		defer path_destroy(&p)
		path_rect(&p, rect.x, rect.y, rect.w, rect.h)
		fill_path(&c, &p, paint_color(color))
		layer_pop(&c)
		renderer_flush(&r, &c)
	}

	// Quarter turn (90 deg): horizontal blur std=(6, 0) blurs along device Y, not device X;
	// offset dx=10 moves along +Y.
	{
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		prims := [?]Filter_Primitive {
			{op = .Offset, dx = 10, dy = 0},
			{op = .Gaussian_Blur, std = {6, 0}},
		}
		f := Filter{primitives = prims[:], srgb = true}
		xf := transform_multiply(transform_rotation(math.PI / 2), transform_translation(64, 32))
		render(128, 128, xf, &f, {-10, -10, 20, 20}, {1, 0, 0, 1}, &sw)
		// Source square at [-10,10]^2 shifted by dx=10 sits at x=[0,20], y=[-10,10] in user space ->
		// after 90 deg rotation + translate(64,32): x=[54,74], y=[32,52]; X blur std maps to Y blur.
		testing.expect(t, px_at(&sw, 128, 64, 28).a > 0, "quarter turn blurs along rotated X (+Y in device)")
		testing.expect(t, px_at(&sw, 128, 64, 56).a > 0, "quarter turn blurs symmetric along +Y")
		testing.expect_value(t, px_at(&sw, 128, 48, 42).a, 0)
		testing.expect_value(t, px_at(&sw, 128, 80, 42).a, 0)
	}

	// Reflection scale(-1, 1): offset dx=12 moves in -X in device space.
	{
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		prims := [?]Filter_Primitive{{op = .Offset, dx = 12, dy = 0}}
		f := Filter{primitives = prims[:], srgb = true}
		xf := transform_multiply(transform_scaling(-1, 1), transform_translation(64, 32))
		render(128, 128, xf, &f, {0, 0, 10, 10}, {0, 1, 0, 1}, &sw)
		// User [12,22] x [0,10] maps to device [42,52] x [32,42].
		testing.expect_value(t, px_at(&sw, 128, 47, 37), [4]u8{0, 255, 0, 255})
		testing.expect_value(t, px_at(&sw, 128, 59, 37).a, 0)
	}

	// Skew + region + intermediate offset (matches Filter Effects 1 user-space region clip).
	{
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		prims := [?]Filter_Primitive {
			{op = .Flood, color = {0, 0.5, 0, 1}, subregion = {60, 50, 30, 30}, has_subregion = true},
			{op = .Flood, color = {1, 0, 0, 1}, subregion = {40, 90, 10, 10}, has_subregion = true},
			{op = .Offset, dx = -40, dy = 0},
			{op = .Offset, dx = 40, dy = 0},
			{op = .Merge, merge_first = 0, merge_count = 2},
		}
		refs := [?]Filter_Ref{{kind = .Result, index = 0}, {kind = .Previous}}
		f := Filter {
			primitives = prims[:],
			merge_refs = refs[:],
			srgb       = true,
			region     = {units = .User_Space_On_Use, x = 40, y = 40, w = 60, h = 60},
		}
		xf := transform_skew_x(math.PI / 4)
		render(200, 200, xf, &f, {40, 40, 60, 60}, TRANSPARENT, &sw)
		// Red at x=[40,50], shifted -40 to [0,10] gets clipped out by filter region [40,100],
		// then shifted +40 back remains transparent. No red pixel should exist.
		has_red := false
		has_green := false
		for i := 0; i < len(sw.pixels); i += 4 {
			if sw.pixels[i] > sw.pixels[i + 1] {
				has_red = true
			}
			if sw.pixels[i + 1] > 100 && sw.pixels[i] < 10 {
				has_green = true
			}
		}
		testing.expect(t, has_green, "green subregion flood visible")
		testing.expect(t, !has_red, "red intermediate offset clipped by user-space region")
	}

	// Distant light under rotation: azimuth=0 in user space points along rotated +X.
	{
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		prims := [?]Filter_Primitive {
			{
				op                = .Diffuse_Lighting,
				color             = WHITE,
				surface_scale     = 10,
				light_constant    = 1,
				specular_exponent = 1,
				light             = {kind = .Distant, azimuth = 0, elevation = 30},
			},
		}
		f := Filter{primitives = prims[:], srgb = true}
		r: Renderer
		renderer_init(&r, software_backend(&sw))
		defer renderer_destroy(&r)
		c: Canvas
		canvas_init(&c, renderer_target(&r))
		defer canvas_destroy(&c)
		set_size(&c, 128, 128)
		clear_rect(&c, 0, 0, 128, 128, TRANSPARENT)
		xf := transform_multiply(transform_rotation(math.PI / 2), transform_translation(64, 64))
		set_transform(&c, xf)
		layer_push(&c, {filter = &f})
		grad := paint_radial_gradient(0, 0, 0, 30, WHITE, {0, 0, 0, 0})
		p: Path
		defer path_destroy(&p)
		path_circle(&p, 0, 0, 30)
		fill_path(&c, &p, grad)
		layer_pop(&c)
		renderer_flush(&r, &c)
		// User +X maps to device +Y, so the gradient slope facing azimuth=0 (+X in user space)
		// makes device (64, 64+15) brighter than (64, 64-15), while symmetric along X.
		top := px_at(&sw, 128, 64, 49)
		bot := px_at(&sw, 128, 64, 79)
		testing.expectf(t, bot.r > top.r + 30, "rotated distant light illuminates rotated +X (+Y device): bot=%v top=%v", bot, top)

		// Scaling a rotated layer by 2x preserves user-space surfaceScale brightness.
		sw2: Software_Backend
		software_backend_init(&sw2)
		defer software_backend_destroy(&sw2)
		r2: Renderer
		renderer_init(&r2, software_backend(&sw2))
		defer renderer_destroy(&r2)
		c2: Canvas
		canvas_init(&c2, renderer_target(&r2))
		defer canvas_destroy(&c2)
		set_size(&c2, 256, 256)
		clear_rect(&c2, 0, 0, 256, 256, TRANSPARENT)
		xf2 := transform_multiply(transform_multiply(transform_rotation(math.PI / 2), transform_scaling(2, 2)), transform_translation(128, 128))
		set_transform(&c2, xf2)
		layer_push(&c2, {filter = &f})
		fill_path(&c2, &p, grad)
		layer_pop(&c2)
		renderer_flush(&r2, &c2)
		top2 := px_at(&sw2, 256, 128, 98)
		bot2 := px_at(&sw2, 256, 128, 158)
		testing.expectf(t, abs(int(bot2.r) - int(bot.r)) <= 4 && abs(int(top2.r) - int(top.r)) <= 4, "2x rotated lighting matches 1x brightness: 1x=(%d,%d) 2x=(%d,%d)", top.r, bot.r, top2.r, bot2.r)
	}
}

// `Filter_Op.Draw` renders a recorded draw range in filter user space under
// identity, scaling, and rotation, respects subregion and filter region
// clipping, handles linearRGB conversion, and supports chained nested filters.
@(test)
test_filter_draw :: proc(t: ^testing.T) {
	px_at :: proc(sw: ^Software_Backend, w: u32, x, y: u32) -> [4]u8 {
		i := (y * w + x) * 4
		return {sw.pixels[i], sw.pixels[i + 1], sw.pixels[i + 2], sw.pixels[i + 3]}
	}

	// Identity, scaled, and rotated/skewed transforms with protruding subregion clipping.
	for tc, idx in ([3]struct {
		xf:    Transform2D,
		probe: [2]u32,
		out:   [2]u32,
	}{
		{TRANSFORM_IDENTITY, {30, 30}, {15, 30}},
		{transform_scaling(2, 2), {60, 60}, {30, 60}},
		{transform_multiply(transform_rotation(math.PI / 2), transform_translation(100, 0)), {70, 30}, {70, 15}},
	}) {
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		r: Renderer
		renderer_init(&r, software_backend(&sw))
		defer renderer_destroy(&r)
		c: Canvas
		canvas_init(&c, renderer_target(&r))
		defer canvas_destroy(&c)
		set_size(&c, 100, 100)
		clear_rect(&c, 0, 0, 100, 100, TRANSPARENT)

		prims := [?]Filter_Primitive{{op = .Draw, image = 0, subregion = {20, 20, 40, 40}, has_subregion = true}}
		f := Filter{primitives = prims[:], srgb = idx != 1, region = {units = .User_Space_On_Use, x = 10, y = 10, w = 40, h = 40}}

		p, target_p: Path
		path_init(&p)
		path_init(&target_p)
		defer path_destroy(&p)
		defer path_destroy(&target_p)
		path_rect(&p, 0, 0, 50, 50)
		path_rect(&target_p, 10, 10, 40, 40)

		set_transform(&c, tc.xf)
		layer_push(&c, {filter = &f})
		layer_filter_draw_begin(&c, 0)
		// Subregion clip [20,50) x [20,50) intersected with region [10,50) x [10,50).
		fill_path(&c, &target_p, paint_color({0, 1, 0, 1}))
		layer_filter_draw_end(&c)
		fill_path(&c, &p, paint_color({1, 0, 0, 1}))
		layer_pop(&c)
		renderer_flush(&r, &c)

		inside := px_at(&sw, 100, tc.probe[0], tc.probe[1])
		outside := px_at(&sw, 100, tc.out[0], tc.out[1])
		testing.expectf(t, inside == {0, 255, 0, 255}, "case %d inside=%v", idx, inside)
		testing.expectf(t, outside.a == 0, "case %d outside=%v", idx, outside)
	}

	// Chained nested `Filter_Op.Draw` (re-entrant `apply_filter` and `ls.filters`).
	{
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		r: Renderer
		renderer_init(&r, software_backend(&sw))
		defer renderer_destroy(&r)
		c: Canvas
		canvas_init(&c, renderer_target(&r))
		defer canvas_destroy(&c)
		set_size(&c, 80, 80)
		clear_rect(&c, 0, 0, 80, 80, TRANSPARENT)

		p1 := [?]Filter_Primitive{{op = .Draw, image = 0}}
		p2 := [?]Filter_Primitive{{op = .Draw, image = 0}}
		f1 := Filter{primitives = p1[:], srgb = true, region = {units = .User_Space_On_Use, x = 0, y = 0, w = 80, h = 80}}
		f2 := Filter{primitives = p2[:], srgb = false, region = {units = .User_Space_On_Use, x = 0, y = 0, w = 80, h = 80}}

		q1, q2: Path
		path_init(&q1)
		path_init(&q2)
		defer path_destroy(&q1)
		defer path_destroy(&q2)
		path_rect(&q1, 10, 10, 60, 60)
		path_rect(&q2, 20, 20, 40, 40)

		layer_push(&c, {filter = &f1})
		layer_filter_draw_begin(&c, 0)
		layer_push(&c, {filter = &f2})
		layer_filter_draw_begin(&c, 0)
		fill_path(&c, &q2, paint_color({0, 1, 0, 1}))
		layer_filter_draw_end(&c)
		fill_path(&c, &q1, paint_color({1, 0, 0, 1}))
		layer_pop(&c)
		layer_filter_draw_end(&c)
		fill_path(&c, &q1, paint_color({0, 0, 1, 1}))
		layer_pop(&c)
		renderer_flush(&r, &c)

		testing.expect_value(t, px_at(&sw, 80, 40, 40), [4]u8{0, 255, 0, 255})
		testing.expect_value(t, px_at(&sw, 80, 15, 15).a, 0)
	}
}

// CSS filter matrix helpers (`brightness`, `contrast`, `grayscale`, `invert`,
// `opacity`, `sepia`) and sequential multi-filter chains on `Layer_Params.filters`
// (mixed sRGB/linearRGB, differing regions, and rotated transform).
@(test)
test_filter_css_matrices_and_chains :: proc(t: ^testing.T) {
	{
		s: Fx
		fx_open(&s)
		defer fx_close(&s)
		in_px := [4]u8{46, 139, 87, 255}
		testing.expectf(t, near(run_filter(&s, color_matrix_brightness(0.5), in_px), {23, 70, 44, 255}), "brightness 0.5")
		testing.expectf(t, near(run_filter(&s, color_matrix_brightness(2), in_px), {92, 255, 174, 255}), "brightness 2")
		testing.expectf(t, near(run_filter(&s, color_matrix_contrast(0), in_px), {128, 128, 128, 255}), "contrast 0")
		testing.expectf(t, near(run_filter(&s, color_matrix_contrast(0.5), in_px), {87, 133, 107, 255}), "contrast 0.5")
		testing.expectf(t, near(run_filter(&s, color_matrix_contrast(2), in_px), {0, 150, 46, 255}), "contrast 2")
		testing.expectf(t, near(run_filter(&s, color_matrix_grayscale(0.5), in_px), {81, 127, 101, 255}), "grayscale 0.5")
		testing.expectf(t, near(run_filter(&s, color_matrix_grayscale(2), in_px), {115, 115, 115, 255}), "grayscale 2 clamped")
		testing.expectf(t, near(run_filter(&s, color_matrix_invert(0.5), in_px), {128, 128, 128, 255}), "invert 0.5")
		testing.expectf(t, near(run_filter(&s, color_matrix_invert(1), in_px), {209, 116, 168, 255}), "invert 1")
		testing.expectf(t, near(run_filter(&s, color_matrix_opacity(0.5), in_px), {23, 70, 44, 128}), "opacity 0.5 premul")
		testing.expectf(t, near(run_filter(&s, color_matrix_sepia(0.5), in_px), {94, 133, 93, 255}), "sepia 0.5")
		testing.expectf(t, near(run_filter(&s, color_matrix_sepia(1), in_px), {141, 126, 98, 255}), "sepia 1")
	}

	px_at :: proc(sw: ^Software_Backend, w, x, y: u32) -> [4]u8 {
		i := (y * w + x) * 4
		return {sw.pixels[i], sw.pixels[i + 1], sw.pixels[i + 2], sw.pixels[i + 3]}
	}

	// Sequential chain with mixed color spaces, differing regions, and rotation:
	// f0 cuts [0,0,80,80] to center [20,20,40,40]; f1 (linearRGB) expands blur onto [0,0,80,80];
	// f2 (sRGB) applies invert(1) over [20,20,40,40].
	for rotated in ([2]bool{false, true}) {
		sw: Software_Backend
		software_backend_init(&sw)
		defer software_backend_destroy(&sw)
		r: Renderer
		renderer_init(&r, software_backend(&sw))
		defer renderer_destroy(&r)
		c: Canvas
		canvas_init(&c, renderer_target(&r))
		defer canvas_destroy(&c)
		set_size(&c, 80, 80)
		clear_rect(&c, 0, 0, 80, 80, TRANSPARENT)

		p0 := [?]Filter_Primitive{{op = .Color_Matrix, color_matrix = COLOR_MATRIX_IDENTITY.m}}
		p1 := [?]Filter_Primitive{{op = .Color_Matrix, color_matrix = color_matrix_saturate(0).m}}
		p2 := [?]Filter_Primitive{{op = .Color_Matrix, color_matrix = color_matrix_invert(1).m}}
		fls := [3]Filter {
			{primitives = p0[:], srgb = true, region = {units = .User_Space_On_Use, x = 20, y = 20, w = 40, h = 40}},
			{primitives = p1[:], srgb = false, region = {units = .User_Space_On_Use, x = 0, y = 0, w = 80, h = 80}},
			{primitives = p2[:], srgb = true, region = {units = .None}},
		}
		xf := transform_multiply(transform_rotation(math.PI / 2), transform_translation(80, 0)) if rotated else TRANSFORM_IDENTITY
		set_transform(&c, xf)
		layer_push(&c, {filters = fls[:]})
		q: Path
		path_init(&q)
		defer path_destroy(&q)
		path_rect(&q, 10, 10, 60, 60)
		// Pure white saturated -> white -> inverted -> opaque black; corners outside [20..60] clipped by f0.
		fill_path(&c, &q, paint_color(WHITE))
		layer_pop(&c)
		renderer_flush(&r, &c)

		testing.expectf(t, px_at(&sw, 80, 40, 40) == {0, 0, 0, 255}, "rot=%v center=%v", rotated, px_at(&sw, 80, 40, 40))
		testing.expectf(t, px_at(&sw, 80, 15, 40).a == 0, "rot=%v clipped=%v", rotated, px_at(&sw, 80, 15, 40))
	}
}
