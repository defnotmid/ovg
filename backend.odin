package ovg

import "core:math"
import "core:mem"

import cv "deps:ocurves"

// Renderer contract and the types that cross the canvas -> backend boundary.
//
// A backend is a `Backend` value: a data pointer plus procedures. A canvas
// records a frame's `Command`s, paints and shape instances and logs its
// image and program work; a `Renderer` applies that work through the
// backend's procedures, its images living in the renderer's `Image_Store`,
// and hands the frame to `render` (`Backend_Frame`).

Error :: enum u8 {
	None,
	General,
	Out_Of_Memory,
	Font_Parse,
	Shader_Compile,
	Render_Target,
	Image_Id_Not_Found,
	Image_Update_Out_Of_Bounds,
	Image_Update_With_Different_Format,
	Unsupported_Format,
	Unsupported_Operation,
}

// `[start, start + count)` into one of the frame's arrays; `count == 0`
// means "absent".
Range :: struct {
	start, count: u32,
}

Shader_Type :: enum u8 {
	Fill_Gradient             = 0,
	Fill_Image                = 1,
	// An image read as a luminance mask (Params.tex_type 0 Rec. 709
	// weights, 1 PDF's): its premultiplied color's luminance (the straight
	// color's times alpha) as white of that alpha.
	Fill_Image_Luminance      = 2,
	Fill_Image_Gradient       = 3,
	Filter_Image              = 4,
	Fill_Color                = 5,
	// Repeating pattern tile sampled with an sx x sy box grid over a pixel
	// footprint (`common.glsl`'s `sample_pattern`).
	Fill_Image_Pattern        = 6,
	Fill_Gradient_Conic       = 8,
	Fill_Image_Gradient_Conic = 9,
	// Image filter passes (full-target quads, Copy blend).
	Filter_Color_Matrix       = 10,
	Filter_Blend              = 11,
	Filter_Composite          = 12,
	Filter_Color_Space        = 13,
	Filter_Component_Transfer = 14,
	Filter_Morphology         = 15,
	Filter_Lighting           = 16,
	Filter_Tile               = 17,
	Filter_Displacement       = 18,
	Filter_Convolve           = 19,
	Filter_Turbulence         = 20,
	Filter_Bloom_Bright       = 21,
	Filter_Bloom_Add          = 22,
	// An image that covers only where it isn't transparent: a texel under
	// half an 8-bit step of alpha is discarded, so a Porter-Duff operation
	// (Copy, Source_In) composited with it leaves those pixels as they
	// were (a layer's bounded composite).
	Fill_Image_Bounded        = 23,
	Filter_Pattern_Prefilter  = 24,
}

// A paint (a row of `Frame.paints`), shared by every draw of it: what it
// draws, in drawing coordinates, whatever a draw's scissor, clip and
// opacity (its `Draw_State`). The shape shaders read it as five vec4
// (`pack_paint_row`, docs/scene.md step 4b).
@(private)
Params :: struct {
	// Drawing coordinates into the paint's own space: an image's units
	// (0 to `extent`), a linear gradient's t along x, a radial or conic
	// gradient's space about its centre.
	paint_mat:   Transform2D,
	inner_col:   [4]f32,
	outer_col:   [4]f32,
	shader_type: Shader_Type,
	// How an image's texels read: 0 premultiplied, 1 straight, 2 one
	// channel to all four (tex_type_for); a luminance read's 0 Rec. 709
	// weights, 1 PDF's.
	tex_type:    u8,
	// `Gradient_Spread` plus the `Gradient_Clip` bits times 4.
	spread:      u8,
	// A one-centre radial gradient: t = (|p| - radii[0]) / radii[1].
	radial:      bool,
	// A two-point radial gradient: the outer radius radii[0] about the
	// origin, the focal circle radii[1] about `focal`.
	focal:       bool,
	radii:       [2]f32,
	focal_at:    [2]f32,
	// An image paint's size in its units (what `paint_mat` maps into), and
	// its mip level (Image_Flag.Generate_Mipmaps): log2 of the longer step
	// in level 0's texels from one pixel to the next, at least 0. The
	// paint is affine, so it holds at every pixel.
	extent:      [2]f32,
	image_lod:   f32,
	// An image read nearest-neighbour (Image_Flag.Nearest): the shader picks
	// the texel itself (common.glsl's image_point), so the sampler's own
	// rounding never chooses it.
	nearest:     bool,
	// Per-axis sub-pixel tap count minus one (0..3 -> 1..4) for supersampled
	// repeating tiles (common.glsl's sample_pattern).
	samples_x:   u8,
	samples_y:   u8,
}

@(private)
default_params :: proc "contextless" () -> Params {
	return {}
}

// The lanes of a paint row's flags (row 1 .z, an integer exact in an f32):
// the shader type in bits 0-4, the texture type in 5-6, spread and clip in
// 7-11, focal 12, radial 13, a nearest image 14, and per-axis sample counts
// minus one (0..3 -> 1..4) in 15-16 (x) and 17-18 (y).
PAINT_FLAG_TEX :: 5
PAINT_FLAG_SPREAD :: 7
PAINT_FLAG_FOCAL :: 12
PAINT_FLAG_RADIAL :: 13
PAINT_FLAG_NEAREST :: 14
PAINT_FLAG_SAMPLES_X :: 15
PAINT_FLAG_SAMPLES_Y :: 17

// A paint as the shape shaders read it (common.glsl): the matrix's linear
// part (row 0), its translation, flags and mip level (row 1), the inner
// and outer colours (rows 2-3), and a radial gradient's radii and focal
// centre or an image's size (row 4).
@(private)
pack_paint_row :: proc "contextless" (p: Params) -> (out: [5][4]f32) {
	m := p.paint_mat
	flags := u32(p.shader_type) | u32(p.tex_type) << PAINT_FLAG_TEX | u32(p.spread) << PAINT_FLAG_SPREAD | u32(p.focal) << PAINT_FLAG_FOCAL | u32(p.radial) << PAINT_FLAG_RADIAL | u32(p.nearest) << PAINT_FLAG_NEAREST | u32(p.samples_x) << PAINT_FLAG_SAMPLES_X | u32(p.samples_y) << PAINT_FLAG_SAMPLES_Y
	out[0] = {m[0], m[1], m[2], m[3]}
	out[1] = {m[4], m[5], f32(flags), p.image_lod}
	out[2] = p.inner_col
	out[3] = p.outer_col
	out[4] = {p.radii[0], p.radii[1], p.focal_at[0], p.focal_at[1]} if p.radial || p.focal else {p.extent[0], p.extent[1], 0, 0}
	return
}

// A packed paint row's shader type and texture type.
paint_row_type :: #force_inline proc "contextless" (pr: ^[5][4]f32) -> Shader_Type {
	return Shader_Type(u32(pr[1][2]) & 31)
}

paint_row_tex_type :: #force_inline proc "contextless" (pr: ^[5][4]f32) -> u32 {
	return (u32(pr[1][2]) >> PAINT_FLAG_TEX) & 3
}

// What a shape draw takes from the state it is drawn under, apart from its
// paint (a row of `Frame.draw_states`; consecutive draws under one state
// share one, and row 0 is none of it): its scissor (the inverse of the
// scissor's transform, its half extent, and its edge ramp's scale), its
// clip (clip_path: one-based in the frame's clips, 0 for none, and the
// drawing-coordinate pixels its image covers, x0, y0, x1, y1, empty when it
// has none and cuts the draw away, set when the frame is sealed) and its
// opacity, which multiplies the paint's colour.
Draw_State :: struct {
	scissor_mat:   [12]f32,
	scissor_ext:   [2]f32,
	scissor_scale: [2]f32,
	clip:          u32,
	clip_cell:     [4]f32,
	opacity:       f32,
}

// A draw under no scissor or clip, at full opacity (row 0 of a frame's).
NO_DRAW_STATE :: Draw_State {
	scissor_ext   = {1, 1},
	scissor_scale = {1, 1},
	opacity       = 1,
}

// The six vec4 the shape shaders read of a state row (shapes.glsl S()):
// the scissor's matrix in rows 0-2 (.xyz), its extent and scale in row 3,
// the opacity in row 4 .x, the clip in the spare lanes (row 0 .w 0 none,
// 1 its image's cell in rows 1-2 .w and row 4 .yz, -1 cut away whole),
// the fractional axis-aligned unit-ramp scissor flag in row 4 .w (1 when
// active, 0 otherwise), and the scissor's device pixel box [x0, y0, x1, y1]
// in row 5 when row 4 .w is non-zero.
pack_draw_state :: proc "contextless" (d: Draw_State) -> (out: [6][4]f32) {
	clipped: f32 = 0
	if d.clip != 0 {
		clipped = 1 if d.clip_cell[0] < d.clip_cell[2] && d.clip_cell[1] < d.clip_cell[3] else -1
	}
	frac_flag: f32 = 0
	frac_box: [4]f32
	if d.scissor_mat[1] == 0 && d.scissor_mat[4] == 0 && d.scissor_mat[0] != 0 && d.scissor_mat[5] != 0 {
		sx, sy := abs(d.scissor_mat[0]), abs(d.scissor_mat[5])
		if abs(d.scissor_scale[0] - 1 / sx) <= 1e-3 && abs(d.scissor_scale[1] - 1 / sy) <= 1e-3 {
			cx, cy := -d.scissor_mat[8] / d.scissor_mat[0], -d.scissor_mat[9] / d.scissor_mat[5]
			hx, hy := d.scissor_ext[0] / sx, d.scissor_ext[1] / sy
			x0, y0, x1, y1 := cx - hx, cy - hy, cx + hx, cy + hy
			if abs(x0 - math.round(x0)) > 1e-3 || abs(y0 - math.round(y0)) > 1e-3 || abs(x1 - math.round(x1)) > 1e-3 || abs(y1 - math.round(y1)) > 1e-3 {
				frac_flag = 1
				frac_box = {x0, y0, x1, y1}
			}
		}
	}
	out[0] = {d.scissor_mat[0], d.scissor_mat[1], d.scissor_mat[2], clipped}
	out[1] = {d.scissor_mat[4], d.scissor_mat[5], d.scissor_mat[6], d.clip_cell[0]}
	out[2] = {d.scissor_mat[8], d.scissor_mat[9], d.scissor_mat[10], d.clip_cell[1]}
	out[3] = {d.scissor_ext[0], d.scissor_ext[1], d.scissor_scale[0], d.scissor_scale[1]}
	out[4] = {d.opacity, d.clip_cell[2], d.clip_cell[3], frac_flag}
	out[5] = frac_box
	return
}

// `nil` is the screen (the backend's default output); an `Image_Id` renders
// into that image. Images rendered into are stored top-down, like uploaded
// images, on every backend.
Render_Target :: union {
	Image_Id,
}

Fill_Rule :: cv.Fill_Rule

Line_Cap :: enum u8 {
	Butt,
	Round,
	Square,
}

Line_Join :: enum u8 {
	Miter,
	Round,
	Bevel,
}

Solidity :: enum u8 {
	None,
	Solid,
	Hole,
}

Blend_Factor :: enum u8 {
	Zero,
	One,
	Src_Color,
	One_Minus_Src_Color,
	Dst_Color,
	One_Minus_Dst_Color,
	Src_Alpha,
	One_Minus_Src_Alpha,
	Dst_Alpha,
	One_Minus_Dst_Alpha,
	Src_Alpha_Saturate,
}

Composite_Operation :: enum u8 {
	Source_Over,
	Source_In,
	Source_Out,
	Atop,
	Destination_Over,
	Destination_In,
	Destination_Out,
	Destination_Atop,
	Lighter,
	Copy,
	Xor,
}

Composite_Operation_State :: struct {
	src_rgb, dst_rgb, src_alpha, dst_alpha: Blend_Factor,
}

composite_state_from_op :: proc "contextless" (op: Composite_Operation) -> Composite_Operation_State {
	s, d: Blend_Factor
	switch op {
	case .Source_Over:
		s, d = .One, .One_Minus_Src_Alpha
	case .Source_In:
		s, d = .Dst_Alpha, .Zero
	case .Source_Out:
		s, d = .One_Minus_Dst_Alpha, .Zero
	case .Atop:
		s, d = .Dst_Alpha, .One_Minus_Src_Alpha
	case .Destination_Over:
		s, d = .One_Minus_Dst_Alpha, .One
	case .Destination_In:
		s, d = .Zero, .Src_Alpha
	case .Destination_Out:
		s, d = .Zero, .One_Minus_Src_Alpha
	case .Destination_Atop:
		s, d = .One_Minus_Dst_Alpha, .Src_Alpha
	case .Lighter:
		s, d = .One, .One
	case .Copy:
		s, d = .One, .Zero
	case .Xor:
		s, d = .One_Minus_Dst_Alpha, .One_Minus_Src_Alpha
	}
	return {s, d, s, d}
}

// Drawing coordinates (x, y) land on pixel (x - origin.x, y - origin.y) of
// `target`: the target is a window onto a larger drawing space (the layer
// stack draws a layer in canvas coordinates into an image of its bounds).
// Clear rectangles and scissor rectangles are in drawing coordinates too;
// image filters and programs ignore the origin. With `velocity` (motion
// blur, Frame.motion) the target keeps a velocity twin beside its pixels:
// each draw's motion goes to it as its colour goes to the pixels.
Cmd_Set_Render_Target :: struct {
	target:   Render_Target,
	origin:   [2]i32,
	velocity: bool,
}
// Motion blur: a layer's motion composited onto the current target's twin,
// as its pixels were (the layer stack records it after the layer's own
// composite, whose draw writes no motion). Over window (x, y, w, h)
// (drawing coordinates), `source`'s twin, each pixel's motion as its
// content left it, goes source-over onto the target's faded by `opacity`
// and cut to `alpha`'s coverage where that is less: the layer as clipped
// and masked (`source` itself when nothing else applied); where a filter
// spread the layer its motion stays its content's. Both images lie at the
// window.
Cmd_Composite_Velocity :: struct {
	source, alpha: Image_Id,
	x, y, w, h:    f32,
	opacity:       f32,
}
// Overwrites `rect` (clipped by the command's scissor) with `color`.
Cmd_Clear_Rect :: struct {
	x, y, w, h: u32,
	color:      Color,
}
// Shape instances `Frame.shapes[instances]`, each filled by coverage
// (shape.odin) with its own paint row; one command covers a run of them
// that share the command's image, blend and scissor. When `group` is not
// 0 the instances draw as one: each pixel composites them in order
// (source-over), times paint row `group - 1` (the tint), and is blended
// once. A group opacity is a tint of (o, o, o, o); a translucent run
// filling as one (glyphs that overlap without darkening) is instances
// painted white tinted by the run's paint.
Cmd_Draw_Shapes :: struct {
	instances: Range,
	group:     u32,
}
// A shape drawn under `transform` (shape units to drawing coordinates):
// `shape` (kept by its owner; GPU backends upload it once), or when nil
// `Frame.shape_words[words]` (a path filled this frame: its pieces, which
// each backend makes the grid it reads from with cv.grid_append; a
// hairline glyph's whole shape, outline and all). A pixel's
// coverage is its footprint's, `widen` pixels wider than the pixel (a
// feathered edge), as `edge` takes it; with `hairline` its share within
// hairline / 2 pixels of the shape's outline (`hairline_shape`) instead. A `marker` has no words: it is the unit
// square or circle its transform scales and places, filled (`marker_fill`,
// with its paint) and outlined `hairline` pixels wide (with its group's
// tint) (`draw_markers`, cv.marker).
Shape_Instance :: struct {
	shape:       ^Shape,
	words:       Range,
	transform:   Transform2D,
	paint:       u32,
	// Its row of `Frame.draw_states`.
	state:       u32,
	rule:        Fill_Rule,
	edge:        Shape_Edge,
	marker:      Marker_Kind,
	marker_fill: bool,
	widen:       f32,
	hairline:    f32,
}

// How a fill's coverage meets its edge: its footprint's exact area; its
// center's winding (a paint without anti-aliasing, feathered or not); or
// the exact area eased in and out across the edge, a smoothstep, so a
// feathered fill's wide edge has no visible shoulder.
Shape_Edge :: enum u8 {
	Exact,
	Aliased,
	Smooth,
}

Marker_Kind :: enum u8 {
	None,
	Square,
	Circle,
}

// The words the instance draws: a kept shape's level for its transform
// (shape_level), a frame's its range of `frame_words` (the frame's
// `shape_words`).
instance_words :: proc "contextless" (inst: Shape_Instance, frame_words: []u32) -> []u32 {
	if inst.shape != nil {
		lo, hi, _ := shape_level(inst.shape, inst.transform)
		return inst.shape.data[lo:hi]
	}
	return frame_words[inst.words.start:][:inst.words.count]
}

// The pixels the instance's coverage reaches.
instance_bounds :: proc "contextless" (inst: Shape_Instance, frame_words: []u32) -> Bounds {
	if inst.marker != .None {
		t, g := inst.transform, instance_reach(inst)
		ex, ey := abs(t[0]) + abs(t[2]) + g, abs(t[1]) + abs(t[3]) + g
		return {t[4] - ex, t[5] - ey, t[4] + ex, t[5] + ey}
	}
	return device_bounds(instance_shape_bounds(inst, frame_words), inst.transform, instance_reach(inst))
}

// The instance's shape's bounds in shape units: a kept shape's from the
// Shape, a frame's from its words. Not for markers.
instance_shape_bounds :: proc "contextless" (inst: Shape_Instance, frame_words: []u32) -> Bounds {
	if inst.shape != nil {
		return inst.shape.bounds
	}
	return words_bounds(frame_words[inst.words.start:][:inst.words.count])
}

// How many pixels past the shape's bounds the instance's coverage reaches.
instance_reach :: proc "contextless" (inst: Shape_Instance) -> f32 {
	return 1 + 0.5 * inst.hairline if inst.hairline > 0 else 1 + inst.widen
}

// A pixel's sides in shape units under the instance's transform, widened:
// its footprint (shape_footprint).
instance_footprint :: proc "contextless" (inst: Shape_Instance) -> (u, v: Vec2) {
	u, v = shape_footprint(inst.transform)
	return u * (1 + inst.widen), v * (1 + inst.widen)
}
// `Frame.filters[filter]` from the command's image into `target_image`.
Cmd_Filter_Image :: struct {
	target_image: Image_Id,
	filter:       u32,
}

Command_Type :: union {
	Cmd_Set_Render_Target,
	Cmd_Clear_Rect,
	Cmd_Draw_Shapes,
	Cmd_Filter_Image,
	Cmd_Run_Program,
	Cmd_Run_External,
	Cmd_Composite_Velocity,
}

Command :: struct {
	type:                Command_Type,
	// Paint image, gradient ramp, or the filter source.
	image:               Image_Id,
	image_sampling:      Image_Sampling,
	image_repeat:        Image_Repeat,
	composite_operation: Composite_Operation_State,
	// Axis-aligned scissor captured at record time. `nil` means either no
	// clipping or a rotated scissor that only the shader's `scissor_mat`
	// test handles.
	scissor_rect:        Maybe(Rect),
	// A shape draw's clip image (clip_path): its draws' coverage times the
	// image's at the pixel, inside the cell their paint rows give.
	clip_image:          Image_Id,
}

Frame_Image_Kind :: enum u8 {
	Target,
	Upload,
}

// A frame-owned image declared during canvas recording and allocated/reused
// internally by the backend while rendering that frame.
Frame_Image_Desc :: struct {
	kind:   Frame_Image_Kind,
	info:   Image_Info,
	pixels: Range,
}

// Computes the first and last command index using each `.Target` entry in
// `frame.frame_images` (`{-1, -1}` when unused); `Cmd_Run_External` extends
// overlapping lifetimes across the external call.
frame_target_lifetimes :: proc(frame: Backend_Frame, uses: ^[dynamic][2]int) {
	resize(uses, len(frame.frame_images))
	for &u in uses {
		u = {-1, -1}
	}
	use :: proc "contextless" (frame: Backend_Frame, uses: [][2]int, id: Image_Id, at: int) {
		if !image_id_is_frame(id) {
			return
		}
		i := int(id.key.idx)
		if i < 0 || i >= len(frame.frame_images) || frame.frame_images[i].kind != .Target {
			return
		}
		u := &uses[i]
		if u[0] < 0 {
			u[0] = at
		}
		u[1] = at
	}
	externals := false
	active_target: Image_Id
	for cmd, k in frame.commands {
		use(frame, uses[:], cmd.image, k)
		use(frame, uses[:], cmd.clip_image, k)
		switch c in cmd.type {
		case Cmd_Set_Render_Target:
			active_target = {}
			if id, ok := c.target.(Image_Id); ok {
				active_target = id
				use(frame, uses[:], id, k)
			}
		case Cmd_Clear_Rect, Cmd_Draw_Shapes:
			use(frame, uses[:], active_target, k)
		case Cmd_Composite_Velocity:
			use(frame, uses[:], c.source, k)
			use(frame, uses[:], c.alpha, k)
		case Cmd_Filter_Image:
			use(frame, uses[:], c.target_image, k)
			use(frame, uses[:], filter_backdrop(frame.filters[c.filter]), k)
		case Cmd_Run_Program:
			r := frame.runs[c.run]
			use(frame, uses[:], r.target, k)
			for ch in r.channels {
				use(frame, uses[:], ch, k)
			}
		case Cmd_Run_External:
			externals = true
		}
	}
	if externals {
		for cmd, k in frame.commands {
			if _, ok := cmd.type.(Cmd_Run_External); !ok {
				continue
			}
			for &u in uses {
				if u[0] >= 0 {
					u[0], u[1] = min(u[0], k), max(u[1], k)
				}
			}
		}
	}
}

// What a backend reads of a frame (renderer_draw).
Backend_Frame :: struct {
	// Paint rows as the shaders read them (pack_paint_row).
	paints:    [][5][4]f32,
	draw_states: []Draw_State,
	commands:  []Command,
	// Uniform blocks of program runs (`Program_Run.uniforms`).
	bytes:     []u8,
	filters:   []Image_Filter,
	runs:      []Program_Run,
	// Each run's backend program (the renderer's, for Program_Run.program).
	programs:  []Backend_Program,
	shapes:    []Shape_Instance,
	// The words of the shapes built this frame (`Shape_Instance.words`):
	// fills' pieces (cv.pieces_append), the same whichever backend draws
	// them, and hairline glyphs' whole shapes (cv.has_grid tells them apart).
	shape_words: []u32,
	// Motion blur (canvas_motion_blur): the frame target and the targets set
	// with `velocity` keep velocity twins, and `motions` holds each shape
	// instance's motion, row for row with `shapes` (empty without).
	motion:       bool,
	motions:      []Shape_Motion,
	frame_images: []Frame_Image_Desc,
	frame_pixels: []u8,
}

// A shape instance's motion over the shutter's first half: at drawing
// coordinates p its velocity is `velocity(p)` (pixels, the middle minus the
// opening), and `nearness` orders surfaces (larger is nearer: a later
// set_motion). A nearness of 0 writes no motion: the layer stack's own
// composites, whose layer's motion goes by Cmd_Composite_Velocity.
Shape_Motion :: struct {
	velocity: Transform2D,
	nearness: f32,
}

// Backend-specific output for `render`; ovg/gpu reads it as a pointer to
// its `Output` (`output`; 0 = its own offscreen screen texture).
Render_Output :: distinct u64

Screenshot :: struct {
	pixels: []u8, // RGBA8, top-down
	width:  u32,
	height: u32,
}

Backend :: struct {
	data:         rawptr,
	set_size:     proc(data: rawptr, width, height: u32, dpi: f32),
	render:       proc(data: rawptr, output: Render_Output, images: ^Image_Store, frame: Backend_Frame),
	alloc_image:  proc(data: rawptr, info: Image_Info) -> (Backend_Image, Error),
	update_image: proc(data: rawptr, image: ^Backend_Image, info: Image_Info, src: Image_Source, x, y: u32) -> Error,
	delete_image: proc(data: rawptr, image: Backend_Image, id: Image_Id),
	screenshot:   proc(data: rawptr, allocator: mem.Allocator) -> (Screenshot, Error),
	// An image's texels as stored, tightly packed (`read_image`); nil when
	// unsupported.
	read_image:   proc(data: rawptr, image: Backend_Image, info: Image_Info, allocator: mem.Allocator) -> ([]u8, Error),
	// Images are read from memory as stored (`Backend_Image.pixels`): a
	// renderer borrows a keyed image's stable pixels instead of copying them.
	memory_images: bool,
	// `.Transient` images whose uses in a render don't overlap share
	// memory (the software backend lends each its bytes by lifetime), so
	// a pool of them (the layer stack's) holds a fresh image for each use
	// in a frame rather than handing one back out, which would join its
	// uses into one lifetime. Without it each image is its own memory (a
	// GPU texture), and reusing one within the frame is what shares it.
	transient_by_lifetime: bool,
	// Custom programs (program.odin); nil when unsupported.
	create_program: proc(data: rawptr, desc: Program_Desc) -> (Backend_Program, Error),
	delete_program: proc(data: rawptr, program: Backend_Program),
	// Device images (renderer.odin, image.odin): created and uploaded
	// anywhere, published on the render thread, retired when replaced or
	// destroyed.
	maker_init:     proc(data: rawptr, allocator: mem.Allocator) -> (rawptr, Error),
	maker_make:     proc(data: rawptr, state: rawptr, src: Image_Source, flags: Image_Flags, reuse: Device_Image) -> (Device_Image, Error),
	maker_destroy:  proc(data: rawptr, state: rawptr),
	create_target:  proc(data: rawptr, info: Image_Info) -> (Device_Image, Error),
	retire_image:   proc(data: rawptr, img: Device_Image, published: bool),
	mark_published: proc(data: rawptr),
	current_point:  proc(data: rawptr) -> u64,
}
