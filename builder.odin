package ovg

import "base:runtime"
import "core:sync"

// The canvas builds a Scene (docs/scene.md, "Canvas as a builder"): its
// drawing, layer and frame calls append to the frame's Scene, which the
// frame's end (renderer_flush, canvas_take) checks and records onto the
// canvas's Recorder (scene_record). The state calls (save, restore,
// transforms, scissor, alpha, operation) are the Recorder's, on its state
// stack, which the builder reads at each draw and the frame's end sets
// aside while it records.
//
// Masks' draws go to ranges of their own, put before `main` at the frame's
// end.
// Image work (a bracket into an image, a program, an image filter, an
// external call) begun while a layer or clip is open moves to just before
// the outermost one open in its bracket, in the order it began. Clips are
// synced at each draw: the scissor and the clips by path of the draw's
// layer (or mask, or bracket) are pushed, and those no longer wanted
// popped, so clips held across a frame's end hold in the next Scene.

@(private)
Builder :: struct {
	allocator:  runtime.Allocator,
	scene:      Scene,
	render:     Scene_Renderer,
	layers:     Layer_Stack,
	// Draw sequences: 0 is main, then masks' and hoisted image work's.
	segs:       [dynamic][dynamic]Scene_Draw,
	nsegs:      int,
	cur:        int,
	// Masks and filter draws in the order they ended, with their segments.
	ended:      [dynamic]Builder_Ended,
	hoists:     [dynamic]Builder_Hoist,
	// Open layers, masks and brackets, innermost last; contexts[0] is the
	// frame's clip context, contexts[i + 1] that of opens[i].
	opens:      [dynamic]Builder_Open,
	contexts:   [dynamic]Builder_Context,
	ncontexts:  int,
	// Clips by path, live while the state they were set in is.
	clips:      [dynamic]Builder_Clip,
	clip_paths: [dynamic]Path,
	wanted:     [dynamic]Builder_Open_Clip,
	// Rows made this frame.
	// Keyed by the id as a number: it is a value, and the map keeps none
	// of what a caller's paint or filter points at.
	image_rows: map[u64]Scene_Image_Id,
	// The stand-in ids of the frame images made this frame (b_frame_image),
	// kept until the frame has rendered (b_release_virtuals).
	virtuals:   [dynamic]Image_Id,
	nearness:   f32,
	motion_row: Motion_Id,
	// Per font drawn this frame (the first `nfonts`): its glyphs' path rows.
	fonts:      [dynamic]Builder_Font,
	nfonts:     int,
	glyph_path: Path,
	scratch:    Path,
	saved:      [dynamic]State,
	problem:    Scene_Problem,
	// The nearness the frame's last record ended at (1 at its start): the
	// next record goes on from it, whatever building did to the
	// Recorder's meanwhile.
	recorded_nearness: f32,
}

// A font's glyphs this frame: each glyph's path row (0 not yet asked,
// NO_GLYPH_PATH without an outline), indexed by glyph, and the glyphs set,
// to clear when the frame ends. The rows keep their room across frames.
// The font is named by its address, only compared: the builder keeps no
// reference to it.
@(private)
Builder_Font :: struct {
	font:  uintptr,
	paths: [dynamic]Path_Id,
	set:   [dynamic]u32,
}

@(private)
NO_GLYPH_PATH :: max(Path_Id)

@(private)
Builder_Hoist :: struct {
	seg, at, child: int,
}

@(private)
Builder_Ended :: struct {
	kind: enum u8 {Mask, Filter_Draw},
	id:   int,
	seg:  int,
}

@(private)
Builder_Open_Kind :: enum u8 {
	Layer,
	Mask,
	Filter_Draw,
	Bracket,
	Render_Target,
}

@(private)
Builder_Open :: struct {
	kind:        Builder_Open_Kind,
	// The segment its draws go to, and its push's index there.
	seg:         int,
	at:          int,
	// A bracket's image and format; the segment drawing resumes in after
	// a mask, filter draw, or hoisted bracket ends.
	image:       Scene_Image_Id,
	format:      Pixel_Format,
	size:        [2]u32,
	back:        int,
	// A layer's mask reading: alpha, inverted, its luminance weights, or
	// its filter row (`Filter_Draw` holds an index into `Scene.filter_draws`).
	mask_alpha:     bool,
	mask_invert:    bool,
	mask_luminance: Mask_Luminance,
	mask:           Mask_Id,
	filter:         Filter_Id,
	filter_count:   u16,
	filter_draw:    int,
	cull_reach:     Vec2,
	cull_unbounded: bool,
}

@(private)
Builder_Context :: struct {
	seg:  int,
	open: [dynamic]Builder_Open_Clip,
}

// A clip pushed in a context: the scissor it was, or clip `clip` of
// Builder.clips; and its push's index in the context's segment.
@(private)
Builder_Open_Clip :: struct {
	scissor: Scissor,
	// The scissor rounded out to the whole pixels it touches: what a
	// layer's composite is cut to (its drawing takes the scissor itself).
	whole:   bool,
	clip:    int,
	at:      int,
}

@(private)
Builder_Clip :: struct {
	path:    int,
	rule:    Fill_Rule,
	depth:   int,
	serial:  u32,
	scope:   int,
	row:     Path_Id,
}

@(private)
builder_init :: proc(b: ^Builder, allocator := context.allocator) {
	b.allocator = allocator
	b.recorded_nearness = 1
	scene_init(&b.scene, allocator)
	scene_renderer_init(&b.render, allocator)
	b.segs = make([dynamic][dynamic]Scene_Draw, allocator)
	b.ended = make([dynamic]Builder_Ended, allocator)
	b.hoists = make([dynamic]Builder_Hoist, allocator)
	b.opens = make([dynamic]Builder_Open, allocator)
	b.contexts = make([dynamic]Builder_Context, allocator)
	b.clips = make([dynamic]Builder_Clip, allocator)
	b.clip_paths = make([dynamic]Path, allocator)
	b.wanted = make([dynamic]Builder_Open_Clip, allocator)
	b.image_rows = make(map[u64]Scene_Image_Id, allocator)
	b.virtuals = make([dynamic]Image_Id, allocator)
	b.fonts = make([dynamic]Builder_Font, allocator)
	b.saved = make([dynamic]State, allocator)
	append(&b.segs, make([dynamic]Scene_Draw, allocator))
	b.nsegs = 1
	append(&b.contexts, Builder_Context{open = make([dynamic]Builder_Open_Clip, allocator)})
	b.ncontexts = 1
	path_init(&b.scratch, allocator)
	path_init(&b.glyph_path, allocator)
}

@(private)
builder_destroy :: proc(b: ^Builder, c: ^Canvas) {
	scene_renderer_destroy(&b.render, c)
	layer_stack_destroy(&b.layers, c)
	scene_destroy(&b.scene)
	for &s in b.segs {
		delete(s)
	}
	delete(b.segs)
	delete(b.ended)
	delete(b.hoists)
	delete(b.opens)
	for &x in b.contexts {
		delete(x.open)
	}
	delete(b.contexts)
	delete(b.clips)
	delete(b.wanted)
	for &p in b.clip_paths {
		path_destroy(&p)
	}
	delete(b.clip_paths)
	delete(b.image_rows)
	for id in b.virtuals {
		image_table_remove(&c.images, id)
	}
	delete(b.virtuals)
	for &f in b.fonts {
		delete(f.paths)
		delete(f.set)
	}
	delete(b.fonts)
	path_destroy(&b.scratch)
	path_destroy(&b.glyph_path)
	delete(b.saved)
}

// The problem the last frame's Scene had (nothing was drawn then), or
// none.
canvas_scene_problem :: proc(c: ^Canvas) -> Scene_Problem {
	return c.build.problem
}

// ---- rows ----------------------------------------------------------------------------

// Segment `i`'s draws: main's are the Scene's table itself.
@(private = "file")
b_seg :: #force_inline proc(b: ^Builder, i: int) -> ^[dynamic]Scene_Draw {
	return &b.scene.draws if i == 0 else &b.segs[i]
}

@(private)
b_draw :: proc(c: ^Canvas, d: Scene_Draw) -> int {
	seg := b_seg(&c.build, c.build.cur)
	append(seg, d)
	return len(seg) - 1
}

// `t` as a transform row: the last one again when it is the same (it was
// just written, so the compare reads what is in cache).
@(private)
b_transform :: proc(c: ^Canvas, t: Transform2D) -> Transform_Id {
	rows := &c.build.scene.transforms
	if n := len(rows); n > 0 && rows[n - 1] == t {
		return Transform_Id(n)
	}
	append(rows, t)
	return Transform_Id(len(rows))
}

// `p` (drawing units) as a Scene path.
@(private = "file")
b_path :: proc(c: ^Canvas, p: ^Path) -> Path_Id {
	s := &c.build.scene
	v0, p0 := len(s.verbs), len(s.points)
	box := EMPTY_BOUNDS
	add :: proc(s: ^Scene, box: ^Bounds, q: Vec2) {
		append(&s.points, q)
		box^ = {min(box.minx, q.x), min(box.miny, q.y), max(box.maxx, q.x), max(box.maxy, q.y)}
	}
	for ct, k in p.contours {
		append(&s.verbs, Path_Verb.Move)
		add(s, &box, p.pts[ct.start])
		at := int(ct.start) + 1
		for kind in p.kinds[ct.seg:][:ct.segs] {
			if kind == .Line {
				append(&s.verbs, Path_Verb.Line)
				add(s, &box, p.pts[at])
				at += 1
			} else {
				append(&s.verbs, Path_Verb.Cubic)
				for i in 0 ..< 3 {
					add(s, &box, p.pts[at + i])
				}
				at += 3
			}
		}
		if ct.closed {
			append(&s.verbs, Path_Verb.Close)
		}
		_ = k
	}
	append(&s.paths, Scene_Path{verbs = {u32(v0), u32(len(s.verbs) - v0)}, points = {u32(p0), u32(len(s.points) - p0)}, bounds = box})
	return Path_Id(len(s.paths))
}

// The Scene image row of image `id` (a store image, or one the canvas made
// this frame).
@(private = "file")
b_image :: proc(c: ^Canvas, id: Image_Id) -> Scene_Image_Id {
	b := &c.build
	key := transmute(u64)id
	if row, ok := b.image_rows[key]; ok {
		return row
	}
	row := scene_add_image(&b.scene, transmute(Image_Id)key)
	b.image_rows[key] = row
	return row
}

// How an image's flags read it, as its paints say.
@(private = "file")
b_reading :: proc(c: ^Canvas, id: Image_Id) -> (sampling: Image_Sampling, repeat: Image_Repeat) {
	info, _ := image_info(c, id)
	sampling = .Nearest if .Nearest in info.flags else .Area if .Generate_Mipmaps in info.flags else .Linear
	if .Repeat_X in info.flags {
		repeat += {.X}
	}
	if .Repeat_Y in info.flags {
		repeat += {.Y}
	}
	return
}

@(private = "file")
b_stops :: proc(c: ^Canvas, colors: Gradient_Colors) -> Range {
	s := &c.build.scene
	at := u32(len(s.stops))
	switch g in colors {
	case Two_Stop_Gradient:
		append(&s.stops, Gradient_Stop{0, g.start_color}, Gradient_Stop{1, g.end_color})
	case Multi_Stop_Gradient:
		for st in g.stops {
			col := st.color
			col.a *= g.tint
			append(&s.stops, Gradient_Stop{st.offset, col})
		}
	}
	return {at, u32(len(s.stops)) - at}
}

@(private = "file")
b_premul :: proc "contextless" (col: Color) -> [4]f32 {
	return {col.r * col.a, col.g * col.a, col.b * col.a, col.a}
}

// `paint` as a Scene paint, its space under the current transform.
@(private)
b_paint :: proc(c: ^Canvas, paint: Paint) -> Paint_Id {
	s := &c.build.scene
	user := paint.transform if paint.transform != {} else TRANSFORM_IDENTITY
	dev := transform_multiply(user, state(c).transform)
	p: Scene_Paint
	switch f in paint.flavor {
	case Paint_Color:
		p = Scene_Solid{b_premul(f)}
	// Points are copied by component: the compiler takes a whole copy out
	// of a paint (which holds the caller's stops) as keeping a reference.
	case Paint_Linear_Gradient:
		p = Scene_Linear{transform = b_transform(c, dev), start = {f.start.x, f.start.y}, end = {f.end.x, f.end.y}, stops = b_stops(c, f.colors), spread = paint.spread, clip = paint.gradient_clip}
	case Paint_Radial_Gradient:
		p = Scene_Radial{transform = b_transform(c, dev), focal = f.center + f.focal, focal_r = f.in_radius, center = {f.center.x, f.center.y}, radius = f.out_radius, stops = b_stops(c, f.colors), spread = paint.spread, clip = paint.gradient_clip}
	case Paint_Conic_Gradient:
		p = Scene_Conic{transform = b_transform(c, dev), center = {f.center.x, f.center.y}, stops = b_stops(c, f.colors)}
	case Paint_Image:
		img := f.id
		// The image's pixels onto its rectangle: a 1:1 draw is a translation.
		info, _ := image_info(c, img)
		sx := f.width / f32(info.width) if info.width > 0 else f.width
		sy := f.height / f32(info.height) if info.height > 0 else f.height
		unit := transform_multiply(transform_multiply(transform_scaling(sx, sy), transform_rotation(f.angle)), transform_translation(f.x, f.y))
		sampling, repeat := b_reading(c, img)
		p = Scene_Image_Paint{image = b_image(c, img), transform = b_transform(c, transform_multiply(unit, dev)), sampling = sampling, repeat = repeat, tint = b_premul(f.tint)}
	case:
		p = Scene_Solid{}
	}
	return scene_add_paint(s, p)
}

// The paint row of `paint` for a draw now, `slot`'s while the state it was
// made under holds.
@(private = "file")
b_slot_paint :: proc(c: ^Canvas, paint: Paint, slot: ^Paint_Slot) -> Paint_Id {
	if slot != nil && slot.canvas == c && slot.gen == c.paint_gen && slot.row != 0 {
		return Paint_Id(slot.row)
	}
	id := b_paint(c, paint)
	if slot != nil {
		slot^ = {canvas = c, gen = c.paint_gen, row = u32(id)}
	}
	return id
}

// A draw's look under the current state: its global alpha, operation and
// motion.
@(private)
b_look :: proc(c: ^Canvas, paint: Paint_Id) -> Scene_Look {
	st := state(c)
	return {paint = paint, opacity = st.alpha, blend = {op = st.operation}, motion = b_motion(c)}
}

// The current motion's row: a set_motion call (or a restore back to an
// older one) starts a surface; the frame's first is still, and a mask's
// draws don't move.
@(private = "file")
b_motion :: proc(c: ^Canvas) -> Motion_Id {
	b := &c.build
	st := state(c)
	if st.motion.nearness <= 1 {
		return 0
	}
	for o in b.opens {
		if o.kind == .Mask || o.kind == .Filter_Draw {
			return 0
		}
	}
	if b.motion_row == 0 || b.nearness != st.motion.nearness {
		b.nearness = st.motion.nearness
		b.motion_row = scene_add_motion(&b.scene, st.opened)
	}
	return b.motion_row
}

@(private = "file")
b_edge :: proc "contextless" (paint: Paint) -> Scene_Edge {
	if !paint.anti_alias {
		return {kind = .Aliased}
	}
	if paint.feather > 0 {
		return {kind = .Smooth, feather = paint.feather}
	}
	return {}
}

// Whether what lies within `box` (device pixels) grown by `reach` misses
// the target drawn into now: as the canvas did, a draw off it adds nothing.
@(private = "file")
b_outside :: proc(c: ^Canvas, box: Bounds, reach: f32) -> bool {
	w, h := f32(c.width), f32(c.height)
	extra := Vec2{reach, reach}
	b := &c.build
	for i := len(b.opens) - 1; i >= 0; i -= 1 {
		o := b.opens[i]
		if o.kind == .Filter_Draw {
			return false
		}
		if o.kind == .Bracket || o.kind == .Render_Target {
			w, h = f32(o.size[0]), f32(o.size[1])
			break
		}
		if o.kind == .Layer {
			if o.cull_unbounded {
				return false
			}
			extra += o.cull_reach
		}
	}
	return box.maxx + extra.x < 0 || box.minx - extra.x > w || box.maxy + extra.y < 0 || box.miny - extra.y > h
}

// ---- clips ---------------------------------------------------------------------------

@(private = "file")
b_context :: proc(c: ^Canvas) -> ^Builder_Context {
	return &c.build.contexts[c.build.ncontexts - 1]
}

@(private = "file")
b_context_push :: proc(c: ^Canvas, seg: int) {
	b := &c.build
	if b.ncontexts == len(b.contexts) {
		append(&b.contexts, Builder_Context{open = make([dynamic]Builder_Open_Clip, b.allocator)})
	}
	x := &b.contexts[b.ncontexts]
	x.seg = seg
	clear(&x.open)
	b.ncontexts += 1
}

// Pops the innermost context's clips (into its segment) and the context.
@(private = "file")
b_context_close :: proc(c: ^Canvas, keep := false) {
	b := &c.build
	x := b_context(c)
	for _ in x.open {
		append(b_seg(b, x.seg), Clip_Pop{})
	}
	clear(&x.open)
	if !keep {
		b.ncontexts -= 1
	}
}

@(private = "file")
b_clip_alive :: proc(c: ^Canvas, cl: Builder_Clip) -> bool {
	return cl.depth < len(c.states) && c.states[cl.depth].serial == cl.serial
}

// The clip shape of clip `k`: its path, made a row of this frame's Scene.
@(private = "file")
b_clip_shape :: proc(c: ^Canvas, k: int) -> Clip_Shape {
	cl := &c.build.clips[k]
	if cl.row == 0 {
		cl.row = b_path(c, &c.build.clip_paths[cl.path])
	}
	return Clip_Path{cl.row, b_transform(c, TRANSFORM_IDENTITY), cl.rule}
}

// The scissor as a clip: a rectangle on whole pixels, else its outline;
// `whole`, the whole pixels it touches.
@(private = "file")
b_scissor_shape :: proc(c: ^Canvas, sc: Scissor, whole: bool) -> Clip_Shape {
	if whole {
		if r, ok := scissor_pixels(sc).?; ok {
			return Clip_Rect{i32(r.x), i32(r.y), i32(r.x + r.w), i32(r.y + r.h)}
		}
	}
	if r, ok := scissor_as_rect(sc, 0, 0); ok {
		x0, y0, x1, y1 := r.x, r.y, r.x + r.w, r.y + r.h
		whole :: proc "contextless" (v: f32) -> bool {return v == f32(i32(v))}
		if whole(x0) && whole(y0) && whole(x1) && whole(y1) {
			return Clip_Rect{i32(x0), i32(y0), i32(x1), i32(y1)}
		}
	}
	p := &c.build.scratch
	path_reset(p)
	m := sc.transform
	ex, ey := sc.extent[0], sc.extent[1]
	corners := [4]Vec2{{-ex, -ey}, {ex, -ey}, {ex, ey}, {-ex, ey}}
	for q, i in corners {
		d := transform_point(m, q.x, q.y)
		if i == 0 {
			path_move_to(p, d.x, d.y)
		} else {
			path_line_to(p, d.x, d.y)
		}
	}
	path_close(p)
	return Clip_Path{b_path(c, p), b_transform(c, TRANSFORM_IDENTITY), .Non_Zero}
}

// Makes the open clips of the current context those a draw now takes:
// the scissor, then its clips by path, in the order they were set.
@(private)
b_sync :: proc(c: ^Canvas, layer := false) {
	b := &c.build
	x := b_context(c)
	scope := b.ncontexts - 1
	wanted := &b.wanted
	clear(wanted)
	if sc := state(c).scissor; sc.has_extent {
		append(wanted, Builder_Open_Clip{scissor = sc, whole = layer, clip = -1})
	}
	for cl, k in b.clips {
		if cl.scope == scope && b_clip_alive(c, cl) {
			append(wanted, Builder_Open_Clip{clip = k})
		}
	}
	same :: proc "contextless" (a, b: Builder_Open_Clip) -> bool {
		return a.clip == b.clip && a.scissor == b.scissor && a.whole == b.whole
	}
	prefix := 0
	for prefix < len(x.open) && prefix < len(wanted) && same(x.open[prefix], wanted[prefix]) {
		prefix += 1
	}
	if prefix == len(x.open) && prefix == len(wanted) {
		return
	}
	// Pop past the common prefix, then push the rest.
	for len(x.open) > prefix {
		pop(&x.open)
		append(b_seg(b, x.seg), Clip_Pop{})
	}
	for w in wanted[prefix:] {
		shape := b_scissor_shape(c, w.scissor, w.whole) if w.clip < 0 else b_clip_shape(c, w.clip)
		append(b_seg(b, x.seg), Clip_Push{shape})
		o := w
		o.at = len(b_seg(b, x.seg)) - 1
		append(&x.open, o)
	}
}

// ---- image work, brackets ------------------------------------------------------------

@(private = "file")
b_seg_new :: proc(c: ^Canvas) -> int {
	b := &c.build
	if b.nsegs == len(b.segs) {
		append(&b.segs, make([dynamic]Scene_Draw, b.allocator))
	}
	clear(&b.segs[b.nsegs])
	b.nsegs += 1
	return b.nsegs - 1
}

// Where image work begun now goes: -1 inline, else the index in segment
// `seg` of the outermost layer or clip push open in the current bracket.
@(private = "file")
b_hoist_point :: proc(c: ^Canvas) -> (seg, at: int) {
	b := &c.build
	first := 0
	for i := len(b.opens) - 1; i >= 0; i -= 1 {
		if b.opens[i].kind == .Bracket || b.opens[i].kind == .Render_Target {
			first = i + 1
			break
		}
	}
	at = -1
	seg = b.contexts[first].seg
	for o in b.opens[first:] {
		if o.kind == .Mask || o.kind == .Filter_Draw {
			// A mask's or filter draw's draws are rendered outside main: what
			// is begun in them stays there (and the check refuses it).
			return seg, -1
		}
		if at < 0 || o.at < at {
			at = o.at
		}
	}
	for x in b.contexts[first:b.ncontexts] {
		for o in x.open {
			if at < 0 || o.at < at {
				at = o.at
			}
		}
	}
	return seg, at
}

@(private = "file")
b_bracket_begin :: proc(c: ^Canvas, image: Scene_Image_Id, kind: Builder_Open_Kind, format: Pixel_Format, size: [2]u32) {
	b := &c.build
	seg, at := b_hoist_point(c)
	o := Builder_Open{kind = kind, image = image, format = format, size = size, back = b.cur}
	if at >= 0 {
		child := b_seg_new(c)
		append(&b.hoists, Builder_Hoist{seg, at, child})
		b.cur = child
	}
	o.seg = b.cur
	o.at = b_draw(c, Target_Push{image})
	append(&b.opens, o)
	b_context_push(c, b.cur)
}

@(private = "file")
b_bracket_end :: proc(c: ^Canvas, kind: Builder_Open_Kind) {
	b := &c.build
	if len(b.opens) == 0 || b.opens[len(b.opens) - 1].kind != kind {
		return
	}
	b_context_close(c)
	o := pop(&b.opens)
	append(b_seg(b, o.seg), Target_Pop{})
	b.cur = o.back
}

// A program, an image filter or an external call: where a layer or clip
// is open, moved just before the outermost; inside a bracket with nothing
// open, between two halves of it (the image keeps what it holds, and the
// work reads what was drawn into it).
@(private = "file")
b_image_work :: proc(c: ^Canvas, d: Scene_Draw) {
	b := &c.build
	seg, at := b_hoist_point(c)
	if at >= 0 {
		child := b_seg_new(c)
		append(&b.hoists, Builder_Hoist{seg, at, child})
		append(&b.segs[child], d)
		return
	}
	if n := len(b.opens); n > 0 && (b.opens[n - 1].kind == .Bracket || b.opens[n - 1].kind == .Render_Target) {
		o := &b.opens[n - 1]
		b_context_close(c, keep = true)
		append(b_seg(b, o.seg), Target_Pop{}, d, Target_Push{o.image})
		return
	}
	b_draw(c, d)
}

// ---- drawing -------------------------------------------------------------------------

set_motion :: proc "contextless" (c: ^Canvas, opened: Transform2D) {
	rec_set_motion(c, opened)
	state(c).opened = opened
}

// Directs drawing to `target` (`nil` = the screen) until it is directed
// elsewhere: the draws go into the image (over what it holds), its top-left
// pixel at the origin. `origin` must be the origin.
set_render_target :: proc(c: ^Canvas, target: Render_Target, origin := [2]i32{}) {
	assert(origin == {}, "set_render_target draws at the image's own origin")
	b_bracket_end(c, .Render_Target)
	if id, ok := target.(Image_Id); ok && image_id_valid(id) {
		info, _ := image_info(c, id)
		b_bracket_begin(c, b_image(c, id), .Render_Target, info.format, {info.width, info.height})
	}
}

// Sets `width x height` pixels at (x, y) of the current target to `color`,
// ignoring the transform, clips and operation but cut by an axis-aligned
// scissor (to the whole pixels it touches).
clear_rect :: proc(c: ^Canvas, x, y, width, height: u32, color: Color) {
	r := [4]i32{i32(x), i32(y), i32(x + width), i32(y + height)}
	if sc := state(c).scissor; sc.has_extent {
		if sr, ok := scissor_as_rect(sc, 0, 0); ok {
			r = {max(r[0], i32(floor_f32(sr.x))), max(r[1], i32(floor_f32(sr.y))), min(r[2], i32(ceil_f32(sr.x + sr.w))), min(r[3], i32(ceil_f32(sr.y + sr.h)))}
		}
	}
	if r[2] <= r[0] || r[3] <= r[1] {
		return
	}
	b_draw(c, Scene_Clear{r, b_premul(color)})
}

fill_path :: proc(c: ^Canvas, p: ^Path, paint: Paint) {
	if path_is_empty(p) || b_outside(c, path_bounds(c, p), paint.feather * 3 + 1) {
		return
	}
	b_sync(c)
	b_draw(c, Scene_Fill{path = b_path(c, p), transform = b_transform(c, state(c).transform), rule = paint.fill_rule, edge = b_edge(paint), look = b_look(c, b_paint(c, paint))})
}

fill_shape :: proc(c: ^Canvas, s: ^Shape, paint: Paint, local := TRANSFORM_IDENTITY, slot: ^Paint_Slot = nil) {
	t := transform_multiply(local, state(c).transform)
	if b_outside(c, device_bounds(s.bounds, transform_multiply(shape_local(s), t), 1), paint.feather * 3) {
		return
	}
	b_sync(c)
	id := b_slot_paint(c, paint, slot)
	b_draw(c, Scene_Fill{path = scene_add_shape(&c.build.scene, s), transform = b_transform(c, transform_multiply(local, state(c).transform)), rule = paint.fill_rule, edge = b_edge(paint), look = b_look(c, id)})
}

fill_shapes :: proc(c: ^Canvas, s: ^Shape, paint: Paint, locals: []Transform2D, slot: ^Paint_Slot = nil) {
	local_slot: Paint_Slot
	slot := slot if slot != nil else &local_slot
	for l in locals {
		fill_shape(c, s, paint, l, slot)
	}
}

hairline_shape :: proc(c: ^Canvas, s: ^Shape, paint: Paint, width: f32, local := TRANSFORM_IDENTITY, slot: ^Paint_Slot = nil) {
	if !(width > 0) {
		return
	}
	t := transform_multiply(local, state(c).transform)
	if b_outside(c, device_bounds(s.bounds, transform_multiply(shape_local(s), t), 1), width) {
		return
	}
	b_sync(c)
	id := b_slot_paint(c, paint, slot)
	style := scene_add_stroke(&c.build.scene, {width = width, hairline = true})
	b_draw(c, Scene_Stroke{path = scene_add_shape(&c.build.scene, s), transform = b_transform(c, transform_multiply(local, state(c).transform)), style = style, look = b_look(c, id)})
}

hairline_shapes :: proc(c: ^Canvas, s: ^Shape, paint: Paint, width: f32, locals: []Transform2D, slot: ^Paint_Slot = nil) {
	local_slot: Paint_Slot
	slot := slot if slot != nil else &local_slot
	for l in locals {
		hairline_shape(c, s, paint, width, l, slot)
	}
}

draw_markers :: proc(c: ^Canvas, kind: Marker_Kind, radius, outline: f32, fill, stroke: Maybe(Paint), points: []Vec2) {
	if len(points) == 0 || kind == .None || fill == nil && stroke == nil {
		return
	}
	b_sync(c)
	s := &c.build.scene
	at := u32(len(s.points))
	append(&s.points, ..points)
	fill_id, stroke_id: Paint_Id
	if f, ok := fill.?; ok {
		fill_id = b_paint(c, f)
	}
	if st, ok := stroke.?; ok {
		stroke_id = b_paint(c, st)
	}
	b_draw(c, Scene_Markers{kind = kind, radius = radius, outline = outline, points = {at, u32(len(points))}, transform = b_transform(c, state(c).transform), stroke = stroke_id, look = b_look(c, fill_id)})
}

fill_markers :: proc(c: ^Canvas, kind: Marker_Kind, radius, outline: f32, paint: Paint, points: []Vec2) {
	if outline > 0 {
		draw_markers(c, kind, radius, outline, nil, paint, points)
	} else {
		draw_markers(c, kind, radius, 0, paint, nil, points)
	}
}

stroke_path :: proc(c: ^Canvas, p: ^Path, paint: Paint) {
	if path_is_empty(p) {
		return
	}
	b_sync(c)
	s := &c.build.scene
	st := paint.stroke
	at := u32(len(s.dashes))
	append(&s.dashes, ..st.dash)
	style := scene_add_stroke(s, {width = st.line_width, cap_start = st.line_cap_start, cap_end = st.line_cap_end, join = st.line_join, miter_limit = st.miter_limit, dashes = {at, u32(len(st.dash))}, dash_phase = st.dash_offset, path_length = st.path_length})
	b_draw(c, Scene_Stroke{path = b_path(c, p), transform = b_transform(c, state(c).transform), style = style, look = b_look(c, b_paint(c, paint))})
}

filter_image :: proc(c: ^Canvas, target: Image_Id, filter: Image_Filter, source: Image_Id) {
	b_image_work(c, Scene_Image_Filter{b_image(c, target), b_image(c, source), scene_add_image_filter(&c.build.scene, filter)})
}

run_program :: proc(c: ^Canvas, id: Program_Id, target: Image_Id, uniforms: []u8, channels: []Image_Id = nil, flags: Program_Flags = {}) -> Error {
	if program_record(c, id) == nil {
		return .General
	}
	info, ok := image_table_info(&c.images, target)
	if !ok {
		return .Image_Id_Not_Found
	}
	if info.format != .RGBA8 && info.format != .RGBA16F {
		return .Unsupported_Format
	}
	d := Scene_Program{program = id, target = b_image(c, target), uniforms = scene_add_bytes(&c.build.scene, uniforms), flags = flags}
	for ch, i in channels[:min(len(channels), PROGRAM_MAX_CHANNELS)] {
		if ch == target {
			return .Unsupported_Operation
		}
		if image_id_valid(ch) {
			d.channels[i] = b_image(c, ch)
		}
	}
	b_image_work(c, d)
	return nil
}

run_external :: proc(c: ^Canvas, fn: External_Proc, user: rawptr) {
	if fn != nil {
		b_image_work(c, Scene_External{fn, user})
	}
}

clip_path :: proc(c: ^Canvas, p: ^Path, rule := Fill_Rule.Non_Zero) {
	b := &c.build
	k := len(b.clips)
	if k == len(b.clip_paths) {
		append(&b.clip_paths, Path{})
		path_init(&b.clip_paths[k], b.allocator)
	}
	path_reset(&b.clip_paths[k])
	path_append(&b.clip_paths[k], p, state(c).transform)
	append(&b.clips, Builder_Clip{path = k, rule = rule, depth = len(c.states) - 1, serial = state(c).serial, scope = b.ncontexts - 1})
}

// ---- text ----------------------------------------------------------------------------

// Glyph `g` of `f` as a path row of this frame's, one per glyph however
// often it is drawn: the font's kept shape, or for a font that keeps none
// its outline in glyph units (y down). 0 when it has no outline.
@(private)
b_glyph_path :: proc(c: ^Canvas, f: ^Font, g: Glyph_Index) -> Path_Id {
	b := &c.build
	t: ^Builder_Font
	for &x in b.fonts[:b.nfonts] {
		if x.font == uintptr(f) {
			t = &x
			break
		}
	}
	if t == nil {
		if b.nfonts == len(b.fonts) {
			append(&b.fonts, Builder_Font{paths = make([dynamic]Path_Id, b.allocator), set = make([dynamic]u32, b.allocator)})
		}
		t = &b.fonts[b.nfonts]
		b.nfonts += 1
		t.font = uintptr(f)
		if n := int(f.face.glyph_count); len(t.paths) < n {
			resize(&t.paths, n)
		}
	}
	if int(g) >= len(t.paths) {
		return 0
	}
	if id := t.paths[g]; id != 0 {
		return 0 if id == NO_GLYPH_PATH else id
	}
	id := NO_GLYPH_PATH
	if f.frame_shapes {
		p := &b.glyph_path
		path_reset(p)
		if font_glyph_path(f, g, 0, 0, 1, p) && !path_is_empty(p) {
			id = b_path(c, p)
		}
	} else if sh := kept_glyph_shape(f, g); sh != nil {
		id = scene_add_shape(&c.build.scene, sh)
	}
	t.paths[g] = id
	append(&t.set, u32(g))
	return 0 if id == NO_GLYPH_PATH else id
}

// The glyphs added to the Scene since `start`, as one run under the
// current transform drawn with `look`; nothing when there are none.
@(private)
b_glyph_run :: proc(c: ^Canvas, start: int, look: Scene_Look) {
	s := &c.build.scene
	if len(s.glyphs) <= start {
		return
	}
	append(&s.runs, Scene_Run{{u32(start), u32(len(s.glyphs) - start)}, b_transform(c, state(c).transform)})
	b_draw(c, Scene_Glyphs{run = Run_Id(len(s.runs)), look = look})
}

// Fills the glyph outlines: exact under any transform and any paint.
// `scale` converts font units to pixels. The glyphs are one run (a
// translucent run paints once where glyphs overlap), each glyph the
// font's shape (font_glyph_shape), or for a font that keeps no shapes (a
// layout's instance) its outline, once for the call. A feathered or
// aliased paint fills the outlines as one path instead (`scratch`, reset
// here). Colour glyphs (COLR) draw their own colours, `paint` standing for
// the text colour.
fill_glyph_outlines :: proc(c: ^Canvas, f: ^Font, glyphs: []Positioned_Glyph, scale: f32, paint: Paint, scratch: ^Path) {
	nz := paint
	nz.fill_rule = .Non_Zero
	if f.colr != nil {
		sync.mutex_lock(&f.colr.lock)
	}
	defer if f.colr != nil {
		sync.mutex_unlock(&f.colr.lock)
	}
	if paint.feather == 0 && paint.anti_alias {
		b := &c.build
		b_sync(c)
		look := b_look(c, b_paint(c, nz))
		start := len(b.scene.glyphs)
		for g in glyphs {
			if f.colr != nil && colr_glyph(f.colr, g.glyph).colour {
				// In its place: the run so far, then the colour glyph.
				b_glyph_run(c, start, look)
				colr_draw_glyph(c, f, g, scale, paint)
				b_sync(c)
				start = len(b.scene.glyphs)
				continue
			}
			if id := b_glyph_path(c, f, g.glyph); id != 0 {
				append(&b.scene.glyphs, Scene_Glyph{id, scene_add_transform(&b.scene, {scale, 0, 0, scale, g.x, g.y})})
			}
		}
		b_glyph_run(c, start, look)
		return
	}
	path_reset(scratch)
	for g in glyphs {
		if f.colr == nil || !colr_draw_glyph(c, f, g, scale, paint) {
			font_glyph_path(f, g.glyph, g.x, g.y, scale, scratch)
		}
	}
	fill_path(c, scratch, nz)
}

// Draws the glyphs' contours as hairlines `width` pixels wide whatever the
// transform scales or turns (hairline_shape on each glyph's shape), all
// sharing one paint row: text in an editor's outline view, without a
// stroke to build. `scale` converts font units to pixels. A colour glyph
// (COLR) draws its own outline, the one fonts give it for where colour
// isn't drawn (none when it has none).
hairline_glyph_outlines :: proc(c: ^Canvas, f: ^Font, glyphs: []Positioned_Glyph, scale: f32, paint: Paint, width: f32) {
	if !(width > 0) {
		return
	}
	b := &c.build
	b_sync(c)
	look := b_look(c, b_paint(c, paint))
	style := scene_add_stroke(&b.scene, {width = width, hairline = true})
	for g in glyphs {
		if id := b_glyph_path(c, f, g.glyph); id != 0 {
			b_draw(c, Scene_Stroke{path = id, transform = b_transform(c, transform_multiply({scale, 0, 0, scale, g.x, g.y}, state(c).transform)), style = style, look = look})
		}
	}
}

// Strokes the glyph outlines.
stroke_glyph_outlines :: proc(c: ^Canvas, f: ^Font, glyphs: []Positioned_Glyph, scale: f32, paint: Paint, scratch: ^Path) {
	path_reset(scratch)
	for g in glyphs {
		font_glyph_path(f, g.glyph, g.x, g.y, scale, scratch)
	}
	stroke_path(c, scratch, paint)
}

// ---- layers --------------------------------------------------------------------------

// The size in pixels of what the canvas draws into now: the image the
// innermost layer_image_begin, layer_pattern_begin or set_render_target
// opened, else the canvas.
target_size :: proc(c: ^Canvas) -> (w, h: u32) {
	b := &c.build
	#reverse for o in b.opens {
		if o.kind == .Bracket || o.kind == .Render_Target {
			return o.size.x, o.size.y
		}
	}
	return c.width, c.height
}

layer_push :: proc(c: ^Canvas, params: Layer_Params) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b := &c.build
	// The composite is cut to the scissor's whole pixels, as the canvas's
	// layers are; the drawing inside, to the scissor itself.
	b_sync(c, layer = true)
	d := Layer_Push {
		opacity  = params.opacity if params.opacity > 0 else 1,
		blend    = {mode = params.blend},
		isolated = true,
		blur     = params.blur,
	}
	single: [1]Filter
	fls := params.filters
	if len(fls) == 0 && params.filter != nil {
		single[0] = params.filter^
		fls = single[:]
	}
	t := state(c).transform
	if params.blur != 0 || len(fls) > 0 {
		d.transform = b_transform(c, t)
	}
	cull_reach: Vec2
	cull_unbounded := false
	for &f, k in fls {
		images := make([]Scene_Image_Id, len(f.images), context.temp_allocator)
		for id, i in f.images {
			images[i] = b_image(c, id)
		}
		draw_slots := 0
		for &p in f.primitives {
			if p.op == .Draw {
				draw_slots = max(draw_slots, int(p.image) + 1)
			}
			if p.op == .Tile || p.op == .Draw {
				cull_unbounded = true
			}
		}
		draws := make([]Range, draw_slots, context.temp_allocator)
		fid := scene_add_filter(&b.scene, f, images, draws)
		if k == 0 {
			d.filter = fid
		}
		fr, bounded := filter_reach(&f, t)
		cull_reach += fr
		if !bounded {
			cull_unbounded = true
		}
	}
	d.filter_count = u16(len(fls))
	if params.blur > 0 {
		bp := params.blur * transform_average_scale(t)
		cull_reach += blur_reach({bp, bp}, LAYER_MAX_EXACT_SIGMA)
	}
	at := b_draw(c, d)
	append(&b.opens, Builder_Open{
		kind           = .Layer,
		seg            = b.cur,
		at             = at,
		mask_alpha     = params.mask_alpha,
		mask_invert    = params.mask_invert,
		mask_luminance = params.mask_luminance,
		filter         = d.filter,
		filter_count   = d.filter_count,
		cull_reach     = cull_reach,
		cull_unbounded = cull_unbounded,
	})
	b_context_push(c, b.cur)
}

layer_mask_begin :: proc(c: ^Canvas) {
	b := &c.build
	n := len(b.opens)
	if n == 0 || b.opens[n - 1].kind != .Layer {
		return
	}
	layer := &b.opens[n - 1]
	m := Scene_Mask{read = .Alpha if layer.mask_alpha else .Luminance_Pdf if layer.mask_luminance == .Pdf else .Luminance, invert = layer.mask_invert}
	append(&b.scene.masks, m)
	id := Mask_Id(len(b.scene.masks))
	push := &b_seg(b, layer.seg)[layer.at].(Layer_Push)
	push.mask = id
	seg := b_seg_new(c)
	append(&b.opens, Builder_Open{kind = .Mask, seg = seg, back = b.cur, mask = id})
	b.cur = seg
	b_context_push(c, seg)
}

layer_mask_end :: proc(c: ^Canvas) {
	b := &c.build
	n := len(b.opens)
	if n == 0 || b.opens[n - 1].kind != .Mask {
		return
	}
	b_context_close(c)
	o := pop(&b.opens)
	append(&b.ended, Builder_Ended{kind = .Mask, id = int(o.mask), seg = o.seg})
	b.cur = o.back
}

// Begins recording draws for `Filter_Op.Draw` slot `slot` of filter `filter_index`
// on the open filtered layer, in that filter's plain user space, until
// `layer_filter_draw_end`.
layer_filter_draw_begin :: proc(c: ^Canvas, slot: u16, filter_index: u16 = 0) {
	b := &c.build
	n := len(b.opens)
	if n == 0 || b.opens[n - 1].kind != .Layer {
		return
	}
	layer := &b.opens[n - 1]
	if layer.filter == 0 || u32(filter_index) >= u32(max(layer.filter_count, 1)) {
		return
	}
	sf := b.scene.filters[int(layer.filter) - 1 + int(filter_index)]
	if u32(slot) >= sf.draws.count {
		return
	}
	seg := b_seg_new(c)
	append(&b.opens, Builder_Open{kind = .Filter_Draw, seg = seg, back = b.cur, filter_draw = int(sf.draws.start) + int(slot)})
	b.cur = seg
	b_context_push(c, seg)
	save(c)
	reset_transform(c)
	reset_scissor(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
}

// Ends recording the current `Filter_Op.Draw` slot begun by `layer_filter_draw_begin`.
layer_filter_draw_end :: proc(c: ^Canvas) {
	b := &c.build
	n := len(b.opens)
	if n == 0 || b.opens[n - 1].kind != .Filter_Draw {
		return
	}
	restore(c)
	b_context_close(c)
	o := pop(&b.opens)
	append(&b.ended, Builder_Ended{kind = .Filter_Draw, id = o.filter_draw, seg = o.seg})
	b.cur = o.back
}

layer_pop :: proc(c: ^Canvas) {
	b := &c.build
	layer_mask_end(c)
	layer_filter_draw_end(c)
	n := len(b.opens)
	if n == 0 || b.opens[n - 1].kind != .Layer {
		return
	}
	b_context_close(c)
	o := pop(&b.opens)
	append(b_seg(b, o.seg), Layer_Pop{})
}

// A frame image the canvas makes: its id, a stand-in mapped to its row.
@(private = "file")
b_frame_image :: proc(c: ^Canvas, w, h: u32, format: Pixel_Format, flags: Image_Flags) -> (Image_Id, Scene_Image_Id) {
	b := &c.build
	id := image_table_alloc_virtual(&c.images, {flags, w, h, format})
	append(&b.virtuals, id)
	row := scene_add_image(&b.scene, Frame_Image{w, h, .RGBA16F if format == .RGBA16F else .RGBA8_Premul})
	b.image_rows[transmute(u64)id] = row
	return id, row
}

// The format images drawn now take: the bracket's, else RGBA8.
@(private = "file")
b_format :: proc(c: ^Canvas) -> Pixel_Format {
	b := &c.build
	for i := len(b.opens) - 1; i >= 0; i -= 1 {
		if b.opens[i].kind == .Bracket || b.opens[i].kind == .Render_Target {
			return b.opens[i].format
		}
	}
	return .RGBA8
}

layer_image_begin :: proc(c: ^Canvas, w, h: u32, format := Pixel_Format.RGBA8) -> Image_Id {
	assert(format == .RGBA8 || format == .RGBA16F, "an offscreen image is RGBA8 or RGBA16F")
	id, row := b_frame_image(c, w, h, format, {.Premultiplied, .Transient})
	b_bracket_begin(c, row, .Bracket, format, {w, h})
	return id
}

layer_image_end :: proc(c: ^Canvas) {
	b_bracket_end(c, .Bracket)
}

// Cursor for drawing one pattern cell's copies into a planned tile on a
// Canvas (`pattern_begin`, `pattern_next`, `pattern_end`).
Pattern :: struct {
	c:            ^Canvas,
	tile:         Image_Id,
	plan:         Pattern_Tile_Plan,
	cell_to_user: Transform2D,
	cur_t:        Transform2D,
	to_image:     Transform2D,
	step:         Vec2,
	clip:         Rect,
	i, j:         i32,
	started:      bool,
	in_copy:      bool,
}

// Plans a pattern tile for a cell whose transform to current user space is
// `cell_to_user`, lattice period `step`, cell clip rectangle `clip`, and
// painted user-space bounds `reach` (empty for the whole target), then begins
// drawing into the planned tile. Returns `false` when nothing reaches the
// target; otherwise iterate with `pattern_next` and finish with `pattern_end`.
pattern_begin :: proc(c: ^Canvas, cell_to_user: Transform2D, step: Vec2, clip: Rect, reach: Rect = {}) -> (pat: Pattern, ok: bool) {
	abs_step := Vec2{abs(step.x), abs(step.y)}
	if abs_step.x <= 0 || abs_step.y <= 0 || clip.w <= 0 || clip.h <= 0 {
		return {}, false
	}
	cur_t := current_transform(c)
	tw, th := target_size(c)
	dev_reach := [4]f32{0, 0, f32(tw), f32(th)}
	if reach.w > 0 && reach.h > 0 {
		db := device_bounds({reach.x, reach.y, reach.x + reach.w, reach.y + reach.h}, cur_t, 0)
		dev_reach = {max(db.minx, 0), max(db.miny, 0), min(db.maxx, f32(tw)), min(db.maxy, f32(th))}
	}
	if dev_reach[2] <= dev_reach[0] || dev_reach[3] <= dev_reach[1] {
		return {}, false
	}
	t := transform_multiply(cell_to_user, cur_t)
	plan := pattern_tile_plan(t, 1, abs_step, {clip.x, clip.y}, {clip.w, clip.h}, dev_reach, true)
	to_image, _ := pattern_tile_transforms(plan, t, {clip.x, clip.y})
	format := b_format(c)
	flags := pattern_tile_flags(plan)
	if plan.supersampled.x || plan.supersampled.y {
		flags += {.Generate_Mipmaps}
	}
	id, row := b_frame_image(c, plan.size.x, plan.size.y, format, flags)
	b_bracket_begin(c, row, .Bracket, format, plan.size)
	save(c)
	reset_transform(c)
	reset_scissor(c)
	set_global_alpha(c, 1)
	set_composite_operation(c, .Source_Over)
	return Pattern {
			c            = c,
			tile         = id,
			plan         = plan,
			cell_to_user = cell_to_user,
			cur_t        = cur_t,
			to_image     = to_image,
			step         = abs_step,
			clip         = clip,
			i            = plan.first.x,
			j            = plan.first.y,
		},
		true
}

// Advances to the next copy of `pat` that reaches the tile, setting its clip
// and cell-to-tile transform on the canvas; returns `false` once all copies
// are done.
pattern_next :: proc(pat: ^Pattern) -> bool {
	c := pat.c
	if pat.in_copy {
		restore(c)
		pat.in_copy = false
	}
	if !pat.started {
		pat.started = true
	} else {
		pat.i += 1
		if pat.i > pat.plan.last.x {
			pat.i = pat.plan.first.x
			pat.j += 1
		}
	}
	if pat.i > pat.plan.last.x || pat.j > pat.plan.last.y {
		return false
	}
	save(c)
	pat.in_copy = true
	copy_xform, sc := pattern_copy_placement(pat.plan, pat.to_image, pat.step, pat.clip, pat.i, pat.j)
	if pat.plan.device_box {
		clip_p: Path
		path_init(&clip_p)
		defer path_destroy(&clip_p)
		pattern_device_clip_path(&clip_p, copy_xform, pat.clip)
		clip_path(c, &clip_p)
	} else if !pat.plan.repeat.x || !pat.plan.repeat.y || sc.x > 1e-3 || sc.y > 1e-3 || sc.x + sc.w < f32(pat.plan.size.x) - 1e-3 || sc.y + sc.h < f32(pat.plan.size.y) - 1e-3 {
		scissor(c, sc.x, sc.y, sc.w, sc.h)
	}
	apply_transform(c, copy_xform)
	return true
}

// Finishes `pat`, closes the pattern tile bracket, and returns the repeating or
// clamped image paint mapped into user space.
pattern_end :: proc(pat: ^Pattern) -> Paint {
	c := pat.c
	if pat.in_copy {
		restore(c)
		pat.in_copy = false
	}
	restore(c)
	b_bracket_end(c, .Bracket)
	if pat.plan.device_box {
		p := paint_image(pat.tile, pat.plan.origin.x, pat.plan.origin.y, f32(pat.plan.size.x), f32(pat.plan.size.y), 0)
		p.transform = transform_inverse(pat.cur_t)
		return p
	}
	p := paint_image(pat.tile, pat.clip.x + pat.plan.origin.x / pat.plan.k.x, pat.clip.y + pat.plan.origin.y / pat.plan.k.y, f32(pat.plan.size.x) / pat.plan.k.x, f32(pat.plan.size.y) / pat.plan.k.y, 0)
	if pat.cell_to_user != TRANSFORM_IDENTITY {
		p.transform = pat.cell_to_user
	}
	return p
}

layer_backdrop_blur :: proc(c: ^Canvas, p: ^Path, sigma: f32) {
	if path_is_empty(p) {
		return
	}
	b_sync(c)
	st := state(c)
	b_draw(c, Scene_Backdrop_Blur{path = b_path(c, p), transform = b_transform(c, st.transform), sigma = sigma, opacity = st.alpha, op = st.operation})
}

// ---- the frame -----------------------------------------------------------------------

// `draws` (segment `seg`'s) into the Scene's table, each hoisted segment
// before the draw it was moved ahead of.
@(private = "file")
b_expand :: proc(b: ^Builder, draws: []Scene_Draw, seg: int) {
	for d, i in draws {
		for h in b.hoists {
			if h.seg == seg && h.at == i {
				b_expand(b, b.segs[h.child][:], h.child)
			}
		}
		append(&b.scene.draws, d)
	}
}

// Puts the frame's Scene together. Main's draws were written into the
// Scene's table as they came; the masks' ranges follow it, in the order
// they ended (main may name any mask). Image work moved ahead of a layer
// or clip is put in its place, which copies main once.
@(private = "file")
b_assemble :: proc(c: ^Canvas) {
	b := &c.build
	for len(b.opens) > 0 {
		o := b.opens[len(b.opens) - 1]
		switch o.kind {
		case .Layer:
			layer_pop(c)
		case .Mask:
			layer_mask_end(c)
		case .Filter_Draw:
			layer_filter_draw_end(c)
		case .Bracket, .Render_Target:
			b_bracket_end(c, o.kind)
		}
	}
	b_context_close(c, keep = true)
	s := &b.scene
	if len(b.hoists) > 0 {
		// Main into segment 0's room, then back with the hoisted work.
		s.draws, b.segs[0] = b.segs[0], s.draws
		clear(&s.draws)
		b_expand(b, b.segs[0][:], 0)
	}
	s.main = {0, u32(len(s.draws))}
	for e in b.ended {
		at := u32(len(s.draws))
		b_expand(b, b.segs[e.seg][:], e.seg)
		rg := Range{at, u32(len(s.draws)) - at}
		switch e.kind {
		case .Mask:
			s.masks[e.id - 1].draws = rg
		case .Filter_Draw:
			s.filter_draws[e.id] = rg
		}
	}
}

// Clears what a frame built and keeps the room.
@(private = "file")
b_reset :: proc(c: ^Canvas) {
	b := &c.build
	scene_clear(&b.scene)
	for i in 0 ..< b.nsegs {
		clear(&b.segs[i])
	}
	b.nsegs, b.cur = 1, 0
	clear(&b.ended)
	clear(&b.hoists)
	clear(&b.image_rows)
	b.motion_row = 0
	for &f in b.fonts[:b.nfonts] {
		for g in f.set {
			f.paths[g] = 0
		}
		clear(&f.set)
	}
	b.nfonts = 0
	// Clips whose state is gone go; those held keep their paths, made rows
	// again when next drawn under.
	kept := 0
	for cl in b.clips {
		if b_clip_alive(c, cl) {
			b.clips[kept] = cl
			b.clips[kept].row = 0
			kept += 1
		}
	}
	resize(&b.clips, kept)
}

// Records the frame's Scene onto the Recorder, under a fresh state; the
// builder's state comes back after, and the builder starts the next frame.
// What recording made for one render (scene_renderer_release) goes once
// the Recorder has flushed.
@(private)
canvas_prepare :: proc(c: ^Canvas) {
	b := &c.build
	b_assemble(c)
	b.problem = canvas_record(c, &b.scene)
	// A rejected scene made no images (scene_record returns before).
	if b.problem.error == .None {
		b_resolve_virtuals(c)
	}
	b_reset(c)
}

// Each frame image this record made, its stand-in id pointed at the image
// recording drew it into, so that what the frame runs by that id (an
// external call at its row, say, reading the image layer_image_begin
// returned) finds it drawn. The stand-ins stay until the frame has
// rendered; removing one never frees the image it points at.
@(private = "file")
b_resolve_virtuals :: proc(c: ^Canvas) {
	b := &c.build
	for key, row in b.image_rows {
		// Only this record's frame images: a stand-in an earlier record
		// resolved (draw_scene mid-frame) is a store image's row now, the
		// stand-in itself.
		if _, frame := b.scene.images[row - 1].(Frame_Image); !frame {
			continue
		}
		if made := b.render.images[row - 1]; image_id_valid(made) {
			image_table_stand_in(&c.images, transmute(Image_Id)key, made)
		}
	}
}

// The frame's stand-in ids, once it has rendered.
@(private = "file")
b_release_virtuals :: proc(c: ^Canvas) {
	b := &c.build
	for id in b.virtuals {
		image_table_remove(&c.images, id)
	}
	clear(&b.virtuals)
}

// Records Scene `s` into the frame, from the default state, the canvas's
// state kept for what it draws after.
@(private)
canvas_record :: proc(c: ^Canvas, s: ^Scene) -> Scene_Problem {
	// What recording grows (the layer stack's pools, say) is the canvas's.
	context.allocator = c.allocator
	b := &c.build
	clear(&b.saved)
	append(&b.saved, ..c.states[:])
	clear(&c.states)
	append(&c.states, default_state())
	// The frame's surfaces go on from the last record's.
	c.nearness = b.recorded_nearness
	p := scene_record(&b.render, c, &b.layers, s)
	b.recorded_nearness = c.nearness
	clear(&c.states)
	append(&c.states, ..b.saved[:])
	paint_rows_stale(c)
	return p
}

// Draws Scene `s` into the frame, over what the canvas drew before it and
// under what it draws after. The Scene is in drawing coordinates with its
// own transforms, clips and looks: the canvas's state doesn't apply to it.
// It is read now, so it may change or go once this returns, but the kept
// shapes it names stay the caller's until the frame is rendered (as with
// fill_shape). It is drawn at the top level: no layer, mask, image or
// render target the canvas opened may be open. Returns what the Scene's
// check found (scene_check), in which case nothing of it is drawn.
draw_scene :: proc(c: ^Canvas, s: ^Scene) -> Scene_Problem {
	assert(len(c.build.opens) == 0, "draw_scene is drawn at the top level: close the canvas's layers, masks, images and render target first")
	canvas_prepare(c)
	return canvas_record(c, s)
}

// After a frame is handed over (canvas_take, renderer_flush): what
// recording made for that render goes, and the builder starts the next.
@(private)
canvas_frame_done :: proc(c: ^Canvas) {
	scene_renderer_release(&c.build.render, c)
	b_release_virtuals(c)
	c.build.recorded_nearness = 1
}

@(private = "file")
floor_f32 :: #force_inline proc "contextless" (v: f32) -> f32 {
	f := f32(i32(v))
	return f - 1 if f > v else f
}

@(private = "file")
ceil_f32 :: #force_inline proc "contextless" (v: f32) -> f32 {
	f := f32(i32(v))
	return f + 1 if f < v else f
}

