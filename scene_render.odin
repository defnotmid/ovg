package ovg

import "base:runtime"
import "core:math"
import "core:slice"

import cv "deps:ocurves"

// A Scene recorded onto a canvas, through its layer stack, so that either
// backend draws it with today's machinery (docs/scene.md, staging step 4).
// What this path can't yet draw exactly is rejected whole, before anything
// is recorded, rather than drawn approximately: a Porter-Duff operation
// with a mask, clips directly inside a knockout group, motion and filters
// inside a non-isolated, knockout or Porter-Duff group (and motion on a
// glyph run under a Porter-Duff operation), programs and
// external calls inside a layer, and the pattern cases listed at
// scene_record_supported. Non-isolated and knockout groups are
// drawn as scene_group and scene_knockout say, when something in them
// reads their backdrop (scene_backdrop_groups); otherwise as isolated
// groups, which composite the same. A layer or a run
// under a Porter-Duff operation is drawn into an image first, which then
// composites with the operation where it isn't transparent (bounded).
//
// A pattern cell is rendered once into a tile, before anything else: every
// copy of its draws that reaches the tile, in cell space mapped onto whole
// pixels, each cut to its clip rectangle. Copies that overlap (a step
// shorter than the clip rectangle) of a cell painting in Normal are folded
// from one drawing of the cell, each over those before it (scene_tile). A
// tile spans one lattice step, or only the part of the lattice its
// painters reach where that is less (a step longer than the canvas), at
// the finest scale it's painted at (a pattern inside a cell at that cell
// tile's); a step under a pixel there spans one, copies a pixel apart
// (scene_tile_plans). A pattern paint draws the tile repeating, through
// the cell's transform onto where it is painted. That is exact when the
// lattice lands on whole device pixels, and resampled otherwise. Masks
// read inside a cell are drawn there, in cell space.
//
// A mask read once is drawn where its reader is, into that layer's mask. One
// read more than once, inside a group drawn in passes, or needing a pass of
// its own is rendered once, before anything else and outside every layer,
// into an image of the canvas's size: a luminance mask's group isolated,
// then over its backdrop colour (PDF's /BC; black adds nothing to the
// luminance and is skipped), its transfer table (/TR) applied once to its
// value. Every reader copies that image into its own mask, 1:1. Clips by path and run are clip_path:
// coverage each draw takes.
//
// A layer's blur and filter graph go to layer_push under the layer's
// transform; motion starts a surface (set_motion) wherever it changes along
// the draws; programs and external calls are recorded at their place.

// What recording a scene works in, kept by the caller across scenes, and
// the per-render images it made, released by
// `scene_renderer_release` once the canvas has flushed.
@(private)
Scene_Renderer :: struct {
	path:      Path,
	glyph:     Path,
	clip:      Path,
	paths:     [dynamic]Path,
	operands:  [dynamic]Bool_Operand,
	booleans:  Bool_Scratch,
	images:    [dynamic]Image_Id,
	// Each image's size in pixels, which its paints' transforms map from.
	sizes:     [dynamic][2]u32,
	made:      [dynamic]Image_Id,
	rgba:      [dynamic]u8,
	// Per open Layer_Push, the mask its pop draws (0: none), as
	// scene_mask_ready made it ready.
	layer_masks: [dynamic]Scene_Layer_Mask,
	// Per open push, whether it pushed a layer (true) or saved a scissor.
	pushed_layer: [dynamic]bool,
	// Per mask, its image (none when nothing names it).
	mask_images: [dynamic]Image_Id,
	// Per pattern, its tile (none when nothing paints with it).
	tiles:       [dynamic]Scene_Tile,
	// What every transform read composes onto: the device for main and
	// masks, a tile's pixels inside a pattern cell.
	base:        Transform2D,
	// Inside an uncoloured cell: every paint is white, so only coverage
	// reaches the tile.
	white:       bool,
	// The look being drawn: its opacity (the draws' state rows') and
	// Porter-Duff operation (their commands'), not the canvas's state.
	alpha:       f32,
	op:          Composite_Operation,
	// How many pattern cells the draws being recorded are inside.
	cells:       int,
	// The device extent the scene draws in: the canvas, and every image a
	// bracket draws into.
	extent:      Vec2,
	// Drawing a non-isolated group's alpha: blend modes are off and groups
	// inside are isolated (scene_group).
	alpha_pass:  bool,
	// Drawing a knockout element's shape: white, opaque, unmasked, blend
	// modes off, groups plain (scene_knockout).
	shape_pass:  bool,
	// Per open Layer_Push, its Porter-Duff operation: anything but
	// source-over draws the layer into an image first (scene_bounded_end).
	layer_ops:   [dynamic]Composite_Operation,
	// The open bounded images, innermost last.
	bounded:     [dynamic]Image_Id,
	// How each image's paints read it (temp, for one record).
	reads:       []Scene_Image_Read,
	// Whether the frame draws in a root layer, and per mask its readers
	// outside pattern cells and whether one is in a group drawn in passes
	// (scene_record_supported; temp, for one record).
	root:           bool,
	mask_readers:   []int,
	mask_in_passes: []bool,
	// The draw index of every non-isolated group that reads its backdrop,
	// ascending (scene_backdrop_groups; temp, for one record).
	backdrop_groups: []u32,
	// Per path, its glyph words once built (scene_glyph_words; temp, for
	// one record).
	glyph_words: []Scene_Glyph_Words,
	// Motion blur, when the scene has motion and the canvas records it:
	// the surface the last draw started (its Motion_Id plus 1, 0 before
	// the first) and the motion set for it.
	moving:      bool,
	surface:     u32,
	motion:      Shape_Motion,
	// Per Scene paint, its row for this record (scene_paint_row), made in
	// the mode current then: `mode` names the current one (main's, a
	// pattern cell's, a knockout's shape pass), `modes` counts them.
	paint_rows:      [dynamic]Scene_Paint_Row,
	mode:            u32,
	modes:           u32,
	// Active layer stack during scene_record and cached pre-filtered tiles.
	ls:              ^Layer_Stack,
	tile_prefilters: [dynamic]Scene_Tile_Prefilter,
	target_stack:    [dynamic]Scene_Image_Id,
	image_ready_cmd: [dynamic]int,
	image_painted_px:[dynamic]f32,
}

@(private)
Scene_Tile_Prefilter :: struct {
	src: Image_Id,
	pf:  Pattern_Prefilter,
	dst: Image_Id,
}

// A Scene paint's row in the frame, the mode it was made in, and whether
// its colours are opaque (text drawn with it needs no group).
@(private)
Scene_Paint_Row :: struct {
	row:    Paint_Row,
	mode:   u32,
	opaque: bool,
}

// Scene paint `id`'s row: made once in each mode a record draws it in, in
// drawing coordinates (the Scene's transform onto the base), from the
// Scene paint itself, then named by every draw of it.
@(private)
scene_paint_row :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, id: Paint_Id) -> Scene_Paint_Row {
	e := &r.paint_rows[id - 1]
	if e.mode != r.mode {
		p, image, opaque, sampling, repeat := scene_paint_params(r, c, s, id)
		params_image_read(c, &p)
		e^ = {{add_paint(c, p), image, true, sampling, repeat}, r.mode, opaque}
	}
	return e^
}

// Scene paint `id`'s row fields in the current mode, the image its draws
// sample (an image, a tile, a gradient's ramp) and whether its colours are
// all opaque. The shape pass paints white; an uncoloured cell's paints are
// white too, an image keeping its alpha (a stencil). `alpha` multiplies
// its colours (straight, before premultiplying); a row for draws under
// `draw` (a glyph run's tint) maps through it back to drawing coordinates.
@(private = "file")
scene_paint_params :: proc(
	r: ^Scene_Renderer,
	c: ^Canvas,
	s: ^Scene,
	id: Paint_Id,
	alpha: f32 = 1,
	draw := TRANSFORM_IDENTITY,
) -> (
	p: Params,
	image: Image_Id,
	opaque: bool,
	sampling: Image_Sampling,
	repeat: Image_Repeat,
) {
	// The paint's space into drawing coordinates: onto the base, then
	// through `draw` and back.
	local :: proc "contextless" (r: ^Scene_Renderer, m: Transform2D, draw: Transform2D) -> Transform2D {
		return m if draw == TRANSFORM_IDENTITY else transform_multiply(m, transform_inverse(draw))
	}
	global :: proc "contextless" (m: Transform2D, draw: Transform2D) -> Transform2D {
		if draw == TRANSFORM_IDENTITY {
			return m
		}
		return draw if m == TRANSFORM_IDENTITY else transform_multiply(m, draw)
	}
	space :: proc "contextless" (r: ^Scene_Renderer, s: ^Scene, t: Transform_Id, draw: Transform2D) -> Transform2D {
		return global(local(r, transform_multiply(s.transforms[t - 1], r.base), draw), draw)
	}
	image_row :: proc(
		r: ^Scene_Renderer,
		c: ^Canvas,
		img: Scene_Image_Id,
		tint: Color,
		t: Transform2D,
		supersample := false,
		repeating := false,
		smp := Image_Sampling.Linear,
		flip_y := false,
	) -> (
		Params,
		Image_Id,
	) {
		size := r.sizes[img - 1]
		id := r.images[img - 1]
		use_ss := supersample
		if use_ss && repeating {
			if pf_img, did_pf := scene_prefilter_tile(r, c, id, size, t, r.image_ready_cmd[img - 1], r.image_painted_px[img - 1]); did_pf {
				id = pf_img
				use_ss = false
			}
		}
		return params_image(id, {}, {f32(size.x), f32(size.y)}, 0, tint, t, use_ss, smp, flip_y), id
	}
	white := Color{1, 1, 1, alpha}
	if r.shape_pass {
		return params_color(white), {}, true, .Linear, {}
	}
	if r.white {
		if ip, is_image := s.paints[id - 1].(Scene_Image_Paint); is_image {
			_, is_frame := s.images[ip.image - 1].(Frame_Image)
			p, image = image_row(r, c, ip.image, white, space(r, s, ip.transform, draw), is_frame && ip.sampling == .Area, ip.repeat == {.X, .Y}, ip.sampling, ip.flip_y)
			return p, image, false, ip.sampling, ip.repeat
		}
		return params_color(white), {}, true, .Linear, {}
	}
	switch v in s.paints[id - 1] {
	case Scene_Solid:
		color := scene_color(v.color)
		color.a *= alpha
		return params_color(color), {}, color.a >= 1, .Linear, {}
	case Scene_Linear:
		colors := gradient_colors_from_stops(s.stops[v.stops.start:][:v.stops.count])
		gradient_colors_mul_alpha(&colors, alpha)
		p = params_linear(v.start, v.end, colors, space(r, s, v.transform, draw))
		p.spread = u8(v.spread) | transmute(u8)v.clip << 2
		ramp := gradient_ramp(c, colors)
		return p, ramp, gradient_opaque(colors), .Linear, {.Y} if image_id_valid(ramp) else {}
	case Scene_Radial:
		// The circles as the Scene has them: a focal circle outside the
		// outer one makes a cone (PDF); SVG's move of the focal point onto
		// the edge is its importer's, made before the Scene.
		colors := gradient_colors_from_stops(s.stops[v.stops.start:][:v.stops.count])
		gradient_colors_mul_alpha(&colors, alpha)
		p = params_radial(v.center, v.focal_r, v.radius, v.focal - v.center, colors, space(r, s, v.transform, draw))
		p.spread = u8(v.spread) | transmute(u8)v.clip << 2
		ramp := gradient_ramp(c, colors)
		return p, ramp, gradient_opaque(colors), .Linear, {.Y} if image_id_valid(ramp) else {}
	case Scene_Conic:
		colors := gradient_colors_from_stops(s.stops[v.stops.start:][:v.stops.count])
		gradient_colors_mul_alpha(&colors, alpha)
		// The start angle: turned about the centre in paint space.
		turn := transform_multiply(transform_multiply(transform_translation(-v.center.x, -v.center.y), transform_rotation(v.angle)), transform_translation(v.center.x, v.center.y))
		m := transform_multiply(turn, local(r, transform_multiply(s.transforms[v.transform - 1], r.base), draw))
		ramp := gradient_ramp(c, colors)
		return params_conic(v.center, colors, global(m, draw)), ramp, gradient_opaque(colors), .Linear, {.Y} if image_id_valid(ramp) else {}
	case Scene_Image_Paint:
		tint := scene_color(v.tint)
		tint.a *= alpha
		_, is_frame := s.images[v.image - 1].(Frame_Image)
		p, image = image_row(r, c, v.image, tint, space(r, s, v.transform, draw), is_frame && v.sampling == .Area, v.repeat == {.X, .Y}, v.sampling, v.flip_y)
		return p, image, false, v.sampling, v.repeat
	case Scene_Pattern_Paint:
		// The tile repeating, from its pixels to where it's painted; an
		// uncoloured cell's coverage tinted.
		t := r.tiles[v.pattern - 1]
		tint := scene_color(v.color) if s.patterns[v.pattern - 1].uncoloured else Color{1, 1, 1, 1}
		tint.a *= alpha
		m := global(local(r, transform_multiply(t.to_space, r.base), draw), draw)
		img := t.image
		use_ss := t.plan.supersampled.x || t.plan.supersampled.y
		if use_ss && !t.plan.device_box && t.plan.repeat.x && t.plan.repeat.y {
			if pf_img, did_pf := scene_prefilter_tile(r, c, t.image, t.plan.size, m, t.ready_cmd, t.painted_px); did_pf {
				img = pf_img
				use_ss = false
			}
		}
		smp, rep := pattern_tile_reading(t.plan)
		return params_image(img, {}, {f32(t.plan.size.x), f32(t.plan.size.y)}, 0, tint, m, use_ss, smp), img, false, smp, rep
	}
	return params_color({}), {}, false, .Linear, {}
}

// Starts a mode whose paints differ from the current one's; returns the
// current one, for scene_mode_end.
@(private)
scene_mode_begin :: proc(r: ^Scene_Renderer) -> u32 {
	outer := r.mode
	r.modes += 1
	r.mode = r.modes
	return outer
}

@(private)
scene_mode_end :: proc(r: ^Scene_Renderer, outer: u32) {
	r.mode = outer
}

@(private)
Scene_Glyph_Words :: struct {
	// A fill's words, and a hairline's.
	glyph: [2]Frame_Glyph,
	built: [2]bool,
}

@(private)
Scene_Layer_Mask :: struct {
	mask:  Mask_Id,
	image: Image_Id,
	made:  bool,
}

// A pattern cell's tile (scene_tile_plans): its image and size in pixels,
// the copies' spacing in those pixels (a step, or a pixel where a step is
// less; the size, unless the tile holds only the part of the lattice its
// painters reach), where pixel 0 is in the
// lattice's pixels (the clip rectangle's corner at their origin), and
// pixels per cell unit; cell space onto the tile, and the tile onto the
// space its painters draw in (the cell transform's).
@(private)
Scene_Tile :: struct {
	image:      Image_Id,
	plan:       Pattern_Tile_Plan,
	to_image:   Transform2D,
	to_space:   Transform2D,
	ready_cmd:  int,
	painted_px: f32,
}

// Minimum painted-to-tile-texel ratio required to amortize pre-filtering
// across measured SW crossovers (~2.7x axis-aligned, ~1.2x rotated).
@(private = "file")
PATTERN_PREFILTER_MIN_AREA_RATIO :: f32(3)

// Pre-filters repeating supersampled tile `src` once per distinct sampled
// transform (keyed by footprint `(du, dv, sx, sy)`) using a pooled tile image
// when total painted area meets `PATTERN_PREFILTER_MIN_AREA_RATIO * tile_texels`.
@(private = "file")
scene_prefilter_tile :: proc(r: ^Scene_Renderer, c: ^Canvas, src: Image_Id, size: [2]u32, m: Transform2D, ready_cmd: int, painted_px: f32) -> (Image_Id, bool) {
	if r.ls == nil || !image_id_valid(src) {
		return src, false
	}
	tile_texels := f32(size.x) * f32(size.y)
	if tile_texels <= 0 || painted_px < PATTERN_PREFILTER_MIN_AREA_RATIO * tile_texels {
		return src, false
	}
	pf, ok := pattern_prefilter_params(size, m)
	if !ok {
		return src, false
	}
	for e in r.tile_prefilters {
		if e.src == src &&
		   abs(e.pf.du.x - pf.du.x) <= 1e-4 && abs(e.pf.du.y - pf.du.y) <= 1e-4 &&
		   abs(e.pf.dv.x - pf.dv.x) <= 1e-4 && abs(e.pf.dv.y - pf.dv.y) <= 1e-4 &&
		   e.pf.sx == pf.sx && e.pf.sy == pf.sy {
			return e.dst, true
		}
	}
	info, info_ok := image_info(src)
	if !info_ok {
		return src, false
	}
	dst := layer_pool_take(r.ls, c, &r.ls.tiles, info.width, info.height, info.format, info.flags)
	if layer_filter_image_hoisted(r.ls, c, dst, pf, src, ready_cmd) {
		append(&r.tile_prefilters, Scene_Tile_Prefilter{src, pf, dst})
	}
	return dst, true
}

@(private)
scene_renderer_init :: proc(r: ^Scene_Renderer, allocator := context.allocator) {
	path_init(&r.path, allocator)
	path_init(&r.glyph, allocator)
	path_init(&r.clip, allocator)
	r.paths = make([dynamic]Path, allocator)
	r.operands = make([dynamic]Bool_Operand, allocator)
	r.images = make([dynamic]Image_Id, allocator)
	r.sizes = make([dynamic][2]u32, allocator)
	r.made = make([dynamic]Image_Id, allocator)
	r.rgba = make([dynamic]u8, allocator)
	r.layer_masks = make([dynamic]Scene_Layer_Mask, allocator)
	r.pushed_layer = make([dynamic]bool, allocator)
	r.mask_images = make([dynamic]Image_Id, allocator)
	r.tiles = make([dynamic]Scene_Tile, allocator)
	r.layer_ops = make([dynamic]Composite_Operation, allocator)
	r.bounded = make([dynamic]Image_Id, allocator)
	r.tile_prefilters = make([dynamic]Scene_Tile_Prefilter, allocator)
	r.target_stack = make([dynamic]Scene_Image_Id, allocator)
	r.image_ready_cmd = make([dynamic]int, allocator)
	r.image_painted_px = make([dynamic]f32, allocator)
	r.base = TRANSFORM_IDENTITY
}

@(private)
scene_renderer_destroy :: proc(r: ^Scene_Renderer, c: ^Canvas) {
	scene_renderer_release(r, c)
	path_destroy(&r.path)
	path_destroy(&r.glyph)
	path_destroy(&r.clip)
	for &p in r.paths {
		path_destroy(&p)
	}
	delete(r.paths)
	delete(r.operands)
	bool_scratch_destroy(&r.booleans)
	delete(r.images)
	delete(r.sizes)
	delete(r.made)
	delete(r.rgba)
	delete(r.layer_masks)
	delete(r.pushed_layer)
	delete(r.mask_images)
	delete(r.tiles)
	delete(r.paint_rows)
	delete(r.layer_ops)
	delete(r.bounded)
	delete(r.tile_prefilters)
	delete(r.target_stack)
	delete(r.image_ready_cmd)
	delete(r.image_painted_px)
}

// Frees what recording a scene made for one render (images for borrowed
// views): call it after the canvas has flushed.
@(private)
scene_renderer_release :: proc(r: ^Scene_Renderer, c: ^Canvas) {
	for id in r.made {
		delete_image(c, id)
	}
	clear(&r.made)
}

// Checks `s`, then records it onto `c` through `ls` (begun and ended here,
// over the canvas's size). On a problem nothing is recorded and the first
// one is returned.
@(private)
scene_record :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene) -> Scene_Problem {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if p := scene_check(s); p.error != .None {
		return p
	}
	r.backdrop_groups = scene_backdrop_groups(s)
	if p := scene_record_supported(r, c, s); p.error != .None {
		return p
	}
	// Images: a store image must have .Generate_Mipmaps when a paint reads
	// it with .Area; views and frame images allocate mips when any paint asks.
	reads := r.reads
	for img, i in s.images {
		if id, stored := img.(Image_Id); stored && reads[i].named && reads[i].sampling == .Area {
			info, _ := image_info(id)
			if .Generate_Mipmaps not_in info.flags {
				return {.Unsupported, .Images, i}
			}
		}
	}
	clear(&r.images)
	clear(&r.sizes)
	for img, i in s.images {
		switch v in img {
		case Image_Id:
			append(&r.images, v)
			info, _ := image_info(v)
			append(&r.sizes, [2]u32{info.width, info.height})
		case Pixel_View:
			append(&r.images, scene_upload(r, c, v, reads[i]))
			append(&r.sizes, [2]u32{v.width, v.height})
		case Frame_Image:
			append(&r.images, Image_Id{})
			append(&r.sizes, [2]u32{v.width, v.height})
		}
	}
	root := r.root
	ls.scene_renderer = r
	ls.scene = s
	r.ls = ls
	defer {
		r.ls = nil
		ls.scene_renderer = nil
		ls.scene = nil
	}
	rec_layer_stack_begin(ls, c, c.width, c.height, nil, root)
	// A frame that starts by clearing all of its target says every pixel:
	// its root replaces the screen, rather than composite over the last
	// frame's pixels there (a clear lands in the root, not on the screen).
	if root && s.main.count > 0 {
		if cl, ok := s.draws[s.main.start].(Scene_Clear); ok && cl.rect[0] <= 0 && cl.rect[1] <= 0 && cl.rect[2] >= i32(c.width) && cl.rect[3] >= i32(c.height) {
			ls.root_replaces = true
		}
	}
	save(c)
	clear(&r.layer_masks)
	clear(&r.pushed_layer)
	clear(&r.layer_ops)
	clear(&r.bounded)
	clear(&r.tile_prefilters)
	clear(&r.target_stack)
	resize(&r.image_ready_cmd, len(s.images))
	slice.zero(r.image_ready_cmd[:])
	resize(&r.image_painted_px, len(s.images))
	slice.zero(r.image_painted_px[:])
	scene_image_painted_areas(r, s)
	r.alpha_pass, r.shape_pass = false, false
	resize(&r.paint_rows, len(s.paints))
	slice.zero(r.paint_rows[:])
	r.mode, r.modes = 1, 1
	r.moving, r.surface = len(s.motions) > 0 && c.motion_blur, 0
	r.glyph_words = nil
	r.alpha, r.op = 1, .Source_Over
	scene_render_masks(r, c, ls, s)
	scene_record_range(r, c, ls, s, s.main)
	restore(c)
	rec_layer_stack_end(ls, c)
	return {}
}

// The draw index of each non-isolated group whose draws read its
// backdrop, ascending: one with a draw or layer inside that blends other
// than Normal, composites other than source-over, clears or blurs its
// backdrop, or with such a group inside. Every other non-isolated group
// (knockout or not) composites as the isolated one does: with Normal
// elements, a group drawn over its backdrop B comes out I + (1 - a_g) B,
// I the isolated group's colour and a_g its alpha, so taking B back out
// (scene_group, scene_knockout) leaves I (PDF 11.4.8). Those are drawn as
// isolated groups, in one pass.
@(private = "file")
scene_backdrop_groups :: proc(s: ^Scene) -> []u32 {
	Open :: struct {
		at:       u32,
		isolated: bool,
		blends:   bool,
	}
	out := make([dynamic]u32, 0, 0, context.temp_allocator)
	opens := make([dynamic]Open, 0, 16, context.temp_allocator)
	walk :: proc(s: ^Scene, rg: Range, opens: ^[dynamic]Open, out: ^[dynamic]u32) {
		clear(opens)
		for k in rg.start ..< rg.start + rg.count {
			if _, is_pop := s.draws[k].(Layer_Pop); is_pop {
				o := pop(opens)
				if !o.blends || o.isolated {
					continue
				}
				append(out, o.at)
				// Its draws see the backdrop of the group around it.
				if len(opens) > 0 {
					opens[len(opens) - 1].blends = true
				}
				continue
			}
			if scene_reads_backdrop(s.draws[k]) && len(opens) > 0 {
				opens[len(opens) - 1].blends = true
			}
			if v, push := s.draws[k].(Layer_Push); push {
				append(opens, Open{k, v.isolated, false})
			}
		}
	}
	walk(s, s.main, &opens, &out)
	for mk in s.masks {
		walk(s, mk.draws, &opens, &out)
	}
	for cell in s.patterns {
		walk(s, cell.draws, &opens, &out)
	}
	for dr in s.filter_draws {
		walk(s, dr, &opens, &out)
	}
	slice.sort(out[:])
	return slice.unique(out[:])
}

// Whether draw `d` reads what is under it: it blends other than Normal,
// composites other than source-over, or clears or blurs its backdrop.
@(private = "file")
scene_reads_backdrop :: proc "contextless" (d: Scene_Draw) -> bool {
	blend: Scene_Blend
	#partial switch v in d {
	case Scene_Fill:
		blend = v.blend
	case Scene_Stroke:
		blend = v.blend
	case Scene_Glyphs:
		blend = v.blend
	case Scene_Markers:
		blend = v.blend
	case Layer_Push:
		blend = v.blend
	case Scene_Clear, Scene_Backdrop_Blur:
		return true
	}
	return blend.mode != .Normal || blend.op != .Source_Over
}

// Whether pattern cell draws `rg` read the backdrop they are drawn over,
// the copies under them: a draw or layer outside every isolated group in
// them does (scene_reads_backdrop). Otherwise a copy comes out the same
// composited over its backdrop as drawn onto it, so the cell can be drawn
// once and replicated (PDF 11.6.7: only when it paints in Normal).
@(private = "file")
scene_cell_reads_backdrop :: proc "contextless" (s: ^Scene, rg: Range) -> bool {
	open, isolated_at := 0, 0
	for k in rg.start ..< rg.start + rg.count {
		d := s.draws[k]
		if isolated_at == 0 && scene_reads_backdrop(d) {
			return true
		}
		#partial switch v in d {
		case Layer_Push:
			open += 1
			if isolated_at == 0 && v.isolated {
				isolated_at = open
			}
		case Layer_Pop:
			if open == isolated_at {
				isolated_at = 0
			}
			open -= 1
		}
	}
	return false
}

// Whether the group pushed at draw `k` is drawn isolated: it is, or
// nothing in it reads its backdrop (scene_backdrop_groups).
@(private = "file")
scene_isolated :: proc(r: ^Scene_Renderer, k: u32, v: Layer_Push) -> bool {
	if v.isolated {
		return true
	}
	_, found := slice.binary_search(r.backdrop_groups, k)
	return !found
}

// Rejects, whole, what this recording can't draw exactly yet, and in the
// same walk over the draws gathers what recording needs to know of the
// whole scene: whether the frame takes a root layer (r.root), the extent
// it draws in (r.extent), each mask's readers outside pattern cells and
// whether one is in a group drawn in passes (r.mask_readers,
// r.mask_in_passes), and how each image is read (r.reads).
@(private = "file")
scene_record_supported :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene) -> Scene_Problem {
	look :: proc(s: ^Scene, l: Scene_Look) -> bool {
		// A mask or blend mode draws through a layer, which composites
		// source-over: a Porter-Duff operation would apply inside it.
		return l.blend.op == .Source_Over || l.mask == 0 && l.blend.mode == .Normal
	}
	kept :: proc(s: ^Scene, p: Path_Id) -> bool {
		return s.paths[p - 1].shape != nil
	}
	// What each open push is. Inside a non-isolated group: no clears and
	// no Porter-Duff operations, which PDF's groups don't have and the
	// group's alpha (scene_group) can't follow. A knockout group's elements
	// are its draws and layers: no clips directly inside one yet.
	// Motion and filters inside a group drawn in passes (non-isolated,
	// knockout, or under a Porter-Duff operation) would be drawn more than
	// once: not yet. Programs and external calls go outside every layer.
	Open :: enum u8 {Rect, Path_Clip, Target, Isolated, Bounded, Group, Knockout}
	opens := make([dynamic]Open, 0, 16, context.temp_allocator)
	inside, passes, layers := 0, 0, 0
	// What reads the screen as an image (a blend mode, a group drawn over a
	// copy of its backdrop, a backdrop blur) draws the frame in a root
	// layer. Only main's draws outside every target bracket draw on the
	// screen: inside a bracket, and in masks and pattern cells, the target
	// is an image already.
	r.root = false
	brackets := 0
	main_end := s.main.start + s.main.count
	r.extent = {f32(c.width), f32(c.height)}
	r.mask_readers = make([]int, len(s.masks), context.temp_allocator)
	r.mask_in_passes = make([]bool, len(s.masks), context.temp_allocator)
	// A mask read in a pattern cell or filter draw is made ready there (scene_mask_ready).
	in_cell: []bool
	if len(s.patterns) > 0 || len(s.filter_draws) > 0 {
		in_cell = make([]bool, len(s.draws), context.temp_allocator)
		for cell in s.patterns {
			slice.fill(in_cell[cell.draws.start:][:cell.draws.count], true)
		}
		for dr in s.filter_draws {
			slice.fill(in_cell[dr.start:][:dr.count], true)
		}
	}
	for d, k in s.draws {
		in_main := u32(k) >= s.main.start && u32(k) < main_end
		mask: Mask_Id
		l: Scene_Look
		#partial switch v in d {
		case Scene_Fill:
			l = v.look
		case Scene_Stroke:
			l = v.look
		case Scene_Glyphs:
			l = v.look
		case Layer_Push:
			l.blend = v.blend
		case Clip_Push:
			if len(opens) > 0 && opens[len(opens) - 1] == .Knockout {
				return {.Unsupported, .Draws, k}
			}
		case Scene_Clear:
			if inside > 0 {
				return {.Unsupported, .Draws, k}
			}
		case Scene_Markers:
			l = v.look
		case Scene_Program, Scene_External, Scene_Image_Filter, Scene_Backdrop_Blur:
			if layers > 0 {
				return {.Unsupported, .Draws, k}
			}
		case Target_Push:
			// A bracket begins where nothing but brackets is open.
			for o in opens {
				if o != .Target {
					return {.Unsupported, .Draws, k}
				}
			}
		}
		// The facts of the whole scene, before this draw's push opens.
		mask = l.mask
		// A group drawn in passes counts as one around its own mask.
		passes_here := inside > 0
		#partial switch v in d {
		case Layer_Push:
			mask = v.mask
			isolated := scene_isolated(r, u32(k), v)
			passes_here ||= !isolated || v.knockout
			r.root ||= in_main && brackets == 0 && !isolated
		case Scene_Backdrop_Blur:
			r.root ||= in_main && brackets == 0
		case Target_Push:
			size := scene_image_size(c, s, v.image)
			r.extent = {max(r.extent.x, f32(size.x)), max(r.extent.y, f32(size.y))}
			brackets += int(in_main)
		case Target_Pop:
			brackets -= int(in_main)
		}
		r.root ||= in_main && brackets == 0 && l.blend.mode != .Normal
		if mask != 0 && (in_cell == nil || !in_cell[k]) {
			r.mask_readers[mask - 1] += 1
			r.mask_in_passes[mask - 1] ||= passes_here
		}
		if inside > 0 && l.blend.op != .Source_Over {
			return {.Unsupported, .Draws, k}
		}
		// A run under a Porter-Duff operation is drawn into an image first.
		_, run := d.(Scene_Glyphs)
		if l.motion != 0 && (passes > 0 || run && l.blend.op != .Source_Over) {
			return {.Unsupported, .Draws, k}
		}
		#partial switch v in d {
		case Layer_Push:
			isolated := scene_isolated(r, u32(k), v)
			o := Open.Knockout if v.knockout else .Isolated if isolated && v.blend.op == .Source_Over else .Bounded if isolated else .Group
			if (v.filter != 0 || v.blur != 0) && (o != .Isolated || passes > 0) {
				return {.Unsupported, .Draws, k}
			}
			append(&opens, o)
			inside += int(o >= .Group)
			passes += int(o >= .Bounded)
			layers += 1
		case Clip_Push:
			_, rect := v.shape.(Clip_Rect)
			append(&opens, Open.Rect if rect else .Path_Clip)
		case Target_Push:
			append(&opens, Open.Target)
		case Layer_Pop, Clip_Pop, Target_Pop:
			if len(opens) > 0 {
				o := pop(&opens)
				inside -= int(o >= .Group)
				passes -= int(o >= .Bounded)
				layers -= int(o >= .Isolated)
			}
		}
		ok := true
		#partial switch v in d {
		case Scene_Fill:
			ok = look(s, v.look)
		case Scene_Stroke:
			// A kept shape's stroke is its hairline, so far.
			ok = look(s, v.look) && (!kept(s, v.path) || s.strokes[v.style - 1].hairline)
		case Scene_Markers:
			ok = look(s, v.look)
		case Scene_Backdrop_Blur:
			ok = v.op == .Source_Over
		case Scene_Glyphs:
			// A run composites as a group, through a layer, which takes no
			// Porter-Duff operation yet; no hairline pen for runs yet.
			ok = look(s, v.look) && (v.blend.op == .Source_Over || v.mask == 0 && v.blend.mode == .Normal)
			if ok && v.stroke != 0 {
				// A stroked run reads its glyphs' paths: no kept shapes.
				ok = !s.strokes[v.stroke - 1].hairline
				run := s.runs[v.run - 1]
				for g in s.glyphs[run.glyphs.start:][:run.glyphs.count] {
					ok &&= !kept(s, g.path)
				}
			}
		case Clip_Push:
			#partial switch c in v.shape {
			case Clip_Path:
				ok = !kept(s, c.path)
			case Clip_Run:
				run := s.runs[c.run - 1]
				for g in s.glyphs[run.glyphs.start:][:run.glyphs.count] {
					ok &&= !kept(s, g.path)
				}
			}
		case Layer_Push:
			ok = v.blend.op == .Source_Over || v.mask == 0 && v.blend.mode == .Normal && scene_isolated(r, u32(k), v) && !v.knockout
		}
		if !ok {
			return {.Unsupported, .Draws, k}
		}
	}
	// Pattern cells: a step along each axis, and draws made in cell space:
	// no whole-pixel clips or clears inside; an uncoloured cell paints
	// coverage, so its images must be stencils.
	for cell, i in s.patterns {
		if cell.step.x == 0 || cell.step.y == 0 {
			return {.Unsupported, .Patterns, i}
		}
		for k in cell.draws.start ..< cell.draws.start + cell.draws.count {
			paint: Paint_Id
			#partial switch d in s.draws[k] {
			case Scene_Fill:
				paint = d.paint
			case Scene_Stroke:
				paint = d.paint
			case Scene_Glyphs:
				paint = d.paint
			case Scene_Markers:
				paint = d.paint
			case Clip_Push:
				if _, rect := d.shape.(Clip_Rect); rect {
					return {.Unsupported, .Draws, int(k)}
				}
			case Scene_Clear:
				return {.Unsupported, .Draws, int(k)}
			}
			if paint == 0 || !cell.uncoloured {
				continue
			}
			if ip, is_image := s.paints[paint - 1].(Scene_Image_Paint); is_image {
				if view, is_view := s.images[ip.image - 1].(Pixel_View); !is_view || view.format != .Alpha8 {
					return {.Unsupported, .Draws, int(k)}
				}
			}
		}
	}
	// Track whether any paint asks for .Area sampling on an image (for
	// stored images requiring .Generate_Mipmaps and Pixel_View mip upload).
	reads, _, _ := scene_sampling(s)
	r.reads = reads
	return {}
}

// Scene image `id`'s size in pixels.
@(private = "file")
scene_image_size :: proc(c: ^Canvas, s: ^Scene, id: Scene_Image_Id) -> [2]u32 {
	switch v in s.images[id - 1] {
	case Image_Id:
		info, _ := image_info(v)
		return {info.width, info.height}
	case Pixel_View:
		return {v.width, v.height}
	case Frame_Image:
		return {v.width, v.height}
	}
	return {}
}

// How an image's paints read it: Area when any paint asks for Area
// (stored images must keep mipmaps; Pixel_View uploads build them).
@(private)
Scene_Image_Read :: struct {
	named:    bool,
	sampling: Image_Sampling,
	repeat:   Image_Repeat,
}

@(private = "file")
scene_sampling :: proc(s: ^Scene) -> (reads: []Scene_Image_Read, bad: int, ok: bool) {
	reads = make([]Scene_Image_Read, len(s.images), context.temp_allocator)
	for p in s.paints {
		ip, is_image := p.(Scene_Image_Paint)
		if !is_image {
			continue
		}
		k := int(ip.image) - 1
		if !reads[k].named || ip.sampling == .Area {
			reads[k] = {true, ip.sampling, ip.repeat}
		}
	}
	return reads, 0, true
}

@(private = "file")
scene_image_flags :: proc "contextless" (read: Scene_Image_Read) -> Image_Flags {
	return {.Generate_Mipmaps} if read.sampling == .Area else {}
}

// A borrowed view as an image of this render, in the format it says.
@(private = "file")
scene_upload :: proc(r: ^Scene_Renderer, c: ^Canvas, v: Pixel_View, read: Scene_Image_Read) -> Image_Id {
	src := Image_Source{width = v.width, height = v.height, data = v.data, row_stride = v.stride}
	flags: Image_Flags
	switch v.format {
	case .RGBA8_Premul:
		src.format = .RGBA8
		flags = {.Premultiplied}
	case .RGBA8_Straight:
		src.format = .RGBA8
	case .Alpha8:
		// Gray8 samples as (1, 1, 1, g): a stencil.
		src.format = .Gray8
	case .Luma8:
		// (g, g, g, 1), as opaque RGBA.
		resize(&r.rgba, int(v.width * v.height * 4))
		stride := int(v.stride) if v.stride != 0 else int(v.width)
		for y in 0 ..< int(v.height) {
			for x in 0 ..< int(v.width) {
				g := v.data[y * stride + x]
				o := (y * int(v.width) + x) * 4
				r.rgba[o], r.rgba[o + 1], r.rgba[o + 2], r.rgba[o + 3] = g, g, g, 255
			}
		}
		src = image_source_rgba(r.rgba[:], v.width, v.height)
		flags = {.Premultiplied}
	case .RGBA16F:
		src.format = .RGBA16F
		flags = {.Premultiplied}
	}
	flags += scene_image_flags(read)
	id, err := create_image(c, src, flags)
	if err != nil {
		return {}
	}
	append(&r.made, id)
	return id
}

@(private = "file")
scene_color :: proc "contextless" (premul: [4]f32) -> Color {
	a := premul[3]
	if a <= 0 {
		return {}
	}
	return {premul[0] / a, premul[1] / a, premul[2] / a, a}
}

// Transform `id` on to the device (or, inside a pattern cell, the tile).
@(private = "file")
scene_xf :: proc "contextless" (r: ^Scene_Renderer, s: ^Scene, id: Transform_Id) -> Transform2D {
	return transform_multiply(s.transforms[id - 1], r.base)
}

// Scene path `id` into `out`, its points mapped by `t`.
@(private = "file")
scene_path_into :: proc(s: ^Scene, id: Path_Id, out: ^Path, t := TRANSFORM_IDENTITY) {
	path_reset(out)
	sp := s.paths[id - 1]
	pts := s.points[sp.points.start:][:sp.points.count]
	at := 0
	tp :: proc "contextless" (t: Transform2D, p: Vec2) -> Vec2 {
		return transform_point(t, p.x, p.y)
	}
	for v in s.verbs[sp.verbs.start:][:sp.verbs.count] {
		switch v {
		case .Move:
			q := tp(t, pts[at])
			path_move_to(out, q.x, q.y)
		case .Line:
			q := tp(t, pts[at])
			path_line_to(out, q.x, q.y)
		case .Quad:
			a, b := tp(t, pts[at]), tp(t, pts[at + 1])
			path_quad_to(out, a.x, a.y, b.x, b.y)
		case .Cubic:
			a, b, e := tp(t, pts[at]), tp(t, pts[at + 1]), tp(t, pts[at + 2])
			path_bezier_to(out, a.x, a.y, b.x, b.y, e.x, e.y)
		case .Close:
			path_close(out)
		}
		at += path_verb_points(v)
	}
}

// Draws range `rg` of `s.draws` in order.
@(private = "file")
scene_record_range :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, rg: Range) {
	culled := 0
	for k := rg.start; k < rg.start + rg.count; k += 1 {
		d := s.draws[k]
		// Inside a transparent layer: nothing until its pop.
		if culled > 0 {
			#partial switch _ in d {
			case Layer_Push, Clip_Push:
				culled += 1
			case Layer_Pop, Clip_Pop:
				culled -= 1
			}
			continue
		}
		if r.moving {
			#partial switch v in d {
			case Scene_Fill:
				scene_motion(r, c, s, v.motion)
			case Scene_Stroke:
				scene_motion(r, c, s, v.motion)
			case Scene_Glyphs:
				scene_motion(r, c, s, v.motion)
			case Scene_Markers:
				scene_motion(r, c, s, v.motion)
			}
		}
		switch v in d {
		case Scene_Fill:
			if !r.moving && scene_look_plain(r, v.look) {
				k = scene_record_run(r, c, s, k, rg.start + rg.count)
				continue
			}
			scene_record_look(r, c, ls, s, v.look, proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, d: Scene_Draw) {
				if inst, row, ok := scene_fill_instance(r, c, s, d.(Scene_Fill)); ok {
					scene_push(r, c, inst, row)
				}
			}, d)
		case Scene_Stroke:
			if !r.moving && scene_look_plain(r, v.look) {
				k = scene_record_run(r, c, s, k, rg.start + rg.count)
				continue
			}
			scene_record_look(r, c, ls, s, v.look, proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, d: Scene_Draw) {
				if inst, row, ok := scene_stroke_instance(r, c, s, d.(Scene_Stroke)); ok {
					scene_push(r, c, inst, row)
				}
			}, d)
		case Scene_Glyphs:
			scene_record_glyphs(r, c, ls, s, v)
		case Scene_Markers:
			scene_record_look(r, c, ls, s, v.look, proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, d: Scene_Draw) {
				m := d.(Scene_Markers)
				t := scene_xf(r, s, m.transform)
				fill, stroke: Maybe(Paint_Row)
				if m.paint != 0 {
					fill = scene_paint_row(r, c, s, m.paint).row
				}
				if m.stroke != 0 {
					stroke = scene_paint_row(r, c, s, m.stroke).row
				}
				// Markers draw through the canvas's state: the look's.
				save(c)
				set_global_alpha(c, r.alpha)
				set_composite_operation(c, r.op)
				set_transform(c, t)
				rec_draw_markers(c, m.kind, m.radius, m.outline, fill, stroke, s.points[m.points.start:][:m.points.count])
				restore(c)
			}, d)
		case Scene_Clear:
			save(c)
			reset_transform(c)
			reset_scissor(c)
			if r.base == TRANSFORM_IDENTITY {
				x0, y0 := max(v.rect[0], 0), max(v.rect[1], 0)
				x1, y1 := v.rect[2], v.rect[3]
				if x1 > x0 && y1 > y0 {
					rec_clear_rect(c, u32(x0), u32(y0), u32(x1 - x0), u32(y1 - y0), scene_color(v.color))
				}
			} else {
				x0, y0, x1, y1 := f32(v.rect[0]), f32(v.rect[1]), f32(v.rect[2]), f32(v.rect[3])
				if x1 > x0 && y1 > y0 {
					path_reset(&r.path)
					for q, idx in ([4]Vec2{{x0, y0}, {x1, y0}, {x1, y1}, {x0, y1}}) {
						p := transform_point(r.base, q.x, q.y)
						if idx == 0 {
							path_move_to(&r.path, p.x, p.y)
						} else {
							path_line_to(&r.path, p.x, p.y)
						}
					}
					path_close(&r.path)
					set_global_alpha(c, 1)
					set_composite_operation(c, .Copy)
					fill_path_row(c, &r.path, false, color_row(c, scene_color(v.color)))
				}
			}
			restore(c)
		case Clip_Push:
			switch cl in v.shape {
			case Clip_Rect:
				save(c)
				reset_transform(c)
				if r.base == TRANSFORM_IDENTITY {
					intersect_scissor(c, f32(cl[0]), f32(cl[1]), f32(cl[2] - cl[0]), f32(cl[3] - cl[1]))
				} else if filter_xform_axis_aligned(r.base) {
					p0 := transform_point(r.base, f32(cl[0]), f32(cl[1]))
					p1 := transform_point(r.base, f32(cl[2]), f32(cl[3]))
					intersect_scissor(c, p0.x, p0.y, p1.x - p0.x, p1.y - p0.y)
				} else {
					path_reset(&r.clip)
					x0, y0, x1, y1 := f32(cl[0]), f32(cl[1]), f32(cl[2]), f32(cl[3])
					for q, idx in ([4]Vec2{{x0, y0}, {x1, y0}, {x1, y1}, {x0, y1}}) {
						p := transform_point(r.base, q.x, q.y)
						if idx == 0 {
							path_move_to(&r.clip, p.x, p.y)
						} else {
							path_line_to(&r.clip, p.x, p.y)
						}
					}
					path_close(&r.clip)
					rec_clip_path(c, &r.clip, .Non_Zero)
				}
				append(&r.pushed_layer, false)
			case Clip_Path:
				// A clip is coverage each draw takes (clip_path), no layer.
				scene_path_into(s, cl.path, &r.clip, scene_xf(r, s, cl.transform))
				save(c)
				reset_transform(c)
				rec_clip_path(c, &r.clip, cl.rule)
				append(&r.pushed_layer, false)
			case Clip_Run:
				scene_run_union(r, s, cl.run, &r.clip)
				save(c)
				reset_transform(c)
				rec_clip_path(c, &r.clip, .Non_Zero)
				append(&r.pushed_layer, false)
			}
		case Clip_Pop:
			if pop(&r.pushed_layer) {
				rec_layer_pop(ls, c)
			} else {
				restore(c)
			}
		case Layer_Push:
			if r.shape_pass {
				// A group's shape is its elements' union, whatever it is.
				rec_layer_push(ls, c, {opacity = 1})
				append(&r.layer_masks, Scene_Layer_Mask{})
				append(&r.layer_ops, Composite_Operation.Source_Over)
				continue
			}
			if v.opacity <= 0 {
				culled = 1
				continue
			}
			if v.knockout {
				pop_at := scene_matching_pop(s, k)
				scene_knockout(r, c, ls, s, v, {k + 1, pop_at - k - 1}, scene_isolated(r, k, v))
				k = pop_at
				continue
			}
			if !r.alpha_pass && !scene_isolated(r, k, v) {
				pop_at := scene_matching_pop(s, k)
				scene_group(r, c, ls, s, v, {k + 1, pop_at - k - 1})
				k = pop_at
				continue
			}
			if v.filter != 0 {
				xform := scene_xf(r, s, v.transform)
				all_device_ok := filter_xform_axis_aligned(xform)
				if !all_device_ok && filter_xform_similarity(xform) {
					all_device_ok = true
					start, count := scene_layer_filter_range(v)
					for fk in start ..< start + count {
						f := s.filters[fk]
						fl_chk := Filter{primitives = s.filter_primitives[f.primitives.start:][:f.primitives.count]}
						if !filter_device_ok(&fl_chk) {
							all_device_ok = false
							break
						}
					}
				}
				if !all_device_ok {
					pop_at := scene_matching_pop(s, k)
					inner := Range{k + 1, pop_at - k - 1}
					if v.blend.op != .Source_Over {
						scene_bounded_begin(r, c, ls)
					}
					scene_filtered_layer(r, c, ls, s, v, inner, xform)
					if v.blend.op != .Source_Over {
						scene_bounded_end(r, c, ls, v.blend.op)
					}
					k = pop_at
					continue
				}
			}
			if v.blend.op != .Source_Over {
				scene_bounded_begin(r, c, ls)
			}
			if v.isolated && v.opacity >= 1 && v.blend == {.Source_Over, .Normal} && v.mask == 0 && v.filter == 0 && v.blur == 0 && !r.alpha_pass {
				pop_at := scene_matching_pop(s, k)
				inner := Range{k + 1, pop_at - k - 1}
				if scene_range_single_passthrough(s, inner) {
					scene_record_range(r, c, ls, s, inner)
					k = pop_at
					continue
				}
			}
			params := Layer_Params{opacity = v.opacity, blend = scene_mode(r, v.blend.mode)}
			scene_mask_params(s, v.mask, &params)
			if v.filter != 0 || v.blur != 0 {
				// Lengths and the filter's user space are the layer's
				// transform's, as layer_push takes the current one.
				set_transform(c, scene_xf(r, s, v.transform))
				params.blur = v.blur
			}
			start, count := scene_layer_filter_range(v)
			fdraws: [][]Range
			if count > 0 {
				fls := make([]Filter, count, context.temp_allocator)
				fdraws = make([][]Range, count, context.temp_allocator)
				for k in 0 ..< count {
					f := s.filters[start + k]
					images := make([]Image_Id, f.images.count, context.temp_allocator)
					for img, i in s.filter_images[f.images.start:][:f.images.count] {
						images[i] = r.images[img - 1]
					}
					fls[k] = {
						primitives = s.filter_primitives[f.primitives.start:][:f.primitives.count],
						merge_refs = s.filter_refs[f.refs.start:][:f.refs.count],
						srgb       = f.srgb,
						region     = f.region,
						values     = s.filter_values[f.values.start:][:f.values.count],
						images     = images,
					}
					fdraws[k] = s.filter_draws[f.draws.start:][:f.draws.count]
				}
				params.filters = fls
			}
			img, made := scene_mask_ready(r, c, ls, s, v.mask)
			rec_layer_push(ls, c, params, fdraws)
			append(&r.layer_masks, Scene_Layer_Mask{v.mask, img, made})
			append(&r.layer_ops, v.blend.op)
		case Layer_Pop:
			m := pop(&r.layer_masks)
			if m.mask != 0 {
				scene_record_mask(r, c, ls, s, m.mask, m.image)
			}
			rec_layer_pop(ls, c)
			if m.made {
				layer_image_release(ls, m.image)
			}
			if op := pop(&r.layer_ops); op != .Source_Over {
				scene_bounded_end(r, c, ls, op)
			}
		case Scene_Program:
			scene_frame_image(r, c, ls, s, v.target)
			channels: [PROGRAM_MAX_CHANNELS]Image_Id
			for ch, i in v.channels {
				if ch != 0 {
					channels[i] = r.images[ch - 1]
				}
			}
			rec_run_program(c, v.program, r.images[v.target - 1], s.bytes[v.uniforms.start:][:v.uniforms.count], channels[:], v.flags, v.channel_sampling, v.channel_repeat)
		case Scene_External:
			rec_run_external(c, v.fn, v.user)
		case Scene_Image_Filter:
			scene_frame_image(r, c, ls, s, v.target)
			rec_filter_image(c, r.images[v.target - 1], s.image_filters[v.filter - 1], r.images[v.source - 1])
		case Target_Push:
			scene_target_begin(r, c, ls, s, v.image)
			append(&r.target_stack, v.image)
		case Target_Pop:
			restore(c)
			layer_offscreen_end(ls, c)
			if len(r.target_stack) > 0 {
				img_id := pop(&r.target_stack)
				r.image_ready_cmd[img_id - 1] = len(c.commands)
			}
		case Scene_Backdrop_Blur:
			if v.opacity <= 0 {
				continue
			}
			scene_path_into(s, v.path, &r.path)
			save(c)
			set_transform(c, scene_xf(r, s, v.transform))
			set_global_alpha(c, v.opacity)
			set_composite_operation(c, v.op)
			rec_layer_backdrop_blur(ls, c, &r.path, v.sigma)
			restore(c)
		}
	}
}

// Instance `inst` of a Scene draw painted with `row`, under the current
// clip and scissor and the look's opacity and operation.
@(private = "file")
scene_push :: proc(r: ^Scene_Renderer, c: ^Canvas, inst: Shape_Instance, row: Paint_Row) {
	inst := inst
	inst.paint = row.row
	state := draw_state_row_at(c, r.alpha)
	push_shape_in(c, {composite_operation = composite_state_from_op(r.op), scissor_rect = c.state_rect, image = row.image, image_sampling = row.sampling, image_repeat = row.repeat}, inst, state)
}

// Whether `rg` contains at most one plain fill or stroke (optionally inside
// clips) with no nested layers, targets, masks, or backdrop-reading ops, so an
// outer identity isolated layer composites identically when elided.
@(private = "file")
scene_range_single_passthrough :: proc "contextless" (s: ^Scene, rg: Range) -> bool {
	draws := 0
	for k in rg.start ..< rg.start + rg.count {
		switch v in s.draws[k] {
		case Scene_Fill:
			if v.look.mask != 0 || v.look.blend.mode != .Normal || v.look.blend.op != .Source_Over {
				return false
			}
			draws += 1
			if draws > 1 {
				return false
			}
		case Scene_Stroke:
			if v.look.mask != 0 || v.look.blend.mode != .Normal || v.look.blend.op != .Source_Over {
				return false
			}
			draws += 1
			if draws > 1 {
				return false
			}
		case Clip_Push, Clip_Pop:
		case Scene_Glyphs, Scene_Markers, Scene_Clear, Layer_Push, Layer_Pop, Scene_Program, Scene_External, Scene_Image_Filter, Target_Push, Target_Pop, Scene_Backdrop_Blur:
			return false
		}
	}
	return true
}

// Scene fill `f` as an instance, its paint row named (its state row not
// yet): none where it lies outside the target. A kept shape is drawn as
// it is; a path's words are built from the Scene's verbs and points at
// fill_path's tolerance.
@(private = "file")
scene_fill_instance :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, f: Scene_Fill) -> (inst: Shape_Instance, row: Paint_Row, ok: bool) {
	t := scene_xf(r, s, f.transform)
	row = scene_paint_row(r, c, s, f.paint).row
	// The draw's edge; its paint is the row's.
	edge := paint_instance({fill_rule = f.rule, anti_alias = f.edge.kind != .Aliased, feather = f.edge.feather if f.edge.kind == .Smooth else 0}, t)
	if sh := s.paths[f.path - 1].shape; sh != nil {
		inst, ok = scene_shape_instance(c, sh, edge, t)
	} else {
		b := &c.scratch.builder
		shape_builder_reset(b)
		b.tol = 1.0 / 256
		shape_add_scene_path(b, s, f.path, t)
		inst, ok = built_instance(c, edge)
	}
	inst.paint = row.row
	return
}

// Scene stroke `st` as an instance, as scene_fill_instance: a kept shape's
// hairline (scene_record_supported), a path's hairline as words of the
// frame built once a record in the path's units (the width in device
// pixels whatever the transform does), or the stroke's outline filled.
@(private = "file")
scene_stroke_instance :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, st: Scene_Stroke) -> (inst: Shape_Instance, row: Paint_Row, ok: bool) {
	t := scene_xf(r, s, st.transform)
	style := s.strokes[st.style - 1]
	row = scene_paint_row(r, c, s, st.paint).row
	if sh := s.paths[st.path - 1].shape; sh != nil {
		if style.width > 0 {
			inst, ok = scene_shape_instance(c, sh, {hairline = style.width}, t)
		}
	} else if style.hairline {
		if fg, built := scene_path_words(r, c, s, st.path, true); built && style.width > 0 {
			inst = {hairline = style.width, transform = transform_multiply(fg.local, t)}
			if !outside_target(c, device_bounds(fg.bounds, inst.transform, instance_reach(inst))) {
				inst.words, ok = fg.words, true
			}
		}
	} else {
		scene_path_into(s, st.path, &r.path)
		pen := Stroke_Settings {
			miter_limit    = style.miter_limit,
			line_width     = style.width,
			line_cap_start = style.cap_start,
			line_cap_end   = style.cap_end,
			line_join      = style.join,
			dash           = s.dashes[style.dashes.start:][:style.dashes.count],
			dash_offset    = style.dash_phase,
			path_length    = style.path_length,
		}
		if stroke_build(c, &r.path, pen, t) {
			inst, ok = built_instance(c, paint_instance({fill_rule = .Non_Zero, anti_alias = true}, t))
		}
	}
	inst.paint = row.row
	return
}

// Kept shape `sh` under `t` (Scene units to drawing coordinates) as an
// instance like `inst` (a fill's rule and edge, or a hairline's width),
// none where it lies outside the target.
@(private = "file")
scene_shape_instance :: proc(c: ^Canvas, sh: ^Shape, inst: Shape_Instance, t: Transform2D) -> (Shape_Instance, bool) {
	inst := inst
	inst.transform = transform_multiply(shape_local(sh), t)
	if outside_target(c, device_bounds(sh.bounds, inst.transform, instance_reach(inst))) {
		return {}, false
	}
	inst.shape = sh
	return inst, true
}

// Whether a draw's look needs nothing around it: no layer (its blend mode
// Normal as drawn, no mask), drawn at some opacity, outside the shape
// pass. Runs of such draws compile as a batch (scene_record_run).
@(private = "file")
scene_look_plain :: proc "contextless" (r: ^Scene_Renderer, l: Scene_Look) -> bool {
	return !r.shape_pass && l.opacity > 0 && l.mask == 0 && scene_mode(r, l.blend.mode) == .Normal
}

// The run of fills and strokes from draw `k` (before `end`) whose looks are
// draw k's, a plain one: one state row and command for them all, each
// draw's instance appended, and one commit per stretch that binds one
// image, as the draws pushed one by one would have merged. Returns the
// run's last draw.
@(private = "file")
scene_record_run :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, k, end: u32) -> u32 {
	look :: proc "contextless" (d: Scene_Draw) -> (Scene_Look, bool) {
		#partial switch v in d {
		case Scene_Fill:
			return v.look, true
		case Scene_Stroke:
			return v.look, true
		}
		return {}, false
	}
	first, _ := look(s.draws[k])
	alpha, op := r.alpha, r.op
	r.alpha, r.op = first.opacity, first.blend.op
	state := draw_state_row_at(c, r.alpha)
	base := Command{composite_operation = composite_state_from_op(r.op), scissor_rect = c.state_rect}
	start := len(c.shapes)
	j := k
	for ; j < end; j += 1 {
		l, is_draw := look(s.draws[j])
		if !is_draw || l.opacity != first.opacity || l.blend != first.blend || l.mask != 0 {
			break
		}
		inst: Shape_Instance
		row: Paint_Row
		ok: bool
		#partial switch v in s.draws[j] {
		case Scene_Fill:
			inst, row, ok = scene_fill_instance(r, c, s, v)
		case Scene_Stroke:
			inst, row, ok = scene_stroke_instance(r, c, s, v)
		}
		if !ok {
			continue
		}
		if row.image.key != base.image.key || row.sampling != base.image_sampling || row.repeat != base.image_repeat {
			commit_instances(c, base, start)
			start = len(c.shapes)
			base.image = row.image
			base.image_sampling = row.sampling
			base.image_repeat = row.repeat
		}
		inst.state = state
		clip_use(c, inst)
		append(&c.shapes, inst)
	}
	commit_instances(c, base, start)
	r.alpha, r.op = alpha, op
	return j - 1
}

// Frame image `id`, made now if no bracket drew it yet (a program or an
// image filter writes it first): transparent, as a bracket's first is.
@(private = "file")
scene_frame_image :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, id: Scene_Image_Id) {
	k := int(id) - 1
	if _, made := s.images[k].(Frame_Image); made && !image_id_valid(r.images[k]) {
		scene_target_begin(r, c, ls, s, id)
		restore(c)
		layer_offscreen_end(ls, c)
		r.image_ready_cmd[k] = len(c.commands)
	}
}

// Draws go into image `id` until the matching Target_Pop: a store image
// as it is, a frame image made the first time (pooled, transient: its
// memory shared by lifetime) and kept after, under a fresh state.
@(private = "file")
scene_target_begin :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, id: Scene_Image_Id) {
	k := int(id) - 1
	#partial switch v in s.images[k] {
	case Image_Id:
		info, _ := image_info(v)
		layer_offscreen_into(ls, c, v, info.width, info.height, info.format, true)
	case Frame_Image:
		format := Pixel_Format.RGBA16F if v.format == .RGBA16F else .RGBA8
		if image_id_valid(r.images[k]) {
			layer_offscreen_into(ls, c, r.images[k], v.width, v.height, format, true)
		} else {
			r.images[k] = layer_offscreen_begin(ls, c, &ls.images, v.width, v.height, format, {.Premultiplied, .Transient})
		}
	}
	save(c)
	reset_transform(c)
	reset_scissor(c)
}

// Path `id` (not a kept shape) as words of the frame, built once a record
// as a font that keeps no shapes builds its glyphs (frame_glyph): in the
// path's units, at the default tolerance (1/4096 of each curve's size);
// its fill's pieces, or with `outline` a hairline's contours (a grid,
// without search).
@(private = "file")
scene_path_words :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, id: Path_Id, outline: bool) -> (Frame_Glyph, bool) {
	if len(r.glyph_words) != len(s.paths) {
		r.glyph_words = make([]Scene_Glyph_Words, len(s.paths), context.temp_allocator)
	}
	gw := &r.glyph_words[id - 1]
	k := 1 if outline else 0
	if !gw.built[k] {
		gw.built[k] = true
		b := &c.scratch.builder
		shape_builder_reset(b)
		b.tol = 0
		b.outline = outline
		shape_add_scene_path(b, s, id)
		start := len(c.shape_words)
		origin: [2]f32
		extent: f32
		ok: bool
		if outline {
			origin, extent, ok = cv.build_append(b, &c.shape_words, search = false)
		} else {
			origin, extent, ok = cv.pieces_append(b, &c.shape_words)
		}
		if ok {
			words := c.shape_words[start:]
			gw.glyph[k] = {words = {u32(start), u32(len(words))}, local = {extent, 0, 0, extent, origin.x, origin.y}, bounds = words_bounds(words)}
		}
	}
	return gw.glyph[k], gw.glyph[k].words.count > 0
}

// Motion blur: a draw with motion `m` starts a surface where the motion
// changes along the draws (a still draw, m = 0, too), as each set_motion
// call does, and takes that surface's motion again after a restore put an
// older one back.
@(private = "file")
scene_motion :: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, m: Motion_Id) {
	if u32(m) + 1 != r.surface {
		rec_set_motion(c, s.motions[m - 1] if m != 0 else TRANSFORM_IDENTITY)
		r.surface, r.motion = u32(m) + 1, state(c).motion
	} else if state(c).motion != r.motion {
		state(c).motion = r.motion
	}
}

// The layer params that read mask `m` as its readers take it (as alpha
// once its transfer table has run).
@(private = "file")
scene_mask_params :: proc "contextless" (s: ^Scene, m: Mask_Id, params: ^Layer_Params) {
	if m == 0 {
		return
	}
	params.mask_invert = s.masks[m - 1].invert
	read := s.masks[m - 1].read
	if s.masks[m - 1].lut != 0 {
		read = .Alpha
	}
	switch read {
	case .Alpha:
		params.mask_alpha = true
	case .Luminance:
		params.mask_luminance = .Rec709
	case .Luminance_Pdf:
		params.mask_luminance = .Pdf
	}
}

// Mask `m` into the open layer's mask: `img` (scene_mask_ready) copied
// 1:1, or, with none, the mask drawn here.
@(private = "file")
scene_record_mask :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, m: Mask_Id, img: Image_Id) {
	rec_layer_mask_begin(ls, c)
	if image_id_valid(img) {
		scene_copy(ls, c, img)
	} else {
		// Its one reader's: drawn here, whatever the clips around it.
		save(c)
		reset_scissor(c)
		set_global_alpha(c, 1)
		set_composite_operation(c, .Source_Over)
		scene_mask_draws(r, c, ls, s, s.masks[m - 1].draws)
		restore(c)
	}
	rec_layer_mask_end(ls, c)
}

// `img` (the canvas's size) drawn over the current target 1:1, unclipped.
@(private = "file")
scene_copy :: proc(ls: ^Layer_Stack, c: ^Canvas, img: Image_Id) {
	save(c)
	reset_transform(c)
	reset_scissor(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	path_reset(&ls.scratch)
	path_rect(&ls.scratch, 0, 0, f32(ls.width), f32(ls.height))
	fill_path_row(c, &ls.scratch, false, image_row(c, img, {}, {f32(ls.width), f32(ls.height)}))
	restore(c)
}

// A blend mode as drawn: off while drawing a non-isolated group's alpha.
@(private = "file")
scene_mode :: #force_inline proc "contextless" (r: ^Scene_Renderer, m: Blend_Mode) -> Blend_Mode {
	return .Normal if r.alpha_pass else m
}

// The Layer_Pop closing the Layer_Push at `push` (scene_check has checked
// the nesting).
@(private = "file")
scene_matching_pop :: proc(s: ^Scene, push: u32) -> u32 {
	depth := 0
	for k := push; ; k += 1 {
		#partial switch _ in s.draws[k] {
		case Layer_Push, Clip_Push:
			depth += 1
		case Layer_Pop, Clip_Pop:
			depth -= 1
			if depth == 0 {
				return k
			}
		}
	}
}

// A non-isolated group (PDF 11.4.4, 11.4.8) of the draws `inner`. They
// composite onto a copy of the backdrop B (G), so a blend mode inside
// blends with what is under the group. Drawn again into a transparent
// image with blend modes off and groups inside isolated, they give the
// group's alpha a_g (A), which G can't give back over an opaque backdrop.
// The group's own colour is G - (1 - a_g) B with alpha a_g: B with A drawn
// over it Destination_Out is (1 - a_g) B (T), and G - T is one arithmetic
// composite (its alpha comes out a_g). That composites onto the backdrop
// with the group's opacity, blend mode and mask. Every image is RGBA16F,
// so the subtraction keeps faint levels.
@(private = "file")
scene_group :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, v: Layer_Push, inner: Range) {
	w, h := ls.width, ls.height
	b := layer_backdrop(ls, c, .RGBA16F)
	g := rec_layer_image_begin(ls, c, w, h, .RGBA16F)
	scene_copy(ls, c, b)
	scene_record_range(r, c, ls, s, inner)
	rec_layer_image_end(ls, c)
	a := rec_layer_image_begin(ls, c, w, h, .RGBA16F)
	alpha_pass := r.alpha_pass
	r.alpha_pass = true
	scene_record_range(r, c, ls, s, inner)
	r.alpha_pass = alpha_pass
	rec_layer_image_end(ls, c)
	own := scene_remove(ls, c, g, a, b)
	layer_release(ls, b)
	layer_image_release(ls, g)
	layer_image_release(ls, a)
	scene_group_composite(r, c, ls, s, v, own)
	layer_release(ls, own)
}

// `g` less (1 - m) `b`, where `m` is `a`'s alpha: B with A drawn over it
// Destination_Out, then one arithmetic composite. A pooled RGBA16F image
// the stack's size, for `layer_release`.
@(private = "file")
scene_remove :: proc(ls: ^Layer_Stack, c: ^Canvas, g, a, b: Image_Id) -> Image_Id {
	w, h := ls.width, ls.height
	t := layer_acquire(ls, c, w, h, format = .RGBA16F)
	layer_target_begin(ls, c, t, keep = true)
	save(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Copy)
	layer_blit(ls, c, b, 0, 0, w, h, 1, keep_motion = true)
	set_composite_operation(c, .Destination_Out)
	layer_blit(ls, c, a, 0, 0, w, h, 1, keep_motion = true)
	restore(c)
	layer_target_end(ls, c)
	out := layer_acquire(ls, c, w, h, format = .RGBA16F)
	rec_filter_image(c, out, Composite{op = .Arithmetic, k = {0, 1, -1, 0}, backdrop = t}, g)
	layer_release(ls, t)
	return out
}

// A group's own colour `own` onto its backdrop, with the group's opacity,
// blend mode and mask.
@(private = "file")
scene_group_composite :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, v: Layer_Push, own: Image_Id) {
	params := Layer_Params{opacity = v.opacity, blend = scene_mode(r, v.blend.mode)}
	scene_mask_params(s, v.mask, &params)
	img, made := scene_mask_ready(r, c, ls, s, v.mask)
	rec_layer_push(ls, c, params)
	scene_copy(ls, c, own)
	if v.mask != 0 {
		scene_record_mask(r, c, ls, s, v.mask, img)
	}
	rec_layer_pop(ls, c)
	if made {
		layer_image_release(ls, img)
	}
}

// `into` (a pooled image) with `shape`'s alpha f knocked out of it, then
// `add` added: into (1 - f) + add.
@(private = "file")
scene_knock :: proc(ls: ^Layer_Stack, c: ^Canvas, into, shape, add: Image_Id) {
	w, h := ls.width, ls.height
	layer_target_begin(ls, c, into, keep = true)
	save(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Destination_Out)
	layer_blit(ls, c, shape, 0, 0, w, h, 1, keep_motion = true)
	set_composite_operation(c, .Lighter)
	layer_blit(ls, c, add, 0, 0, w, h, 1, keep_motion = true)
	restore(c)
	layer_target_end(ls, c)
}

// A knockout group (PDF 11.4.6) of the draws `inner`. Each element (a draw,
// or a layer and its range) composites with the group's starting backdrop
// C0 rather than with the elements before it, and replaces them by its
// shape f. With X the element drawn onto C0 (its own opacity, blend mode
// and mask; f in it once), f C_t = X - (1 - f) C0, so the result R,
// starting as C0, becomes R (1 - f) + X - (1 - f) C0: R with the element's
// shape S drawn Destination_Out, then X - (1 - f) C0 added. An isolated
// group's C0 is transparent, which leaves X. A non-isolated group's alpha
// knocks out alike, A (1 - f) plus the element's alpha alone, and its
// colour is then R - (1 - a_g) C0, as in scene_group. Images are RGBA16F
// and handed back per element.
@(private = "file")
scene_knockout :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, v: Layer_Push, inner: Range, drawn_isolated: bool) {
	w, h := ls.width, ls.height
	isolated := drawn_isolated || r.alpha_pass
	b, a: Image_Id
	if !isolated {
		b = layer_backdrop(ls, c, .RGBA16F)
		a = layer_acquire(ls, c, w, h, format = .RGBA16F)
		layer_target_begin(ls, c, a)
		layer_target_end(ls, c)
	}
	res := layer_acquire(ls, c, w, h, format = .RGBA16F)
	layer_target_begin(ls, c, res, keep = !isolated)
	if !isolated {
		save(c)
		set_global_alpha(c, 1)
		set_composite_operation(c, .Copy)
		layer_blit(ls, c, b, 0, 0, w, h, 1, keep_motion = true)
		restore(c)
	}
	layer_target_end(ls, c)
	for k := inner.start; k < inner.start + inner.count; k += 1 {
		el := Range{k, 1}
		if _, push := s.draws[k].(Layer_Push); push {
			pop_at := scene_matching_pop(s, k)
			el = {k, pop_at - k + 1}
			k = pop_at
		}
		shape := rec_layer_image_begin(ls, c, w, h, .RGBA16F)
		shape_pass := r.shape_pass
		r.shape_pass = true
		mode := scene_mode_begin(r)
		scene_record_range(r, c, ls, s, el)
		scene_mode_end(r, mode)
		r.shape_pass = shape_pass
		rec_layer_image_end(ls, c)
		x := rec_layer_image_begin(ls, c, w, h, .RGBA16F)
		if !isolated {
			scene_copy(ls, c, b)
		}
		scene_record_range(r, c, ls, s, el)
		rec_layer_image_end(ls, c)
		if isolated {
			scene_knock(ls, c, res, shape, x)
		} else {
			add := scene_remove(ls, c, x, shape, b)
			scene_knock(ls, c, res, shape, add)
			layer_release(ls, add)
			alone := rec_layer_image_begin(ls, c, w, h, .RGBA16F)
			alpha_pass := r.alpha_pass
			r.alpha_pass = true
			scene_record_range(r, c, ls, s, el)
			r.alpha_pass = alpha_pass
			rec_layer_image_end(ls, c)
			scene_knock(ls, c, a, shape, alone)
			layer_image_release(ls, alone)
		}
		layer_image_release(ls, x)
		layer_image_release(ls, shape)
	}
	own := res
	if !isolated {
		own = scene_remove(ls, c, res, a, b)
		layer_release(ls, res)
		layer_release(ls, a)
		layer_release(ls, b)
	}
	scene_group_composite(r, c, ls, s, v, own)
	layer_release(ls, own)
}

// A layer or run under a Porter-Duff operation: drawn source-over into an
// image the open target's size, which `scene_bounded_end` composites with
// the operation where the image isn't transparent (half an 8-bit step or
// more), leaving every other pixel as it was, whatever size the backend
// made the layer's window.
@(private = "file")
scene_bounded_begin :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack) {
	append(&r.bounded, rec_layer_image_begin(ls, c, ls.width, ls.height, .RGBA16F if ls.format == .RGBA16F else .RGBA8))
}

@(private = "file")
scene_bounded_end :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, op: Composite_Operation) {
	img := pop(&r.bounded)
	rec_layer_image_end(ls, c)
	save(c)
	reset_transform(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, op)
	path_reset(&ls.scratch)
	path_rect(&ls.scratch, 0, 0, f32(ls.width), f32(ls.height))
	c.image_bounded = true
	row := image_row(c, img, {}, {f32(ls.width), f32(ls.height)})
	c.image_bounded = false
	fill_path_row(c, &ls.scratch, false, row)
	restore(c)
}

// Every mask a draw or layer names and every pattern a paint uses, made
// ready before main and outside every layer (a layer that turns out to
// draw nothing drops what was recorded in it), in the order their draws
// come in `draws`: their draws name only masks and patterns whose draws
// come before, so those are ready first. Each tile is planned first, from
// where its pattern is painted (scene_tile_plans).
@(private = "file")
scene_render_masks :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene) {
	resize(&r.mask_images, len(s.masks))
	resize(&r.tiles, len(s.patterns))
	slice.zero(r.mask_images[:])
	slice.zero(r.tiles[:])
	// How many draws and layers outside pattern cells (main's and masks')
	// read each mask, and whether one does inside a group drawn in passes
	// (non-isolated or knockout), which draws it more than once. A reader in
	// a cell makes the mask ready itself (scene_mask_ready).
	readers, in_passes := r.mask_readers, r.mask_in_passes
	// A scene with no patterns has no tiles to plan.
	if len(s.patterns) > 0 {
		scene_tile_plans(r, s)
	}
	// (draw start, 0 mask or 1 pattern, index)
	order := make([dynamic][3]u32, 0, len(s.masks) + len(s.patterns), context.temp_allocator)
	// A mask its one reader draws as it is, into that layer's own mask
	// (bounded by the layer's window, nothing copied); one read more than
	// once, or needing its own pass (a backdrop colour, a transfer table)
	// or read inside a group drawn in passes, is rendered once first.
	for mk, i in s.masks {
		if readers[i] > 1 || readers[i] == 1 && (scene_mask_own_pass(mk) || in_passes[i]) {
			append(&order, [3]u32{mk.draws.start, 0, u32(i)})
		}
	}
	for cell, i in s.patterns {
		if r.tiles[i].plan.size.x > 0 {
			append(&order, [3]u32{cell.draws.start, 1, u32(i)})
		}
	}
	slice.sort_by(order[:], proc(a, b: [3]u32) -> bool {
		return a[0] < b[0] || a[0] == b[0] && (a[1] < b[1] || a[1] == b[1] && a[2] < b[2])
	})
	for o in order {
		if o[1] == 0 {
			r.mask_images[o[2]] = scene_mask_image(r, c, ls, s, Mask_Id(o[2] + 1))
		} else {
			scene_tile(r, c, ls, s, Pattern_Id(o[2] + 1))
		}
	}
}

// Whether mask `mk` is drawn in a pass of its own before its reader can
// read it: over a backdrop colour (scene_mask_over), or through a transfer
// table.
@(private = "file")
scene_mask_own_pass :: proc "contextless" (mk: Scene_Mask) -> bool {
	return mk.lut != 0 || scene_mask_over(mk)
}

// Whether a luminance mask's group goes over its backdrop colour: unless
// that is black, whatever its alpha, which adds nothing to the colour the
// luminance is read from (premultiplied).
@(private = "file")
scene_mask_over :: proc "contextless" (mk: Scene_Mask) -> bool {
	return mk.read != .Alpha && mk.backdrop.rgb != 0
}

// The masks and patterns range `rg`'s draws name, as items: mask m is
// m - 1, pattern p is len(s.masks) + p - 1.
@(private = "file")
scene_range_refs :: proc(s: ^Scene, rg: Range, out: ^[dynamic]u32) {
	clear(out)
	pattern :: proc(s: ^Scene, p: Paint_Id, out: ^[dynamic]u32) {
		if p == 0 {
			return
		}
		if pp, ok := s.paints[p - 1].(Scene_Pattern_Paint); ok {
			append(out, u32(len(s.masks)) + u32(pp.pattern) - 1)
		}
	}
	for k in rg.start ..< rg.start + rg.count {
		l: Scene_Look
		#partial switch v in s.draws[k] {
		case Scene_Fill:
			l = v.look
		case Scene_Stroke:
			l = v.look
		case Scene_Glyphs:
			l = v.look
		case Scene_Markers:
			l = v.look
			pattern(s, v.stroke, out)
		case Layer_Push:
			l.mask = v.mask
		}
		if l.mask != 0 {
			append(out, u32(l.mask) - 1)
		}
		pattern(s, l.paint, out)
	}
}

@(private = "file")
clamped_bounds_area :: #force_inline proc "contextless" (b: Bounds, ext: Vec2) -> f32 {
	w := min(b.maxx, ext.x) - max(b.minx, 0)
	h := min(b.maxy, ext.y) - max(b.miny, 0)
	return w * h if w > 0 && h > 0 else 0
}

@(private = "file")
scene_draw_device_bounds :: proc "contextless" (s: ^Scene, d: Scene_Draw, ext: Vec2) -> (b: Bounds, has_bounds: bool) {
	#partial switch v in d {
	case Scene_Fill:
		sp := s.paths[v.path - 1]
		if pb := sp.bounds; pb.minx <= pb.maxx && pb.miny <= pb.maxy {
			xf := s.transforms[v.transform - 1]
			if sp.shape != nil {
				xf = transform_multiply(shape_local(sp.shape), xf)
			}
			pad := v.edge.feather * 3 if v.edge.kind == .Smooth else 0
			return device_bounds(pb, xf, pad), true
		}
	case Scene_Stroke:
		style := s.strokes[v.style - 1]
		if style.width <= 0 {
			return {}, false
		}
		sp := s.paths[v.path - 1]
		if pb := sp.bounds; pb.minx <= pb.maxx && pb.miny <= pb.maxy {
			xf := s.transforms[v.transform - 1]
			if sp.shape != nil {
				return device_bounds(pb, transform_multiply(shape_local(sp.shape), xf), style.width * 0.5), true
			}
			if style.hairline {
				return device_bounds(pb, xf, style.width * 0.5), true
			}
			pad := stroke_bounds_pad(style.width, style.miter_limit, style.join)
			expanded := Bounds{pb.minx - pad, pb.miny - pad, pb.maxx + pad, pb.maxy + pad}
			return device_bounds(expanded, xf, 0), true
		}
	case Scene_Glyphs, Scene_Markers:
		return {0, 0, ext.x, ext.y}, true
	}
	return {}, false
}

// Sums clamped device painted areas per Area-sampled repeating Frame_Image
// across `s.main` (and `s.masks`), assigning `r.extent.x * r.extent.y` if used in
// non-device spaces (`s.filter_draws` or `s.patterns`).
@(private = "file")
scene_image_painted_areas :: proc(r: ^Scene_Renderer, s: ^Scene) {
	area_img_at :: proc "contextless" (s: ^Scene, p: Paint_Id) -> (Scene_Image_Id, bool) {
		if p == 0 {
			return 0, false
		}
		ip, ok := s.paints[p - 1].(Scene_Image_Paint)
		if !ok || ip.sampling != .Area || ip.repeat != {.X, .Y} {
			return 0, false
		}
		_, is_frame := s.images[ip.image - 1].(Frame_Image)
		return ip.image, is_frame
	}
	add_paint_area :: proc "contextless" (out: []f32, s: ^Scene, p: Paint_Id, area: f32) {
		if id, ok := area_img_at(s, p); ok {
			out[id - 1] += area
		}
	}
	scan_device_range :: proc(out: []f32, s: ^Scene, rng: Range, ext: Vec2) {
		for k in rng.start ..< rng.start + rng.count {
			d := s.draws[k]
			db, ok := scene_draw_device_bounds(s, d, ext)
			if !ok {
				continue
			}
			area := clamped_bounds_area(db, ext)
			if area <= 0 {
				continue
			}
			#partial switch v in d {
			case Scene_Fill:
				add_paint_area(out, s, v.paint, area)
			case Scene_Stroke:
				add_paint_area(out, s, v.paint, area)
			case Scene_Glyphs:
				add_paint_area(out, s, v.paint, area)
			case Scene_Markers:
				add_paint_area(out, s, v.paint, area)
				add_paint_area(out, s, v.stroke, area)
			}
		}
	}
	scan_device_range(r.image_painted_px[:], s, s.main, r.extent)
	for mk in s.masks {
		scan_device_range(r.image_painted_px[:], s, mk.draws, r.extent)
	}
	full := r.extent.x * r.extent.y
	mark_range_full :: proc(out: []f32, s: ^Scene, rng: Range, full: f32) {
		for k in rng.start ..< rng.start + rng.count {
			#partial switch v in s.draws[k] {
			case Scene_Fill:
				if id, ok := area_img_at(s, v.paint); ok { out[id - 1] = max(out[id - 1], full) }
			case Scene_Stroke:
				if id, ok := area_img_at(s, v.paint); ok { out[id - 1] = max(out[id - 1], full) }
			case Scene_Glyphs:
				if id, ok := area_img_at(s, v.paint); ok { out[id - 1] = max(out[id - 1], full) }
			case Scene_Markers:
				if id, ok := area_img_at(s, v.paint); ok { out[id - 1] = max(out[id - 1], full) }
				if id, ok := area_img_at(s, v.stroke); ok { out[id - 1] = max(out[id - 1], full) }
			}
		}
	}
	for dr in s.filter_draws {
		mark_range_full(r.image_painted_px[:], s, dr, full)
	}
	for cell in s.patterns {
		mark_range_full(r.image_painted_px[:], s, cell.draws, full)
	}
}

// Each painted pattern's tile, planned from where it is painted: in device
// space (main's draws, and those of masks read there) or in a pattern
// cell's (its draws, and those of masks read in it). `pattern_tile_plan`
// picks the tile's geometry and sampling per axis (and `device_box` for
// single rotated copies), using painted device bounds for top-level
// patterns. Nested or multi-copy rotated tiles that span under one period
// keep the tight reach-clipped slice (padded by 0.5 texels on supersampled
// axes so bilinear taps never wrap across the cut edge). Planned last first:
// whatever paints a pattern comes after it in `draws`, so it is planned
// before it.
@(private = "file")
scene_tile_plans :: proc(r: ^Scene_Renderer, s: ^Scene) {
	nm := len(s.masks)
	n := nm + len(s.patterns)
	// Per item (scene_range_refs), whether it's drawn in device space, and
	// (item, pattern) pairs for each cell it's drawn in.
	device := make([]bool, n, context.temp_allocator)
	in_cell := make([dynamic][2]u32, 0, 0, context.temp_allocator)
	refs := make([dynamic]u32, 0, 16, context.temp_allocator)
	scene_range_refs(s, s.main, &refs)
	for it in refs {
		device[it] = true
	}
	dev_bounds := make([][4]f32, len(s.patterns), context.temp_allocator)
	for &b in dev_bounds {
		b = {max(f32), max(f32), min(f32), min(f32)}
	}
	painted_px := make([]f32, len(s.patterns), context.temp_allocator)
	full := [4]f32{0, 0, r.extent.x, r.extent.y}
	full_area := r.extent.x * r.extent.y
	for dr in s.filter_draws {
		scene_range_refs(s, dr, &refs)
		for it in refs {
			device[it] = true
			if int(it) >= nm {
				dev_bounds[int(it) - nm] = full
				painted_px[int(it) - nm] = max(painted_px[int(it) - nm], full_area)
			}
		}
	}
	pattern_paint_at :: proc "contextless" (s: ^Scene, p: Paint_Id) -> (Pattern_Id, bool) {
		if p == 0 {
			return 0, false
		}
		pp, ok := s.paints[p - 1].(Scene_Pattern_Paint)
		return pp.pattern, ok
	}
	add_paint_bounds :: proc "contextless" (dev_bounds: [][4]f32, painted_px: []f32, pat: Pattern_Id, db: Bounds, ext: Vec2) {
		b := &dev_bounds[pat - 1]
		b^ = {min(b[0], db.minx), min(b[1], db.miny), max(b[2], db.maxx), max(b[3], db.maxy)}
		painted_px[pat - 1] += clamped_bounds_area(db, ext)
	}
	for k in s.main.start ..< s.main.start + s.main.count {
		d := s.draws[k]
		db, ok := scene_draw_device_bounds(s, d, r.extent)
		if !ok {
			continue
		}
		#partial switch v in d {
		case Scene_Fill:
			if pat, pok := pattern_paint_at(s, v.paint); pok {
				add_paint_bounds(dev_bounds, painted_px, pat, db, r.extent)
			}
		case Scene_Stroke:
			if pat, pok := pattern_paint_at(s, v.paint); pok {
				add_paint_bounds(dev_bounds, painted_px, pat, db, r.extent)
			}
		case Scene_Glyphs:
			if pat, pok := pattern_paint_at(s, v.paint); pok {
				add_paint_bounds(dev_bounds, painted_px, pat, db, r.extent)
			}
		case Scene_Markers:
			if pat, pok := pattern_paint_at(s, v.paint); pok {
				add_paint_bounds(dev_bounds, painted_px, pat, db, r.extent)
			}
			if pat, pok := pattern_paint_at(s, v.stroke); pok {
				add_paint_bounds(dev_bounds, painted_px, pat, db, r.extent)
			}
		}
	}
	for &b in dev_bounds {
		b = {max(b[0], 0), max(b[1], 0), min(b[2], r.extent.x), min(b[3], r.extent.y)}
	}
	// (draw start, item), last first.
	order := make([][2]u32, n, context.temp_allocator)
	for mk, i in s.masks {
		order[i] = {mk.draws.start, u32(i)}
	}
	for cell, i in s.patterns {
		order[nm + i] = {cell.draws.start, u32(nm + i)}
	}
	slice.sort_by(order, proc(a, b: [2]u32) -> bool {
		return a[0] > b[0] || a[0] == b[0] && a[1] > b[1]
	})
	for o in order {
		it := o[1]
		cells := len(in_cell)
		if int(it) < nm {
			// Drawn wherever its readers are.
			scene_range_refs(s, s.masks[it].draws, &refs)
			for ref in refs {
				device[ref] ||= device[it]
				if device[it] && int(ref) >= nm {
					dev_bounds[int(ref) - nm] = full
					painted_px[int(ref) - nm] = max(painted_px[int(ref) - nm], full_area)
				}
				for k in 0 ..< cells {
					if in_cell[k][0] == it {
						append(&in_cell, [2]u32{ref, in_cell[k][1]})
					}
				}
			}
			continue
		}
		p := int(it) - nm
		cell := s.patterns[p]
		t := s.transforms[cell.transform - 1]
		// The finest of where it's painted, in pixels per unit there.
		u: f32 = 1 if device[it] else 0
		in_any_cell := false
		for k in 0 ..< cells {
			if in_cell[k][0] == it {
				in_any_cell = true
				o := r.tiles[in_cell[k][1]]
				u = max(u, o.plan.k.x, o.plan.k.y)
			}
		}
		if u == 0 {
			continue
		}
		step := Vec2{abs(cell.step.x), abs(cell.step.y)}
		extent := Vec2{cell.clip.maxx - cell.clip.minx, cell.clip.maxy - cell.clip.miny}
		top_device := device[it] && !in_any_cell
		if top_device && (dev_bounds[p][2] <= dev_bounds[p][0] || dev_bounds[p][3] <= dev_bounds[p][1]) {
			r.tiles[p] = {
				plan     = {size = {1, 1}, step = {1, 1}, k = {1, 1}, first = {1, 1}, last = {0, 0}},
				to_image = TRANSFORM_IDENTITY,
				to_space = t,
			}
			continue
		}
		reach_box := dev_bounds[p] if top_device else [4]f32{}
		plan := pattern_tile_plan(t, u, step, {cell.clip.minx, cell.clip.miny}, extent, reach_box, top_device)
		if !plan.device_box && !top_device && (plan.repeat.x || plan.repeat.y) {
			// Nested pattern cells determine their painted reach across the
			// outer pattern tiles that reference them.
			to_tile := transform_multiply(transform_translation(-cell.clip.minx, -cell.clip.miny), transform_scaling(plan.k.x, plan.k.y))
			from_space := transform_multiply(transform_inverse(t), to_tile)
			lo, hi := Vec2{max(f32), max(f32)}, Vec2{min(f32), min(f32)}
			reach_corners :: proc(lo, hi: ^Vec2, m: Transform2D, x0, y0, x1, y1: f32) {
				for q in ([4]Vec2{{x0, y0}, {x1, y0}, {x0, y1}, {x1, y1}}) {
					v := transform_point(m, q.x, q.y)
					lo^ = {min(lo.x, v.x), min(lo.y, v.y)}
					hi^ = {max(hi.x, v.x), max(hi.y, v.y)}
				}
			}
			if device[it] {
				reach_corners(&lo, &hi, from_space, 0, 0, r.extent.x, r.extent.y)
			}
			for j in 0 ..< cells {
				if in_cell[j][0] == it {
					o := r.tiles[in_cell[j][1]]
					reach_corners(&lo, &hi, transform_multiply(transform_inverse(o.to_image), from_space), 0, 0, f32(o.plan.size.x), f32(o.plan.size.y))
				}
			}
			pattern_tile_trim(&plan, lo, hi, extent)
		}
		area := painted_px[p]
		if !top_device {
			for k in 0 ..< cells {
				if in_cell[k][0] == it {
					o := r.tiles[in_cell[k][1]]
					area += f32(o.plan.size.x) * f32(o.plan.size.y)
				}
			}
		}
		to_image, to_space := pattern_tile_transforms(plan, t, {cell.clip.minx, cell.clip.miny})
		r.tiles[p] = {
			plan       = plan,
			to_image   = to_image,
			to_space   = to_space,
			painted_px = area,
		}
		scene_range_refs(s, cell.draws, &refs)
		for ref in refs {
			append(&in_cell, [2]u32{ref, u32(p)})
		}
	}
}

// Pattern `id`'s tile, as planned (scene_tile_plans): every copy of its
// cell whose clip rectangle reaches the tile, in lattice order (row by row,
// along each row), each its cell's draws mapped from cell space onto the
// tile and cut to its clip rectangle. Copies overlap when a step is
// shorter than the clip rectangle (PDF 8.7.3.1). When they do and nothing
// in the cell reads its backdrop (scene_cell_reads_backdrop), the cell is
// drawn once, into an image of its clip rectangle, and the tile folded
// from it: a row's copies of the image into a band the tile's width, then
// the band's copies down the tile, each over those before it, so a draw
// per copy along each axis, not a recording per copy; that is drawing each
// copy over the tile. Otherwise each copy is drawn into the tile, blending
// into the copies under it (PDF 11.6.7).
@(private = "file")
scene_tile :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, id: Pattern_Id) {
	t := &r.tiles[id - 1]
	cell := s.patterns[id - 1]
	flags := Image_Flags{.Premultiplied, .Transient}
	clip_rect := Rect{cell.clip.minx, cell.clip.miny, cell.clip.maxx - cell.clip.minx, cell.clip.maxy - cell.clip.miny}
	save(c)
	reset_transform(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	base, white := r.base, r.white
	r.white = cell.uncoloured
	if t.plan.device_box {
		t.image = rec_layer_pattern_begin(ls, c, t.plan.size.x, t.plan.size.y, flags)
		for j in t.plan.first.y ..= t.plan.last.y {
			for i in t.plan.first.x ..= t.plan.last.x {
				copy_base, _ := pattern_copy_placement(t.plan, t.to_image, cell.step, clip_rect, i, j)
				pattern_device_clip_path(&r.clip, copy_base, clip_rect)
				save(c)
				reset_scissor(c)
				rec_clip_path(c, &r.clip, .Non_Zero)
				r.base = copy_base
				r.cells += 1
				mode := scene_mode_begin(r)
				scene_record_range(r, c, ls, s, cell.draws)
				scene_mode_end(r, mode)
				r.cells -= 1
				restore(c)
			}
		}
		rec_layer_pattern_end(ls, c)
	} else {
		clip := Vec2{clip_rect.w * t.plan.k.x, clip_rect.h * t.plan.k.y}
		overlap := t.plan.first.x <= t.plan.last.x && t.plan.first.y <= t.plan.last.y && t.plan.first != t.plan.last
		if !overlap || scene_cell_reads_backdrop(s, cell.draws) {
			t.image = rec_layer_pattern_begin(ls, c, t.plan.size.x, t.plan.size.y, flags)
			for j := t.plan.first.y; j <= t.plan.last.y; j += 1 {
				for i := t.plan.first.x; i <= t.plan.last.x; i += 1 {
					copy_base, sc := pattern_copy_placement(t.plan, t.to_image, cell.step, clip_rect, i, j)
					scene_tile_cell(r, c, ls, s, cell, copy_base, sc)
				}
			}
			rec_layer_pattern_end(ls, c)
		} else {
			w, h := u32(math.ceil(clip.x)), u32(math.ceil(clip.y))
			img := rec_layer_image_begin(ls, c, w, h, ls.format)
			copy_base := transform_multiply(t.to_image, transform_translation(t.plan.origin.x, t.plan.origin.y))
			scene_tile_cell(r, c, ls, s, cell, copy_base, {0, 0, clip.x, clip.y})
			rec_layer_image_end(ls, c)
			band := rec_layer_image_begin(ls, c, t.plan.size.x, h, ls.format)
			for i := t.plan.first.x; i <= t.plan.last.x; i += 1 {
				layer_blit(ls, c, img, f32(i) * t.plan.step.x - t.plan.origin.x, 0, w, h, 1)
			}
			rec_layer_image_end(ls, c)
			layer_image_release(ls, img)
			t.image = rec_layer_pattern_begin(ls, c, t.plan.size.x, t.plan.size.y, flags)
			for j := t.plan.first.y; j <= t.plan.last.y; j += 1 {
				layer_blit(ls, c, band, 0, f32(j) * t.plan.step.y - t.plan.origin.y, t.plan.size.x, h, 1)
			}
			rec_layer_pattern_end(ls, c)
			layer_image_release(ls, band)
		}
	}
	r.base, r.white = base, white
	restore(c)
	t.ready_cmd = len(c.commands)
}

// Pattern cell `cell`'s draws under `copy_base` (cell-to-tile transform), cut
// to `sc` (tile pixels).
@(private = "file")
scene_tile_cell :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, cell: Pattern_Cell, copy_base: Transform2D, sc: Rect) {
	reset_scissor(c)
	scissor(c, sc.x, sc.y, sc.w, sc.h)
	r.base = copy_base
	r.cells += 1
	mode := scene_mode_begin(r)
	scene_record_range(r, c, ls, s, cell.draws)
	scene_mode_end(r, mode)
	r.cells -= 1
}

// Mask `m` made ready for a reader about to push its layer: the image
// rendered before main when there is one and the reader is outside pattern
// cells, one rendered now (`made`, for the reader to release after its pop)
// when the reader is in a cell and the mask needs a pass of its own, or
// none, when scene_record_mask draws it in place.
@(private = "file")
scene_mask_ready :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, m: Mask_Id) -> (img: Image_Id, made: bool) {
	if m == 0 {
		return
	}
	if r.cells == 0 {
		return r.mask_images[m - 1], false
	}
	if scene_mask_own_pass(s.masks[m - 1]) {
		return scene_mask_image(r, c, ls, s, m), true
	}
	return
}

// A mask's draws `rg` as its own: in their own paints with blend modes on,
// whatever pass or uncoloured cell its reader is drawn in.
@(private = "file")
scene_mask_draws :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, rg: Range) {
	white, alpha_pass, shape_pass := r.white, r.alpha_pass, r.shape_pass
	r.white, r.alpha_pass, r.shape_pass = false, false, false
	// Paints differ in white or the shape pass: their rows are made again.
	fresh := white || shape_pass
	mode: u32
	if fresh {
		mode = scene_mode_begin(r)
	}
	pushed := len(r.pushed_layer)
	scene_record_range(r, c, ls, s, rg)
	assert(len(r.pushed_layer) == pushed)
	if fresh {
		scene_mode_end(r, mode)
	}
	r.white, r.alpha_pass, r.shape_pass = white, alpha_pass, shape_pass
}

// Mask `m` rendered, in device space and the canvas's size. Read as
// luminance with a backdrop colour (PDF's /BC), its group is drawn
// isolated, then composited over the backdrop (PDF 11.6.5.2), so where it
// draws nothing the mask is the backdrop's and its blend modes don't meet
// the backdrop. With a transfer table, its value (luminance or alpha) is
// written as white of that alpha and put through the table (PDF's /TR), so
// readers take it as alpha.
@(private = "file")
scene_mask_image :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, m: Mask_Id) -> Image_Id {
	mk := s.masks[m - 1]
	w, h := ls.width, ls.height
	img := rec_layer_image_begin(ls, c, w, h)
	save(c)
	reset_scissor(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	over := scene_mask_over(mk)
	if over {
		rec_clear_rect(c, 0, 0, w, h, scene_color(mk.backdrop))
		rec_layer_push(ls, c, {opacity = 1})
	}
	// A mask is drawn whatever the clips of its readers.
	scene_mask_draws(r, c, ls, s, mk.draws)
	if over {
		rec_layer_pop(ls, c)
	}
	restore(c)
	rec_layer_image_end(ls, c)
	if mk.lut != 0 {
		// The value as white of that alpha: a luminance read takes the
		// premultiplied colour's luminance (v0.1.13), an alpha read the
		// alpha as it is.
		value := rec_layer_image_begin(ls, c, w, h)
		if mk.read != .Alpha {
			c.image_luminance = .Pdf if mk.read == .Luminance_Pdf else .Rec709
		}
		scene_copy(ls, c, img)
		c.image_luminance = nil
		rec_layer_image_end(ls, c)
		layer_image_release(ls, img)
		// RGB stays white; alpha goes through the table.
		table := s.luts[mk.lut - 1]
		lut: [256 * 4]u8
		for v, i in table {
			lut[i * 4], lut[i * 4 + 1], lut[i * 4 + 2], lut[i * 4 + 3] = 255, 255, 255, v
		}
		lut_id, err := create_image(c, image_source_rgba(lut[:], 256, 1), {})
		if err == nil {
			append(&r.made, lut_id)
			img = rec_layer_image_begin(ls, c, w, h)
			rec_layer_image_end(ls, c)
			rec_filter_image(c, img, Component_Transfer{lut_id}, value)
			layer_image_release(ls, value)
		} else {
			img = value
		}
	}
	return img
}

// A painting draw under its look: skipped at opacity 0; a blend mode, or a
// mask, wraps it in a layer of its own (a mask is read by that draw
// alone); its opacity and Porter-Duff operation are the canvas's.
@(private = "file")
scene_record_look :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, l: Scene_Look, draw: proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, d: Scene_Draw), d: Scene_Draw) {
	l := l
	if r.shape_pass {
		// The shape alone: an element at opacity 0 still has one.
		l.opacity, l.mask, l.blend = 1, 0, {}
	}
	if l.opacity <= 0 {
		return
	}
	mode := scene_mode(r, l.blend.mode)
	wrap := mode != .Normal || l.mask != 0
	img, made := scene_mask_ready(r, c, ls, s, l.mask)
	if wrap {
		params := Layer_Params{opacity = 1, blend = mode}
		scene_mask_params(s, l.mask, &params)
		rec_layer_push(ls, c, params)
	}
	alpha, op := r.alpha, r.op
	r.alpha, r.op = l.opacity, l.blend.op
	draw(r, c, s, d)
	r.alpha, r.op = alpha, op
	if wrap {
		if l.mask != 0 {
			scene_record_mask(r, c, ls, s, l.mask, img)
		}
		rec_layer_pop(ls, c)
	}
	if made {
		layer_image_release(ls, img)
	}
}

// A glyph run's coverage is the union of its glyphs': a filled run draws
// as canvas text does (a group where it is translucent); a stroked run
// paints its bounds through an alpha mask of the glyphs' strokes, so it
// paints once wherever they overlap.
@(private = "file")
scene_record_glyphs :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, g: Scene_Glyphs) {
	g := g
	if r.shape_pass {
		g.opacity, g.mask, g.blend = 1, 0, {}
	}
	if g.opacity <= 0 {
		return
	}
	run := s.runs[g.run - 1]
	if run.glyphs.count == 0 {
		return
	}
	if g.blend.op != .Source_Over {
		// Drawn source-over into an image, which then composites with the
		// operation where the run covers.
		over := g
		over.blend.op = .Source_Over
		scene_bounded_begin(r, c, ls)
		scene_record_glyphs(r, c, ls, s, over)
		scene_bounded_end(r, c, ls, g.blend.op)
		return
	}
	rt := scene_xf(r, s, run.transform)
	if g.stroke == 0 {
		// As canvas text: each glyph an instance of the run's paint row, a
		// translucent run one group (Cmd_Draw_Shapes.group) that paints
		// once where glyphs overlap; a mask or blend mode through a layer.
		scene_record_look(r, c, ls, s, g.look, proc(r: ^Scene_Renderer, c: ^Canvas, s: ^Scene, d: Scene_Draw) {
			g := d.(Scene_Glyphs)
			run := s.runs[g.run - 1]
			rt := scene_xf(r, s, run.transform)
			pr := scene_paint_row(r, c, s, g.paint)
			row := pr.row.row
			alpha := r.alpha
			group: u32
			if !(pr.opaque && r.alpha >= 1 && r.op == .Source_Over) {
				// White glyphs at full opacity under the run's scissor and
				// clip, tinted once by the paint at the run's opacity: the
				// group's own row, so the next run is a group of its own.
				tint, _, _, _, _ := scene_paint_params(r, c, s, g.paint, r.alpha, rt)
				params_image_read(c, &tint)
				group = add_paint(c, tint) + 1
				row = solid_paint(c, {1, 1, 1, 1})
				alpha = 1
			}
			state := draw_state_row_at(c, alpha)
			base := Command {
				composite_operation = composite_state_from_op(r.op),
				scissor_rect        = c.state_rect,
				image               = pr.row.image,
				image_sampling      = pr.row.sampling,
				image_repeat        = pr.row.repeat,
			}
			// The run's glyphs as one batch: the target once, each glyph
			// culled against it, the clip's used area grown by those drawn
			// (clip_use's bounds), one commit.
			w, h := render_target_size(c)
			x0, y0 := f32(c.current_render_origin.x), f32(c.current_render_origin.y)
			x1, y1 := x0 + f32(w), y0 + f32(h)
			clip := c.draw_states[state].clip
			start := len(c.shapes)
			for gl in s.glyphs[run.glyphs.start:][:run.glyphs.count] {
				t := transform_multiply(s.transforms[gl.transform - 1], rt)
				inst := Shape_Instance{paint = row, rule = .Non_Zero, state = state}
				sb: Bounds
				if sh := s.paths[gl.path - 1].shape; sh != nil {
					inst.shape, inst.transform, sb = sh, transform_multiply(shape_local(sh), t), sh.bounds
				} else if fg, ok := scene_path_words(r, c, s, gl.path, false); ok {
					inst.words, inst.transform, sb = fg.words, transform_multiply(fg.local, t), fg.bounds
				} else {
					continue
				}
				b := device_bounds(sb, inst.transform, 1)
				if b.maxx < x0 || b.minx > x1 || b.maxy < y0 || b.miny > y1 {
					continue
				}
				if clip != 0 {
					clip_grow(c, clip, device_bounds(sb, inst.transform, 1 + instance_reach(inst)))
				}
				append(&c.shapes, inst)
			}
			commit_instances(c, base, start, group)
		}, g)
		return
	}
	// The run's device bounds, filled with the paint through the glyphs.
	b := EMPTY_BOUNDS
	for gl in s.glyphs[run.glyphs.start:][:run.glyphs.count] {
		t := transform_multiply(s.transforms[gl.transform - 1], rt)
		pb := s.paths[gl.path - 1].bounds
		for q in ([4]Vec2{{pb.minx, pb.miny}, {pb.maxx, pb.miny}, {pb.maxx, pb.maxy}, {pb.minx, pb.maxy}}) {
			d := transform_point(t, q.x, q.y)
			b = {min(b.minx, d.x), min(b.miny, d.y), max(b.maxx, d.x), max(b.maxy, d.y)}
		}
	}
	if g.stroke != 0 {
		// The pen reaches past the outlines: by half the width and the
		// miter, in run space.
		st := s.strokes[g.stroke - 1]
		reach := st.width * 0.5 * max(st.miter_limit, 1)
		// The run's transform stretches the pen by at most its longer axis.
		scale := max(math.hypot(rt[0], rt[1]), math.hypot(rt[2], rt[3]))
		b = bounds_grow_f(b, reach * scale)
	}
	// Out to whole pixels, plus one: the content must cover every pixel the
	// glyphs touch fully, or its own edge would cut their coverage twice.
	b = {math.floor(b.minx) - 1, math.floor(b.miny) - 1, math.ceil(b.maxx) + 1, math.ceil(b.maxy) + 1}
	// Drawn as: a layer at the run's opacity whose content is the bounds
	// filled with the paint and whose alpha mask is the glyphs. A run
	// under a mask of its own gets it on an outer layer, which also takes
	// the blend mode, so the blend meets the backdrop.
	masked := g.mask != 0
	mode := scene_mode(r, g.blend.mode)
	img, made := scene_mask_ready(r, c, ls, s, g.mask)
	if masked {
		outer := Layer_Params{opacity = 1, blend = mode}
		scene_mask_params(s, g.mask, &outer)
		rec_layer_push(ls, c, outer)
	}
	params := Layer_Params{opacity = g.opacity, blend = .Normal if masked else mode, mask_alpha = true}
	rec_layer_push(ls, c, params)
	save(c)
	reset_transform(c)
	path_reset(&r.path)
	path_rect(&r.path, b.minx, b.miny, b.maxx - b.minx, b.maxy - b.miny)
	fill_path_row(c, &r.path, true, scene_paint_row(r, c, s, g.paint).row)
	restore(c)
	rec_layer_mask_begin(ls, c)
	save(c)
	set_transform(c, rt)
	white := color_row(c, {1, 1, 1, 1})
	for gl in s.glyphs[run.glyphs.start:][:run.glyphs.count] {
		scene_path_into(s, gl.path, &r.glyph, s.transforms[gl.transform - 1])
		if g.stroke == 0 {
			fill_path_row(c, &r.glyph, true, white)
		} else {
			st := s.strokes[g.stroke - 1]
			pen := Stroke_Settings{miter_limit = st.miter_limit, line_width = st.width, line_cap_start = st.cap_start, line_cap_end = st.cap_end, line_join = st.join, dash = s.dashes[st.dashes.start:][:st.dashes.count], dash_offset = st.dash_phase}
			stroke_path_row(c, &r.glyph, pen, white)
		}
	}
	restore(c)
	rec_layer_mask_end(ls, c)
	rec_layer_pop(ls, c)
	if masked {
		scene_record_mask(r, c, ls, s, g.mask, img)
		rec_layer_pop(ls, c)
	}
	if made {
		layer_image_release(ls, img)
	}
}

@(private = "file")
FILTER_MAX_DIM :: u32(8192)

@(private = "file")
scene_bounds_xform :: proc "contextless" (b: Bounds, t: Transform2D) -> Bounds {
	if b.minx > b.maxx || b.miny > b.maxy {
		return EMPTY_BOUNDS
	}
	out := EMPTY_BOUNDS
	for q in ([4]Vec2{{b.minx, b.miny}, {b.maxx, b.miny}, {b.minx, b.maxy}, {b.maxx, b.maxy}}) {
		p := transform_point(t, q.x, q.y)
		out = {min(out.minx, p.x), min(out.miny, p.y), max(out.maxx, p.x), max(out.maxy, p.y)}
	}
	return out
}

// Conservative user-space bounds (under `to_user`) of what `rg` draws; false if
// any nested filtered layer is unbounded without a filter region.
@(private = "file")
scene_range_user_bounds :: proc(r: ^Scene_Renderer, s: ^Scene, rg: Range, to_user: Transform2D) -> (b: Bounds, bounded: bool) {
	path_box :: proc "contextless" (s: ^Scene, id: Path_Id, t: Transform2D) -> (Bounds, Transform2D) {
		sp := s.paths[id - 1]
		if sp.shape != nil {
			return sp.shape.bounds, transform_multiply(shape_local(sp.shape), t)
		}
		return sp.bounds, t
	}
	b = EMPTY_BOUNDS
	for k := rg.start; k < rg.start + rg.count; k += 1 {
		switch v in s.draws[k] {
		case Scene_Fill:
			if v.look.opacity <= 0 {
				continue
			}
			t := transform_multiply(s.transforms[v.transform - 1], to_user)
			pb, pt := path_box(s, v.path, t)
			fb := scene_bounds_xform(pb, pt)
			if v.edge.kind == .Smooth {
				min_scale := max(min(math.hypot(t[0], t[1]), math.hypot(t[2], t[3])), f32(1e-3))
				pad := (v.edge.feather * 3 + 1) / min_scale
				fb = bounds_grow_f(fb, pad)
			}
			b = bounds_union(b, fb)
		case Scene_Stroke:
			if v.look.opacity <= 0 {
				continue
			}
			t := transform_multiply(s.transforms[v.transform - 1], to_user)
			st := s.strokes[v.style - 1]
			pb, pt := path_box(s, v.path, t)
			if pb.minx > pb.maxx || pb.miny > pb.maxy {
				continue
			}
			if st.hairline {
				fb := scene_bounds_xform(pb, pt)
				min_scale := max(min(math.hypot(t[0], t[1]), math.hypot(t[2], t[3])), f32(1e-3))
				b = bounds_union(b, bounds_grow_f(fb, (st.width * 0.5 + 1) / min_scale))
			} else {
				reach := st.width * 0.5 * max(st.miter_limit, 1)
				b = bounds_union(b, scene_bounds_xform(bounds_grow_f(pb, reach), pt))
			}
		case Scene_Glyphs:
			if v.opacity <= 0 {
				continue
			}
			run := s.runs[v.run - 1]
			rt := transform_multiply(s.transforms[run.transform - 1], to_user)
			stroke_reach: f32
			if v.stroke != 0 {
				st := s.strokes[v.stroke - 1]
				stroke_reach = st.width * 0.5 * max(st.miter_limit, 1)
			}
			for gl in s.glyphs[run.glyphs.start:][:run.glyphs.count] {
				gt := s.transforms[gl.transform - 1]
				if v.stroke != 0 {
					pb, pt := path_box(s, gl.path, gt)
					b = bounds_union(b, scene_bounds_xform(bounds_grow_f(scene_bounds_xform(pb, pt), stroke_reach), rt))
				} else {
					pb, pt := path_box(s, gl.path, transform_multiply(gt, rt))
					b = bounds_union(b, scene_bounds_xform(pb, pt))
				}
			}
		case Scene_Markers:
			if v.look.opacity <= 0 {
				continue
			}
			t := transform_multiply(s.transforms[v.transform - 1], to_user)
			reach := v.radius + v.outline
			pad := Vec2{reach * (abs(t[0]) + abs(t[2])), reach * (abs(t[1]) + abs(t[3]))}
			for q in s.points[v.points.start:][:v.points.count] {
				p := transform_point(t, q.x, q.y)
				b = bounds_union(b, {p.x - pad.x, p.y - pad.y, p.x + pad.x, p.y + pad.y})
			}
		case Scene_Clear:
			if v.color[3] > 0 {
				b = bounds_union(b, scene_bounds_xform({f32(v.rect[0]), f32(v.rect[1]), f32(v.rect[2]), f32(v.rect[3])}, to_user))
			}
		case Layer_Push:
			pop_at := scene_matching_pop(s, k)
			if v.opacity <= 0 {
				k = pop_at
				continue
			}
			ib, ib_ok := scene_range_user_bounds(r, s, {k + 1, pop_at - k - 1}, to_user)
			if !ib_ok {
				return EMPTY_BOUNDS, false
			}
			if v.filter != 0 || v.blur != 0 {
				nt := transform_multiply(s.transforms[v.transform - 1], to_user) if v.transform != 0 else to_user
				if v.filter != 0 {
					start, count := scene_layer_filter_range(v)
					for k in 0 ..< count {
						f := s.filters[start + k]
						nf := Filter {
							primitives = s.filter_primitives[f.primitives.start:][:f.primitives.count],
							merge_refs = s.filter_refs[f.refs.start:][:f.refs.count],
							srgb       = f.srgb,
							region     = f.region,
							values     = s.filter_values[f.values.start:][:f.values.count],
						}
						nr, n_bounded := filter_reach(&nf, TRANSFORM_IDENTITY)
						if !n_bounded {
							if rr, has_rr := filter_region_rect(nf.region); has_rr {
								ib = scene_bounds_xform({rr.x, rr.y, rr.x + rr.w, rr.y + rr.h}, nt)
							} else {
								return EMPTY_BOUNDS, false
							}
						} else {
							pad := Vec2{nr.x * abs(nt[0]) + nr.y * abs(nt[2]), nr.x * abs(nt[1]) + nr.y * abs(nt[3])}
							ib = bounds_grow(ib, pad)
							if rr, has_rr := filter_region_rect(nf.region); has_rr {
								ib = bounds_intersect(ib, scene_bounds_xform({rr.x, rr.y, rr.x + rr.w, rr.y + rr.h}, nt))
							}
						}
					}
				}
				if v.blur != 0 {
					br := blur_reach({v.blur, v.blur}, LAYER_MAX_EXACT_SIGMA)
					pad := Vec2{br.x * abs(nt[0]) + br.y * abs(nt[2]), br.x * abs(nt[1]) + br.y * abs(nt[3])}
					ib = bounds_grow(ib, pad)
				}
			}
			b = bounds_union(b, ib)
			k = pop_at
		case Clip_Push, Clip_Pop, Layer_Pop, Scene_Program, Scene_External, Scene_Image_Filter, Target_Push, Target_Pop, Scene_Backdrop_Blur:
		}
	}
	return b, true
}

// Evaluates a filtered layer whose transform `xform` rotates, skews, or flips
// in an axis-aligned buffer in the layer's own user space: draws record straight
// into that buffer with `r.base`, filter primitives and region/subregion clips
// run there in plain user units, and the result composites back through `xform`
// once with area sampling (`supersample = true`).
@(private = "file")
scene_filtered_layer :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, v: Layer_Push, inner: Range, xform: Transform2D) {
	if transform_singular(xform) {
		return
	}
	start, count := scene_layer_filter_range(v)
	if count == 0 {
		return
	}
	fls := make([]Filter, count, context.temp_allocator)
	fdraws := make([][]Range, count, context.temp_allocator)
	for k in 0 ..< count {
		f := s.filters[start + k]
		images := make([]Image_Id, f.images.count, context.temp_allocator)
		for img, i in s.filter_images[f.images.start:][:f.images.count] {
			images[i] = r.images[img - 1]
		}
		fls[k] = {
			primitives = s.filter_primitives[f.primitives.start:][:f.primitives.count],
			merge_refs = s.filter_refs[f.refs.start:][:f.refs.count],
			srgb       = f.srgb,
			region     = f.region,
			values     = s.filter_values[f.values.start:][:f.values.count],
			images     = images,
		}
		fdraws[k] = s.filter_draws[f.draws.start:][:f.draws.count]
	}
	buf_scale := filter_buffer_scale(xform)
	vis_outer := Bounds{0, 0, f32(ls.width), f32(ls.height)}
	if k := state(c).clip; k != 0 {
		cr := c.clips[k - 1].cell
		vis_outer = bounds_intersect(vis_outer, {f32(cr[0]), f32(cr[1]), f32(cr[2]), f32(cr[3])})
	}
	if sr, has_sc := scissor_pixels(state(c).scissor).?; has_sc {
		vis_outer = bounds_intersect(vis_outer, {sr.x, sr.y, sr.x + sr.w, sr.y + sr.h})
	}
	if vis_outer.minx >= vis_outer.maxx || vis_outer.miny >= vis_outer.maxy {
		return
	}
	if v.blur > 0 {
		bp := v.blur * transform_average_scale(xform)
		vis_outer = bounds_grow(vis_outer, blur_reach({bp, bp}, LAYER_MAX_EXACT_SIGMA))
	}
	vis_user := scene_bounds_xform(vis_outer, transform_inverse(xform))
	pad := Vec2{1 / buf_scale, 1 / buf_scale}
	to_user := transform_inverse(s.transforms[v.transform - 1])
	area: Bounds
	if count == 1 {
		fl := &fls[0]
		reg_rect, has_region := filter_region_rect(fl.region)
		if has_region && (reg_rect.w <= 0 || reg_rect.h <= 0) {
			return
		}
		reg_bounds := Bounds{reg_rect.x, reg_rect.y, reg_rect.x + reg_rect.w, reg_rect.y + reg_rect.h}
		reach_px, bounded := filter_reach(fl, transform_scaling(buf_scale, buf_scale))
		user_reach := reach_px / buf_scale
		has_tile := filter_has_tile(fl)
		vis_need := bounds_grow(vis_user, user_reach + pad)
		if bounded {
			drawn_user, drawn_bounded := scene_range_user_bounds(r, s, inner, to_user)
			if drawn_bounded {
				if drawn_user.minx > drawn_user.maxx || drawn_user.miny > drawn_user.maxy {
					return
				}
				area = bounds_grow(drawn_user, user_reach + pad)
			} else {
				area = vis_need
			}
			if has_region {
				area = bounds_intersect(area, bounds_grow(reg_bounds, pad))
			}
			if !has_tile {
				area = bounds_intersect(area, vis_need)
			}
		} else {
			if has_region {
				area = bounds_grow(reg_bounds, pad)
				if !has_tile {
					area = bounds_intersect(area, vis_need)
				}
			} else {
				area = vis_need
			}
		}
	} else {
		total_reach := Vec2{}
		any_tile := false
		for &fl in fls {
			r_px, _ := filter_reach(&fl, transform_scaling(buf_scale, buf_scale))
			total_reach += r_px / buf_scale
			any_tile ||= filter_has_tile(&fl)
		}
		vis_need := bounds_grow(vis_user, total_reach + pad)
		cur, cur_bounded := scene_range_user_bounds(r, s, inner, to_user)
		if cur_bounded && cur.minx <= cur.maxx && cur.miny <= cur.maxy {
			cur = bounds_grow(cur, pad)
		} else if !cur_bounded {
			cur = vis_need
		} else {
			cur = EMPTY_BOUNDS
		}
		buf := EMPTY_BOUNDS
		for &fl in fls {
			r_px, b_k := filter_reach(&fl, transform_scaling(buf_scale, buf_scale))
			ur_k := r_px / buf_scale
			if b_k && cur_bounded {
				if cur.minx <= cur.maxx && cur.miny <= cur.maxy {
					cur = bounds_grow(cur, ur_k)
				}
			} else {
				cur = vis_need
				cur_bounded = false
			}
			if rr, has_rr := filter_region_rect(fl.region); has_rr {
				rb := bounds_grow(Bounds{rr.x, rr.y, rr.x + rr.w, rr.y + rr.h}, pad)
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
			return
		}
		area = buf
		if !any_tile {
			area = bounds_intersect(area, vis_need)
		}
	}
	if area.minx >= area.maxx || area.miny >= area.maxy {
		return
	}
	if max_span := max((area.maxx - area.minx) * buf_scale, (area.maxy - area.miny) * buf_scale); max_span > f32(FILTER_MAX_DIM) {
		buf_scale *= f32(FILTER_MAX_DIM) / max_span
	}
	raw_bw := u32(max(math.ceil((area.maxx - area.minx) * buf_scale), 1))
	raw_bh := u32(max(math.ceil((area.maxy - area.miny) * buf_scale), 1))
	bw, bh := layer_bucket(raw_bw, FILTER_MAX_DIM), layer_bucket(raw_bh, FILTER_MAX_DIM)
	buf_xform := Transform2D{buf_scale, 0, 0, buf_scale, -area.minx * buf_scale, -area.miny * buf_scale}

	content := layer_acquire(ls, c, bw, bh)
	layer_offscreen_into(ls, c, content, bw, bh, ls.format, keep = false)
	save(c)
	reset_transform(c)
	reset_scissor(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	old_base, old_cells := r.base, r.cells
	r.base = transform_multiply(to_user, buf_xform)
	r.cells += 1
	mode := scene_mode_begin(r)
	scene_record_range(r, c, ls, s, inner)
	scene_mode_end(r, mode)
	r.cells = old_cells
	r.base = old_base
	restore(c)
	layer_offscreen_end(ls, c)

	outer_w, outer_h, outer_win := ls.width, ls.height, ls.window
	ls.width, ls.height = bw, bh
	ls.window = {0, 0, bw, bh}
	save(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	reset_scissor(c)
	for &fl, k in fls {
		filter_region_clip(ls, c, &fl, buf_xform, content, user_space = true)
		content = apply_filter(ls, c, &fl, content, buf_xform, user_space = true, draws = fdraws[k])
		filter_region_clip(ls, c, &fl, buf_xform, content, user_space = true)
	}
	restore(c)
	ls.width, ls.height, ls.window = outer_w, outer_h, outer_win

	inv_s := 1 / buf_scale
	buf_to_user := Transform2D{inv_s, 0, 0, inv_s, area.minx, area.miny}
	buf_to_outer := transform_multiply(buf_to_user, xform)
	quad := Rect{area.minx, area.miny, f32(raw_bw) * inv_s, f32(raw_bh) * inv_s}
	if quad.w <= 0 || quad.h <= 0 {
		layer_release(ls, content)
		return
	}
	blend_mode := scene_mode(r, v.blend.mode)
	needs_layer := v.blur != 0 || v.mask != 0 || blend_mode != .Normal
	if !needs_layer {
		p := params_image(content, {}, {f32(bw), f32(bh)}, 0, {1, 1, 1, v.opacity}, buf_to_outer, supersample = true)
		params_image_read(c, &p)
		row := Paint_Row{row = add_paint(c, p), image = content, made = true}
		save(c)
		state(c).motion = {}
		set_global_alpha(c, 1)
		set_composite_operation(c, .Source_Over)
		set_transform(c, xform)
		path_reset(&ls.scratch)
		path_rect(&ls.scratch, quad.x, quad.y, quad.w, quad.h)
		fill_path_row(c, &ls.scratch, true, row)
		restore(c)
	} else {
		save(c)
		if v.blur != 0 {
			set_transform(c, xform)
		}
		params := Layer_Params{opacity = v.opacity, blur = v.blur, blend = blend_mode}
		scene_mask_params(s, v.mask, &params)
		img, made := scene_mask_ready(r, c, ls, s, v.mask)
		rec_layer_push(ls, c, params)
		p := params_image(content, {}, {f32(bw), f32(bh)}, 0, {1, 1, 1, 1}, buf_to_outer, supersample = true)
		params_image_read(c, &p)
		row := Paint_Row{row = add_paint(c, p), image = content, made = true}
		save(c)
		set_global_alpha(c, 1)
		set_composite_operation(c, .Source_Over)
		set_transform(c, xform)
		path_reset(&ls.scratch)
		path_rect(&ls.scratch, quad.x, quad.y, quad.w, quad.h)
		fill_path_row(c, &ls.scratch, true, row)
		restore(c)
		if v.mask != 0 {
			scene_record_mask(r, c, ls, s, v.mask, img)
		}
		rec_layer_pop(ls, c)
		restore(c)
		if made {
			layer_image_release(ls, img)
		}
	}
	layer_release(ls, content)
}

// Records filter draw range `dr` into the open filter target (`win`, placed at
// `win.x, win.y` under `xform`) in the filter's user space.
@(private)
scene_record_filter_draw :: proc(r: ^Scene_Renderer, c: ^Canvas, ls: ^Layer_Stack, s: ^Scene, dr: Range, xform: Transform2D, win: Layer_Window) {
	base, cells, alpha, op, white, alpha_pass, shape_pass := r.base, r.cells, r.alpha, r.op, r.white, r.alpha_pass, r.shape_pass
	outer_win := ls.window
	mode := scene_mode_begin(r)
	r.base = transform_multiply(xform, transform_translation(-f32(win.x), -f32(win.y)))
	r.cells += 1
	r.alpha = 1
	r.op = .Source_Over
	r.white = false
	r.alpha_pass = false
	r.shape_pass = false
	save(c)
	reset_transform(c)
	reset_scissor(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	scene_record_range(r, c, ls, s, dr)
	restore(c)
	scene_mode_end(r, mode)
	ls.window = outer_win
	r.base, r.cells, r.alpha, r.op, r.white, r.alpha_pass, r.shape_pass = base, cells, alpha, op, white, alpha_pass, shape_pass
}

@(private = "file")
bounds_grow_f :: proc "contextless" (b: Bounds, d: f32) -> Bounds {
	return {b.minx - d, b.miny - d, b.maxx + d, b.maxy + d}
}

// The union of a run's glyphs in device space, each through its own
// non-zero winding, as one path (ocurves' booleans).
@(private = "file")
scene_run_union :: proc(r: ^Scene_Renderer, s: ^Scene, id: Run_Id, out: ^Path) {
	run := s.runs[id - 1]
	rt := scene_xf(r, s, run.transform)
	n := int(run.glyphs.count)
	for len(r.paths) < n {
		p: Path
		path_init(&p)
		append(&r.paths, p)
	}
	path_reset(out)
	if n == 0 {
		// The union of nothing: the clip lets nothing through.
		return
	}
	clear(&r.operands)
	for gl, i in s.glyphs[run.glyphs.start:][:n] {
		scene_path_into(s, gl.path, &r.paths[i], transform_multiply(s.transforms[gl.transform - 1], rt))
		append(&r.operands, Bool_Operand{&r.paths[i], .Non_Zero})
	}
	if n == 1 {
		path_append(out, &r.paths[0])
		return
	}
	if path_boolean_many(out, r.operands[:], .Union, &r.booleans) != nil {
		// Too hard for the booleans: the glyphs as they are, which differs
		// only where outlines of opposite winding overlap.
		path_reset(out)
		for i in 0 ..< n {
			path_append(out, &r.paths[i])
		}
	}
}
