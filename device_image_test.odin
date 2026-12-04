package ovg

import "core:mem"
import "core:sync"
import "core:testing"
import "core:thread"

@(private = "file")
Sw_Worker_Args :: struct {
	maker:       ^Image_Maker,
	lock:        ^sync.Mutex,
	ready:       ^[dynamic]Sw_Made,
	worker_idx:  int,
	worker_cnt:  int,
	total_tasks: int,
}

@(private = "file")
Sw_Made :: struct {
	img:   Image,
	color: [4]u8,
	index: int,
}

@(private = "file")
sw_worker_job :: proc(th: ^thread.Thread) {
	args := (^Sw_Worker_Args)(th.data)
	W, H :: u32(16), u32(16)
	px: [W * H * 4]u8
	for i := args.worker_idx; i < args.total_tasks; i += args.worker_cnt {
		col := [4]u8{u8(40 + i * 12), u8(220 - i * 8), 80, 255}
		for o := 0; o < len(px); o += 4 {
			px[o], px[o + 1], px[o + 2], px[o + 3] = col[0], col[1], col[2], col[3]
		}
		flags := Image_Flags{.Premultiplied, .Generate_Mipmaps} if i % 2 == 0 else Image_Flags{.Premultiplied}
		made, err := make_image(args.maker, image_source_rgba(px[:], W, H), flags)
		if err == nil {
			sync.lock(args.lock)
			append(args.ready, Sw_Made{made, col, i})
			sync.unlock(args.lock)
		}
	}
}

@(test)
test_device_image_worker_threads :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)

	N_MAKERS :: 4
	N_TASKS :: 16
	makers: [N_MAKERS]Image_Maker
	for &m in makers {
		testing.expect_value(t, image_maker_init(&m, &r), Error.None)
	}
	defer for &m in makers {
		image_maker_destroy(&m)
	}

	lock: sync.Mutex
	ready := make([dynamic]Sw_Made)
	defer delete(ready)
	args: [N_MAKERS]Sw_Worker_Args
	threads: [N_MAKERS]^thread.Thread
	for w in 0 ..< N_MAKERS {
		args[w] = {
			maker       = &makers[w],
			lock        = &lock,
			ready       = &ready,
			worker_idx  = w,
			worker_cnt  = N_MAKERS,
			total_tasks = N_TASKS,
		}
		threads[w] = thread.create(sw_worker_job)
		threads[w].data = &args[w]
		thread.start(threads[w])
	}

	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 16)
	batch := make([dynamic]Sw_Made)
	defer delete(batch)
	done := 0
	for done < N_TASKS {
		clear(&batch)
		sync.lock(&lock)
		if len(ready) > 0 {
			append(&batch, ..ready[:])
			clear(&ready)
		}
		sync.unlock(&lock)
		if len(batch) == 0 {
			thread.yield()
			continue
		}
		for item in batch {
			id := item.img
			testing.expect(t, image_valid(id))
			set_size(&c, 16, 16)
			clear_rect(&c, 0, 0, 16, 16, TRANSPARENT)
			fill_path(&c, &p, paint_image(id, 0, 0, 16, 16, 0))
			renderer_flush(&r, &c)
			testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, item.color)
			image_destroy(&r, id)
			done += 1
		}
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
}

@(test)
test_device_image_destroy_undrawn :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)

	m: Image_Maker
	testing.expect_value(t, image_maker_init(&m, &r), Error.None)
	defer image_maker_destroy(&m)

	px: [8 * 8 * 4]u8
	img, err := make_image(&m, image_source_rgba(px[:], 8, 8), {.Premultiplied, .Generate_Mipmaps})
	testing.expect_value(t, err, Error.None)
	image_destroy(&r, img)
}

// image_destroy from another thread, after the frame that drew the image:
// the pixels stay until the render thread next renders (or the backend is
// destroyed), and the frame drawn is the one drawn without the destroy.
@(test)
test_device_image_destroy_from_another_thread :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)

	px: [4 * 4 * 4]u8
	for i := 0; i < len(px); i += 4 {
		px[i], px[i + 3] = 200, 255
	}
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	draw :: proc(r: ^Renderer, c: ^Canvas, p: ^Path, img: Image) {
		set_size(c, 8, 8)
		clear_rect(c, 0, 0, 8, 8, TRANSPARENT)
		fill_path(c, p, paint_image(img, 0, 0, 4, 4, 0))
		renderer_flush(r, c)
	}

	kept, err := renderer_make_image(&r, image_source_rgba(px[:], 4, 4), {.Premultiplied})
	testing.expect_value(t, err, Error.None)
	defer image_destroy(&r, kept)
	draw(&r, &c, &p, kept)
	want := make([]u8, len(b.pixels))
	defer delete(want)
	copy(want, b.pixels)

	img, err2 := renderer_make_image(&r, image_source_rgba(px[:], 4, 4), {.Premultiplied})
	testing.expect_value(t, err2, Error.None)
	draw(&r, &c, &p, img)
	testing.expect(t, mem.compare(want, b.pixels) == 0, "the frame with the image to destroy")

	Destroy :: struct {
		r:   ^Renderer,
		img: Image,
	}
	d := Destroy{&r, img}
	th := thread.create(proc(th: ^thread.Thread) {
		d := (^Destroy)(th.data)
		image_destroy(d.r, d.img)
	})
	th.data = &d
	thread.start(th)
	thread.join(th)
	thread.destroy(th)
	testing.expect_value(t, len(b.retired), 1)

	draw(&r, &c, &p, kept)
	testing.expect_value(t, len(b.retired), 0)
	testing.expect(t, mem.compare(want, b.pixels) == 0, "the frame after the destroy")
}

// A stream's frames through a ring of three backings: the image drawn last
// frame comes back through image_reusable and make_image's `reuse`, and
// every frame draws what fresh images would.
@(test)
test_device_image_stream_reuse :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)
	m: Image_Maker
	testing.expect_value(t, image_maker_init(&m, &r), Error.None)
	defer image_maker_destroy(&m)

	W, H :: u32(16), u32(16)
	px: [W * H * 4]u8
	// Three resting in the ring and the one drawn: four backings in all.
	ring: [3]Image
	ptrs: [4]rawptr
	current: Image
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 16)

	for frame in 0 ..< 24 {
		v := u8(10 + frame * 7)
		for i := 0; i < len(px); i += 4 {
			px[i], px[i + 1], px[i + 2], px[i + 3] = v, 40, 90, 255
		}
		reuse := ring[0]
		ring[0], ring[1], ring[2] = ring[1], ring[2], {}
		img, err := make_image(&m, image_source_rgba(px[:], W, H), {.Premultiplied}, reuse)
		testing.expect_value(t, err, Error.None)
		if frame < 4 {
			ptrs[frame] = img.backing.pixels
		} else {
			testing.expect(t, img.backing.pixels == ptrs[frame % 4], "a reused image keeps its pixels in place")
		}
		// The frames so far drew `current`; the next draws `img`.
		ring[2] = image_reusable(&r, current)
		current = img
		set_size(&c, 16, 16)
		fill_path(&c, &p, paint_image(current, 0, 0, 16, 16, 0))
		renderer_flush(&r, &c)
		testing.expect_value(t, b.pixels[0], v)
	}
	image_destroy(&r, current)
	for img in ring {
		image_destroy(&r, img)
	}
}

// A frame recorded with a slot image draws whichever image each draw names
// for the slot, and nothing of it when the slot is empty or holds another
// size.
@(test)
test_slot_image :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)

	solid :: proc(r: ^Renderer, n: u32, v: u8) -> Image {
		px := make([]u8, n * n * 4, context.temp_allocator)
		for i := 0; i < len(px); i += 4 {
			px[i], px[i + 3] = v, 255
		}
		img, _ := renderer_make_image(r, image_source_rgba(px, n, n), {.Premultiplied})
		return img
	}
	a, a2, small := solid(&r, 4, 50), solid(&r, 4, 200), solid(&r, 2, 90)
	defer {
		image_destroy(&r, a)
		image_destroy(&r, a2)
		image_destroy(&r, small)
	}

	slot := slot_image(0, a.info)
	set_size(&c, 4, 4)
	clear_rect(&c, 0, 0, 4, 4, BLACK)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(&c, &p, paint_image(slot, 0, 0, 4, 4, 0))
	f: Frame
	defer frame_destroy(&f)
	canvas_take(&c, &f)
	testing.expect_value(t, renderer_apply(&r, &f), Error.None)

	for want, i in ([?]u8{50, 200, 0, 0}) {
		slots := [?][]Image{{a}, {a2}, {small}, nil}
		testing.expect_value(t, renderer_draw(&r, &f, slots = slots[i]), Error.None)
		testing.expectf(t, b.pixels[0] == want, "draw %d: %d, want %d", i, b.pixels[0], want)
	}
}

@(test)
test_device_image_filter_target :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)

	W :: u32(32)
	_, mip_err := renderer_create_target(&r, W, W, .RGBA8, {.Premultiplied, .Generate_Mipmaps})
	testing.expect(t, mip_err != nil, "target rejects Generate_Mipmaps")

	src_px: [W * W * 4]u8
	center := (16 * W + 16) * 4
	src_px[center], src_px[center + 1], src_px[center + 2], src_px[center + 3] = 255, 255, 255, 255
	src_id, err1 := renderer_make_image(&r, image_source_rgba(src_px[:], W, W), {.Premultiplied})
	dst_id, err2 := renderer_create_target(&r, W, W, .RGBA8, {.Premultiplied})
	testing.expect(t, err1 == nil && err2 == nil)

	set_size(&c, W, W)
	filter_image(&c, dst_id, Gaussian_Blur{2}, src_id)
	renderer_flush(&r, &c)

	out, rerr := renderer_read_image(&r, dst_id)
	defer delete(out)
	testing.expect_value(t, rerr, Error.None)
	testing.expect(t, out[center + 3] < 200 && out[center + 3] > 0)
	testing.expect(t, out[(16 * W + 18) * 4 + 3] > 0)
	testing.expect_value(t, out[(2 * W + 2) * 4 + 3], u8(0))

	image_destroy(&r, src_id)
	image_destroy(&r, dst_id)
}

@(test)
test_turbulence_lattice_dedup_per_frame :: proc(t: ^testing.T) {
	b: Software_Backend
	software_backend_init(&b)
	defer software_backend_destroy(&b)
	r: Renderer
	renderer_init(&r, software_backend(&b))
	defer renderer_destroy(&r)
	c: Canvas
	canvas_init(&c, renderer_target(&r))
	defer canvas_destroy(&c)

	set_size(&c, 64, 64)
	clear_rect(&c, 0, 0, 64, 64, TRANSPARENT)

	p: Path
	defer path_destroy(&p)
	path_rect(&p, 4, 4, 24, 24)

	prims1 := [?]Filter_Primitive{{op = .Turbulence, base_frequency = {0.05, 0.05}, octaves = 2, seed = 42}}
	prims2 := [?]Filter_Primitive{{op = .Turbulence, base_frequency = {0.08, 0.08}, octaves = 2, seed = 42}}
	prims3 := [?]Filter_Primitive{{op = .Turbulence, base_frequency = {0.05, 0.05}, octaves = 2, seed = 7}}
	f1 := Filter{primitives = prims1[:]}
	f2 := Filter{primitives = prims2[:]}
	f3 := Filter{primitives = prims3[:]}

	for f in ([?]^Filter{&f1, &f2, &f3}) {
		layer_push(&c, {filter = f})
		fill_path(&c, &p, paint_color(WHITE))
		layer_pop(&c)
	}

	frame: Frame
	defer frame_destroy(&frame)
	canvas_take(&c, &frame)
	uploads := 0
	for desc in frame.frame_images {
		if desc.kind == .Upload {
			uploads += 1
		}
	}
	testing.expect_value(t, uploads, 2)
	renderer_render(&r, &frame)
	testing.expect_value(t, len(c.build.layers.frame_lattices), 0)
}
