package ovg

import "core:sync"
import "core:testing"
import "core:thread"

import work "deps:oplat/work"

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
	img:   Device_Image,
	color: [4]u8,
	index: int,
}

@(private = "file")
sw_worker_job :: proc(raw: rawptr) {
	args := (^Sw_Worker_Args)(raw)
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
test_device_image_worker_pool :: proc(t: ^testing.T) {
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

	pool: work.Pool
	_ = work.pool_init(&pool, N_MAKERS)
	defer work.pool_destroy(&pool)

	lock: sync.Mutex
	ready := make([dynamic]Sw_Made)
	defer delete(ready)
	args: [N_MAKERS]Sw_Worker_Args
	jobs: [N_MAKERS]work.Job
	for w in 0 ..< N_MAKERS {
		args[w] = {
			maker       = &makers[w],
			lock        = &lock,
			ready       = &ready,
			worker_idx  = w,
			worker_cnt  = N_MAKERS,
			total_tasks = N_TASKS,
		}
		jobs[w] = {procedure = sw_worker_job, data = &args[w]}
		work.spawn(&pool, &jobs[w], .High)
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
			id := image_publish(&r, item.img)
			testing.expect(t, image_id_valid(id))
			set_size(&c, 16, 16)
			clear_rect(&c, 0, 0, 16, 16, TRANSPARENT)
			fill_path(&c, &p, paint_image(id, 0, 0, 16, 16, 0))
			renderer_flush(&r, &c)
			testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, item.color)
			image_destroy(&r, id)
			done += 1
		}
	}
	for &j in jobs {
		work.join(&j)
	}
}

@(test)
test_device_image_destroy_unpublished :: proc(t: ^testing.T) {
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

@(test)
test_device_image_destroy_after_frame_queued :: proc(t: ^testing.T) {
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
	id, err := renderer_make_image(&r, image_source_rgba(px[:], 4, 4), {.Premultiplied})
	testing.expect_value(t, err, Error.None)

	set_size(&c, 8, 8)
	clear_rect(&c, 0, 0, 8, 8, TRANSPARENT)
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 4, 4)
	fill_path(&c, &p, paint_image(id, 0, 0, 4, 4, 0))
	f: Frame
	canvas_take(&c, &f)
	defer frame_destroy(&f)

	renderer_render(&r, &f)
	testing.expect_value(t, b.pixels[0], u8(200))
	image_destroy(&r, id)
	_, still_there := image_store_get(&r.images, id)
	testing.expect(t, !still_there)
}

@(test)
test_device_image_video_ring_reuse :: proc(t: ^testing.T) {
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
	// 3 resting in the FIFO ring + 1 currently published = 4 buffers total.
	ring: [3]Device_Image
	ptrs: [4]rawptr
	published: Image_Id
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
			ptrs[frame] = raw_data(img.backing.pixels)
		} else {
			testing.expect(t, raw_data(img.backing.pixels) == ptrs[frame % 4], "software reuse keeps buffer in place")
		}
		if frame == 0 {
			published = image_publish(&r, img)
		} else {
			prev: Device_Image
			published, prev = image_replace(&r, published, img)
			ring[2] = prev
		}
		set_size(&c, 16, 16)
		fill_path(&c, &p, paint_image(published, 0, 0, 16, 16, 0))
		renderer_flush(&r, &c)
		testing.expect_value(t, b.pixels[0], v)
	}
	image_destroy(&r, published)
	for img in ring {
		image_destroy(&r, img)
	}
}

@(test)
test_device_image_stale_info_skipped :: proc(t: ^testing.T) {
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

	small: [8 * 8 * 4]u8
	for i := 0; i < len(small); i += 4 {
		small[i + 1], small[i + 3] = 255, 255 // green
	}
	big: [16 * 16 * 4]u8
	for i := 0; i < len(big); i += 4 {
		big[i + 2], big[i + 3] = 255, 255 // blue
	}
	img1, _ := make_image(&m, image_source_rgba(small[:], 8, 8), {.Premultiplied})
	id1 := image_publish(&r, img1)

	set_size(&c, 16, 16)
	clear_rect(&c, 0, 0, 16, 16, rgb(255, 0, 0))
	p: Path
	defer path_destroy(&p)
	path_rect(&p, 0, 0, 16, 16)
	fill_path(&c, &p, paint_image(id1, 0, 0, 16, 16, 0))
	f_old: Frame
	canvas_take(&c, &f_old)
	defer frame_destroy(&f_old)

	// Replace with different size before f_old renders.
	img2, _ := make_image(&m, image_source_rgba(big[:], 16, 16), {.Premultiplied})
	id2, prev := image_replace(&r, id1, img2)
	image_destroy(&r, prev)

	renderer_render(&r, &f_old)
	// Draw of stale id1 must be skipped: red background stays untouched.
	testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, [4]u8{255, 0, 0, 255})

	// Drawing with the updated id2 draws the new blue image.
	clear_rect(&c, 0, 0, 16, 16, rgb(255, 0, 0))
	fill_path(&c, &p, paint_image(id2, 0, 0, 16, 16, 0))
	renderer_flush(&r, &c)
	testing.expect_value(t, [4]u8{b.pixels[0], b.pixels[1], b.pixels[2], b.pixels[3]}, [4]u8{0, 0, 255, 255})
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
