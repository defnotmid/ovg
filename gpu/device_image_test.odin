package ovg_gpu

import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"

import gpu "deps:oplat/gpu"
import work "deps:oplat/work"
import vg ".."

@(private = "file")
test_device_lock: sync.Mutex

// Serializes Odin's Tracking_Allocator across worker threads during GPU tests
// so allocations made by `Image_Maker` on workers stay leak-checked without racing.
@(private = "file")
Locked_Allocator :: struct {
	backing: mem.Allocator,
	mutex:   sync.Mutex,
}

@(private = "file")
locked_allocator :: proc(la: ^Locked_Allocator) -> mem.Allocator {
	return mem.Allocator{
		procedure = proc(allocator_data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]u8, mem.Allocator_Error) {
			la := (^Locked_Allocator)(allocator_data)
			sync.guard(&la.mutex)
			return la.backing.procedure(la.backing.data, mode, size, alignment, old_memory, old_size, location)
		},
		data = la,
	}
}

@(private = "file")
Gpu_Test_Env :: struct {
	d:  gpu.Device,
	gb: Gpu_Backend,
	r:  vg.Renderer,
	c:  vg.Canvas,
}

@(private = "file")
gpu_test_open :: proc(t: ^testing.T, env: ^Gpu_Test_Env) {
	if err := gpu.device_init(&env.d, {debug = os.get_env("OVG_GPU_DEBUG", context.temp_allocator) != ""}); err != .None {
		testing.fail_now(t, "gpu.device_init failed")
	}
	if err := init(&env.gb, &env.d); err != nil {
		gpu.device_destroy(&env.d)
		testing.fail_now(t, "gpu backend init failed")
	}
	vg.renderer_init(&env.r, backend(&env.gb))
	vg.canvas_init(&env.c, vg.renderer_target(&env.r))
}

@(private = "file")
gpu_test_close :: proc(t: ^testing.T, env: ^Gpu_Test_Env) {
	vg.canvas_destroy(&env.c)
	vg.renderer_destroy(&env.r)
	destroy(&env.gb)
	testing.expect_value(t, env.d.validation_errors, 0)
	gpu.device_destroy(&env.d)
}

@(private = "file")
Gpu_Worker_Args :: struct {
	maker:       ^vg.Image_Maker,
	lock:        ^sync.Mutex,
	ready:       ^[dynamic]Gpu_Made,
	worker_idx:  int,
	worker_cnt:  int,
	total_tasks: int,
}

@(private = "file")
Gpu_Made :: struct {
	img:   vg.Device_Image,
	color: [4]u8,
	index: int,
}

@(private = "file")
gpu_worker_job :: proc(raw: rawptr) {
	args := (^Gpu_Worker_Args)(raw)
	W, H :: u32(32), u32(32)
	px: [W * H * 4]u8
	for i := args.worker_idx; i < args.total_tasks; i += args.worker_cnt {
		col := [4]u8{u8(30 + i * 14), u8(240 - i * 10), 64, 255}
		for o := 0; o < len(px); o += 4 {
			px[o], px[o + 1], px[o + 2], px[o + 3] = col[0], col[1], col[2], col[3]
		}
		flags := vg.Image_Flags{.Premultiplied, .Generate_Mipmaps} if i % 2 == 0 else vg.Image_Flags{.Premultiplied}
		made, err := vg.make_image(args.maker, vg.image_source_rgba(px[:], W, H), flags)
		if err == nil {
			sync.lock(args.lock)
			append(args.ready, Gpu_Made{made, col, i})
			sync.unlock(args.lock)
		}
	}
}

@(test)
test_gpu_device_image_worker_pool :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)
	env.gb.frames_in_flight = 2

	la := Locked_Allocator{backing = context.allocator}
	worker_alloc := locked_allocator(&la)
	N_MAKERS :: 4
	N_TASKS :: 16
	makers: [N_MAKERS]vg.Image_Maker
	for &m in makers {
		testing.expect_value(t, vg.image_maker_init(&m, &env.r, worker_alloc), vg.Error.None)
	}
	defer for &m in makers {
		vg.image_maker_destroy(&m)
	}

	pool: work.Pool
	_ = work.pool_init(&pool, N_MAKERS)
	defer work.pool_destroy(&pool)

	lock: sync.Mutex
	ready := make([dynamic]Gpu_Made)
	defer delete(ready)
	args: [N_MAKERS]Gpu_Worker_Args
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
		jobs[w] = {procedure = gpu_worker_job, data = &args[w]}
		work.spawn(&pool, &jobs[w], .High)
	}

	ids := make([dynamic]vg.Image_Id)
	defer delete(ids)
	p: vg.Path
	defer vg.path_destroy(&p)
	vg.path_rect(&p, 0, 0, 32, 32)
	batch := make([dynamic]Gpu_Made)
	defer delete(batch)
	last_color: [4]u8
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
			id := vg.image_publish(&env.r, item.img)
			testing.expect(t, vg.image_id_valid(id))
			append(&ids, id)
			vg.set_size(&env.c, 32, 32)
			vg.clear_rect(&env.c, 0, 0, 32, 32, vg.TRANSPARENT)
			vg.fill_path(&env.c, &p, vg.paint_image(id, 0, 0, 32, 32, 0))
			vg.renderer_flush(&env.r, &env.c)
			last_color = item.color
			done += 1
		}
	}
	for &j in jobs {
		work.join(&j)
	}
	sc, serr := vg.renderer_screenshot(&env.r)
	defer delete(sc.pixels)
	testing.expect_value(t, serr, vg.Error.None)
	testing.expect_value(t, [4]u8{sc.pixels[0], sc.pixels[1], sc.pixels[2], sc.pixels[3]}, last_color)
	for id in ids {
		vg.image_destroy(&env.r, id)
	}
}

@(test)
test_gpu_device_image_destroy_in_flight :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)
	env.gb.frames_in_flight = 2

	px: [16 * 16 * 4]u8
	for i := 0; i < len(px); i += 4 {
		px[i], px[i + 1], px[i + 3] = 220, 120, 255
	}
	id, err := vg.renderer_make_image(&env.r, vg.image_source_rgba(px[:], 16, 16), {.Premultiplied})
	testing.expect_value(t, err, vg.Error.None)

	p: vg.Path
	defer vg.path_destroy(&p)
	vg.path_rect(&p, 0, 0, 16, 16)
	vg.set_size(&env.c, 16, 16)
	vg.fill_path(&env.c, &p, vg.paint_image(id, 0, 0, 16, 16, 0))
	vg.renderer_flush(&env.r, &env.c)
	vg.image_destroy(&env.r, id)
	testing.expect(t, len(env.gb.retired) <= 1)

	for _ in 0 ..< 4 {
		vg.set_size(&env.c, 16, 16)
		vg.clear_rect(&env.c, 0, 0, 16, 16, vg.rgb(10, 20, 30))
		vg.renderer_flush(&env.r, &env.c)
	}
}

@(test)
test_gpu_device_image_destroy_unpublished :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)

	m: vg.Image_Maker
	testing.expect_value(t, vg.image_maker_init(&m, &env.r), vg.Error.None)
	defer vg.image_maker_destroy(&m)

	px: [16 * 16 * 4]u8
	img, err := vg.make_image(&m, vg.image_source_rgba(px[:], 16, 16), {.Premultiplied, .Generate_Mipmaps})
	testing.expect_value(t, err, vg.Error.None)
	vg.image_destroy(&env.r, img)
}

@(test)
test_gpu_device_image_video_ring_reuse :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)
	env.gb.frames_in_flight = 2

	m: vg.Image_Maker
	testing.expect_value(t, vg.image_maker_init(&m, &env.r), vg.Error.None)
	defer vg.image_maker_destroy(&m)

	W, H :: u32(32), u32(32)
	px: [W * H * 4]u8
	// 3 resting in the FIFO ring + 1 currently published = 4 textures total.
	ring: [3]vg.Device_Image
	handles: [4]u32
	published: vg.Image_Id
	p: vg.Path
	defer vg.path_destroy(&p)
	vg.path_rect(&p, 0, 0, 32, 32)

	last_v: u8
	for frame in 0 ..< 60 {
		v := u8(20 + (frame % 200))
		last_v = v
		for i := 0; i < len(px); i += 4 {
			px[i], px[i + 1], px[i + 2], px[i + 3] = v, 60, 120, 255
		}
		reuse := ring[0]
		ring[0], ring[1], ring[2] = ring[1], ring[2], {}
		img, err := vg.make_image(&m, vg.image_source_rgba(px[:], W, H), {.Premultiplied}, reuse)
		testing.expect_value(t, err, vg.Error.None)
		if frame < 4 {
			handles[frame] = img.backing.handle
		} else {
			testing.expect_value(t, img.backing.handle, handles[frame % 4])
		}
		if frame == 0 {
			published = vg.image_publish(&env.r, img)
		} else {
			prev: vg.Device_Image
			published, prev = vg.image_replace(&env.r, published, img)
			ring[2] = prev
		}
		vg.set_size(&env.c, 32, 32)
		vg.fill_path(&env.c, &p, vg.paint_image(published, 0, 0, 32, 32, 0))
		vg.renderer_flush(&env.r, &env.c)
	}
	sc, serr := vg.renderer_screenshot(&env.r)
	defer delete(sc.pixels)
	testing.expect_value(t, serr, vg.Error.None)
	testing.expect_value(t, sc.pixels[0], last_v)

	vg.image_destroy(&env.r, published)
	for img in ring {
		vg.image_destroy(&env.r, img)
	}
}

@(test)
test_gpu_device_image_stale_info_skipped :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)

	m: vg.Image_Maker
	testing.expect_value(t, vg.image_maker_init(&m, &env.r), vg.Error.None)
	defer vg.image_maker_destroy(&m)

	small: [8 * 8 * 4]u8
	for i := 0; i < len(small); i += 4 {
		small[i + 1], small[i + 3] = 255, 255 // green
	}
	big: [16 * 16 * 4]u8
	for i := 0; i < len(big); i += 4 {
		big[i + 2], big[i + 3] = 255, 255 // blue
	}
	img1, _ := vg.make_image(&m, vg.image_source_rgba(small[:], 8, 8), {.Premultiplied})
	id1 := vg.image_publish(&env.r, img1)

	vg.set_size(&env.c, 16, 16)
	vg.clear_rect(&env.c, 0, 0, 16, 16, vg.rgb(255, 0, 0))
	p: vg.Path
	defer vg.path_destroy(&p)
	vg.path_rect(&p, 0, 0, 16, 16)
	vg.fill_path(&env.c, &p, vg.paint_image(id1, 0, 0, 16, 16, 0))
	f_old: vg.Frame
	vg.canvas_take(&env.c, &f_old)
	defer vg.frame_destroy(&f_old)

	img2, _ := vg.make_image(&m, vg.image_source_rgba(big[:], 16, 16), {.Premultiplied})
	id2, prev := vg.image_replace(&env.r, id1, img2)
	vg.image_destroy(&env.r, prev)

	vg.renderer_render(&env.r, &f_old)
	sc1, _ := vg.renderer_screenshot(&env.r)
	defer delete(sc1.pixels)
	testing.expect_value(t, [4]u8{sc1.pixels[0], sc1.pixels[1], sc1.pixels[2], sc1.pixels[3]}, [4]u8{255, 0, 0, 255})

	vg.clear_rect(&env.c, 0, 0, 16, 16, vg.rgb(255, 0, 0))
	vg.fill_path(&env.c, &p, vg.paint_image(id2, 0, 0, 16, 16, 0))
	vg.renderer_flush(&env.r, &env.c)
	sc2, _ := vg.renderer_screenshot(&env.r)
	defer delete(sc2.pixels)
	testing.expect_value(t, [4]u8{sc2.pixels[0], sc2.pixels[1], sc2.pixels[2], sc2.pixels[3]}, [4]u8{0, 0, 255, 255})
}

@(test)
test_gpu_device_image_filter_target :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)

	W :: u32(32)
	_, mip_err := vg.renderer_create_target(&env.r, W, W, .RGBA8, {.Premultiplied, .Generate_Mipmaps})
	testing.expect(t, mip_err != nil)

	src_px: [W * W * 4]u8
	center := (16 * W + 16) * 4
	src_px[center], src_px[center + 1], src_px[center + 2], src_px[center + 3] = 255, 255, 255, 255
	src_id, err1 := vg.renderer_make_image(&env.r, vg.image_source_rgba(src_px[:], W, W), {.Premultiplied})
	dst_id, err2 := vg.renderer_create_target(&env.r, W, W, .RGBA8, {.Premultiplied})
	testing.expect(t, err1 == nil && err2 == nil)

	vg.set_size(&env.c, W, W)
	vg.filter_image(&env.c, dst_id, vg.Gaussian_Blur{2}, src_id)
	vg.renderer_flush(&env.r, &env.c)

	testing.expect(t, image_store_texture(&env.r.images, dst_id) != 0)
	wrapped := wrap_texture(image_store_texture(&env.r.images, dst_id), {flags = {.Premultiplied}, width = W, height = W, format = .RGBA8})
	wid := vg.image_publish(&env.r, wrapped)
	testing.expect(t, image_store_texture(&env.r.images, wid) == image_store_texture(&env.r.images, dst_id))
	vg.image_destroy(&env.r, wid)

	out, rerr := vg.renderer_read_image(&env.r, dst_id)
	defer delete(out)
	testing.expect_value(t, rerr, vg.Error.None)
	testing.expect(t, out[center + 3] < 200 && out[center + 3] > 0)
	testing.expect(t, out[(16 * W + 18) * 4 + 3] > 0)
	testing.expect_value(t, out[(2 * W + 2) * 4 + 3], u8(0))

	vg.image_destroy(&env.r, src_id)
	vg.image_destroy(&env.r, dst_id)
}

// Frames recorded one after another into a host's recorder, as a window or
// an encoder records them: what each frame lets go of is freed once the
// host has submitted the frames before it, not kept until the host stops.
@(test)
test_gpu_host_frames_free_retired :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)

	W, H :: u32(16), u32(16)
	tex, terr := gpu.texture_create(&env.d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}})
	if terr != .None {
		testing.fail_now(t, "host texture")
	}
	defer gpu.texture_destroy(&env.d, tex)

	host: gpu.Recorder
	if gpu.recorder_init(&env.d, &host) != .None {
		testing.fail_now(t, "host recorder")
	}
	defer gpu.recorder_destroy(&host)

	gpu.begin(&host)
	gpu.texture_init(&host, tex)
	_ = gpu.wait(&env.d, gpu.submit(&host))
	out := Output{texture = tex, format = .RGBA8_Unorm, width = W, height = H, recorder = &host}

	px: [W * H * 4]u8
	for i := 0; i < len(px); i += 4 {
		px[i], px[i + 2], px[i + 3] = 200, 90, 255
	}
	p: vg.Path
	defer vg.path_destroy(&p)
	vg.path_rect(&p, 0, 0, f32(W), f32(H))
	FRAMES :: 24
	for _ in 0 ..< FRAMES {
		_ = gpu.wait(&env.d, host.point)
		gpu.begin(&host)
		id, err := vg.renderer_make_image(&env.r, vg.image_source_rgba(px[:], W, H), {.Premultiplied})
		testing.expect_value(t, err, vg.Error.None)
		vg.set_size(&env.c, W, H)
		vg.fill_path(&env.c, &p, vg.paint_image(id, 0, 0, f32(W), f32(H), 0))
		vg.renderer_flush(&env.r, &env.c, output(&out))
		_ = gpu.submit(&host)
		vg.image_destroy(&env.r, id)
	}
	_ = gpu.wait(&env.d, host.point)
	// Only what the host frames still in the ring may read waits: one image
	// a frame for those, and the one let go of after the last.
	testing.expectf(t, len(env.gb.retired) <= env.gb.slot_count + 1, "%d retired after %d host frames, ring of %d", len(env.gb.retired), FRAMES, env.gb.slot_count)
}

// Frames that upload nothing but copy their own shape words into the store,
// submitted back to back from two host recorders: each copy overwrites the
// words the frame before drew with, so the frame's head barrier must order
// it after that frame's reads (Metal runs consecutive submits' untracked
// work together, and the frame before read the new words).
@(test)
test_gpu_store_copy_waits_for_earlier_frames :: proc(t: ^testing.T) {
	sync.guard(&test_device_lock)
	env: Gpu_Test_Env
	gpu_test_open(t, &env)
	defer gpu_test_close(t, &env)

	W, H :: u32(32), u32(32)
	tex, terr := gpu.texture_create(&env.d, {width = W, height = H, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}})
	if terr != .None {
		testing.fail_now(t, "host texture")
	}
	defer gpu.texture_destroy(&env.d, tex)

	hosts: [2]gpu.Recorder
	for &h in hosts {
		if gpu.recorder_init(&env.d, &h) != .None {
			testing.fail_now(t, "host recorder")
		}
	}
	defer for &h in hosts {
		_ = gpu.wait(&env.d, h.point)
		gpu.recorder_destroy(&h)
	}
	gpu.begin(&hosts[0])
	gpu.texture_init(&hosts[0], tex)
	_ = gpu.wait(&env.d, gpu.submit(&hosts[0]))

	p: vg.Path
	defer vg.path_destroy(&p)
	FRAMES :: 8
	for f in 0 ..< FRAMES {
		h := &hosts[f % 2]
		_ = gpu.wait(&env.d, h.point)
		gpu.begin(h)
		vg.path_reset(&p)
		vg.path_move_to(&p, 2, 2)
		vg.path_quad_to(&p, f32(W) - 2, f32(4 + f), 2, f32(H) - 2)
		vg.path_close(&p)
		vg.set_size(&env.c, W, H)
		vg.fill_path(&env.c, &p, vg.paint_color({1, 0.5, 0.25, 1}))
		out := Output{texture = tex, format = .RGBA8_Unorm, width = W, height = H, recorder = h}
		testing.expect_value(t, vg.renderer_flush(&env.r, &env.c, output(&out)), vg.Error.None)
		_ = gpu.submit(h)
		if f > 0 {
			stats := env.gb.stats
			testing.expectf(t, stats.shape_upload_words > 0, "frame %d copied no shape words", f)
			// The head's barrier, then the first pass's.
			testing.expectf(t, stats.barriers >= 2, "frame %d: %d barriers", f, stats.barriers)
		}
	}
}
