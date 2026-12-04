package ovg

import "core:math"
import "core:slice"


// Offscreen layers for group effects, like Skia's saveLayer: drawing between
// `layer_push` and `layer_pop` goes to a transparent layer, which is then
// blurred, clipped by a path, masked and composited onto what was there
// with an opacity (SVG group opacity, feGaussianBlur, clip-path, mask).
//
// A layer covers only its window: the device-space bounds of what was drawn
// into it, grown by how far its filter and blur reach, cut to its clip path,
// its mask and the canvas. The window is known only at the pop, so drawing
// is recorded against a stand-in target the size of the canvas, and the pop
// points those commands at the window's image, placed at the window's
// corner (`Cmd_Set_Render_Target.origin`): everything is still drawn in
// canvas coordinates. A layer with nothing to show drops what it recorded. Wide blurs downscale on the grid a whole-canvas
// layer would use, so the pixels match a full-frame layer's. A layer that a
// child blends with (`blend` other than Normal) covers the whole canvas.
// Inside an offscreen image (a pattern tile or `layer_image_begin`) the
// "canvas" is that image: layers are sized and placed within it, and they
// and pattern tiles are made in its format (an RGBA16F image's keep its
// precision).
//
// A layer composites under the scissor current at its push, as drawing
// does: what its filter or blur makes past it (a blur's spread, a flood) is
// cut there. Its drawing was cut by the scissor already, so the composite
// cuts at the whole pixels the scissor covers (a rotated scissor's bounding
// box), which leaves every pixel it drew as it was.
//
// The stack keeps a pool of layer images, sized in steps (see
// `layer_bucket`) and reused across frames; images unused for a while are
// freed. Commands run in order when the frame renders, so a layer released
// mid-frame can be reused by later commands of the same frame. Layers, tiles
// and offscreen images are cleared as they become targets and hold nothing
// from one frame to the next, so they are `.Transient`; uploads (filled
// before the frame's commands run) and turbulence lattices (kept across
// frames) are not.
//
// With motion blur (canvas_motion_blur) a layer's content keeps a velocity
// twin as the target it composites onto does, and the pop composites the
// layer's motion as it composited its pixels (Cmd_Composite_Velocity): the
// content's motion, faded, clipped and masked as the layer is, whatever its
// blend mode; filters don't apply to motion (where one spreads the layer,
// its motion stays where its content drew).

Layer_Params :: struct {
	// The layer's group opacity, 0 meaning 1. The global alpha is not a
	// group opacity: it applies to each draw recorded into the layer.
	opacity:   f32,
	// Gaussian blur of the layer, standard deviation in current units.
	blur:      f32,
	// SVG filter effects, applied before the clip and mask (SVG order:
	// filter, clipping, masking, opacity). Copied at the push. A layer is
	// clipped by pushing it under `clip_path`: its composite is what the
	// clip cuts. `filters`, when non-empty, applies a chain of filters in
	// order on this same layer (taking precedence over `filter`).
	filter:    ^Filter,
	filters:   []Filter,
	// The mask (`layer_mask_begin`) counts by its alpha instead of its
	// luminance times alpha (SVG mask-type="alpha"; luminance is SVG's
	// default).
	mask_alpha: bool,
	// The layer shows where the mask is transparent instead (inverted
	// track mattes).
	mask_invert: bool,
	// The weights a luminance mask takes its luminance with.
	mask_luminance: Mask_Luminance,
	// How the layer combines with what is under it (CSS mix-blend-mode).
	// Anything but Normal needs the backdrop as an image: begin the stack
	// with `root_layer` when the target is the screen.
	blend:     Blend_Mode,
}

@(private)
Pooled_Layer :: struct {
	id:        Image_Id,
	w, h:      u32,
	format:    Pixel_Format,
	in_use:    bool,
	// `Layer_Stack.frame` when last acquired.
	last_used: u32,
	// `Layer_Stack.releases` when last released.
	released:  u32,
}

// Where a layer's image sits on the canvas: it covers device pixels
// [x, x + w) x [y, y + h), inside the canvas.
Layer_Window :: struct {
	x, y, w, h: u32,
}

@(private)
Layer_Target :: struct {
	target:   Render_Target,
	origin:   [2]i32,
	// The layer stack's size and format to restore when this offscreen
	// image ends.
	outer:    [2]u32,
	outer_format: Pixel_Format,
	// It keeps a velocity twin (render_target_set).
	velocity: bool,
	// The clip (clip_path) held when it began: what is drawn into a target
	// starts unclipped, and its composite after `layer_target_end` is what
	// the clip cuts, so a layer is clipped once, as a whole.
	clip:     u32,
}

// Stand-in render targets of one depth (`image_table_alloc_virtual`).
@(private)
Layer_Stand_In :: struct {
	content: Image_Id,
	mask:    Image_Id,
}

@(private)
Layer_Frame :: struct {
	// The canvas before the push: what was recorded since is the layer's.
	mark:       Recorder_Mark,
	// The first command drawn into the layer (after its target switch).
	content:    int,
	// `Layer_Stack.releases` at the push. Images released since were drawn
	// in the layer's commands, so they can't hold the layer itself.
	releases:   u32,
	opacity:    f32,
	blur_px:    f32,
	masked:     bool,
	// A child blends with the layer, which then covers the whole canvas.
	full:         bool,
	filter_count: int,
	filter_slot:  int,
	xform:        Transform2D,
	blend:      Blend_Mode,
	mask_alpha: bool,
	mask_invert: bool,
	mask_luminance: Mask_Luminance,
	// The content keeps a velocity twin, as the target under it does.
	velocity:   bool,
	// The whole pixels of the scissor at the push (drawing coordinates),
	// which the pop composites under; nil without one.
	scissor:    Maybe(Rect),
}

// A layer's filter, copied at its push (`layer_filter` views it).
@(private)
Layer_Filter :: struct {
	srgb:       bool,
	region:     Filter_Region,
	primitives: [dynamic]Filter_Primitive,
	merge_refs: [dynamic]Filter_Ref,
	values:     [dynamic]f32,
	images:     [dynamic]Image_Id,
	draws:      [dynamic]Range,
}

@(private)
Lattice_Image :: struct {
	seed:      i32,
	id:        Image_Id,
	last_used: u32,
}

// Scratch arrays owned by `Layer_Stack` for one active `apply_filter` depth.
@(private)
Filter_Eval :: struct {
	results: [dynamic]Image_Id,
	rects:   [dynamic]Bounds,
	last:    [dynamic]int,
}

@(private)
Layer_Stack :: struct {
	pool:      [dynamic]Pooled_Layer,
	frames:    [dynamic]Layer_Frame,
	// One pair per depth, reused across frames.
	stand_ins: [dynamic]Layer_Stand_In,
	// Filter copies, one active slot per filter evaluation (re-entrant).
	filters:         [dynamic]Layer_Filter,
	filter_top:      int,
	filter_evals:    [dynamic]Filter_Eval,
	filter_eval_top: int,
	// Active scene recording state for `Filter_Op.Draw`.
	scene_renderer: ^Scene_Renderer,
	scene:          ^Scene,
	// Repeating pattern tiles.
	tiles:     [dynamic]Pooled_Layer,
	// Offscreen images (`layer_image_begin`): shader children.
	images:    [dynamic]Pooled_Layer,
	// Images filled from the CPU (`layer_upload`): filter lookup tables
	// and noise. Uploads happen before the frame's commands run, so each
	// is used once per frame.
	uploads:   [dynamic]Pooled_Layer,
	// feTurbulence lattice images by seed (`layer_turbulence_lattice`),
	// kept across frames.
	lattices:  [dynamic]Lattice_Image,
	root:      Image_Id,
	// The root composites onto the target with Copy, not source-over: what
	// was drawn into it began with a clear of all of it (scene_record).
	root_replaces: bool,
	targets:   [dynamic]Layer_Target,
	width:     u32,
	height:    u32,
	// The format layers are made in: RGBA8, or the offscreen image's they
	// are drawn in.
	format:    Pixel_Format,
	// The window of the layer being popped; its effects work at its size.
	window:    Layer_Window,
	// Counts `rec_layer_stack_begin` calls (frames).
	frame:     u32,
	// Counts `layer_release` calls.
	releases:  u32,
	scratch:   Path,
}

// Pooled images and tiles unused for this many frames (rec_layer_stack_begin
// calls) are freed: a layer missing for a frame or two finds its image
// again, and a window that moves and resizes leaves no trail of sizes.
@(private = "file")
LAYER_KEEP_FRAMES :: 2

// Turbulence lattices (a 10 KB table per seed) unused for this many frames
// are freed.
@(private = "file")
LATTICE_KEEP_FRAMES :: 30

// The widest blur `layer_blur` runs at full size (wider ones downscale).
@(private)
LAYER_MAX_EXACT_SIGMA :: 6

// The most words of curves a layer's shape instances may read, summed over
// them, for the layer to draw as a group (layer_group) rather than in a
// pass of its own. A group's pixel composites its instances one after
// another, so its cost grows with their curves, where a pass's cost is
// the pass. Measured on the GPU before the move to oplat: N shapes of K vertices at
// opacity 0.35, grouped against offscreen, cross over between 478 K and
// 680 K words on RADV whatever K; on an M4 grouping still wins to 2 M
// words, and both lose from 800 K with K = 2048. A map's layer of 336
// zoomed-out urban areas (1.4 M words) took 7.2 ms grouped against 0.95
// offscreen on RADV.
@(private)
LAYER_GROUP_MAX_WORDS :: 1 << 19

@(private)
layer_stack_destroy :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	for l in ls.pool {
		delete_image(c, l.id)
	}
	for t in ls.tiles {
		delete_image(c, t.id)
	}
	delete(ls.tiles)
	for t in ls.images {
		delete_image(c, t.id)
	}
	delete(ls.images)
	for t in ls.uploads {
		delete_image(c, t.id)
	}
	delete(ls.uploads)
	for l in ls.lattices {
		delete_image(c, l.id)
	}
	delete(ls.lattices)
	for si in ls.stand_ins {
		delete_image(c, si.content)
		delete_image(c, si.mask)
	}
	delete(ls.stand_ins)
	for &lf in ls.filters {
		delete(lf.primitives)
		delete(lf.merge_refs)
		delete(lf.values)
		delete(lf.images)
		delete(lf.draws)
	}
	delete(ls.filters)
	for &ev in ls.filter_evals {
		delete(ev.results)
		delete(ev.rects)
		delete(ev.last)
	}
	delete(ls.filter_evals)
	delete(ls.pool)
	delete(ls.frames)
	delete(ls.targets)
	path_destroy(&ls.scratch)
	ls^ = {}
}

// Starts a frame: layers are sized `width x height` and composite onto
// `target` (nil = screen). With `root_layer`, the frame itself is drawn into
// a layer (so blend modes can read it) and `layer_stack_end` copies it to
// the target.
@(private)
rec_layer_stack_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, width, height: u32, target: Render_Target = nil, root_layer := false) {
	ls.width, ls.height = width, height
	ls.format = .RGBA8
	ls.frame += 1
	clear(&ls.targets)
	append(&ls.targets, Layer_Target{target = target, velocity = target == nil})
	clear(&ls.frames)
	ls.filter_top = 0
	layer_pool_reset(c, &ls.pool, ls.frame)
	layer_pool_reset(c, &ls.tiles, ls.frame)
	layer_pool_reset(c, &ls.images, ls.frame)
	layer_pool_reset(c, &ls.uploads, ls.frame)
	for i := 0; i < len(ls.lattices); {
		if ls.frame - ls.lattices[i].last_used > LATTICE_KEEP_FRAMES {
			delete_image(c, ls.lattices[i].id)
			unordered_remove(&ls.lattices, i)
			continue
		}
		i += 1
	}
	ls.root = {}
	if root_layer {
		ls.root = layer_acquire(ls, c, width, height)
		layer_target_begin(ls, c, ls.root, velocity = ls.targets[0].velocity)
	}
}

// Ends a frame begun with `root_layer`: draws the root layer onto the target.
@(private)
rec_layer_stack_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	if !image_id_valid(ls.root) {
		return
	}
	layer_target_end(ls, c)
	save(c)
	set_global_alpha(c, 1)
	if ls.root_replaces {
		set_composite_operation(c, .Copy)
	}
	layer_blit(ls, c, ls.root, 0, 0, ls.width, ls.height, 1)
	restore(c)
	ls.root_replaces = false
	layer_composite_velocity(c, ls.root, ls.root, 0, 0, ls.width, ls.height, 1)
	layer_release(ls, ls.root)
	ls.root = {}
}

// A copy of the current target's pixels, an image of its size in `format`:
// what the frame has drawn into it by here (the backdrop a non-isolated
// group starts from, PDF 11.4.4). The target must be an image, so begin the
// stack with `root_layer` when it is the screen; the layer under, if any,
// then covers the whole canvas, as for a blending child. Release it with
// `layer_release`.
@(private)
layer_backdrop :: proc(ls: ^Layer_Stack, c: ^Canvas, format: Pixel_Format) -> Image_Id {
	if len(ls.frames) > 0 {
		ls.frames[len(ls.frames) - 1].full = true
	}
	target, is_image := ls.targets[len(ls.targets) - 1].target.(Image_Id)
	assert(is_image, "a backdrop is read from an image target: begin the stack with a root layer")
	img := layer_acquire(ls, c, ls.width, ls.height, format = format)
	layer_target_begin(ls, c, img, keep = true)
	save(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Copy)
	layer_blit(ls, c, target, 0, 0, ls.width, ls.height, 1, keep_motion = true)
	restore(c)
	layer_target_end(ls, c)
	return img
}

// Planned geometry and sampling for one pattern tile: texel dimensions `size`,
// copy spacing `step` in tile pixels, lattice pixel offset `origin` (or
// integer device top-left when `device_box` is true), cell-to-tile scale `k`,
// inclusive copy indices `first..=last`, per-axis repeat wrap, per-axis
// supersampling flag, and whether a single rotated/skewed copy renders
// directly into its device bounding box at 1x.
Pattern_Tile_Plan :: struct {
	size:         [2]u32,
	step:         Vec2,
	origin:       Vec2,
	k:            Vec2,
	first, last:  [2]i32,
	repeat:       [2]bool,
	supersampled: [2]bool,
	device_box:   bool,
}

// Plans a scale-invariant pattern tile for a cell whose transform to target
// space is `t` scaled by `u` target texels per user unit, with lattice period
// `step`, tile origin `origin`, clip extent `extent`, and painted device
// bounds `reach` (`[x0, y0, x1, y1]`). Integer-aligned axes stay at 1x;
// sub-pixel step axes use a 1-texel fold bounded by `min(1/step, max(px, 1/extent))`;
// single-copy axis-aligned reaches draw non-repeating at 1x aligned to device
// pixels (or clamped at `s=3` / `1x` sliced to reach when only the whole-pixel
// edge touches a neighbor copy); single-copy rotated reaches use `device_box` 1x;
// multi-copy unaligned or rotated reaches supersample one period at `s=3`, which
// is exact at phases/edges that are multiples of 1/3 px and within ~1/12
// (~21.25/255) at arbitrary phases.
pattern_tile_plan :: proc "contextless" (t: Transform2D, u: f32, step, origin, extent: Vec2, reach: [4]f32, aligned_ok: bool) -> (plan: Pattern_Tile_Plan) {
	EPS :: f32(1e-3)
	px := Vec2{math.hypot(t[0], t[1]), math.hypot(t[2], t[3])} * u
	eps_rot :: f32(1e-4)
	straight := abs(t[1]) <= eps_rot * abs(t[0]) && abs(t[2]) <= eps_rot * abs(t[3])
	swapped := !straight && abs(t[0]) <= eps_rot * abs(t[1]) && abs(t[3]) <= eps_rot * abs(t[2])
	corner := transform_point(t, origin.x, origin.y) * u
	has_reach := aligned_ok && reach[2] > reach[0] && reach[3] > reach[1] && !transform_singular(t)

	if has_reach && !straight && !swapped && step.x * px.x >= 1 - EPS && step.y * px.y >= 1 - EPS {
		inv_t := transform_inverse(t)
		inv_u := 1 / u
		d0 := Vec2{math.floor(reach[0]), math.floor(reach[1])}
		d1 := Vec2{math.ceil(reach[2]), math.ceil(reach[3])}
		cmin := Vec2{max(f32), max(f32)}
		cmax := Vec2{min(f32), min(f32)}
		for q in ([4]Vec2{{d0.x, d0.y}, {d1.x, d0.y}, {d0.x, d1.y}, {d1.x, d1.y}}) {
			v := transform_point(inv_t, q.x * inv_u, q.y * inv_u)
			cmin = {min(cmin.x, v.x), min(cmin.y, v.y)}
			cmax = {max(cmax.x, v.x), max(cmax.y, v.y)}
		}
		cf := [2]f32 {
			math.floor((cmin.x + EPS / px.x - origin.x - extent.x) / step.x) + 1,
			math.floor((cmin.y + EPS / px.y - origin.y - extent.y) / step.y) + 1,
		}
		cl := [2]f32 {
			math.ceil((cmax.x - EPS / px.x - origin.x) / step.x) - 1,
			math.ceil((cmax.y - EPS / px.y - origin.y) / step.y) - 1,
		}
		if cf.x >= cl.x && cf.y >= cl.y {
			if cf.x > cl.x || cf.y > cl.y {
				return {size = {1, 1}, step = {1, 1}, k = px, first = {1, 1}, last = {0, 0}}
			}
			return {
				size       = {u32(max(d1.x - d0.x, 1)), u32(max(d1.y - d0.y, 1))},
				step       = step * px,
				origin     = d0,
				k          = px,
				first      = {i32(cf.x), i32(cf.y)},
				last       = {i32(cf.x), i32(cf.y)},
				device_box = true,
			}
		}
	}

	for a in 0 ..< 2 {
		dev := step[a] * px[a]
		done := false
		if dev < 1 - EPS {
			plan.size[a] = 1
			plan.step[a] = 1
			plan.k[a] = min(1 / step[a], max(px[a], 1 / extent[a])) if extent[a] > 0 else 1 / step[a]
			plan.origin[a] = 0
			plan.repeat[a] = true
			plan.supersampled[a] = false
		} else if (straight || swapped) && has_reach {
			da := a if straight else 1 - a
			m_a := ((t[0] if a == 0 else t[3]) if straight else (t[1] if a == 0 else t[2])) * u
			r0, r1 := reach[da], reach[da + 2]
			d0, d1 := math.floor(r0), math.ceil(r1)
			span := max(d1 - d0, 1)
			cmin_r, cmax_r, cmin_d, cmax_d: f32
			if m_a > 0 {
				cmin_r = origin[a] + (r0 - corner[da]) / m_a
				cmax_r = origin[a] + (r1 - corner[da]) / m_a
				cmin_d = origin[a] + (d0 - corner[da]) / m_a
				cmax_d = origin[a] + (d1 - corner[da]) / m_a
			} else {
				cmin_r = origin[a] + (r1 - corner[da]) / m_a
				cmax_r = origin[a] + (r0 - corner[da]) / m_a
				cmin_d = origin[a] + (d1 - corner[da]) / m_a
				cmax_d = origin[a] + (d0 - corner[da]) / m_a
			}
			cf_r := math.floor((cmin_r + EPS / px[a] - origin[a] - extent[a]) / step[a]) + 1
			cl_r := math.ceil((cmax_r - EPS / px[a] - origin[a]) / step[a]) - 1
			cf_d := math.floor((cmin_d + EPS / px[a] - origin[a] - extent[a]) / step[a]) + 1
			cl_d := math.ceil((cmax_d - EPS / px[a] - origin[a]) / step[a]) - 1
			if cf_r > cl_r {
				plan.size[a] = 1
				plan.step[a] = dev
				plan.k[a] = px[a]
				plan.origin[a] = 0
				plan.repeat[a] = false
				plan.supersampled[a] = false
				plan.first[a] = 1
				plan.last[a] = 0
				done = true
			} else if cf_d == cl_d {
				plan.size[a] = u32(span)
				plan.step[a] = dev
				plan.k[a] = px[a]
				plan.origin[a] = (d0 - corner[da]) if m_a > 0 else (corner[da] - d1)
				plan.repeat[a] = false
				plan.supersampled[a] = false
				plan.first[a] = i32(cf_d)
				plan.last[a] = i32(cf_d)
				done = true
			} else if cf_r == cl_r && extent[a] >= step[a] - EPS {
				aligned := abs(dev - math.round(dev)) <= EPS && abs(corner[da] - math.round(corner[da])) <= EPS
				s: f32 = 1 if aligned else 3
				p := max(u32(math.ceil(dev * s - EPS)), 1)
				k_a := f32(p) / step[a]
				pad: f32 = 2 if s > 1 else 0
				lo_t := max(math.floor((cmin_r - origin[a]) * k_a - pad), cf_r * f32(p))
				hi_t := min(math.ceil((cmax_r - origin[a]) * k_a + pad), (cf_r + 1) * f32(p))
				plan.size[a] = u32(max(hi_t - lo_t, 1))
				plan.step[a] = f32(p)
				plan.k[a] = k_a
				plan.origin[a] = lo_t
				plan.repeat[a] = false
				plan.supersampled[a] = s > 1
				plan.first[a] = i32(cf_r)
				plan.last[a] = i32(cf_r)
				done = true
			} else {
				aligned := abs(dev - math.round(dev)) <= EPS && abs(corner[da] - math.round(corner[da])) <= EPS
				s: f32 = 1 if aligned else 3
				p := max(u32(math.ceil(dev * s - EPS)), 1)
				plan.size[a] = p
				plan.step[a] = f32(p)
				plan.k[a] = f32(p) / step[a]
				plan.origin[a] = 0
				plan.repeat[a] = true
				plan.supersampled[a] = s > 1
			}
		} else {
			whole := abs(dev - math.round(dev)) <= EPS
			da := a if straight else 1 - a
			aligned := aligned_ok && (straight || swapped) && whole && abs(corner[da] - math.round(corner[da])) <= EPS
			s: f32 = 1 if aligned else 3
			p := max(u32(math.ceil(dev * s - EPS)), 1)
			plan.size[a] = p
			plan.step[a] = f32(p)
			plan.k[a] = f32(p) / step[a]
			plan.origin[a] = 0
			plan.repeat[a] = true
			plan.supersampled[a] = s > 1
		}
		if !done {
			plan.first[a], plan.last[a] = pattern_tile_copy_range(plan.origin[a], f32(plan.size[a]), plan.step[a], extent[a] * plan.k[a])
		}
	}
	if has_reach && (plan.repeat.x || plan.repeat.y) {
		inv_t := transform_inverse(t)
		inv_u := 1 / u
		lo, hi := Vec2{max(f32), max(f32)}, Vec2{min(f32), min(f32)}
		for q in ([4]Vec2{{reach[0], reach[1]}, {reach[2], reach[1]}, {reach[0], reach[3]}, {reach[2], reach[3]}}) {
			v := (transform_point(inv_t, q.x * inv_u, q.y * inv_u) - origin) * plan.k
			lo = {min(lo.x, v.x), min(lo.y, v.y)}
			hi = {max(hi.x, v.x), max(hi.y, v.y)}
		}
		pattern_tile_trim(&plan, lo, hi, extent)
	}
	return
}

// Inclusive lattice copy index range `[first, last]` whose clipped cells
// overlap `[origin, origin + size)`.
@(private)
pattern_tile_copy_range :: proc "contextless" (origin, size, step, clip: f32) -> (first, last: i32) {
	EPS :: f32(1e-3)
	first = i32(math.floor((origin + EPS - clip) / step) + 1)
	last = i32(math.ceil((origin + size - EPS) / step) - 1)
	return
}

// Trims repeating axes of `plan` to the painted range `[lo, hi]` in tile
// pixel coordinates when that range is strictly narrower than one period.
@(private)
pattern_tile_trim :: proc "contextless" (plan: ^Pattern_Tile_Plan, lo, hi, extent: Vec2) {
	if hi.x < lo.x || hi.y < lo.y {
		return
	}
	for a in 0 ..< 2 {
		if !plan.repeat[a] {
			continue
		}
		pad: f32 = 0.5 if plan.supersampled[a] else 0
		l, h := math.floor(lo[a] - pad), math.ceil(hi[a] + pad)
		if h - l < f32(plan.size[a]) {
			plan.origin[a] = l
			plan.size[a] = u32(max(h - l, 1))
			plan.repeat[a] = false
			plan.first[a], plan.last[a] = pattern_tile_copy_range(plan.origin[a], f32(plan.size[a]), plan.step[a], extent[a] * plan.k[a])
		}
	}
}

// Sampling and repeat mode for a planned pattern tile.
@(private)
pattern_tile_reading :: proc "contextless" (plan: Pattern_Tile_Plan) -> (sampling: Image_Sampling, repeat: Image_Repeat) {
	if !plan.supersampled.x && !plan.supersampled.y {
		sampling = .Nearest
	}
	if plan.repeat.x {
		repeat += {.X}
	}
	if plan.repeat.y {
		repeat += {.Y}
	}
	return
}

// Pre-filtering parameters for a repeating supersampled tile sampled under
// tile-to-target transform `to_space` (translation-independent).
@(private)
pattern_prefilter_params :: proc "contextless" (size: [2]u32, to_space: Transform2D) -> (pf: Pattern_Prefilter, ok: bool) {
	inv := transform_inverse(to_space)
	du := Vec2{inv[0] if size.x > 1 else 0, inv[1] if size.y > 1 else 0}
	dv := Vec2{inv[2] if size.x > 1 else 0, inv[3] if size.y > 1 else 0}
	sx := i32(clamp(int(math.round(math.hypot(du.x, du.y))), 1, 4))
	sy := i32(clamp(int(math.round(math.hypot(dv.x, dv.y))), 1, 4))
	if sx <= 1 && sy <= 1 {
		return {}, false
	}
	return Pattern_Prefilter{du = du, dv = dv, sx = sx, sy = sy}, true
}

// Transforms between pattern cell space, tile image pixels, and outer space
// for a planned pattern tile with cell-to-outer transform `t` and `origin`.
@(private)
pattern_tile_transforms :: proc "contextless" (plan: Pattern_Tile_Plan, t: Transform2D, origin: Vec2) -> (to_image, to_space: Transform2D) {
	if plan.device_box {
		to_image = transform_multiply(t, transform_translation(-plan.origin.x, -plan.origin.y))
		to_space = transform_translation(plan.origin.x, plan.origin.y)
		return
	}
	to_tile := transform_multiply(transform_translation(-origin.x, -origin.y), transform_scaling(plan.k.x, plan.k.y))
	to_image = transform_multiply(to_tile, transform_translation(-plan.origin.x, -plan.origin.y))
	to_space = transform_multiply(transform_inverse(to_image), t)
	return
}

// Cell-to-tile transform and tile-space clip rectangle for copy `(i, j)`.
@(private)
pattern_copy_placement :: proc "contextless" (plan: Pattern_Tile_Plan, to_image: Transform2D, step: Vec2, clip: Rect, i, j: i32) -> (copy_xform: Transform2D, scissor_rect: Rect) {
	if plan.device_box {
		copy_xform = transform_multiply(transform_translation(f32(i) * abs(step.x), f32(j) * abs(step.y)), to_image)
		return
	}
	at := Vec2{f32(i) * plan.step.x - plan.origin.x, f32(j) * plan.step.y - plan.origin.y}
	copy_xform = transform_multiply(to_image, transform_translation(at.x + plan.origin.x, at.y + plan.origin.y))
	scissor_rect = {at.x, at.y, clip.w * plan.k.x, clip.h * plan.k.y}
	return
}

// Builds a closed quad clip path for a single rotated/skewed `device_box` copy.
@(private)
pattern_device_clip_path :: proc(p: ^Path, copy_xform: Transform2D, clip: Rect) {
	path_reset(p)
	p0 := transform_point(copy_xform, clip.x, clip.y)
	p1 := transform_point(copy_xform, clip.x + clip.w, clip.y)
	p2 := transform_point(copy_xform, clip.x + clip.w, clip.y + clip.h)
	p3 := transform_point(copy_xform, clip.x, clip.y + clip.h)
	path_move_to(p, p0.x, p0.y)
	path_line_to(p, p1.x, p1.y)
	path_line_to(p, p2.x, p2.y)
	path_line_to(p, p3.x, p3.y)
	path_close(p)
}

// A pattern tile image (`w x h` pixels) to draw a pattern into: drawing
// goes to it until `layer_pattern_end`, which returns it for an image paint.
// Aligned, 1-texel and non-repeating 1x tiles read nearest; supersampled
// repeating tiles sample bilinearly and box-average over a pixel footprint
// in `sample_pattern` (`common.glsl`) on both backends alike so tile edges
// stay free of seams and gaps while aligned tiles stay at 1x nearest.
// Tiles are pooled with the layers, in the layers' format.
@(private)
rec_layer_pattern_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, w, h: u32, flags: Image_Flags = {.Premultiplied, .Transient}) -> Image_Id {
	return layer_offscreen_begin(ls, c, &ls.tiles, w, h, ls.format, flags)
}

@(private)
rec_layer_pattern_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	layer_offscreen_end(ls, c)
}

// A transparent `w x h` image (edges clamped) to draw into until
// `layer_image_end`; it holds what was drawn for the rest of the frame
// (commands run in order, so later commands of the frame can sample it, as
// a shader child). Pooled like the layers, by size and format; nests.
// `format` is RGBA8 or RGBA16F: an RGBA16F image holds what RGBA8 would
// (premultiplied, sRGB-encoded) in half floats, so faint levels an 8-bit
// texel rounds away survive; layers and pattern tiles made inside it are
// RGBA16F too, and feTurbulence is unrounded (feComponentTransfer stays an
// 8-bit lookup, as resvg's). Values past 1, which only a composite that adds makes (`.Lighter`, or
// blend factors that add), are kept, not clamped.
@(private)
rec_layer_image_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, w, h: u32, format := Pixel_Format.RGBA8) -> Image_Id {
	assert(format == .RGBA8 || format == .RGBA16F, "an offscreen image is RGBA8 or RGBA16F")
	return layer_offscreen_begin(ls, c, &ls.images, w, h, format, {.Premultiplied, .Transient})
}

@(private)
rec_layer_image_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	layer_offscreen_end(ls, c)
}

// Hands an image from `layer_image_begin` back before the frame ends, once
// every command that reads it is recorded: a later image may then reuse it.
layer_image_release :: proc(ls: ^Layer_Stack, id: Image_Id) {
	for &t in ls.images {
		if t.id == id {
			t.in_use = false
		}
	}
}

// Claims a pooled image from `pool` free this frame (exact size, format and
// flags), or creates one without switching render target.
@(private)
layer_pool_take :: proc(ls: ^Layer_Stack, c: ^Canvas, pool: ^[dynamic]Pooled_Layer, w, h: u32, format: Pixel_Format, flags: Image_Flags) -> Image_Id {
	id := Image_Id{}
	// Reused within the frame only once released, and then only where that
	// is how images share memory (Backend.transient_by_lifetime).
	again := !c.target.transient_by_lifetime
	for &t in pool {
		if !t.in_use && t.w == w && t.h == h && t.format == format && (again || t.last_used != ls.frame) {
			if info, _ := image_info(t.id); info.flags != flags {
				continue
			}
			t.in_use = true
			t.last_used = ls.frame
			id = t.id
			break
		}
	}
	if !image_id_valid(id) {
		id, _ = create_image_empty(c, w, h, format, flags)
		append(pool, Pooled_Layer{id, w, h, format, true, ls.frame, 0})
	}
	return id
}

// Records `rec_filter_image(c, target, filter, source)` hoisted before any
// currently open layer pushed at or after `ready_cmd`, returning whether the
// filtered output is visible outside all open layers (cacheable for the frame).
@(private)
layer_filter_image_hoisted :: proc(ls: ^Layer_Stack, c: ^Canvas, target: Image_Id, filter: Image_Filter, source: Image_Id, ready_cmd: int) -> (cacheable: bool) {
	k0 := len(ls.frames)
	for k0 > 0 && ls.frames[k0 - 1].mark.commands >= ready_cmd {
		k0 -= 1
	}
	if k0 == len(ls.frames) {
		rec_filter_image(c, target, filter, source)
		return len(ls.frames) == 0
	}
	at := ls.frames[k0].mark.commands
	f_at := ls.frames[k0].mark.filters
	inject_at(&c.filters, f_at, filter)
	for &cmd in c.commands[at:] {
		if fi, ok := &cmd.type.(Cmd_Filter_Image); ok && int(fi.filter) >= f_at {
			fi.filter += 1
		}
	}
	inject_at(&c.commands, at, Command{type = Cmd_Filter_Image{target, u32(f_at)}, image = source})
	for &f in ls.frames[k0:] {
		f.mark.commands += 1
		f.mark.filters += 1
		f.content += 1
	}
	return k0 == 0
}

// An image of `pool` free this frame (exact size, format and flags), else
// a new one, made the render target. Layers pushed until
// `layer_offscreen_end` work in it: a blend reads it as the backdrop, so
// its layers must be its size, and they keep its precision.
@(private)
layer_offscreen_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, pool: ^[dynamic]Pooled_Layer, w, h: u32, format: Pixel_Format, flags: Image_Flags) -> Image_Id {
	id := layer_pool_take(ls, c, pool, w, h, format, flags)
	layer_offscreen_into(ls, c, id, w, h, format, false)
	return id
}

// Makes image `id` (`w x h`, `format`) the render target until
// `layer_offscreen_end`, as layer_offscreen_begin does: cleared, or with
// what it holds when `keep`.
@(private)
layer_offscreen_into :: proc(ls: ^Layer_Stack, c: ^Canvas, id: Image_Id, w, h: u32, format: Pixel_Format, keep: bool) {
	layer_target_begin(ls, c, id, keep)
	top := &ls.targets[len(ls.targets) - 1]
	top.outer, top.outer_format = {ls.width, ls.height}, ls.format
	ls.width, ls.height, ls.format = w, h, format
}

@(private)
layer_offscreen_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	top := ls.targets[len(ls.targets) - 1]
	ls.width, ls.height, ls.format = top.outer.x, top.outer.y, top.outer_format
	layer_target_end(ls, c)
}

// Redirects drawing into a new layer until the matching `layer_pop`.
@(private)
rec_layer_push :: proc(ls: ^Layer_Stack, c: ^Canvas, params: Layer_Params, filter_draws: [][]Range = nil) {
	depth := len(ls.frames)
	f: Layer_Frame
	f.mark = rec_mark(c)
	f.releases = ls.releases
	f.opacity = params.opacity if params.opacity > 0 else 1
	t := current_transform(c)
	f.blur_px = params.blur * transform_average_scale(t)
	f.xform = t
	f.blend = params.blend
	f.mask_alpha = params.mask_alpha
	f.mask_invert = params.mask_invert
	f.mask_luminance = params.mask_luminance
	f.velocity = ls.targets[len(ls.targets) - 1].velocity
	f.scissor = scissor_pixels(state(c).scissor)
	if params.blend != .Normal && depth > 0 {
		// Blending reads the layer under it as an image of the canvas size.
		ls.frames[depth - 1].full = true
	}
	single: [1]Filter
	fls := params.filters
	if len(fls) == 0 && params.filter != nil {
		single[0] = params.filter^
		fls = single[:]
	}
	if len(fls) > 0 {
		slot := ls.filter_top
		ls.filter_top += len(fls)
		for len(ls.filters) < ls.filter_top {
			append(&ls.filters, Layer_Filter{})
		}
		for &src, k in fls {
			lf := &ls.filters[slot + k]
			lf.srgb, lf.region = src.srgb, src.region
			clear(&lf.primitives)
			append(&lf.primitives, ..src.primitives)
			clear(&lf.merge_refs)
			append(&lf.merge_refs, ..src.merge_refs)
			clear(&lf.values)
			append(&lf.values, ..src.values)
			clear(&lf.images)
			append(&lf.images, ..src.images)
			clear(&lf.draws)
			if k < len(filter_draws) {
				append(&lf.draws, ..filter_draws[k])
			}
		}
		f.filter_count = len(fls)
		f.filter_slot = slot
	}
	for len(ls.stand_ins) <= depth {
		info := Image_Info{{.Premultiplied}, ls.width, ls.height, .RGBA8}
		append(&ls.stand_ins, Layer_Stand_In{image_table_alloc_virtual(&c.images, info), image_table_alloc_virtual(&c.images, info)})
	}
	// Sized to what the layer works in: the canvas or an offscreen image.
	for id in ([2]^Image_Id{&ls.stand_ins[depth].content, &ls.stand_ins[depth].mask}) {
		id.info.width, id.info.height = ls.width, ls.height
		if e := image_table_get(&c.images, id^); e != nil {
			e.info.width, e.info.height = ls.width, ls.height
		}
	}
	append(&ls.frames, f)
	layer_target_begin(ls, c, ls.stand_ins[depth].content, velocity = f.velocity)
	ls.frames[depth].content = len(c.commands)
}

// Starts drawing the top layer's mask: until `layer_mask_end`, drawing
// goes to the mask, and the layer shows where the mask is opaque (alpha).
@(private)
rec_layer_mask_begin :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	depth := len(ls.frames) - 1
	ls.frames[depth].masked = true
	layer_target_end(ls, c)
	layer_target_begin(ls, c, ls.stand_ins[depth].mask)
}

@(private)
rec_layer_mask_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	depth := len(ls.frames) - 1
	layer_target_end(ls, c)
	layer_target_begin(ls, c, ls.stand_ins[depth].content, keep = true, velocity = ls.frames[depth].velocity)
}

// Ends the top layer: blurs, clips, masks and composites it.
@(private)
rec_layer_pop :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	depth := len(ls.frames) - 1
	f := pop(&ls.frames)
	defer if f.filter_count > 0 {
		ls.filter_top -= f.filter_count
	}
	drawn := len(c.commands)
	layer_target_end(ls, c)
	si := ls.stand_ins[depth]
	win, bounds, visible := layer_window(ls, c, &f, si)
	if !visible {
		rec_truncate(c, f.mark)
		return
	}
	if layer_group(c, &f, c.commands[f.content:drawn], bounds) {
		return
	}
	// The global alpha applied to the draws recorded into the layer; the
	// filter, clip, mask and composite run at alpha 1, the layer's own
	// opacity applied once.
	save(c)
	set_global_alpha(c, 1)
	defer restore(c)
	w, h := win.w, win.h
	content := layer_acquire(ls, c, w, h, f.releases)
	mask := Image_Id{}
	if f.masked {
		mask = layer_acquire(ls, c, w, h, f.releases)
	}
	layer_relocate(c, f.mark.commands, si, content, mask, win)
	ls.window = win
	x, y := f32(win.x), f32(win.y)
	// The content's twin holds its motion, which composites cut to the
	// layer's coverage, whatever image that ends in.
	drew := content
	for k in 0 ..< f.filter_count {
		fl, fdraws := layer_filter(ls, f.filter_slot + k)
		// The region cuts what the filter sees and what it makes.
		filter_region_clip(ls, c, &fl, f.xform, content)
		content = apply_filter(ls, c, &fl, content, f.xform, draws = fdraws)
		filter_region_clip(ls, c, &fl, f.xform, content)
	}
	if f.blur_px > 0 {
		content = layer_blur(ls, c, content, f.blur_px)
	}
	// A luminance mask is read as its luminance (the straight color's
	// times alpha) where it's drawn (Shader_Type.Fill_Image_Luminance).
	mask_read: Maybe(Mask_Luminance)
	if f.masked && !f.mask_alpha {
		mask_read = f.mask_luminance
	}
	// The clip it was pushed under (SVG's order: filter, clip, mask,
	// opacity) cuts the composite: the content, masked or not, is drawn
	// onto the target under it.
	scissor := f.scissor
	if f.masked {
		keep := layer_acquire(ls, c, w, h)
		layer_target_begin(ls, c, keep, origin = {i32(win.x), i32(win.y)})
		save(c)
		// The content was cut by the scissor and the composite cuts what
		// spreads past it, so the mask is drawn whole (cutting it too would
		// count the scissor's edge twice).
		reset_scissor(c)
		masks := !f.mask_invert
		if masks {
			c.image_luminance = mask_read
			layer_blit(ls, c, mask, x, y, w, h, 1)
			c.image_luminance = nil
		}
		set_composite_operation(c, .Source_In if masks else .Source_Over)
		layer_blit(ls, c, content, x, y, w, h, 1)
		if f.mask_invert {
			// What the mask covers comes out.
			set_composite_operation(c, .Destination_Out)
			c.image_luminance = mask_read
			layer_blit(ls, c, mask, x, y, w, h, 1)
			c.image_luminance = nil
		}
		restore(c)
		layer_target_end(ls, c)
		layer_release(ls, content)
		layer_release(ls, mask)
		content = keep
	}
	if f.blend != .Normal {
		layer_blend_onto_target(ls, c, content, x, y, f.opacity, f.blend, scissor)
	} else {
		layer_blit(ls, c, content, x, y, w, h, f.opacity, scissor)
	}
	// The motion composites cut to the coverage the content composited
	// with: under a clip (or a clip's scissor), the content drawn under it.
	cut := content
	if f.velocity && c.motion_blur && state(c).clip != 0 {
		under := state(c).clip
		cut = layer_acquire(ls, c, w, h)
		layer_target_begin(ls, c, cut, origin = {i32(win.x), i32(win.y)})
		clip_set(c, under)
		layer_blit(ls, c, content, x, y, w, h, 1, scissor)
		layer_target_end(ls, c)
	}
	layer_composite_velocity(c, drew, cut, x, y, w, h, f.opacity)
	if cut != content {
		layer_release(ls, cut)
	}
	layer_release(ls, content)
}

// The whole pixels a scissor covers, in drawing coordinates (a rotated
// one's bounding box); nil for no scissor.
@(private)
scissor_pixels :: proc "contextless" (s: Scissor) -> Maybe(Rect) {
	if !s.has_extent {
		return nil
	}
	m := s.transform
	hx := s.extent[0] * abs(m[0]) + s.extent[1] * abs(m[2])
	hy := s.extent[0] * abs(m[1]) + s.extent[1] * abs(m[3])
	x0, y0 := math.floor(m[4] - hx), math.floor(m[5] - hy)
	return Rect{x0, y0, math.ceil(m[4] + hx) - x0, math.ceil(m[5] + hy) - y0}
}

// Motion blur: the motion `source` drew (its twin) composited onto the
// current target's twin at `alpha`'s coverage times `opacity`, both images
// lying at (x, y); nothing where the target keeps no twin.
@(private = "file")
layer_composite_velocity :: proc(c: ^Canvas, source, alpha: Image_Id, x, y: f32, w, h: u32, opacity: f32) {
	if c.current_render_velocity {
		append(&c.commands, Command{type = Cmd_Composite_Velocity{source, alpha, x, y, f32(w), f32(h), opacity}})
	}
}

// Draws the layer `f` as a group of its shapes (`Cmd_Draw_Shapes.group`)
// when it has only an opacity and drew (`drawn`, within `bounds`) one shape
// draw, source-over, inside its scissor (so the composite would cut
// nothing): shapes sharing an image, blend and scissor record as one
// (`push_shape`), so that is every layer of plain shapes whose curves
// are few enough (LAYER_GROUP_MAX_WORDS).
@(private = "file")
layer_group :: proc(c: ^Canvas, f: ^Layer_Frame, drawn: []Command, bounds: Bounds) -> bool {
	// Under a clip its draw, recorded unclipped, can't go onto the target.
	if f.filter_count > 0 || f.blur_px > 0 || f.masked || f.full || f.blend != .Normal || len(drawn) != 1 || state(c).clip != 0 {
		return false
	}
	if r, ok := f.scissor.?; ok && (bounds.minx < r.x || bounds.miny < r.y || bounds.maxx > r.x + r.w || bounds.maxy > r.y + r.h) {
		return false
	}
	cmd := drawn[0]
	d, ok := cmd.type.(Cmd_Draw_Shapes)
	if !ok || d.group != 0 || cmd.composite_operation != composite_state_from_op(.Source_Over) {
		return false
	}
	// The group shader draws fills; hairlines keep their own.
	words := 0
	for inst in c.shapes[d.instances.start:][:d.instances.count] {
		if inst.hairline > 0 {
			return false
		}
		words += len(instance_words(inst, c.shape_words[:]))
	}
	if words > LAYER_GROUP_MAX_WORDS {
		return false
	}
	resize(&c.commands, f.mark.commands)
	o := f.opacity
	cmd.composite_operation = state(c).composite_operation
	cmd.type = Cmd_Draw_Shapes{d.instances, solid_paint(c, {o, o, o, o}) + 1}
	append(&c.commands, cmd)
	return true
}

// The filter at `slot`: its copy, valid until that slot is released.
@(private = "file")
layer_filter :: proc(ls: ^Layer_Stack, slot: int) -> (Filter, []Range) {
	lf := &ls.filters[slot]
	return {primitives = lf.primitives[:], merge_refs = lf.merge_refs[:], srgb = lf.srgb, region = lf.region, values = lf.values[:], images = lf.images[:]}, lf.draws[:]
}

// The window of the layer `f` and the bounds of what it
// drew (empty for a whole-canvas layer), false when nothing of it would
// show.
@(private = "file")
layer_window :: proc(ls: ^Layer_Stack, c: ^Canvas, f: ^Layer_Frame, si: Layer_Stand_In) -> (win: Layer_Window, drawn: Bounds, visible: bool) {
	cw, ch := ls.width, ls.height
	if cw == 0 || ch == 0 {
		return {}, EMPTY_BOUNDS, false
	}
	if f.full {
		return {0, 0, cw, ch}, EMPTY_BOUNDS, true
	}
	mask: Bounds
	drawn, mask = layer_scan(c, f.mark.commands, si)
	// How far the effects move or spread a pixel; a pixel of the result
	// depends only on what was drawn that close to it.
	reach: Vec2
	area := Bounds{0, 0, f32(cw), f32(ch)}
	if f.filter_count <= 1 {
		bounded := true
		if f.filter_count == 1 {
			fl, _ := layer_filter(ls, f.filter_slot)
			reach, bounded = filter_reach(&fl, f.xform)
			if rb, ok := filter_region_device(&fl, f.xform); ok {
				area = rb
			}
		}
		if f.blur_px > 0 {
			reach += blur_reach({f.blur_px, f.blur_px}, LAYER_MAX_EXACT_SIGMA)
		}
		if bounded {
			area = bounds_intersect(area, bounds_grow(drawn, reach))
		}
	} else {
		canvas_b := Bounds{0, 0, f32(cw), f32(ch)}
		cur := drawn
		cur_bounded := true
		buf := EMPTY_BOUNDS
		for k in 0 ..< f.filter_count {
			fl, _ := layer_filter(ls, f.filter_slot + k)
			r_k, b_k := filter_reach(&fl, f.xform)
			reach += r_k
			if b_k && cur_bounded {
				if cur.minx <= cur.maxx && cur.miny <= cur.maxy {
					cur = bounds_grow(cur, r_k)
				}
			} else {
				cur = canvas_b
				cur_bounded = false
			}
			if rb, ok := filter_region_device(&fl, f.xform); ok {
				cur = bounds_intersect(cur, rb) if cur_bounded else rb
				cur_bounded = true
			}
			if cur.minx < cur.maxx && cur.miny < cur.maxy {
				buf = bounds_union(buf, cur)
			} else {
				cur = EMPTY_BOUNDS
				cur_bounded = true
			}
		}
		if cur.minx >= cur.maxx || cur.miny >= cur.maxy || buf.minx >= buf.maxx || buf.miny >= buf.maxy {
			return {}, drawn, false
		}
		area = buf
		if f.blur_px > 0 {
			blur_r := blur_reach({f.blur_px, f.blur_px}, LAYER_MAX_EXACT_SIGMA)
			reach += blur_r
			area = bounds_grow(area, blur_r)
		}
	}
	if k := state(c).clip; k != 0 {
		// What it is pushed under cuts the composite: its cell (antialiased
		// edge included), and what the effects move into it.
		r := c.clips[k - 1].cell
		area = bounds_intersect(area, bounds_grow({f32(r[0]), f32(r[1]), f32(r[2]), f32(r[3])}, reach))
	}
	if f.masked && !f.mask_invert {
		area = bounds_intersect(area, bounds_grow(mask, reach))
	}
	x0 := max(math.floor(area.minx), 0)
	y0 := max(math.floor(area.miny), 0)
	x1 := min(math.ceil(area.maxx), f32(cw))
	y1 := min(math.ceil(area.maxy), f32(ch))
	if x1 <= x0 || y1 <= y0 {
		return {}, drawn, false
	}
	// A bucket-sized image, moved back inside the canvas where it would
	// stick out (so it never holds what lies beyond the canvas edge).
	win.w = layer_bucket(u32(x1 - x0), cw)
	win.h = layer_bucket(u32(y1 - y0), ch)
	win.x = min(u32(x0), cw - win.w)
	win.y = min(u32(y0), ch - win.h)
	return win, drawn, true
}

// Bounds (device pixels) of what the commands since `start` drew into the
// stand-ins of `si`.
@(private = "file")
layer_scan :: proc(c: ^Canvas, start: int, si: Layer_Stand_In) -> (content, mask: Bounds) {
	content, mask = EMPTY_BOUNDS, EMPTY_BOUNDS
	into: ^Bounds
	for &cmd in c.commands[start:] {
		if rt, ok := cmd.type.(Cmd_Set_Render_Target); ok {
			id, _ := rt.target.(Image_Id)
			into = &content if id.key == si.content.key else (&mask if id.key == si.mask.key else nil)
			continue
		}
		if into == nil {
			continue
		}
		if b, ok := command_bounds(c, &cmd); ok {
			into^ = bounds_union(into^, b)
		}
	}
	return
}

// The device-space bounds of the pixels a command can change on its
// target; false for commands that draw nothing there.
@(private = "file")
command_bounds :: proc(c: ^Canvas, cmd: ^Command) -> (b: Bounds, ok: bool) {
	b = EMPTY_BOUNDS
	#partial switch v in cmd.type {
	case Cmd_Clear_Rect:
		// Clearing to transparent adds nothing.
		if v.color.a <= 0 {
			return
		}
		b = {f32(v.x), f32(v.y), f32(v.x + v.w), f32(v.y + v.h)}
	case Cmd_Draw_Shapes:
		for inst in c.shapes[v.instances.start:][:v.instances.count] {
			b = bounds_union(b, instance_bounds(inst, c.shape_words[:]))
		}
	case:
		return
	}
	if sr, has := cmd.scissor_rect.?; has {
		b = bounds_intersect(b, {sr.x, sr.y, sr.x + sr.w, sr.y + sr.h})
	}
	return b, b.minx < b.maxx && b.miny < b.maxy
}



@(private)
bounds_union :: proc "contextless" (a, b: Bounds) -> Bounds {
	return {min(a.minx, b.minx), min(a.miny, b.miny), max(a.maxx, b.maxx), max(a.maxy, b.maxy)}
}

@(private)
bounds_intersect :: proc "contextless" (a, b: Bounds) -> Bounds {
	return {max(a.minx, b.minx), max(a.miny, b.miny), min(a.maxx, b.maxx), min(a.maxy, b.maxy)}
}

@(private)
bounds_grow :: proc "contextless" (b: Bounds, d: Vec2) -> Bounds {
	return {b.minx - d.x, b.miny - d.y, b.maxx + d.x, b.maxy + d.y}
}

// Points the commands since `start` that use the stand-ins of `si` at
// `content` and `mask`, placed at the window's corner. Nested layers were
// relocated by their own pop.
@(private = "file")
layer_relocate :: proc(c: ^Canvas, start: int, si: Layer_Stand_In, content, mask: Image_Id, win: Layer_Window) {
	swap :: #force_inline proc "contextless" (id: ^Image_Id, si: Layer_Stand_In, content, mask: Image_Id) -> bool {
		if id.key == si.content.key {
			id^ = content
		} else if id.key == si.mask.key {
			id^ = mask
		} else {
			return false
		}
		return true
	}
	for &cmd in c.commands[start:] {
		// A stand-in read as an image: the backdrop of a blending child.
		swap(&cmd.image, si, content, mask)
		#partial switch &v in cmd.type {
		case Cmd_Set_Render_Target:
			if id, ok := &v.target.(Image_Id); ok && swap(id, si, content, mask) {
				v.origin = {i32(win.x), i32(win.y)}
			}
		case Cmd_Filter_Image:
			swap(&v.target_image, si, content, mask)
			#partial switch &fv in c.filters[v.filter] {
			case Blend:
				swap(&fv.backdrop, si, content, mask)
			case Composite:
				swap(&fv.backdrop, si, content, mask)
			}
		case Cmd_Run_Program:
			run := &c.runs[v.run]
			swap(&run.target, si, content, mask)
			for &ch in run.channels {
				swap(&ch, si, content, mask)
			}
		}
	}
}

// Blends `src`, a window-sized image at (x, y), onto the current target
// within `clip`, which must be a layer image of the canvas size (see
// `Layer_Frame.full`): through a copy of the window's backdrop, so that no
// draw reads the target it writes.
@(private = "file")
layer_blend_onto_target :: proc(ls: ^Layer_Stack, c: ^Canvas, src: Image_Id, x, y, opacity: f32, mode: Blend_Mode, clip: Maybe(Rect)) {
	w, h := ls.window.w, ls.window.h
	target, is_image := ls.targets[len(ls.targets) - 1].target.(Image_Id)
	if !is_image {
		// No backdrop image to read: composite normally.
		layer_blit(ls, c, src, x, y, w, h, opacity, clip)
		return
	}
	// Under a path clip the source is first multiplied by its coverage
	// (below): then the blend works in half floats, so the result rounds
	// once, as an unclipped blend's does.
	under := state(c).clip
	format := Pixel_Format.RGBA16F if under != 0 else ls.format
	backdrop := layer_acquire(ls, c, w, h, format = format)
	layer_target_begin(ls, c, backdrop, keep = true, origin = {i32(x), i32(y)})
	save(c)
	set_composite_operation(c, .Copy)
	// The copy has no twin to write motion to: the motion is left as it is,
	// so that what's drawn after keeps its nearness.
	layer_blit(ls, c, target, 0, 0, ls.width, ls.height, 1, keep_motion = true)
	restore(c)
	layer_target_end(ls, c)
	source := src
	faded := Image_Id{}
	if under != 0 {
		// Under a path clip of coverage k: the blend is linear in the
		// source's alpha, so blending the source times k (and the opacity)
		// gives the backdrop replaced by k, exactly; the copy back is then
		// unclipped.
		faded = layer_acquire(ls, c, w, h, format = format)
		layer_target_begin(ls, c, faded, origin = {i32(x), i32(y)})
		clip_set(c, under)
		save(c)
		set_composite_operation(c, .Source_Over)
		layer_blit(ls, c, src, x, y, w, h, opacity)
		restore(c)
		layer_target_end(ls, c)
		source = faded
	} else if opacity < 1 {
		faded = layer_acquire(ls, c, w, h)
		m := COLOR_MATRIX_IDENTITY
		m.m[18] = opacity
		rec_filter_image(c, faded, m, src)
		source = faded
	}
	blended := layer_acquire(ls, c, w, h, format = format)
	rec_filter_image(c, blended, Blend{mode, backdrop}, source)
	save(c)
	clip_set(c, 0)
	set_composite_operation(c, .Copy)
	layer_blit(ls, c, blended, x, y, w, h, 1, clip)
	restore(c)
	layer_release(ls, blended)
	layer_release(ls, backdrop)
	if image_id_valid(faded) {
		layer_release(ls, faded)
	}
}

// Draws a `w x h` layer image at (x, y) on the current target, untransformed
// and clipped only to `clip` (drawing coordinates), at `opacity` times the
// global alpha. It writes no motion: a layer's goes by its velocity twin
// (layer_pop).
@(private)
layer_blit :: proc(ls: ^Layer_Stack, c: ^Canvas, layer: Image_Id, x, y: f32, w, h: u32, opacity: f32, clip: Maybe(Rect) = nil, keep_motion := false) {
	alpha := opacity * state(c).alpha
	save(c)
	if !keep_motion {
		state(c).motion = {}
	}
	set_global_alpha(c, 1)
	reset_transform(c)
	reset_scissor(c)
	if r, ok := clip.?; ok {
		scissor(c, r.x, r.y, r.w, r.h)
	}
	fw, fh := f32(w), f32(h)
	path_reset(&ls.scratch)
	path_rect(&ls.scratch, x, y, fw, fh)
	fill_path_row(c, &ls.scratch, false, image_row(c, layer, {x, y}, {fw, fh}, alpha))
	restore(c)
}

// Blurs `src` (released) into a new layer of the window's size. Above the
// backends' exact range the blur runs on a downscaled copy, which loses
// nothing for a blur that wide.
@(private)
layer_blur :: proc(ls: ^Layer_Stack, c: ^Canvas, src: Image_Id, sigma: f32) -> Image_Id {
	dst := layer_acquire(ls, c, ls.window.w, ls.window.h)
	layer_blur_into(ls, c, dst, src, {sigma, sigma}, LAYER_MAX_EXACT_SIGMA)
	layer_release(ls, src)
	return dst
}

// The small image a blur `f` times too wide for its filter runs on: the canvas in
// gw x gh cells, so that a moving window's blur doesn't shimmer; sw x sh of them,
// from cell (c0, r0), under the window plus one each side for bilinear filtering.
@(private = "file")
layer_blur_cells :: proc(ls: ^Layer_Stack, f: f32) -> (gw, gh, c0, r0, sw, sh: u32) {
	win := ls.window
	cw, ch := f32(ls.width), f32(ls.height)
	gw = max(u32(math.ceil(cw / f)), 1)
	gh = max(u32(math.ceil(ch / f)), 1)
	c0 = u32(max(math.floor(f32(win.x) * f32(gw) / cw) - 1, 0))
	c1 := u32(min(math.ceil(f32(win.x + win.w) * f32(gw) / cw) + 1, f32(gw)))
	r0 = u32(max(math.floor(f32(win.y) * f32(gh) / ch) - 1, 0))
	r1 := u32(min(math.ceil(f32(win.y + win.h) * f32(gh) / ch) + 1, f32(gh)))
	sw = layer_bucket(c1 - c0, gw)
	sh = layer_bucket(r1 - r0, gh)
	c0 = min(c0, gw - sw)
	r0 = min(r0, gh - sh)
	return
}

// Blurs `src` into `dst` (both of the window's size) with per-axis sigma in
// pixels, `edge` beyond `src`. Above `max_exact` the blur runs on a copy
// downscaled by sigma / max_exact, on the grid a whole-canvas copy would
// use, so the result does not depend on where the window is.
@(private)
layer_blur_into :: proc(ls: ^Layer_Stack, c: ^Canvas, dst, src: Image_Id, sigma: [2]f32, max_exact: f32, edge := Blur_Edge.Transparent) {
	s := max(sigma.x, sigma.y)
	if s <= max_exact {
		rec_filter_image(c, dst, Blur_XY{sigma.x, sigma.y, edge}, src)
		return
	}
	win := ls.window
	f := s / max_exact
	gw, gh, c0, r0, sw, sh := layer_blur_cells(ls, f)
	cw, ch := f32(ls.width), f32(ls.height)
	// Cell (i, j) of `small` is cell (c0 + i, r0 + j) of the canvas; the
	// copies keep dst's precision.
	info, _ := image_info(dst)
	small := layer_acquire(ls, c, sw, sh, format = info.format)
	layer_draw_image(
		ls,
		c,
		small,
		sw,
		sh,
		src,
		f32(win.x) * f32(gw) / cw - f32(c0),
		f32(win.y) * f32(gh) / ch - f32(r0),
		f32(win.w) * f32(gw) / cw,
		f32(win.h) * f32(gh) / ch,
	)
	blurred := layer_acquire(ls, c, sw, sh, format = info.format)
	rec_filter_image(c, blurred, Blur_XY{sigma.x / f, sigma.y / f, edge}, small)
	layer_release(ls, small)
	layer_draw_image(
		ls,
		c,
		dst,
		win.w,
		win.h,
		blurred,
		f32(c0) * cw / f32(gw) - f32(win.x),
		f32(r0) * ch / f32(gh) - f32(win.y),
		f32(sw) * cw / f32(gw),
		f32(sh) * ch / f32(gh),
	)
	layer_release(ls, blurred)
}

// A bloom (`.Bloom`): `src` plus `intensity` of a Gaussian of `sigma` over its
// light above `threshold`, as o3d's over a 3D frame, so the same numbers give the
// same glow: per pixel at half its size, the Gaussian on a small image, added in
// one pass at its size. `encoded`: `src` and `dst` are sRGB-encoded.
@(private)
layer_bloom_into :: proc(ls: ^Layer_Stack, c: ^Canvas, dst, src: Image_Id, threshold, intensity: f32, sigma: [2]f32, encoded: bool) {
	win := ls.window
	half_w, half_h := (win.w + 1) / 2, (win.h + 1) / 2
	bright := layer_acquire(ls, c, half_w, half_h, format = .RGBA16F)
	rec_filter_image(c, bright, Bloom_Bright{threshold, encoded}, src)
	s := max(sigma.x, sigma.y)
	glow: Image_Id
	uv: [4]f32
	if s / 2 <= BLUR_MAX_EXACT_SIGMA {
		glow = layer_acquire(ls, c, half_w, half_h, format = .RGBA16F)
		rec_filter_image(c, glow, Blur_XY{sigma.x / 2, sigma.y / 2, .Transparent}, bright)
		uv = {1 / f32(half_w * 2), 1 / f32(half_h * 2), 0, 0}
	} else {
		f := s / BLUR_MAX_EXACT_SIGMA
		gw, gh, c0, r0, sw, sh := layer_blur_cells(ls, f)
		cw, ch := f32(ls.width), f32(ls.height)
		scale := [2]f32{f32(gw) / cw, f32(gh) / ch}
		small := layer_acquire(ls, c, sw, sh, format = .RGBA16F)
		layer_draw_image(ls, c, small, sw, sh, bright, f32(win.x) * scale.x - f32(c0), f32(win.y) * scale.y - f32(r0), f32(win.w) * scale.x, f32(win.h) * scale.y)
		glow = layer_acquire(ls, c, sw, sh, format = .RGBA16F)
		rec_filter_image(c, glow, Blur_XY{sigma.x / f, sigma.y / f, .Transparent}, small)
		layer_release(ls, small)
		uv = {scale.x / f32(sw), scale.y / f32(sh), (f32(win.x) * scale.x - f32(c0)) / f32(sw), (f32(win.y) * scale.y - f32(r0)) / f32(sh)}
	}
	layer_release(ls, bright)
	rec_filter_image(c, dst, Bloom_Add{glow, intensity, uv, encoded}, src)
	layer_release(ls, glow)
}

// Blurs what the current target holds under `p` (current units and
// transform) with a Gaussian of `sigma` (current units) and fills `p` with
// it, in draw order: the backdrop of a translucent panel drawn next (CSS
// backdrop-filter: blur()). Past the target's edges the blur repeats them.
// The target must hold its pixels: the root layer (`rec_layer_stack_begin`
// with `root_layer`, which a frame drawing one onto the screen takes) or an
// offscreen image, with no layer pushed; otherwise nothing is drawn. The fill takes the current
// scissor, global alpha and blend.
@(private)
rec_layer_backdrop_blur :: proc(ls: ^Layer_Stack, c: ^Canvas, p: ^Path, sigma: f32) {
	top := ls.targets[len(ls.targets) - 1]
	backdrop, is_image := top.target.(Image_Id)
	if !is_image || len(ls.frames) > 0 || sigma <= 0 {
		return
	}
	info, _ := image_info(backdrop)
	t := state(c).transform
	s := sigma * transform_average_scale(t)
	// The target's pixels the blur reads: the path's, grown by its reach.
	reach := blur_reach({s, s}, LAYER_MAX_EXACT_SIGMA)
	b := path_contours_bounds(p, 0, len(p.contours), t)
	ox, oy := f32(top.origin.x), f32(top.origin.y)
	x0 := max(math.floor(b.minx - reach.x), ox)
	y0 := max(math.floor(b.miny - reach.y), oy)
	x1 := min(math.ceil(b.maxx + reach.x), ox + f32(info.width))
	y1 := min(math.ceil(b.maxy + reach.y), oy + f32(info.height))
	if !(x0 < x1 && y0 < y1) {
		return
	}
	// Pooled by bucket size; past the target the copy repeats its edges, as
	// the blur does.
	w := layer_bucket(u32(x1 - x0), info.width)
	h := layer_bucket(u32(y1 - y0), info.height)
	x0 = min(x0, ox + f32(info.width - w))
	y0 = min(y0, oy + f32(info.height - h))
	region := layer_acquire(ls, c, w, h)
	layer_draw_image(ls, c, region, w, h, backdrop, ox - x0, oy - y0, f32(info.width), f32(info.height))
	blurred := layer_acquire(ls, c, w, h)
	window := ls.window
	ls.window = {u32(x0 - ox), u32(y0 - oy), w, h}
	layer_blur_into(ls, c, blurred, region, {s, s}, LAYER_MAX_EXACT_SIGMA, .Clamp)
	ls.window = window
	layer_release(ls, region)
	// The path in device pixels, so the blurred pixels land where they
	// were read whatever the transform.
	save(c)
	reset_transform(c)
	path_reset(&ls.scratch)
	path_append(&ls.scratch, p, t)
	fill_path_row(c, &ls.scratch, true, image_row(c, blurred, {x0, y0}, {f32(w), f32(h)}))
	restore(c)
	layer_release(ls, blurred)
}

// How far (pixels per axis) a blur of `sigma` reads: its taps, plus the
// cells of the downscaled copy above `max_exact`.
@(private)
blur_reach :: proc "contextless" (sigma: Vec2, max_exact: f32) -> Vec2 {
	r := Vec2{math.ceil(3 * max(sigma.x, 0)) + 1, math.ceil(3 * max(sigma.y, 0)) + 1}
	if s := max(sigma.x, sigma.y); s > max_exact {
		r += 3 * math.ceil(s / max_exact) + 2
	}
	return r
}

// The image size for `n` pixels: steps of an eighth of the next power of
// two (16 at least), at most `limit`, so a layer whose size changes from
// frame to frame mostly finds its image in the pool.
@(private)
layer_bucket :: proc "contextless" (n, limit: u32) -> u32 {
	step := max(u32(math.next_power_of_two(int(n))) / 8, 16)
	return min((n + step - 1) / step * step, limit)
}

// A transparent `w x h` layer image of `format` (nil: the stack's) from
// the pool, one not released after release number `released_by`.
@(private)
layer_acquire :: proc(ls: ^Layer_Stack, c: ^Canvas, w, h: u32, released_by := max(u32), format: Maybe(Pixel_Format) = nil) -> Image_Id {
	format := format.? or_else ls.format
	// Reused within the frame only where that is how images share memory
	// (Backend.transient_by_lifetime).
	again := !c.target.transient_by_lifetime
	for &l in ls.pool {
		if !l.in_use && l.w == w && l.h == h && l.format == format && l.released <= released_by && (again || l.last_used != ls.frame) {
			l.in_use = true
			l.last_used = ls.frame
			return l.id
		}
	}
	id, _ := create_image_empty(c, w, h, format, {.Premultiplied, .Transient})
	append(&ls.pool, Pooled_Layer{id, w, h, format, true, ls.frame, 0})
	return id
}

// An image holding `src` (RGBA8) for the rest of the frame: one of the
// upload pool not used yet this frame (exact size), else a new one.
@(private)
layer_upload :: proc(ls: ^Layer_Stack, c: ^Canvas, src: Image_Source, flags: Image_Flags) -> Image_Id {
	id := Image_Id{}
	for &t in ls.uploads {
		if !t.in_use && t.w == src.width && t.h == src.height {
			info, _ := image_info(t.id)
			if info.flags != flags {
				continue
			}
			t.in_use = true
			t.last_used = ls.frame
			id = t.id
			break
		}
	}
	if !image_id_valid(id) {
		id, _ = create_image_empty(c, src.width, src.height, .RGBA8, flags)
		append(&ls.uploads, Pooled_Layer{id, src.width, src.height, .RGBA8, true, ls.frame, 0})
	}
	update_image(c, id, src, 0, 0)
	return id
}

// The lattice image of a `Turbulence` filter with `seed`, made once and
// kept while used.
@(private)
layer_turbulence_lattice :: proc(ls: ^Layer_Stack, c: ^Canvas, seed: i32) -> Image_Id {
	for &l in ls.lattices {
		if l.seed == seed {
			l.last_used = ls.frame
			return l.id
		}
	}
	px := turbulence_lattice_pixels(seed)
	id, _ := create_image_empty(c, TURBULENCE_LATTICE_W, TURBULENCE_LATTICE_H, .RGBA16F, {.Premultiplied})
	update_image(c, id, {.RGBA16F, slice.to_bytes(px[:]), TURBULENCE_LATTICE_W, TURBULENCE_LATTICE_H, 0}, 0, 0)
	append(&ls.lattices, Lattice_Image{seed, id, ls.frame})
	return id
}

layer_release :: proc(ls: ^Layer_Stack, id: Image_Id) {
	ls.releases += 1
	for &l in ls.pool {
		if l.id == id {
			l.in_use = false
			l.released = ls.releases
		}
	}
}

// Marks a pool's images free and frees those unused for LAYER_KEEP_FRAMES.
@(private = "file")
layer_pool_reset :: proc(c: ^Canvas, pool: ^[dynamic]Pooled_Layer, frame: u32) {
	for i := 0; i < len(pool); {
		if frame - pool[i].last_used > LAYER_KEEP_FRAMES {
			delete_image(c, pool[i].id)
			unordered_remove(pool, i)
			continue
		}
		pool[i].in_use = false
		i += 1
	}
}

// Replaces `dst` (dw x dh) with `src` painted as an image at (x, y, w, h).
@(private = "file")
layer_draw_image :: proc(ls: ^Layer_Stack, c: ^Canvas, dst: Image_Id, dw, dh: u32, src: Image_Id, x, y, w, h: f32) {
	layer_target_begin(ls, c, dst)
	save(c)
	set_global_alpha(c, 1)
	reset_transform(c)
	reset_scissor(c)
	path_reset(&ls.scratch)
	path_rect(&ls.scratch, 0, 0, f32(dw), f32(dh))
	fill_path_row(c, &ls.scratch, false, image_row(c, src, {x, y}, {w, h}))
	restore(c)
	layer_target_end(ls, c)
}

// Directs drawing into `layer`, its top-left pixel at `origin` (cleared
// unless `keep`), with a velocity twin if `velocity`.
@(private)
layer_target_begin :: proc(ls: ^Layer_Stack, c: ^Canvas, layer: Image_Id, keep := false, origin := [2]i32{}, velocity := false) {
	append(&ls.targets, Layer_Target{target = layer, origin = origin, velocity = velocity, clip = state(c).clip})
	clip_set(c, 0)
	render_target_set(c, layer, origin, velocity)
	if !keep {
		info, _ := image_info(layer)
		save(c)
		reset_scissor(c)
		rec_clear_rect(c, u32(origin.x), u32(origin.y), info.width, info.height, TRANSPARENT)
		restore(c)
	}
}

@(private)
layer_target_end :: proc(ls: ^Layer_Stack, c: ^Canvas) {
	ended := pop(&ls.targets)
	clip_set(c, ended.clip)
	t := ls.targets[len(ls.targets) - 1]
	render_target_set(c, t.target, t.origin, t.velocity)
}
