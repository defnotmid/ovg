package ovg

import "core:fmt"
import "core:mem"
import "core:testing"

import "deps:oksl"
import work "deps:oplat/work"

// A test's program, compiled as a host compiles one: a fragment shader in
// oplat's layout whose CPU program the software backend runs. Destroy it
// with oksl.destroy once its programs are done.
test_module :: proc(source: string) -> ^oksl.Module {
	m, _, ok := oksl.compile(source, {profile = .Glsl})
	assert(ok, "a test's shader compiles")
	return m
}

// A program that fills its target with `color`.
test_fill_module :: proc(color: [4]f32) -> ^oksl.Module {
	source := fmt.tprintf(
		`layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 color;
void main() {{
    color = vec4(%f, %f, %f, %f);
}}`,
		color[0],
		color[1],
		color[2],
		color[3],
	)
	return test_module(source)
}

// uv.x in red, channel 0's green scaled by `params.y`, blue 1, alpha
// `params.x`.
@(private = "file")
TEST_FRAG :: `uniform vec4 params;
uniform sampler2D channel0;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 color;
void main() {
    vec4 s = textureLod(channel0, uv, 0.0);
    color = vec4(uv.x, s.g * params.y, 1.0, params.x);
}`

// The sizes of channels 0 and 2 in texels, and channel 1's width in tens,
// as 8-bit values.
@(private = "file")
SIZES_FRAG :: `uniform sampler2D channel0;
uniform sampler2D channel1;
uniform sampler2D channel2;
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 color;
void main() {
    vec2 a = vec2(textureSize(channel0, 0));
    vec2 b = vec2(textureSize(channel1, 0));
    vec2 c = vec2(textureSize(channel2, 0));
    color = vec4(a.x + 10.0 * b.x, a.y, c.x, c.y) / 255.0;
}`

// A bound channel's size in texels is its image's own; an unbound
// channel reads as one transparent texel.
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
	m := test_module(SIZES_FRAG)
	defer oksl.destroy(m)
	prog, _ := create_program(&c, {num_samplers = m.num_samplers, cpu = m})
	wide, _ := renderer_create_target(&r, 3, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&r, wide)
	tall, _ := renderer_create_target(&r, 1, 5, .RGBA16F)
	defer image_destroy(&r, tall)
	dst, _ := renderer_create_target(&r, 2, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&r, dst)
	run_program(&c, prog, dst, nil, {wide, {}, tall})
	renderer_flush(&r, &c)
	// Red: channel 0's width 3, and ten times the unbound channel 1's 1.
	testing.expect_value(t, first_pixel(&r, dst), [4]u8{13, 2, 1, 5})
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

	m := test_module(TEST_FRAG)
	defer oksl.destroy(m)
	prog, err := create_program(&c, {uniform_size = m.block_size, num_samplers = m.num_samplers, cpu = m})
	testing.expect_value(t, err, Error.None)
	green := [4]u8{0, 200, 0, 255}
	src, _ := renderer_make_image(&r, image_source_rgba(green[:], 1, 1))
	defer image_destroy(&r, src)
	dst, _ := renderer_create_target(&r, 2, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&r, dst)

	block := [4]f32{0.5, 1, 0, 0}
	testing.expect_value(t, run_program(&c, prog, dst, mem.ptr_to_bytes(&block), {src}), Error.None)
	// The block is copied at record time.
	block[0] = 0
	testing.expect_value(t, run_program(&c, prog, dst, nil, {dst}), Error.Unsupported_Operation)
	renderer_flush(&r, &c)
	// uv.x is 0.25 at the first pixel's centre.
	testing.expect_value(t, first_pixel(&r, dst), [4]u8{64, 200, 255, 128})

	// Opaque forces alpha to 1; unbound channels read transparent black.
	block[0] = 0.25
	run_program(&c, prog, dst, mem.ptr_to_bytes(&block), nil, {.Opaque})
	renderer_flush(&r, &c)
	testing.expect_value(t, first_pixel(&r, dst), [4]u8{64, 0, 255, 255})

	// Half-float targets keep values above 1, and read back as stored;
	// sampled as a channel they come back unclamped.
	hdr, _ := renderer_create_target(&r, 2, 2, .RGBA16F)
	defer image_destroy(&r, hdr)
	hdr2, _ := renderer_create_target(&r, 2, 2, .RGBA16F)
	defer image_destroy(&r, hdr2)
	block = {3, 2, 0, 0}
	testing.expect_value(t, run_program(&c, prog, hdr, mem.ptr_to_bytes(&block), {src}), Error.None)
	testing.expect_value(t, run_program(&c, prog, hdr2, mem.ptr_to_bytes(&block), {hdr}), Error.None)
	renderer_flush(&r, &c)
	texels, rerr := renderer_read_image(&r, hdr2, context.temp_allocator)
	testing.expect_value(t, rerr, Error.None)
	testing.expect_value(t, len(texels), 2 * 2 * 8)
	px := (^[4]f16)(&texels[8])^
	testing.expect_value(t, px, [4]f16{0.75, f16(200.0 / 255 * 4), 1, 3})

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

// The first pixel of image `id` as last drawn.
@(private = "file")
first_pixel :: proc(r: ^Renderer, id: Image) -> [4]u8 {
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
	red_fill, green_fill := test_fill_module({1, 0, 0, 1}), test_fill_module({0, 1, 0, 1})
	defer oksl.destroy(red_fill)
	defer oksl.destroy(green_fill)
	a, _ := create_program(&rc, {cpu = red_fill})
	g, _ := create_program(&rc, {cpu = green_fill})
	dst, _ := renderer_create_target(&r, 2, 2, .RGBA8, {.Premultiplied})
	defer image_destroy(&r, dst)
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
	again, _ := create_program(&rc, {cpu = red_fill})
	testing.expect_value(t, again.key.idx, a.key.idx)
	run_program(&rc, again, dst, nil)
	canvas_take(&rc, &rec)
	renderer_render(&r, &rec)
	testing.expect_value(t, first_pixel(&r, dst), red)
}

// A program's bands on three lanes shade what a plain thread's render
// shades, on RGBA8 and RGBA16F targets taller than one band.
@(test)
test_program_on_lanes :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)

	W, H :: 16, 50
	m := test_module(TEST_FRAG)
	defer oksl.destroy(m)
	prog, perr := create_program(&c, {uniform_size = m.block_size, num_samplers = m.num_samplers, cpu = m})
	testing.expect_value(t, perr, Error.None)
	ramp: [8 * 4]u8
	for i in 0 ..< 8 {
		ramp[i * 4 + 1], ramp[i * 4 + 3] = u8(i * 30), 255
	}
	src, _ := renderer_make_image(&r, image_source_rgba(ramp[:], 8, 1))
	defer image_destroy(&r, src)
	ldr, _ := renderer_create_target(&r, W, H, .RGBA8, {.Premultiplied})
	defer image_destroy(&r, ldr)
	hdr, _ := renderer_create_target(&r, W, H, .RGBA16F)
	defer image_destroy(&r, hdr)

	f: Frame
	defer frame_destroy(&f)
	set_size(&c, W, H)
	block := [4]f32{0.5, 3, 0, 0}
	run_program(&c, prog, ldr, mem.ptr_to_bytes(&block), {src})
	run_program(&c, prog, hdr, mem.ptr_to_bytes(&block), {src}, {.Opaque})
	canvas_take(&c, &f)
	testing.expect_value(t, renderer_apply(&r, &f), Error.None)

	testing.expect_value(t, renderer_draw(&r, &f), Error.None)
	alone_ldr, _ := renderer_read_image(&r, ldr)
	defer delete(alone_ldr)
	alone_hdr, _ := renderer_read_image(&r, hdr)
	defer delete(alone_hdr)
	testing.expect_value(t, (^[4]u8)(&alone_ldr[(H - 1) * W * 4])^, [4]u8{8, 0, 255, 128})

	Draw :: struct {
		r: ^Renderer,
		f: ^Frame,
	}
	d := Draw{&r, &f}
	work.run_lanes(3, proc(data: rawptr) {
		d := (^Draw)(data)
		renderer_draw(d.r, d.f)
	}, &d)
	lanes_ldr, _ := renderer_read_image(&r, ldr)
	defer delete(lanes_ldr)
	lanes_hdr, _ := renderer_read_image(&r, hdr)
	defer delete(lanes_hdr)
	testing.expect(t, mem.compare(alone_ldr, lanes_ldr) == 0, "RGBA8 target on three lanes")
	testing.expect(t, mem.compare(alone_hdr, lanes_hdr) == 0, "RGBA16F target on three lanes")
}
