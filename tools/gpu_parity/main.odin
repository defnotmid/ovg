// Renders the shared scenes with the software backend and oplat's gpu/
// backend (gpu/, on a device of its own) and compares the pixels. Writes
// `<scene>_sw.png`, `<scene>_gpu.png` and `<scene>_diff.png` into the output
// directory. Each scene is drawn again with motion blur: its pixels must not
// change, and its velocity and nearness must match between the backends
// (the motion scene's written as `motion_velocity_{sw,gpu}.png`). The truth
// scenes are held to their exact answers on both.
//
//     odin run tools/gpu_parity -collection:deps=.. -- [out_dir]
package gpu_parity

import "core:fmt"
import "core:os"
import "core:slice"

import image "deps:oicut/image"
import gpu "deps:oplat/gpu"

import vg "../.."
import vgg "../../gpu"
import "../scene_truth"
import "../scenes"

main :: proc() {
	out_dir := os.args[1] if len(os.args) > 1 else "parity_out"
	os.make_directory(out_dir)

	// OVG_GPU_DEBUG=1: on a device with validation (Vulkan's layer; on
	// Metal set MTL_DEBUG_LAYER=1 too), its errors counted at the end.
	device: gpu.Device
	if err := gpu.device_init(&device, {debug = os.get_env("OVG_GPU_DEBUG", context.temp_allocator) != ""}); err != .None {
		fmt.eprintln("gpu device failed:", err, device.missing)
		os.exit(2)
	}
	defer gpu.device_destroy(&device)
	g: vgg.Gpu_Backend
	if err := vgg.init(&g, &device); err != nil {
		fmt.eprintln("gpu backend init failed:", err)
		os.exit(2)
	}
	defer vgg.destroy(&g)
	fmt.println("gpu device:", device.name)

	sw: vg.Software_Backend
	vg.software_backend_init(&sw)
	defer vg.software_backend_destroy(&sw)

	sw_canvas, gpu_canvas: vg.Canvas
	vg.canvas_init(&sw_canvas, vg.software_backend(&sw))
	vg.canvas_init(&gpu_canvas, vgg.backend(&g))
	defer vg.canvas_destroy(&sw_canvas)
	defer vg.canvas_destroy(&gpu_canvas)
	sw_res, gpu_res: scenes.Resources
	scenes.setup(&sw_canvas, &sw_res)
	scenes.setup(&gpu_canvas, &gpu_res)
	defer scenes.resources_destroy(&sw_canvas, &sw_res)
	defer scenes.resources_destroy(&gpu_canvas, &gpu_res)

	failed := truth_check(&sw_canvas, &gpu_canvas)
	for scene in scenes.ALL {
		a := draw(&sw_canvas, scene, &sw_res, false)
		b := draw(&gpu_canvas, scene, &gpu_res, false)
		d := scenes.compare(a, b)
		if !scenes.report(out_dir, scene.name, "sw", "gpu", a, b, d) {
			failed += 1
		}
		delete(d.image)
		if !motion_check(out_dir, scene, &sw, &g, &sw_canvas, &gpu_canvas, &sw_res, &gpu_res, a, b) {
			failed += 1
		}
		delete(a)
		delete(b)
	}
	// A caller-owned output texture, once submitted by the backend and once
	// recorded into the caller's recorder, which the caller submits.
	tex, terr := gpu.texture_create(g.device, {width = scenes.W, height = scenes.H, format = .RGBA8_Unorm, usage = {.Color_Target, .Sampled}})
	if terr != .None {
		fmt.eprintln("output texture:", terr)
		os.exit(2)
	}
	defer gpu.texture_destroy(g.device, tex)
	host: gpu.Recorder
	if gpu.recorder_init(g.device, &host) != .None {
		fmt.eprintln("host recorder failed")
		os.exit(2)
	}
	defer gpu.recorder_destroy(&host)
	scenes.draw_frame(&sw_canvas, scenes.ALL[0], &sw_res)
	vg.flush(&sw_canvas)
	a, _ := vg.screenshot(&sw_canvas)
	defer delete(a.pixels)
	for caller_submits in ([2]bool{false, true}) {
		out := vgg.Output {
			texture = tex,
			format  = .RGBA8_Unorm,
			width   = scenes.W,
			height  = scenes.H,
		}
		if caller_submits {
			_ = gpu.wait(g.device, host.point)
			gpu.begin(&host)
			out.recorder = &host
		}
		scenes.draw_frame(&gpu_canvas, scenes.ALL[0], &gpu_res)
		vg.flush(&gpu_canvas, vgg.output(&out))
		if caller_submits {
			_ = gpu.submit(&host)
		}
		// The backend doesn't read a caller's texture back: it may be a
		// window's image, which nothing copies from.
		if _, serr := vg.screenshot(&gpu_canvas); serr != .Unsupported_Operation {
			fmt.println("screenshot after a frame into an Output:", serr, "(want Unsupported_Operation)")
			failed += 1
		}
		b, _ := vgg.read_texture(&g, {texture = tex, format = .RGBA8_Unorm, width = scenes.W, height = scenes.H})
		d := scenes.compare(a.pixels, b)
		if !scenes.report(out_dir, "output_host" if caller_submits else "output", "sw", "gpu", a.pixels, b, d) {
			failed += 1
		}
		delete(d.image)
		delete(b)
	}
	if !in_flight_check(out_dir, &g, &gpu_canvas, &gpu_res, tex, &host, a.pixels) {
		failed += 1
	}
	if !update_check(&g, &gpu_canvas) {
		failed += 1
	}

	total := 2 * len(scenes.ALL) + 4
	if device.validation_errors > 0 {
		fmt.println("validation errors:", device.validation_errors)
		failed += 1
	}
	fmt.printfln("%d/%d checks match (images in %s)", total - failed, total, out_dir)
	if failed > 0 {
		os.exit(1)
	}
}

// frames_in_flight changed between frames, both up and down, with frames
// recorded into the caller's recorder (which the caller submits after the
// flush) and into the backend's own: a change never settles the frame
// just recorded, which onimite's encoder and preview hit when they set it
// before their first frame, and the last frame still draws the scene.
in_flight_check :: proc(out_dir: string, g: ^vgg.Gpu_Backend, c: ^vg.Canvas, res: ^scenes.Resources, tex: gpu.Texture, host: ^gpu.Recorder, want: []u8) -> bool {
	for n in ([?]int{2, 1, 3, 0, 2, 0}) {
		g.frames_in_flight = n
		for caller_submits in ([2]bool{true, false}) {
			out := vgg.Output {
				texture = tex,
				format  = .RGBA8_Unorm,
				width   = scenes.W,
				height  = scenes.H,
			}
			if caller_submits {
				_ = gpu.wait(g.device, host.point)
				gpu.begin(host)
				out.recorder = host
			}
			scenes.draw_frame(c, scenes.ALL[0], res)
			vg.flush(c, vgg.output(&out))
			if caller_submits {
				_ = gpu.submit(host)
			}
		}
	}
	b, _ := vgg.read_texture(g, {texture = tex, format = .RGBA8_Unorm, width = scenes.W, height = scenes.H})
	defer delete(b)
	d := scenes.compare(want, b)
	defer delete(d.image)
	ok := scenes.report(out_dir, "in_flight", "sw", "gpu", want, b, d)

	// A fresh backend asked for 3 frames in flight before its first frame,
	// its ring at 2 slots: the ring grows before the wait reads the slot 3
	// frames back.
	fresh: vgg.Gpu_Backend
	if err := vgg.init(&fresh, g.device); err != nil {
		fmt.println("fresh backend:", err)
		return false
	}
	defer vgg.destroy(&fresh)
	fc: vg.Canvas
	vg.canvas_init(&fc, vgg.backend(&fresh))
	defer vg.canvas_destroy(&fc)
	fres: scenes.Resources
	scenes.setup(&fc, &fres)
	defer scenes.resources_destroy(&fc, &fres)
	fresh.frames_in_flight = 3
	for _ in 0 ..< 2 {
		scenes.draw_frame(&fc, scenes.ALL[0], &fres)
		vg.flush(&fc)
	}
	shot, _ := vg.screenshot(&fc)
	defer delete(shot.pixels)
	fd := scenes.compare(want, shot.pixels)
	defer delete(fd.image)
	return scenes.report(out_dir, "in_flight_fresh", "sw", "gpu", want, shot.pixels, fd) && ok
}

// An update waits for the next frame's head, so an image read back right
// after it, with no frame between, still reads what was updated: whole,
// then a part over it.
update_check :: proc(g: ^vgg.Gpu_Backend, c: ^vg.Canvas) -> bool {
	px, part: [16 * 16 * 4]u8
	for &v, i in px {
		v = u8(i * 7)
	}
	for &v in part {
		v = 200
	}
	id, _ := vg.create_image(c, vg.image_source_rgba(px[:], 16, 16))
	defer vg.delete_image(c, id)
	vg.update_image(c, id, vg.image_source_rgba(part[:], 8, 8), 4, 4)
	want := px
	for y in 4 ..< 12 {
		for x in 4 ..< 12 {
			for k in 0 ..< 4 {
				want[(y * 16 + x) * 4 + k] = 200
			}
		}
	}
	got, err := vg.read_image(c, id)
	defer delete(got)
	if err != nil || !slice.equal(got, want[:]) {
		fmt.println("FAIL update_check:", err)
		return false
	}
	return true
}

// Scenes with known answers (tools/scene_truth), drawn through
// vg.draw_scene on both backends, each held to its exact truth within
// TRUTH_LEVELS: coverage as exact areas, composites and masks as their
// formulas. Returns the cases a backend failed.
truth_check :: proc(sw_canvas, gpu_canvas: ^vg.Canvas) -> int {
	TRUTH_LEVELS :: 1
	failed := 0
	canvases := [2]^vg.Canvas{sw_canvas, gpu_canvas}
	names := [2]string{"sw", "gpu"}
	for cs in scene_truth.CASES {
		worst: [2]f32
		for c, k in canvases {
			vg.set_size(c, scenes.W, scenes.H)
			s: vg.Scene
			vg.scene_init(&s)
			cs.build(&s)
			if p := vg.draw_scene(c, &s); p.error != .None {
				fmt.printf("truth %-20s %s: not recorded: %v\n", cs.name, names[k], p)
				failed += 1
			}
			vg.flush(c)
			shot, err := vg.screenshot(c)
			if err != nil {
				fmt.eprintln("screenshot failed:", err)
				os.exit(2)
			}
			worst[k] = cs.worst(shot.pixels, int(shot.width))
			delete(shot.pixels)
			vg.scene_destroy(&s)
		}
		ok := worst[0] <= TRUTH_LEVELS && worst[1] <= TRUTH_LEVELS
		fmt.printf("truth %-20s sw %.2f, gpu %.2f levels from exact  %s\n", cs.name, worst[0], worst[1], "ok" if ok else "MISMATCH")
		if !ok {
			failed += 1
		}
	}
	return failed
}

draw :: proc(c: ^vg.Canvas, scene: scenes.Scene, r: ^scenes.Resources, motion: bool) -> []u8 {
	vg.canvas_motion_blur(c, motion)
	scenes.draw_frame(c, scene, r)
	vg.flush(c)
	shot, err := vg.screenshot(c)
	if err != nil {
		fmt.eprintln("screenshot failed:", err)
		os.exit(2)
	}
	return shot.pixels
}

// The scene drawn with motion blur: the same pixels as without (`a`, `b`),
// and the same velocity and nearness on both backends, each within
// MOTION_TOLERANCE, plus MOTION_RELATIVE of its size (the GPU blends twins
// in 16-bit floats), plus MOTION_COVERAGE of the frame's largest (where the
// backends' coverage differs by a few 8-bit steps, as their pixels may).
motion_check :: proc(out_dir: string, scene: scenes.Scene, sw: ^vg.Software_Backend, g: ^vgg.Gpu_Backend, sw_canvas, gpu_canvas: ^vg.Canvas, sw_res, gpu_res: ^scenes.Resources, a, b: []u8) -> bool {
	MOTION_TOLERANCE :: 0.02
	MOTION_RELATIVE :: 0.01
	MOTION_COVERAGE :: 4.0 / 255
	a2 := draw(sw_canvas, scene, sw_res, true)
	defer delete(a2)
	b2 := draw(gpu_canvas, scene, gpu_res, true)
	defer delete(b2)
	same := string(a) == string(a2) && string(b) == string(b2)
	v, n := vg.software_backend_velocity(sw)
	vt, nt := vgg.velocity_textures(g)
	if len(v) != scenes.W * scenes.H || vt == 0 || nt == 0 {
		fmt.printfln("%-10s motion: no velocity  MISMATCH", scene.name)
		return false
	}
	gv, _ := vgg.read_texture(g, {texture = vt, format = .RG16_Float, width = scenes.W, height = scenes.H})
	defer delete(gv)
	gn, _ := vgg.read_texture(g, {texture = nt, format = .R16_Float, width = scenes.W, height = scenes.H})
	defer delete(gn)
	// The GPU's halves as floats.
	half :: proc(b: []u8, i: int) -> f32 {
		return f32(transmute(f16)(u16(b[2 * i]) | u16(b[2 * i + 1]) << 8))
	}
	q := make([]vg.Vec2, len(v))
	defer delete(q)
	m := make([]f32, len(n))
	defer delete(m)
	for i in 0 ..< len(v) {
		q[i], m[i] = {half(gv, 2 * i), half(gv, 2 * i + 1)}, half(gn, i)
	}
	most, nearest: f32
	for i in 0 ..< len(v) {
		most, nearest = max(most, abs(v[i].x), abs(v[i].y)), max(nearest, n[i])
	}
	worst_v, worst_n: f32
	over, first := 0, -1
	for i in 0 ..< len(v) {
		dv := max(abs(q[i].x - v[i].x), abs(q[i].y - v[i].y))
		dn := abs(m[i] - n[i])
		worst_v, worst_n = max(worst_v, dv), max(worst_n, dn)
		if dv > MOTION_TOLERANCE + MOTION_RELATIVE * max(abs(v[i].x), abs(v[i].y)) + MOTION_COVERAGE * most || dn > MOTION_TOLERANCE + MOTION_RELATIVE * n[i] + MOTION_COVERAGE * nearest {
			over += 1
			first = i if first < 0 else first
		}
	}
	ok := same && over == 0
	fmt.printfln("%-10s motion: pixels %s, velocity up to %.2f px (diff %.4f), nearness up to %.1f (diff %.4f), beyond tolerance %d  %s", scene.name, "same" if same else "CHANGED", most, worst_v, nearest, worst_n, over, "ok" if ok else "MISMATCH")
	if first >= 0 {
		fmt.printfln("    first at (%d, %d): software %v %v, GPU %v %v", first % scenes.W, first / scenes.W, v[first], n[first], q[first], m[first])
	}
	if scene.name == "motion" || !ok {
		show(fmt.tprintf("%s/%s_velocity_sw.png", out_dir, scene.name), v, n)
		show(fmt.tprintf("%s/%s_velocity_gpu.png", out_dir, scene.name), q, m)
	}
	return ok
}

// Velocity as colour: 128 plus 8 per pixel of motion in red and green,
// nearness times 12 in blue.
show :: proc(path: string, v: []vg.Vec2, n: []f32) {
	px := make([]u8, scenes.W * scenes.H * 4)
	defer delete(px)
	for i in 0 ..< scenes.W * scenes.H {
		px[4 * i] = u8(clamp(128 + 8 * v[i].x, 0, 255))
		px[4 * i + 1] = u8(clamp(128 + 8 * v[i].y, 0, 255))
		px[4 * i + 2] = u8(clamp(12 * n[i], 0, 255))
		px[4 * i + 3] = 255
	}
	image.write_png(path, px, scenes.W, scenes.H)
}
