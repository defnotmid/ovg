package ovg_gpu

import "base:runtime"
import "core:math"
import "core:mem"
import "core:slice"

import gpu "deps:oplat/gpu"
import work "deps:oplat/work"
import vg ".."

// A frame is planned, laid out, then recorded. Planning turns the commands
// into rows (one GPU operation each), adding the quads and blocks of
// clears, filters and the motion passes after the frame's paints. The
// layout sizes every table the frame reads (paint rows and quad blocks,
// states, shape instances and group records, motions, quads) and writes
// each once, by index, into the current slot's slab, after the uploads
// staged there. Recording orders earlier work with a barrier, clears new
// textures and copies the uploads and the store's new words, then merges
// neighbouring rows that share a pipeline, textures, scissor and target
// into one draw, each draw's push block pointing at the tables. Shape rows
// aren't scissored: each instance carries its scissor's pixels, which the
// shader keeps to where the instance's quad reaches out of them, so
// instances under any scissors draw together.

Pipeline_Key :: struct {
	blend:  vg.Composite_Operation_State,
	format: gpu.Format,
	// The fragment shader: the shape ones (shapes.glsl) pull their
	// instances, the others draw quads.
	frag:   Frag,
	// A second colour target's format (Invalid: none): a twinned target's
	// velocity twin (TWIN_FORMAT, the shader's motion variant), or the
	// resolve's nearness.
	second: gpu.Format,
}

#assert(int(gpu.Blend_Factor.Src_Alpha_Saturate) == int(vg.Blend_Factor.Src_Alpha_Saturate) && int(gpu.Blend_Factor.One_Minus_Dst_Alpha) == int(vg.Blend_Factor.One_Minus_Dst_Alpha))

// A filter pass's block (`vg.Filter_Pass.paint`).
Filter_Block :: [14][4]f32

// A quad as quad.vert pulls it (shaders/push.glsl): its corners in drawing
// coordinates, its texture coordinates there, and its block's first vec4 in
// the paint table.
Quad_Row :: struct {
	rect:  [4]f32,
	uv:    [4]f32,
	block: u32,
}

// The push blocks of the quad and shape units (shaders/push.glsl).
Quad_Draw :: struct {
	quads:     gpu.Gpu_Ptr,
	paints:    gpu.Gpu_Ptr,
	view:      [4]f32,
	tex:       gpu.Texture,
	tex_smp:   gpu.Sampler,
	glyphtex:  gpu.Texture,
	glyph_smp: gpu.Sampler,
}

Shape_Draw :: struct {
	instances: gpu.Gpu_Ptr,
	paints:    gpu.Gpu_Ptr,
	shapes:    gpu.Gpu_Ptr,
	states:    gpu.Gpu_Ptr,
	motions:   gpu.Gpu_Ptr,
	view:      [4]f32,
	tex:       gpu.Texture,
	tex_smp:   gpu.Sampler,
	glyphtex:  gpu.Texture,
	glyph_smp: gpu.Sampler,
}

#assert(size_of(Quad_Draw) == 48 && size_of(Shape_Draw) == 72)

// A texture a draw samples, and its sampler (0, 0: the table's zeros).
Binding :: struct {
	texture: gpu.Texture,
	sampler: gpu.Sampler,
}

Row_Kind :: enum u8 {
	// The planner's quads `verts` (clears, filters) into `target`.
	Draw,
	// Shape instances `verts` (a range of the frame's shapes), one quad
	// each.
	Shapes,
	// `textures[0]`'s texture copied into `target`.
	Copy,
	// A custom program over `target` (`program`).
	Program,
}

// One GPU operation of the frame.
Row :: struct {
	kind:     Row_Kind,
	target:   Image,
	// The second colour target (`Pipeline_Key.second`; texture 0: none).
	second:   Image,
	// Drawing coordinates of the target's top-left pixel.
	origin:   [2]i32,
	key:      Pipeline_Key,
	textures: [2]Binding,
	scissor:  gpu.Rect,
	// The planner's quad rows, or for Shapes instances.
	verts:    vg.Range,
	// Filter passes run in a render pass of their own.
	own_pass: bool,
	program:  ^vg.Program_Run,
	// A program row's backend program (Backend_Frame.programs).
	backend_program: vg.Backend_Program,
}

// Where a frame's tables lie in its slot's slab (render's layout).
@(private = "file")
Tables :: struct {
	paints, states, instances, motions, quads, bytes: gpu.Gpu_Ptr,
}

// Conservative fractional-scissor edge bit check per shape instance.
@(private = "file")
shape_frac_bits :: proc "contextless" (si: ^vg.Shader_Instance, box: [4]f32) -> u32 {
	lo_x, lo_y := si.bounds[0] - si.t[2], si.bounds[1] - si.t[3]
	hi_x, hi_y := si.bounds[2] + si.t[2], si.bounds[3] + si.t[3]
	c0_x := si.m[0] * lo_x + si.m[2] * lo_y + si.t[0]
	c0_y := si.m[1] * lo_x + si.m[3] * lo_y + si.t[1]
	ex_x, ex_y := si.m[0] * (hi_x - lo_x), si.m[1] * (hi_x - lo_x)
	ey_x, ey_y := si.m[2] * (hi_y - lo_y), si.m[3] * (hi_y - lo_y)
	qmin_x := min(c0_x, c0_x + ex_x, c0_x + ey_x, c0_x + ex_x + ey_x)
	qmin_y := min(c0_y, c0_y + ex_y, c0_y + ey_y, c0_y + ex_y + ey_y)
	qmax_x := max(c0_x, c0_x + ex_x, c0_x + ey_x, c0_x + ex_x + ey_x)
	qmax_y := max(c0_y, c0_y + ex_y, c0_y + ey_y, c0_y + ex_y + ey_y)
	if qmin_x - 1 >= box[0] && qmin_y - 1 >= box[1] && qmax_x + 1 <= box[2] && qmax_y + 1 <= box[3] {
		return 16
	}
	return 24
}

// A frame on a lost device (gpu.lost) records nothing and says so; one
// lost while it was recorded or waited for says so too. The waits on a
// lost device return at once, so nothing blocks on it.
@(private)
gpu_render :: proc(data: rawptr, out: vg.Render_Output, images: ^vg.Image_Store, frame: vg.Backend_Frame) -> vg.Error {
	// One thread records a frame: lane 0 of the lanes that called the
	// render.
	if lane, _ := work.lane_here(); lane != 0 {
		return nil
	}
	b := (^Gpu_Backend)(data)
	if gpu.lost(b.device) {
		return .Device_Lost
	}
	gpu_render_frame(data, out, images, frame)
	return .Device_Lost if gpu.lost(b.device) else nil
}

@(private = "file")
gpu_render_frame :: proc(data: rawptr, out: vg.Render_Output, images: ^vg.Image_Store, frame: vg.Backend_Frame) {
	// What this puts on the temp allocator goes when it returns.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b := (^Gpu_Backend)(data)
	o := (^Output)(uintptr(out))
	b.frame += 1
	b.stats = {shape_instances = len(frame.shapes)}
	evict_textures(b, &b.scratch)
	evict_textures(b, &b.twins)
	evict_textures(b, &b.target_pool)
	evict_textures(b, &b.upload_pool)

	screen: Image
	if o != nil {
		screen = {texture = o.texture, format = o.format, width = o.width, height = o.height}
	} else {
		if b.offscreen == nil || b.offscreen.width != b.screen_width || b.offscreen.height != b.screen_height {
			image_destroy(b, b.offscreen)
			img, err := create_texture(b, b.screen_width, b.screen_height, .RGBA8_Unorm)
			if err != nil {
				b.offscreen = nil
				return
			}
			b.offscreen = img
		}
		screen = b.offscreen^
	}
	// Only the backend's own screen is read back (Output).
	b.last_screen = screen if o == nil else {}
	s := slot_current(b)
	if s == nil {
		return
	}
	retire_let_go(b)
	sweep_retired(b)
	if !prepare_frame_images(b, images, frame) {
		return
	}
	defer {
		images.frame = nil
	}
	if !plan_frame(b, images, frame, screen) {
		return
	}
	// Everything the frame copies is staged before anything is recorded:
	// staging may move the slot to a larger slab.
	store_at, store_ok := store_stage(b)
	if !store_ok {
		return
	}
	// The frame's paint rows (5 vec4 each), then the quads' blocks; state
	// row 0 at least (the groups' records and the planner's quads take it).
	paint_count := len(frame.paints) * 5 + len(b.quads)
	state_count := max(len(frame.draw_states), 1)
	instance_count := len(frame.shapes) + len(b.groups)
	// Program runs' uniform blocks (Frame.bytes), each read as its
	// program's size: zeros past the end.
	pad := 0
	for run, i in frame.runs {
		if p := (^Program)(frame.programs[i].user); p != nil {
			pad = max(pad, int(run.uniforms.start) + p.uniform_size - len(frame.bytes))
		}
	}
	at := [7]int{}
	sizes := [6]int{paint_count * size_of([4]f32), state_count * size_of([6][4]f32), instance_count * size_of(vg.Shader_Instance), len(frame.motions) * size_of(vg.Shader_Motion), len(b.quad_rows) * size_of(Quad_Row), len(frame.bytes) + pad}
	at[0] = mem.align_forward_int(s.staged, 16)
	for n, i in sizes {
		at[i + 1] = mem.align_forward_int(at[i] + n, 16)
	}
	// A frame whose memory the device can't provide is dropped.
	if !slot_reserve(b, s, at[6], s.staged) {
		return
	}
	bytes := gpu.slab_cpu(b.device, s.slab)
	if paint_count > 0 {
		rows := ([^][4]f32)(raw_data(bytes[at[0]:]))
		copy(([^][5][4]f32)(rows)[:len(frame.paints)], frame.paints)
		copy(rows[len(frame.paints) * 5:paint_count], b.quads[:])
	}
	states := ([^][6][4]f32)(raw_data(bytes[at[1]:]))
	resize(&b.state_frac, state_count)
	states[0] = vg.pack_draw_state(vg.NO_DRAW_STATE)
	b.state_frac[0] = {}
	any_frac := false
	for d, i in frame.draw_states {
		p := vg.pack_draw_state(d)
		states[i] = p
		active := p[4][3] != 0
		b.state_frac[i] = {p[5], active}
		if active {
			any_frac = true
		}
	}
	if instance_count > 0 {
		out := ([^]vg.Shader_Instance)(raw_data(bytes[at[2]:]))
		for inst, i in frame.shapes {
			si := vg.shader_instance(inst, frame.shape_words, b.shape_offsets[i], b.shape_clips[i])
			if any_frac && inst.marker == .None && (si.data[2] & 0x7f800002) == 0 {
				if sf := b.state_frac[inst.state]; sf.active {
					si.data[2] |= shape_frac_bits(&si, sf.box)
				}
			}
			out[i] = si
		}
		copy(out[len(frame.shapes):instance_count], b.groups[:])
	}
	if len(frame.motions) > 0 {
		out := ([^]vg.Shader_Motion)(raw_data(bytes[at[3]:]))
		for m, i in frame.motions {
			out[i] = vg.shader_motion(m)
		}
	}
	copy(([^]Quad_Row)(raw_data(bytes[at[4]:]))[:len(b.quad_rows)], b.quad_rows[:])
	copy(bytes[at[5]:][:len(frame.bytes)], frame.bytes)
	mem.zero_slice(bytes[at[5] + len(frame.bytes):][:pad])
	base := gpu.slab_gpu(b.device, s.slab)
	tables := Tables{base + gpu.Gpu_Ptr(at[0]), base + gpu.Gpu_Ptr(at[1]), base + gpu.Gpu_Ptr(at[2]), base + gpu.Gpu_Ptr(at[3]), base + gpu.Gpu_Ptr(at[4]), base + gpu.Gpu_Ptr(at[5])}

	owned := o == nil || o.recorder == nil
	r := &s.recorder if owned else o.recorder
	if owned {
		gpu.begin(r)
	}
	record_staged(b, s, r)
	store_record(b, r, store_at)
	clear(&b.shapes.pending)
	record_rows(b, r, images, frame, tables)

	// The ring of frame slots follows `frames_in_flight` up, never down:
	// more slots join it empty, at its end, so the frames in it are settled
	// when their slots come round (slot_settle), as before, only later. A
	// smaller count keeps the ring, since dropping a slot would settle a
	// frame early, one a host may not have submitted yet. Grown before the
	// wait below, which reads the slot `n` frames back.
	n := clamp(b.frames_in_flight, 0, MAX_FRAMES_IN_FLIGHT - 1)
	b.slot_count = max(b.slot_count, n + 2)
	if owned {
		s.point = gpu.submit(r)
		// Leave up to `frames_in_flight` frames running: wait for the one
		// that many before this (by default this one).
		older := &b.slots[(b.slot + b.slot_count - n) % b.slot_count]
		if older.host == nil {
			_ = gpu.wait(b.device, older.point)
		}
	} else {
		s.host, s.host_was, s.seq = r, r.point, b.frames
	}
	b.frames += 1
	slot_next(b)
}

// ---- planning -------------------------------------------------------------------------

@(private = "file")
Planner :: struct {
	b:      ^Gpu_Backend,
	images: ^vg.Image_Store,
	frame:  vg.Backend_Frame,
	screen: Image,
	target: Image,
	origin: [2]i32,
	// The target's velocity twin (texture 0: none).
	twin:   Image,
}

// The planner's next quad row.
@(private = "file")
extra_base :: proc(p: ^Planner) -> u32 {
	return u32(len(p.b.quad_rows))
}

// False when the frame's shapes don't fit the store.
@(private = "file")
plan_frame :: proc(b: ^Gpu_Backend, images: ^vg.Image_Store, frame: vg.Backend_Frame, screen: Image) -> bool {
	clear(&b.quad_rows)
	clear(&b.quads)
	clear(&b.rows)
	clear(&b.groups)
	clear(&b.group_words)
	clear(&b.twin_of)
	b.motion_frame = frame.motion
	p := Planner {
		b      = b,
		images = images,
		frame  = frame,
		screen = screen,
		target = screen,
	}
	if frame.motion {
		p.twin = plan_twin(&p, screen)
	}
	resize(&b.shape_clips, len(frame.shapes))
	for &cmd in frame.commands {
		switch &c in cmd.type {
		case vg.Cmd_Set_Render_Target:
			p.target = screen
			p.origin = c.origin
			if id, ok := c.target.(vg.Image); ok {
				if img, img_ok := lookup(&p, id); img_ok {
					p.target = img
				}
			}
			p.twin = plan_twin(&p, p.target) if c.velocity else {}
		case vg.Cmd_Composite_Velocity:
			plan_composite_velocity(&p, c)
		case vg.Cmd_Clear_Rect:
			plan_clear(&p, cmd, c)
		case vg.Cmd_Draw_Shapes:
			if c.instances.count == 0 {
				continue
			}
			if vg.image_valid(cmd.image) {
				if _, img_ok := lookup(&p, cmd.image); !img_ok {
					continue
				}
			}
			if vg.image_valid(cmd.clip_image) {
				if _, clip_ok := lookup(&p, cmd.clip_image); !clip_ok {
					continue
				}
			}
			row := draw_row(&p, cmd)
			// The whole target cuts nothing a draw would draw: no quad
			// reaches out of it.
			sc := row.scissor
			clip := [4]f32{-math.F32_MAX, -math.F32_MAX, math.F32_MAX, math.F32_MAX}
			if sc != {0, 0, i32(p.target.width), i32(p.target.height)} {
				clip = {f32(sc.x), f32(sc.y), f32(sc.x + sc.width), f32(sc.y + sc.height)}
			}
			for &k in b.shape_clips[c.instances.start:][:c.instances.count] {
				k = clip
			}
			row.kind = .Shapes
			row.scissor = {0, 0, i32(p.target.width), i32(p.target.height)}
			if c.group != 0 {
				plan_group(&p, row, c, clip)
				continue
			}
			plan_shape_rows(&p, row, c.instances)
		case vg.Cmd_Filter_Image:
			plan_filter(&p, cmd, c)
		case vg.Cmd_Run_Program:
			run := &frame.runs[c.run]
			target, target_ok := lookup(&p, run.target)
			if !target_ok || frame.programs[c.run].user == nil {
				continue
			}
			append(&b.rows, Row{kind = .Program, target = target, program = run, backend_program = frame.programs[c.run]})
		}
	}
	plan_resolve_velocity(&p)
	grids, placed := store_place(b, frame)
	for &g in b.groups {
		g.data.x += grids
	}
	return placed
}

// ---- motion blur ----------------------------------------------------------------------

// The twin of `target` this frame: one the frame gave it already, else a
// free one of its size (made if none is), the screen's cleared first (a
// layer clears its own). Texture 0 when none can be made: its motion is
// lost.
@(private = "file")
plan_twin :: proc(p: ^Planner, target: Image) -> Image {
	b := p.b
	for t in b.twin_of {
		if t.target == target.texture {
			return b.twins[t.twin].image
		}
	}
	at := -1
	for t, i in b.twins {
		if t.last_used != b.frame && t.image.width == target.width && t.image.height == target.height {
			at = i
			break
		}
	}
	if at < 0 {
		img, err := create_texture(b, target.width, target.height, TWIN_FORMAT)
		if err != nil {
			return {}
		}
		append(&b.twins, Cached_Texture{img^, b.frame})
		free(img, b.allocator)
		at = len(b.twins) - 1
	}
	b.twins[at].last_used = b.frame
	append(&b.twin_of, Twin_Of{target.texture, at})
	twin := b.twins[at].image
	if target.texture == p.screen.texture {
		plan_quad(p, twin, {}, {blend = vg.composite_state_from_op(.Copy), format = TWIN_FORMAT, frag = .Main}, {}, {0, 0, f32(twin.width), f32(twin.height)}, add_quad(p, {{}}))
	}
	return twin
}

// A layer's motion onto the target's twin (vg.Cmd_Composite_Velocity): a
// quad over its window sampling its twin and its coverage, blended
// source-over.
@(private = "file")
plan_composite_velocity :: proc(p: ^Planner, c: vg.Cmd_Composite_Velocity) {
	src, src_ok := lookup(p, c.source)
	alpha, alpha_ok := lookup(p, c.alpha)
	if p.twin.texture == 0 || !src_ok || !alpha_ok {
		return
	}
	for t in p.b.twin_of {
		if t.target != src.texture {
			continue
		}
		// The opacity rides in the block's first word (velocity.frag).
		paint := add_quad(p, {{c.opacity, 0, 0, 0}})
		nearest := gpu.sampler({filter = .Nearest})
		key := Pipeline_Key{blend = vg.composite_state_from_op(.Source_Over), format = TWIN_FORMAT, frag = .Composite_Velocity}
		plan_quad(p, p.twin, p.origin, key, {{p.b.twins[t.twin].image.texture, nearest}, {alpha.texture, nearest}}, {c.x, c.y, c.w, c.h}, paint)
		return
	}
}

// The screen's twin as the velocity and nearness textures, after the
// frame's drawing.
@(private = "file")
plan_resolve_velocity :: proc(p: ^Planner) {
	b := p.b
	twin: Image
	for t in b.twin_of {
		if t.target == p.screen.texture {
			twin = b.twins[t.twin].image
		}
	}
	if twin.texture == 0 {
		b.motion_frame = false
		return
	}
	for out, k in ([2]^^Image{&b.velocity, &b.nearness}) {
		format := VELOCITY_FORMAT if k == 0 else NEARNESS_FORMAT
		if out^ != nil && (out^.width != twin.width || out^.height != twin.height) {
			image_destroy(b, out^)
			out^ = nil
		}
		if out^ == nil {
			img, err := create_texture(b, twin.width, twin.height, format)
			if err != nil {
				b.motion_frame = false
				return
			}
			out^ = img
		}
	}
	key := Pipeline_Key{blend = vg.composite_state_from_op(.Copy), format = VELOCITY_FORMAT, frag = .Resolve_Velocity, second = NEARNESS_FORMAT}
	plan_quad(p, b.velocity^, {}, key, {{twin.texture, gpu.sampler({filter = .Nearest})}, {}}, {0, 0, f32(twin.width), f32(twin.height)}, 0, b.nearness^)
}

// A row drawing one quad over `rect` (drawing coordinates, texture
// coordinates 0..1) into `target` placed at `origin`.
@(private = "file")
plan_quad :: proc(p: ^Planner, target: Image, origin: [2]i32, key: Pipeline_Key, textures: [2]Binding, rect: vg.Rect, paint: u32, second := Image{}) {
	append(&p.b.rows, Row{kind = .Draw, target = target, second = second, origin = origin, key = key, textures = textures, scissor = {0, 0, i32(target.width), i32(target.height)}, verts = {extra_base(p), 1}})
	append(&p.b.quad_rows, Quad_Row{{rect.x, rect.y, rect.x + rect.w, rect.y + rect.h}, {0, 0, 1, 1}, paint})
}

// Image `id`'s texture, false if unresolved.
@(private = "file")
lookup :: proc(p: ^Planner, id: vg.Image) -> (Image, bool) {
	return lookup_image(p.images, id)
}

// A quad's block (its colour, a filter's parameters) after the frame's
// paint rows: the vec4 it starts at, which the quad shaders read from on.
@(private = "file")
add_quad :: proc(p: ^Planner, rows: [][4]f32) -> u32 {
	at := u32(len(p.frame.paints) * 5 + len(p.b.quads))
	append(&p.b.quads, ..rows)
	return at
}

// A row drawing `cmd` into the current target (and its twin); the caller
// sets its quads or instances.
@(private = "file")
draw_row :: proc(p: ^Planner, cmd: vg.Command) -> Row {
	scissor := gpu.Rect{0, 0, i32(p.target.width), i32(p.target.height)}
	if sr, has := cmd.scissor_rect.?; has {
		scissor = target_rect(p.target, p.origin, sr)
	}
	src, _ := lookup(p, cmd.image)
	return {
		kind = .Draw,
		target = p.target,
		second = p.twin,
		origin = p.origin,
		key = {blend = cmd.composite_operation, format = p.target.format, second = TWIN_FORMAT if p.twin.texture != 0 else .Invalid},
		textures = {texture_binding(src, cmd.image_sampling, cmd.image_repeat), texture_binding(clip_page(p, cmd), .Nearest, {})},
		scissor = scissor,
	}
}

// A shape draw's clip image (`glyphtex`, clip_coverage), zero for others and
// unclipped draws.
@(private = "file")
clip_page :: proc(p: ^Planner, cmd: vg.Command) -> Image {
	if _, shapes := cmd.type.(vg.Cmd_Draw_Shapes); !shapes {
		return {}
	}
	img, _ := lookup(p, cmd.clip_image)
	return img
}

// One quad over (0, 0)..(w, h), texture coordinates 0..1.
@(private = "file")
emit_quad :: proc(p: ^Planner, w, h: f32, paint: u32) {
	append(&p.b.quad_rows, Quad_Row{{0, 0, w, h}, {0, 0, 1, 1}, paint})
}

// `rect` (drawing coordinates) in target pixels, clipped to the target.
@(private = "file")
target_rect :: proc(target: Image, origin: [2]i32, rect: vg.Rect) -> gpu.Rect {
	x0 := clamp(i32(math.floor(rect.x)) - origin.x, 0, i32(target.width))
	y0 := clamp(i32(math.floor(rect.y)) - origin.y, 0, i32(target.height))
	x1 := clamp(i32(math.ceil(rect.x + rect.w)) - origin.x, x0, i32(target.width))
	y1 := clamp(i32(math.ceil(rect.y + rect.h)) - origin.y, y0, i32(target.height))
	return {x0, y0, x1 - x0, y1 - y0}
}

// An image's texture and the sampler `sampling` and `repeat` pick; none for
// no image (the texture table's zeros).
@(private = "file")
texture_binding :: proc(img: Image, sampling := vg.Image_Sampling.Linear, repeat := vg.Image_Repeat{}) -> Binding {
	if img.texture == 0 {
		return {}
	}
	return {img.texture, gpu.sampler({filter = .Nearest if sampling == .Nearest else .Linear, address_u = .Repeat if .X in repeat else .Clamp, address_v = .Repeat if .Y in repeat else .Clamp})}
}

// A clear is a quad drawn with the command's Copy blend, scissored to the
// rectangle (a pass's clear takes its whole target).
@(private = "file")
plan_clear :: proc(p: ^Planner, cmd: vg.Command, c: vg.Cmd_Clear_Rect) {
	rect := vg.Rect{f32(c.x), f32(c.y), f32(c.w), f32(c.h)}
	if sr, ok := cmd.scissor_rect.?; ok {
		rect = vg.rect_intersect(rect, sr)
	}
	area := target_rect(p.target, p.origin, rect)
	if area.width <= 0 || area.height <= 0 {
		return
	}
	paint := add_quad(p, {vg.color_to_array(vg.premultiplied(c.color))})
	row := draw_row(p, cmd)
	row.scissor = area
	row.verts = {extra_base(p), 1}
	append(&p.b.rows, row)
	x0, y0 := f32(c.x), f32(c.y)
	append(&p.b.quad_rows, Quad_Row{{x0, y0, x0 + f32(c.w), y0 + f32(c.h)}, {0.5, 1, 0.5, 1}, paint})
}

// Rows drawing `instances` with `base`'s state: one per stretch of
// instances that are all boxes (no rotation or skew: the box shader) or
// all not. Fills and hairlines share both shaders, so mixing them costs no
// row.
@(private = "file")
plan_shape_rows :: proc(p: ^Planner, base: Row, instances: vg.Range) {
	row := base
	start := instances.start
	for i in instances.start ..< instances.start + instances.count {
		inst := &p.frame.shapes[i]
		frag := Frag.Shape_Box if inst.transform[1] == 0 && inst.transform[2] == 0 else .Shape
		if i > start && frag != row.key.frag {
			row.verts = {start, i - start}
			append(&p.b.rows, row)
			start = i
		}
		row.key.frag = frag
	}
	row.verts = {start, instances.start + instances.count - start}
	append(&p.b.rows, row)
}

// A group (`Cmd_Draw_Shapes.group`): records after the frame's instances
// whose pixels composite the instances (the group shader). Their bounds
// are a grid of cells about one instance in size, each listing the
// instances whose bounds meet it, in order, so a pixel looks at the few
// near it; a record covers a row's run of cells that list any. Records map
// cell units to drawing coordinates and share the grid (`group_words`,
// placed in the store): its columns and rows (nx | ny << 16), each cell's
// first list entry, one more for the end, then the lists (instances from
// the first).
@(private = "file")
plan_group :: proc(p: ^Planner, base: Row, c: vg.Cmd_Draw_Shapes, clip: [4]f32) {
	b := p.b
	g := vg.group_grid(&b.group_grid, &b.group_words, p.frame.shapes[c.instances.start:][:c.instances.count], p.frame.shape_words)
	row := base
	row.key.frag = .Marker_Group if p.frame.shapes[c.instances.start].marker != .None else .Shape_Group
	first := len(b.groups)
	for j in 0 ..< g.ny {
		for i := 0; i < g.nx; {
			if !vg.group_cell_listed(b.group_words[:], g, i, j) {
				i += 1
				continue
			}
			i0 := i
			for i < g.nx && vg.group_cell_listed(b.group_words[:], g, i, j) {
				i += 1
			}
			append(&b.groups, vg.Shader_Instance {
				m = {g.cell.x, 0, 0, g.cell.y},
				t = {g.area.minx, g.area.miny, 0, 0},
				bounds = {f32(i0), f32(j), f32(i), f32(j + 1)},
				data = {u32(g.head), c.group - 1, c.instances.start, 0},
				clip = clip,
			})
		}
	}
	row.verts = {u32(len(p.frame.shapes) + first), u32(len(b.groups) - first)}
	append(&b.rows, row)
}

// One filter quad from `src` (and `backdrop`) into `dst`, a pass of its own
// with Copy blend.
@(private = "file")
plan_filter_pass :: proc(
	p: ^Planner,
	src, backdrop, dst: Image,
	paint: Filter_Block,
	src_sampling := vg.Image_Sampling.Linear,
	src_repeat := vg.Image_Repeat{},
	back_sampling := vg.Image_Sampling.Linear,
) {
	if dst.texture == 0 {
		return
	}
	append(&p.b.rows, Row {
		kind     = .Draw,
		target   = dst,
		key      = {blend = vg.composite_state_from_op(.Copy), format = dst.format, frag = .Filter},
		textures = {texture_binding(src, src_sampling, src_repeat), texture_binding(backdrop, back_sampling, {})},
		scissor  = {0, 0, i32(dst.width), i32(dst.height)},
		verts    = {extra_base(p), 1},
		own_pass = true,
	})
	paint := paint
	emit_quad(p, f32(dst.width), f32(dst.height), add_quad(p, paint[:]))
}

@(private = "file")
plan_copy :: proc(p: ^Planner, src, dst: Image) {
	if src.texture == 0 || dst.texture == 0 {
		return
	}
	append(&p.b.rows, Row{kind = .Copy, target = dst, textures = {{texture = src.texture}, {}}})
}

// Image filters: full-target quads drawn with Copy blend, as
// `vg.filter_plan` lays out their passes and paints.
@(private = "file")
plan_filter :: proc(p: ^Planner, cmd: vg.Command, c: vg.Cmd_Filter_Image) {
	filter := p.frame.filters[c.filter]
	src_info, ok := vg.image_store_info(p.images, cmd.image)
	dst_info, dst_ok := vg.image_store_info(p.images, c.target_image)
	if !ok || !dst_ok {
		return
	}
	backdrop := vg.filter_backdrop(filter)
	back: Maybe(vg.Image_Info)
	if info, back_ok := vg.image_store_info(p.images, backdrop); vg.image_valid(backdrop) && back_ok {
		back = info
	}
	plan, plan_ok := vg.filter_plan(filter, src_info, dst_info, back, c.target_image == cmd.image || c.target_image == backdrop)
	if !plan_ok {
		return
	}
	src, src_ok := lookup(p, cmd.image)
	target, target_ok := lookup(p, c.target_image)
	if !src_ok || !target_ok {
		return
	}
	mid: Image
	if plan.count == 2 || plan.copy {
		m := scratch_image(p.b, src_info if plan.count == 2 else dst_info)
		if m == nil {
			return
		}
		mid = m^
	}
	_, is_prefilter := filter.(vg.Pattern_Prefilter)
	src_rep := vg.Image_Repeat{.X, .Y} if is_prefilter else vg.Image_Repeat{}
	for pass in plan.passes[:plan.count] {
		back_img, _ := lookup(p, backdrop)
		plan_filter_pass(p, mid if pass.from_mid else src, back_img, mid if pass.to_mid else target, pass.paint, .Linear, src_rep if !pass.from_mid else {}, .Linear)
	}
	if plan.copy {
		plan_copy(p, mid, target)
	}
}

// ---- recording ------------------------------------------------------------------------

// What a barrier between rows orders: drawing, the fragment shaders' reads
// of textures and copies, before and after. Nothing a frame's rows do
// writes what a vertex shader reads (the tables are the CPU's, the store's
// words copied at the frame's head), so a pass's vertex work needn't wait.
@(private = "file")
ALL_STAGES :: gpu.Stages{.Color_Output, .Fragment, .Copy}

@(private = "file")
Recording :: struct {
	b:         ^Gpu_Backend,
	images:    ^vg.Image_Store,
	frame:     vg.Backend_Frame,
	r:         ^gpu.Recorder,
	tables:    Tables,
	shapes:    gpu.Gpu_Ptr,
	in_pass:   bool,
	// Work this can't see came last (the frame's head: earlier frames,
	// the staged uploads and the store's copies; or a host's work): the
	// next pass, copy or program waits for all of it.
	unknown:   bool,
	// The pending row's index in the backend's rows.
	pending_at: int,
	// The open pass's targets, origin and view (target size, origin).
	target:    gpu.Texture,
	second:    gpu.Texture,
	origin:    [2]i32,
	view:      [4]f32,
	scissor:   gpu.Rect,
	pipeline:  gpu.Graphics_Pipeline,
	// The draw being gathered: rows merge into it while they continue it.
	pending:   Row,
	gathering: bool,
}

@(private = "file")
record_rows :: proc(b: ^Gpu_Backend, r: ^gpu.Recorder, images: ^vg.Image_Store, frame: vg.Backend_Frame, tables: Tables) {
	rec := Recording {
		b      = b,
		images = images,
		frame  = frame,
		r      = r,
		tables = tables,
		shapes = gpu.slab_gpu(b.device, b.shapes.slab) if b.shapes.slab != 0 else 0,
		unknown = true,
	}
	clear(&b.written)
	clear(&b.read)
	for row, i in b.rows {
		switch row.kind {
		case .Draw, .Shapes:
			if rec.gathering && continues(rec.pending, row) {
				rec.pending.verts.count += row.verts.count
				continue
			}
			flush(&rec)
			rec.pending, rec.gathering, rec.pending_at = row, true, i
		case .Copy:
			flush(&rec)
			end_pass(&rec)
			order(&rec, {row.textures[0].texture}, {row.target.texture})
			gpu.copy_texture_to_texture(r, row.textures[0].texture, row.target.texture)
		case .Program:
			flush(&rec)
			end_pass(&rec)
			run_program(&rec, row)
		}
	}
	flush(&rec)
	end_pass(&rec)
}

// Orders work reading `reads` and writing `writes` (0s skipped) after the
// work before it: a barrier when it reads a texture written since the last
// one, writes one read or written since, or follows unknown work. Work
// that touches none of those runs without one, so sibling layers, masks
// and tiles drawn into textures of their own needn't wait for each other.
@(private = "file")
order :: proc(rec: ^Recording, reads, writes: []gpu.Texture) {
	b := rec.b
	hazard := rec.unknown
	for t in reads {
		hazard ||= t != 0 && slice.contains(b.written[:], t)
	}
	for t in writes {
		hazard ||= t != 0 && (slice.contains(b.written[:], t) || slice.contains(b.read[:], t))
	}
	if hazard {
		barrier(rec)
	}
	if len(b.fresh) > 0 {
		for t in reads {
			init_fresh(b, rec.r, t)
		}
		for t in writes {
			init_fresh(b, rec.r, t)
		}
	}
	for t in reads {
		if t != 0 && !slice.contains(b.read[:], t) {
			append(&b.read, t)
		}
	}
	for t in writes {
		if t != 0 && !slice.contains(b.written[:], t) {
			append(&b.written, t)
		}
	}
}

@(private = "file")
barrier :: proc(rec: ^Recording) {
	gpu.barrier(rec.r, ALL_STAGES, ALL_STAGES)
	rec.b.stats.barriers += 1
	rec.unknown = false
	clear(&rec.b.written)
	clear(&rec.b.read)
}

// The rows from `first` drawn in one pass with it (flush's rule).
@(private = "file")
same_pass :: proc(first, row: Row) -> bool {
	return(
		(row.kind == .Draw || row.kind == .Shapes) &&
		!first.own_pass &&
		!row.own_pass &&
		row.target.texture == first.target.texture &&
		row.second.texture == first.second.texture &&
		row.origin == first.origin \
	)
}

// `row` draws right after `pending` with the same state, so one draw call
// covers both.
@(private = "file")
continues :: proc(pending, row: Row) -> bool {
	return(
		row.kind == pending.kind &&
		!pending.own_pass &&
		!row.own_pass &&
		row.verts.start == pending.verts.start + pending.verts.count &&
		row.target.texture == pending.target.texture &&
		row.second.texture == pending.second.texture &&
		row.origin == pending.origin &&
		row.key == pending.key &&
		row.textures == pending.textures &&
		row.scissor == pending.scissor \
	)
}

// Draws the pending row.
@(private = "file")
flush :: proc(rec: ^Recording) {
	if !rec.gathering {
		return
	}
	row := rec.pending
	rec.gathering = false
	if row.own_pass || rec.target != row.target.texture || rec.second != row.second.texture || rec.origin != row.origin {
		end_pass(rec)
	}
	begin_pass(rec, rec.pending_at)
	pipeline := get_pipeline(rec.b, row.key)
	if pipeline == 0 {
		return
	}
	if pipeline != rec.pipeline {
		rec.pipeline = pipeline
		rec.b.stats.pipeline_binds += 1
	}
	rec.b.stats.draws += 1
	if rec.scissor != row.scissor {
		gpu.scissor(rec.r, row.scissor)
		rec.scissor = row.scissor
	}
	t := row.textures
	// Six vertices a quad or instance, from six times its first:
	// gl_VertexID / 6 is its row.
	if row.kind == .Shapes {
		push := Shape_Draw{rec.tables.instances, rec.tables.paints, rec.shapes, rec.tables.states, rec.tables.motions, rec.view, t[0].texture, t[0].sampler, t[1].texture, t[1].sampler}
		gpu.draw(rec.r, pipeline, &push, 6 * row.verts.count, 1, 6 * row.verts.start)
	} else {
		push := Quad_Draw{rec.tables.quads, rec.tables.paints, rec.view, t[0].texture, t[0].sampler, t[1].texture, t[1].sampler}
		gpu.draw(rec.r, pipeline, &push, 6 * row.verts.count, 1, 6 * row.verts.start)
	}
	if row.own_pass {
		end_pass(rec)
	}
}

// Starts the render pass of the rows from `first` if none is open, ordered
// after the work before by what its draws read and write.
@(private = "file")
begin_pass :: proc(rec: ^Recording, first: int) {
	if rec.in_pass {
		return
	}
	b := rec.b
	head := b.rows[first]
	target, second, origin := head.target, head.second, head.origin
	clear(&b.pass_reads)
	for row, j in b.rows[first:] {
		if j > 0 && !same_pass(head, row) {
			break
		}
		for t in row.textures {
			if t.texture != 0 && !slice.contains(b.pass_reads[:], t.texture) {
				append(&b.pass_reads, t.texture)
			}
		}
	}
	order(rec, b.pass_reads[:], {target.texture, second.texture})
	pass := gpu.Pass{}
	pass.colors[0] = {texture = target.texture, load = .Load, store = .Store}
	pass.colors[1] = {texture = second.texture, load = .Load, store = .Store}
	gpu.pass_begin(rec.r, pass)
	rec.in_pass = true
	rec.b.stats.render_passes += 1
	rec.target, rec.second, rec.origin = target.texture, second.texture, origin
	// The vertex shaders subtract the origin (zw) before mapping to NDC.
	rec.view = {f32(target.width), f32(target.height), f32(origin.x), f32(origin.y)}
	rec.scissor = {0, 0, i32(target.width), i32(target.height)}
	rec.pipeline = 0
}

@(private = "file")
end_pass :: proc(rec: ^Recording) {
	if rec.in_pass {
		gpu.pass_end(rec.r)
		rec.in_pass = false
		rec.target, rec.second = 0, 0
	}
}

// A custom program over its whole target: a pass of its own, cleared
// first, one quad with Copy semantics. Its push block is oksl's fixed rule
// for loose uniforms (program.odin): the uniform block's address, then each
// channel's texture and sampler.
@(private = "file")
run_program :: proc(rec: ^Recording, row: Row) {
	c := row.program
	p := (^Program)(row.backend_program.user)
	opaque := .Opaque in c.flags
	pipeline := program_pipeline(rec.b, p, row.target.format, opaque)
	if pipeline == 0 {
		return
	}
	push: [8 + 8 * vg.PROGRAM_MAX_CHANNELS]u8
	if p.uniform_size > 0 {
		(^gpu.Gpu_Ptr)(&push[0])^ = rec.tables.bytes + gpu.Gpu_Ptr(c.uniforms.start)
	}
	reads: [vg.PROGRAM_MAX_CHANNELS]gpu.Texture
	for i in 0 ..< p.num_samplers {
		binding: Binding
		if vg.image_valid(c.channels[i]) {
			if ch_img, ch_ok := lookup_image(rec.images, c.channels[i]); ch_ok {
				binding = texture_binding(ch_img, c.channel_sampling[i], c.channel_repeat[i])
			}
		}
		(^Binding)(&push[8 + 8 * i])^ = binding
		reads[i] = binding.texture
	}
	order(rec, reads[:p.num_samplers], {row.target.texture})
	gpu.pass_begin(rec.r, {colors = {0 = {texture = row.target.texture, load = .Clear, store = .Store, clear = {0, 0, 0, 1 if opaque else 0}}}})
	gpu.draw(rec.r, pipeline, &push, 6)
	gpu.pass_end(rec.r)
	rec.b.stats.render_passes += 1
	rec.b.stats.draws += 1
}

// Image `id`'s texture in `images`.
@(private = "file")
lookup_image :: proc(images: ^vg.Image_Store, id: vg.Image) -> (Image, bool) {
	entry, ok := vg.image_store_get(images, id)
	if !ok || entry.backing.handle == 0 {
		return {}, false
	}
	return {
		texture  = gpu.Texture(entry.backing.handle),
		format   = texture_format(entry.info.format),
		width    = entry.info.width,
		height   = entry.info.height,
		flags    = entry.info.flags,
		levels   = u32(vg.image_level_count(entry.info)),
		borrowed = entry.backing.kind == .Host_Texture,
	}, true
}

// The pipeline drawing program `p` into `format`; opaque runs keep the
// cleared alpha of 1.
@(private = "file")
program_pipeline :: proc(b: ^Gpu_Backend, p: ^Program, format: gpu.Format, opaque: bool) -> gpu.Graphics_Pipeline {
	for pp in p.pipelines {
		if pp.format == format && pp.opaque == opaque {
			return pp.pipeline
		}
	}
	desc := gpu.Graphics_Pipeline_Desc{vertex = b.program_vert, fragment = p.frag}
	desc.colors[0] = {format = format, keep = {.A} if opaque else {}}
	pipeline, err := gpu.pipeline_create(b.device, desc)
	if err != .None {
		return 0
	}
	append(&p.pipelines, Program_Pipeline{format, opaque, pipeline})
	return pipeline
}

// ---- textures -------------------------------------------------------------------------

// Filter scratch textures and velocity twins unused for this many frames
// (renders) are released, as the layer stack frees its images: one missing
// for a frame finds its texture again, and a window that moves and resizes
// leaves no trail of sizes.
@(private = "file")
TEXTURE_KEEP_FRAMES :: 2

@(private = "file")
evict_textures :: proc(b: ^Gpu_Backend, cache: ^[dynamic]Cached_Texture) {
	for i := 0; i < len(cache); {
		if b.frame - cache[i].last_used > TEXTURE_KEEP_FRAMES {
			retire(b, {texture = cache[i].image.texture})
			unordered_remove(cache, i)
			continue
		}
		i += 1
	}
}

// A texture shaped like `info` for a filter's intermediate result. Passes
// run in order, so one per shape serves every filter of a frame.
// Resolves frame-scoped `.Upload` (pooled textures with staged uploads)
// and `.Target` (pooled textures aliased by non-overlapping command
// lifetimes) entries into `images.frame` for `plan_frame` and `record_rows`.
@(private = "file")
prepare_frame_images :: proc(b: ^Gpu_Backend, images: ^vg.Image_Store, frame: vg.Backend_Frame) -> bool {
	frame_n := len(frame.frame_images)
	resize(&b.frame_entries, frame_n)
	slice.zero(b.frame_entries[:])
	if frame_n == 0 {
		images.frame = b.frame_entries[:]
		return true
	}

	// 1. Frame `.Upload`s: grab an upload-pool texture unused this frame and
	// stage pixels into the current frame slot's slab.
	for desc, i in frame.frame_images {
		if desc.kind != .Upload {
			continue
		}
		fmt := texture_format(desc.info.format)
		levels := u32(vg.image_level_count(desc.info))
		img: Image
		found := false
		for &t in b.upload_pool {
			if t.last_used != b.frame && t.image.width == desc.info.width && t.image.height == desc.info.height && t.image.format == fmt && t.image.levels == levels {
				t.last_used = b.frame
				img = t.image
				found = true
				break
			}
		}
		if !found {
			made, err := create_texture(b, desc.info.width, desc.info.height, fmt, levels)
			if err == .Unsupported_Format {
				made, err = create_texture(b, desc.info.width, desc.info.height, fmt, levels, sampled_only = true)
			}
			if err != nil {
				return false
			}
			made.flags = desc.info.flags
			append(&b.upload_pool, Cached_Texture{made^, b.frame})
			img = made^
			free(made, b.allocator)
		}
		if desc.info.width > 0 && desc.info.height > 0 {
			bpp := int(vg.bytes_per_pixel(desc.info.format))
			level_offsets: [vg.IMAGE_MAX_LEVELS]int
			total_stage := 0
			lw, lh := desc.info.width, desc.info.height
			for l in 0 ..< int(levels) {
				total_stage = mem.align_forward_int(total_stage, 16)
				level_offsets[l] = total_stage
				total_stage += int(lw) * int(lh) * bpp
				lw, lh = max(lw >> 1, 1), max(lh >> 1, 1)
			}
			at := stage(b, total_stage)
			if at < 0 {
				return false
			}
			s := &b.slots[b.slot]
			slab_bytes := gpu.slab_cpu(b.device, s.slab)
			src_px := frame.frame_pixels[desc.pixels.start:][:desc.pixels.count]
			copy(slab_bytes[at + level_offsets[0]:][:len(src_px)], src_px)
			mips_bytes := vg.image_mips_bytes(desc.info)
			if levels > 1 && mips_bytes > 0 {
				mips := make([]u8, mips_bytes, context.temp_allocator)
				vg.image_levels_build_from_src(desc.info, {desc.info.format, src_px, desc.info.width, desc.info.height, 0}, mips)
				mlw, mlh := max(desc.info.width >> 1, 1), max(desc.info.height >> 1, 1)
				for l in 1 ..< int(levels) {
					_, _, src_at := vg.image_level(desc.info, l)
					n := int(mlw) * int(mlh) * bpp
					copy(slab_bytes[at + level_offsets[l]:][:n], mips[src_at - len(src_px):][:n])
					mlw, mlh = max(mlw >> 1, 1), max(mlh >> 1, 1)
				}
			}
			clw, clh := desc.info.width, desc.info.height
			for l in 0 ..< int(levels) {
				append(&s.uploads, Upload{at + level_offsets[l], img.texture, {level = u32(l), width = clw, height = clh}})
				clw, clh = max(clw >> 1, 1), max(clh >> 1, 1)
			}
		}
		b.frame_entries[i] = {info = desc.info, backing = {handle = u32(img.texture), kind = .Texture}}
	}

	// 2. Frame `.Target`s: alias non-overlapping lifetimes via `b.target_pool`.
	vg.frame_target_lifetimes(frame, &b.target_use)
	clear(&b.target_order)
	for u, i in b.target_use {
		if u[0] >= 0 && frame.frame_images[i].kind == .Target {
			append(&b.target_order, [2]int{u[0], i})
		}
	}
	slice.sort_by(b.target_order[:], proc(x, y: [2]int) -> bool {
		return x[0] < y[0] || (x[0] == y[0] && x[1] < y[1])
	})
	clear(&b.target_live)
	for ord in b.target_order {
		first, idx := ord[0], ord[1]
		for k := 0; k < len(b.target_live); {
			if b.target_live[k][1] < first {
				unordered_remove(&b.target_live, k)
			} else {
				k += 1
			}
		}
		desc := frame.frame_images[idx]
		fmt := texture_format(desc.info.format)
		pool_idx := -1
		for &t, pi in b.target_pool {
			if t.image.width == desc.info.width && t.image.height == desc.info.height && t.image.format == fmt {
				busy := false
				for lv in b.target_live {
					if lv[0] == pi {
						busy = true
						break
					}
				}
				if !busy {
					pool_idx = pi
					break
				}
			}
		}
		if pool_idx < 0 {
			made, err := create_texture(b, desc.info.width, desc.info.height, fmt, 1)
			if err != nil {
				return false
			}
			append(&b.target_pool, Cached_Texture{made^, b.frame})
			free(made, b.allocator)
			pool_idx = len(b.target_pool) - 1
		}
		b.target_pool[pool_idx].last_used = b.frame
		append(&b.target_live, [2]int{pool_idx, b.target_use[idx][1]})
		b.frame_entries[idx] = {info = desc.info, backing = {handle = u32(b.target_pool[pool_idx].image.texture), kind = .Texture}}
	}
	images.frame = b.frame_entries[:]
	return true
}

@(private = "file")
scratch_image :: proc(b: ^Gpu_Backend, info: vg.Image_Info) -> ^Image {
	format := texture_format(info.format)
	for &t in b.scratch {
		img := &t.image
		if img.width == info.width && img.height == info.height && img.format == format && img.flags == info.flags {
			t.last_used = b.frame
			return img
		}
	}
	img, err := create_texture(b, info.width, info.height, format)
	if err != nil {
		return nil
	}
	img.flags = info.flags
	append(&b.scratch, Cached_Texture{img^, b.frame})
	free(img, b.allocator)
	return &b.scratch[len(b.scratch) - 1].image
}

// ---- pipelines ------------------------------------------------------------------------

@(private = "file")
color_state :: proc(format: gpu.Format, s: vg.Composite_Operation_State) -> gpu.Color_State {
	return {
		format = format,
		blend = true,
		src_color = gpu.Blend_Factor(s.src_rgb),
		dst_color = gpu.Blend_Factor(s.dst_rgb),
		src_alpha = gpu.Blend_Factor(s.src_alpha),
		dst_alpha = gpu.Blend_Factor(s.dst_alpha),
	}
}

// The pipeline drawing `key`, made the first time a frame needs it; 0 when
// the device can't.
@(private = "file")
get_pipeline :: proc(b: ^Gpu_Backend, key: Pipeline_Key) -> gpu.Graphics_Pipeline {
	if p, ok := b.pipelines[key]; ok {
		return p
	}
	desc: gpu.Graphics_Pipeline_Desc
	desc.colors[0] = color_state(key.format, key.blend)
	variant := 0
	if key.second != .Invalid {
		// A draw's motion goes over the twin source-over, whatever its
		// blend; a clear's (Main) and the resolve's copy as the colour does.
		desc.colors[1] = color_state(key.second, key.blend if key.frag == .Main || key.frag == .Resolve_Velocity else vg.composite_state_from_op(.Source_Over))
		variant = 1 if vg.SHADER_SOURCES[key.frag].motion else 0
	}
	desc.vertex, desc.fragment = b.shaders[key.frag][variant].vertex, b.shaders[key.frag][variant].fragment
	p, err := gpu.pipeline_create(b.device, desc)
	if err != .None {
		return 0
	}
	b.pipelines[key] = p
	return p
}
