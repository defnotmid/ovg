package ovg

import "core:mem"
import "core:slice"
import "core:testing"
import "deps:oksl"

// Writes uv-derived colors, with the first uniform float as alpha, plus
// channel 0's texel under the pixel (as a nearest lookup at its uv reads
// it; transparent black unbound).
@(private = "file")
test_program_cpu :: proc(user: rawptr, uniforms: []u8, width, height: int, out: []u8, stride: int, format: Pixel_Format, sampler: Program_Sampler) {
	alpha := slice.reinterpret([]f32, uniforms)[0]
	for y in 0 ..< height {
		for x in 0 ..< width {
			uv := [2]f32{(f32(x) + 0.5) / f32(width), (f32(y) + 0.5) / f32(height)}
			s := test_channel_texel(sampler.images[0], uv)
			if format == .RGBA16F {
				// Unclamped: the channel doubled, alpha as given.
				(^[4]f16)(&out[y * stride + x * 8])^ = {f16(s.r * 2), f16(s.g * 2), f16(uv.x * 4), f16(alpha)}
				continue
			}
			p := out[y * stride + x * 4:]
			p[0] = u8(uv.x * 255)
			p[1] = u8(s.g * 255)
			p[2] = u8(user != nil) * 255
			p[3] = u8(alpha * 255)
		}
	}
}

@(private = "file")
test_channel_texel :: proc(img: oksl.Channel_Image, uv: [2]f32) -> [4]f32 {
	if len(img.pixels) == 0 {
		return {}
	}
	i := int(uv.y * f32(img.height)) * img.width + int(uv.x * f32(img.width))
	#partial switch img.format {
	case .Rgba8:
		p := img.pixels[i * 4:]
		return {f32(p[0]), f32(p[1]), f32(p[2]), f32(p[3])} / 255
	case .Rgba16f:
		p := (^[4]f16)(&img.pixels[i * 8])^
		return {f32(p[0]), f32(p[1]), f32(p[2]), f32(p[3])}
	}
	return {}
}

// Keeps the channel images' sizes the sampler carries in `user`.
@(private = "file")
test_program_sizes :: proc(user: rawptr, uniforms: []u8, width, height: int, out: []u8, stride: int, format: Pixel_Format, sampler: Program_Sampler) {
	sizes := (^[PROGRAM_MAX_CHANNELS][2]int)(user)
	for im, i in sampler.images {
		sizes[i] = {im.width, im.height}
	}
}

// The sampler's images carry each bound channel's size in texels; an
// unbound channel's is empty.
@(test)
test_program_channel_sizes :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	c: Canvas
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 4, 4)
	sizes: [PROGRAM_MAX_CHANNELS][2]int
	prog, _ := create_program(&c, {num_samplers = 2, cpu = test_program_sizes, cpu_user = &sizes})
	wide, _ := renderer_create_target(&r, 3, 2, .RGBA8, {.Premultiplied})
	tall, _ := renderer_create_target(&r, 1, 5, .RGBA16F)
	dst, _ := renderer_create_target(&r, 2, 2, .RGBA8, {.Premultiplied})
	run_program(&c, prog, dst, nil, {wide, {}, tall})
	renderer_flush(&r, &c)
	testing.expect_value(t, sizes, [PROGRAM_MAX_CHANNELS][2]int{{3, 2}, {}, {1, 5}, {}})
}

@(test)
test_run_program_software :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	c: Canvas
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 4, 4)

	marker := 1
	prog, err := create_program(&c, {uniform_size = 16, num_samplers = 1, cpu = test_program_cpu, cpu_user = &marker})
	testing.expect_value(t, err, Error.None)
	green := [4]u8{0, 200, 0, 255}
	src, _ := renderer_make_image(&r, image_source_rgba(green[:], 1, 1))
	dst, _ := renderer_create_target(&r, 2, 2, .RGBA8, {.Premultiplied})

	block := [4]f32{0.5, 0, 0, 0}
	testing.expect_value(t, run_program(&c, prog, dst, mem.ptr_to_bytes(&block), {src}), Error.None)
	// The block is copied at record time.
	block[0] = 0
	testing.expect_value(t, run_program(&c, prog, dst, nil, {dst}), Error.Unsupported_Operation)
	renderer_flush(&r, &c)
	e, _ := image_store_get(&r.images, dst)
	testing.expect_value(t, e.image.pixels[0], u8(63))
	testing.expect_value(t, e.image.pixels[1], u8(200))
	testing.expect_value(t, e.image.pixels[2], u8(255))
	testing.expect_value(t, e.image.pixels[3], u8(127))

	// Opaque forces alpha to 1; unbound channels read transparent black.
	block[0] = 0.25
	run_program(&c, prog, dst, mem.ptr_to_bytes(&block), nil, {.Opaque})
	renderer_flush(&r, &c)
	testing.expect_value(t, e.image.pixels[1], u8(0))
	testing.expect_value(t, e.image.pixels[3], u8(255))

	// Half-float targets keep values above 1, and read back as stored;
	// sampled as a channel they come back unclamped.
	hdr, _ := renderer_create_target(&r, 2, 2, .RGBA16F)
	hdr2, _ := renderer_create_target(&r, 2, 2, .RGBA16F)
	block[0] = 3
	testing.expect_value(t, run_program(&c, prog, hdr, mem.ptr_to_bytes(&block), {src}), Error.None)
	testing.expect_value(t, run_program(&c, prog, hdr2, mem.ptr_to_bytes(&block), {hdr}), Error.None)
	renderer_flush(&r, &c)
	texels, rerr := renderer_read_image(&r, hdr2, context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, len(texels), 2 * 2 * 8)
	px := (^[4]f16)(&texels[8])^
	testing.expect_value(t, px, [4]f16{0, f16(200.0 / 255 * 4), 3, 3})

	delete_program(&c, prog)
	testing.expect_value(t, run_program(&c, prog, dst, nil), Error.General)
}

@(test)
test_program_unsupported :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	c: Canvas
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	set_size(&c, 4, 4)
	// No CPU program: the software backend can't run it, which the frame's
	// render reports.
	id, err := create_program(&c, {spirv = {1, 2, 3, 4}})
	testing.expect_value(t, err, Error.None)
	failures: [dynamic]Render_Failure
	defer delete(failures)
	testing.expect_value(t, renderer_flush(&r, &c, 0, &failures), Error.Unsupported_Operation)
	testing.expect(t, len(failures) == 1 && failures[0].program == id)
}

// Fills the target with the colour `user` points at.
test_program_fill :: proc(user: rawptr, uniforms: []u8, width, height: int, out: []u8, stride: int, format: Pixel_Format, sampler: Program_Sampler) {
	col := (^[4]u8)(user)^
	for y in 0 ..< height {
		for x in 0 ..< width {
			(^[4]u8)(&out[y * stride + x * 4])^ = col
		}
	}
}

// The first pixel of image `id` as last drawn.
@(private = "file")
first_pixel :: proc(r: ^Renderer, id: Image_Id) -> [4]u8 {
	src, ok := renderer_image_pixels(r, id)
	if !ok || len(src.data) < 4 {
		return {}
	}
	return {src.data[0], src.data[1], src.data[2], src.data[3]}
}

// Programs in taken frames: a frame applied once draws the same twice, and
// a deleted program's backend program goes with it (its slot reused).
@(test)
test_program_taken :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	rc: Canvas
	canvas_init(&rc, renderer_target(&r))
	defer canvas_destroy(&rc)
	rec: Frame
	defer frame_destroy(&rec)
	set_size(&rc, 4, 4)

	red, green := [4]u8{255, 0, 0, 255}, [4]u8{0, 255, 0, 255}
	a, _ := create_program(&rc, {cpu = test_program_fill, cpu_user = &red})
	g, _ := create_program(&rc, {cpu = test_program_fill, cpu_user = &green})
	dst, _ := renderer_create_target(&r, 2, 2, .RGBA8, {.Premultiplied})
	run_program(&rc, g, dst, nil)
	canvas_take(&rc, &rec)
	renderer_apply(&r, &rec)
	for _ in 0 ..< 2 {
		renderer_draw(&r, &rec)
		testing.expect_value(t, first_pixel(&r, dst), green)
	}

	delete_program(&rc, a)
	canvas_take(&rc, &rec)
	renderer_apply(&r, &rec)
	testing.expect_value(t, renderer_program(&r, a), Backend_Program{})
	// The freed key index serves the next program.
	again, _ := create_program(&rc, {cpu = test_program_fill, cpu_user = &red})
	testing.expect_value(t, again.key.idx, a.key.idx)
	run_program(&rc, again, dst, nil)
	canvas_take(&rc, &rec)
	renderer_render(&r, &rec)
	testing.expect_value(t, first_pixel(&r, dst), red)
}

@(private = "file")
External_Probe :: struct {
	// The store the callback got.
	images: ^Image_Store,
	image:  Image_Id,
	// The image's first pixel when the callback ran.
	seen:   [4]u8,
	calls:  int,
	gpu:    rawptr,
}

// Records the image's first pixel, then paints the image blue.
@(private = "file")
test_external_probe :: proc(user: rawptr, gpu: rawptr, images: ^Image_Store) {
	probe := (^External_Probe)(user)
	probe.images = images
	e, _ := image_store_get(images, probe.image)
	pixels := e.image.pixels
	probe.seen = (^[4]u8)(&pixels[0])^
	probe.calls += 1
	probe.gpu = gpu
	for i := 0; i < len(pixels); i += 4 {
		(^[4]u8)(&pixels[i])^ = {0, 0, 255, 255}
	}
}

// An external run sees what the commands before it made, and the commands
// after it see its output, flushed and in taken frames (every draw).
@(test)
test_run_external :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	red, blue := [4]u8{255, 0, 0, 255}, [4]u8{0, 0, 255, 255}
	record :: proc(r: ^Renderer, c: ^Canvas, probe: ^External_Probe, red: ^[4]u8) {
		set_size(c, 4, 4)
		fill, _ := create_program(c, {cpu = test_program_fill, cpu_user = red})
		probe.image, _ = renderer_create_target(r, 2, 2, .RGBA8, {.Premultiplied})
		run_program(c, fill, probe.image, nil)
		run_external(c, test_external_probe, probe)
		p: Path
		defer path_destroy(&p)
		path_rect(&p, 0, 0, 4, 4)
		fill_path(c, &p, paint_image(probe.image, 0, 0, 4, 4, 0))
	}

	c: Canvas
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	live := External_Probe{gpu = &b}
	record(&r, &c, &live, &red)
	renderer_flush(&r, &c)
	testing.expect_value(t, live.calls, 1)
	testing.expect_value(t, live.seen, red)
	testing.expect_value(t, live.gpu, nil)
	testing.expect_value(t, live.images, &r.images)
	testing.expect_value(t, (^[4]u8)(&b.pixels[(2 * 4 + 1) * 4])^, blue)

	// A second canvas's frame, taken, applied once and drawn twice.
	rc: Canvas
	canvas_init(&rc, renderer_target(&r))
	defer canvas_destroy(&rc)
	rec: Frame
	defer frame_destroy(&rec)
	played: External_Probe
	record(&r, &rc, &played, &red)
	canvas_take(&rc, &rec)
	renderer_apply(&r, &rec)
	for i in 1 ..= 2 {
		(^[4]u8)(&b.pixels[(2 * 4 + 1) * 4])^ = {}
		renderer_draw(&r, &rec)
		testing.expect_value(t, played.calls, i)
		testing.expect_value(t, played.seen, red)
		testing.expect_value(t, played.images, &r.images)
		testing.expect_value(t, (^[4]u8)(&b.pixels[(2 * 4 + 1) * 4])^, blue)
	}
}
