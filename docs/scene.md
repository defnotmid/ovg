# The Scene: ovg's boundary as data (design draft)

Status: reviewed 2026-11-26, after ovg v0.1.11, and revised the same day
after a native CPU renderer prototype was measured and set aside (see
Backends). Revised 2026-11-27 for the API and the data's shape: every index
a one-based `*_Id` handle whose zero is never a row, clips by rectangle as
well as path,
masks and patterns in dependency order, lifetimes and glyph reuse kept out of
the Scene, and exact-truth tests (see "Decided in review"). Built since,
each step on its own and released: the "Step 2" to "Step 6" sections below
say what each did and measured, in their own numbering ("Staging" keeps
the plan as reviewed); the last, step 6, is in v0.1.20, with one way taken
("A", below). The priority was the boundary and correctness, not speed.

## Why

This is ovg as of v0.1.11, before the Scene: "today" in this section means
then. ovg's boundary today is a stateful `Canvas` whose frame (`Frame`,
backend.odin) is flat tables, but tables in the GPU's shape:

- Paints are packed fragment uniforms (`Params`, 14 vec4s from
  `pack_frag_uniforms`), made per canvas state. Reusing one is `Paint_Slot`
  and `paint_gen`, whose invalidation follows the canvas's transform and the
  image store.
- A fill is an ocurves record (pieces since v0.1.9), an instance with a
  transform from shape units, and a command per run of instances that share
  an image, blend and scissor.
- Layers, masks, clips and filters are resolved on the canvas side
  (`Layer_Stack`, layers.odin): offscreen images from a pool, render-target
  switches, filter passes, a group fold. A backend sees only render targets and
  commands.
- The software backend runs that frame as a GPU would: the same GLSL, as
  oksl's JIT fragment programs, over quads of pixels. Since v0.1.5 it bypasses
  the JIT for coverage, solid fills and 1:1 blits, recognising those cases in
  the GPU's shape (`sw_fill_solid`, `sw_match_blit_image`).

The cost, measured by odpdf over the 233 PDFs it draws whole (one pass,
ovg v0.1.9): 23.3 G instructions against hayro's 8.6 G.

| | odpdf on ovg | hayro |
| --- | --- | --- |
| image drawing (decode, resample, sample) | 10.2 G | about 1.1 G |
| paths and glyphs | 8.9 G | 2.1 G |
| parse and interpret | 1.8 G | 1.9 G |

Images are resampled twice: once by odpdf while decoding, then again by ovg,
per device pixel through the JIT. A page of vector paths with no text (the
coat of arms) is 3.4 times slower than hayro. On that page 10.8% of the time is
the heap allocator, growing the band lists one shape at a time. Each glyph sets
up, clears and blends its own coverage.

Per page, most of that is milliseconds: a page of dense text costs ovg 5 to
10 ms of one core, the coat of arms 20 ms. The multiples that a reader of
a PDF would notice are in transparency, which odpdf draws today with one
`Layer_Stack` layer per masked or blending draw, each masked draw rendering
its mask again:
- tile_clamp_bug.pdf (8 masked draws, 4 blending, 5 groups) takes 10.6 G
  instructions against 4.6 G drawn without transparency, and hayro's 1.5 G;
- one masked fill under a one-fill luminosity mask (mask_bc.pdf) adds about
  700 M, about 1,450 per device pixel;
- fireworks.pdf's 64 masked draws share 4 masks and render them 64 times.

Patching that pipeline case by case is what v0.1.5 to v0.1.11 did. The
proposal is to move the boundary instead: hand ovg a scene as data, and let
each backend compile it the way its hardware works.

## Goals

- One description of a frame, the Scene: plain tables, read-only while it
  renders, buildable on any thread, the same whichever backend draws it (as
  v0.1.9 made fills).
- Each backend compiles the Scene for itself. The GPU keeps ocurves grids,
  LOD levels, uniform rows and oksl shaders. The CPU keeps today's software
  backend: its exact coverage, its direct solid fills and 1:1 blits, and the
  same oksl shaders for every other paint.
- Data with the meaning of what it describes: image formats that say what
  they mean, paints as a small tagged union, and borrowed pixel views for
  one-shot frames.
- No flag day. `Canvas` stays, as a builder of Scenes, so the apps on it
  (a video tool, a design tool, UI libraries, the site's demos) and ovg's own
  svg and lottie packages move when they're ready.

Non-goals for now: replacing the GPU backend's shaders; a second CPU
renderer (measured, see Backends); text layout (oglyph and ovg's fonts stay
producers of outlines). Filters, custom programs and motion blur keep
today's code at first (see "What stays").

## The Scene

A Scene is a set of tables and a list of draws that refer to them by index.
Every index is a handle of its own type, one-based, read as `table[id - 1]`:
one indexing rule everywhere. Ranges are `Range{start, count}`, as in
`Frame` today, and an empty range is none.

```odin
Path_Id      :: distinct u32 // paths[id - 1]
Transform_Id :: distinct u32 // transforms[id - 1]
Paint_Id     :: distinct u32 // paints[id - 1]
Run_Id       :: distinct u32 // runs[id - 1]
Pattern_Id   :: distinct u32 // patterns[id - 1]
Mask_Id      :: distinct u32 // masks[id - 1]
Stroke_Id    :: distinct u32 // strokes[id - 1]
Motion_Id    :: distinct u32 // motions[id - 1]
Lut_Id       :: distinct u32 // luts[id - 1]
Scene_Image_Id :: distinct u32 // images[id - 1]: a Scene_Image, not an Image
```

Zero is never a row. For an optional handle (a mask, a stroke style, a
motion, a transfer table) it means none, so a `Draw{}` has none of them. For
a required one (a draw's path, transform, paint or run) it means the field
was left out, which the check at compile time rejects instead of drawing
row 0. Distinct types also keep a path handle from being passed where a
transform is wanted. `Image` keeps its own form (a value: info and backing).

A Scene holds what the caller describes and nothing a backend derives from
it: no image lifetimes, no glyph-reuse keys, no compiled rows. Those are
worked out when the scene is compiled, in one pass over its draws, so a
Scene can't contradict itself (an index pointing at the wrong row is the one
mistake left, and the contract below makes it a checked one).

```odin
Scene :: struct {
	// Geometry
	transforms: [dynamic]Transform2D,   // draws and glyphs refer to these
	verbs:      [dynamic]Path_Verb,     // move, line, quad, cubic, close
	points:     [dynamic]Vec2,
	paths:      [dynamic]Scene_Path,    // a range of verbs and of points, its bounds
	strokes:    [dynamic]Stroke_Style,  // width, caps, join, miter, dash range
	dashes:     [dynamic]f32,

	// Paint
	paints:     [dynamic]Scene_Paint,   // small tagged union, below
	stops:      [dynamic]Gradient_Stop, // gradients refer to a range
	images:     [dynamic]Scene_Image,   // a persistent Image or a frame image

	// Text
	runs:       [dynamic]Glyph_Run,     // a range of glyphs
	glyphs:     [dynamic]Glyph,         // outline path + transform index

	// Structure
	draws:      [dynamic]Draw,          // every draw: painted ones and referenced ones
	main:       Range,                  // the draws painted, in order
	masks:      [dynamic]Scene_Mask,    // a draw range rendered to a mask once
	patterns:   [dynamic]Pattern_Cell,  // a draw range drawn per lattice cell
	luts:       [dynamic][256]u8,       // masks' transfer functions

	// Effects
	filters:           [dynamic]Scene_Filter,     // a filter graph: ranges of the five below, region, sRGB
	filter_primitives: [dynamic]Filter_Primitive,
	filter_refs:       [dynamic]Filter_Ref,       // merge inputs
	filter_values:     [dynamic]f32,              // transfer tables, convolution kernels
	filter_images:     [dynamic]Scene_Image_Id,   // feImage bitmap inputs
	filter_draws:      [dynamic]Range,            // feImage element/SVG draw ranges
	motions:           [dynamic]Transform2D,      // where a moving draw was at the opening
	bytes:             [dynamic]u8,               // program uniform blocks
}
```

Only `main` is painted. A mask's or a pattern cell's draws are elsewhere in
`draws`, referred to by range, and drawn only when what names them is: so a
scene keeps one draw table, and nothing outside `main` is ever painted by
accident.

### Paths

Raw verbs and points in the units the caller drew them, with no ocurves
words and no flattening. A path is referred to by every draw that uses it, so
5,000 copies of a glyph or a map symbol are one path. Bounds are computed
once, when the path is added; they're what culling and band binning need.

Kept shapes (`Shape`, `shape_build`: prebuilt with LOD levels, held by the
caller across frames, used for maps and font glyphs) stay caller-owned
objects. A path can name one instead of points (`Scene_Path.shape`), so the
GPU uses its uploaded grid and levels, and the CPU uses its pieces. That isn't a
cache: the caller makes and destroys the shape, as today.

### Paints

```odin
Scene_Paint :: union {
	Solid,            // premultiplied RGBA
	Linear,           // start, end, stops range, spread, clip bits
	Radial,           // two circles (focal), stops range, spread, clip bits
	Conic,            // center, angle, stops range
	Image_Paint,      // Scene_Image_Id, image-to-paint transform, sampling, tint
	Pattern,          // a pattern cell index (below)
}
```

A pattern cell (`Pattern_Cell`) is a draw range outside `main`, a cell
transform, the lattice steps (x step, y step), the cell's clip rectangle (PDF's
BBox) and whether it's uncoloured: an uncoloured cell's draws are coverage,
painted in the colour the use site gives (PDF tiling PaintType 2).

A paint is drawing-space data plus a transform index. Nothing depends on the
canvas's state, so 5,000 glyphs in one colour are one paint row, and
`Paint_Slot` and `paint_gen` go: nothing is made stale when a transform
changes. Each backend turns paints into what it needs, once per paint: a
colour for a solid fill or the CPU's direct cases, otherwise a uniform row
for the shaders, on either backend.

`Image_Paint.sampling` says what to do, not how: nearest, linear, or
area-averaged when minified (mipmaps for store/view images; exact
texel-footprint integration on axis-aligned `Frame_Image`s and sub-pixel
sampling otherwise via `Fill_Image_Pattern`, up to 4×4). The interpolate
hint PDF carries maps to it.

### Images

```odin
Scene_Image :: union {
	Image,             // persistent: a device image or render target
	Frame_Image,       // made for this render: width, height, RGBA8_Premul or RGBA16F
}
```

An image paint says how it reads its image: sampled (`Linear`, `Nearest`,
`Area`), repeated along X, Y or both (clamped otherwise), and optionally
flipped vertically (`flip_y`). Sampling and repeat live on draws, filters,
and program channels rather than on image flags; a stored `Image`
sampled with `Area` must be created with `.Generate_Mipmaps`.

A frame image is drawn by `Target_Push` / `Target_Pop` brackets in `main`
(see Drawing into images) and read only after one: the backend allocates it
and shares its memory by lifetime, and nothing of it outlives the render.

Formats of a `Frame_Image` (and device images with `Pixel_Format`):

| format | samples as |
| --- | --- |
| `RGBA8_Premul` | `RGBA8` with `.Premultiplied` |
| `RGBA8_Straight` | `RGBA8` premultiplied after sampling (mip levels weight colour by alpha) |
| `Luma8` | `(g, g, g, 1)` |
| `Alpha8` | `(1, 1, 1, a)` (a stencil, matching `Gray8`) |
| `RGBA16F` | `RGBA16F` as stored (layers, HDR) |

### Draws

Every painting draw (Fill, Stroke, Glyphs) carries, besides its geometry and
paint:

- an opacity (PDF's ca and CA, SVG's fill- and stroke-opacity, the canvas's
  global alpha), applied to any paint, gradients and images included. It
  means what it says: 0 is transparent (and such a draw is culled), 1
  opaque. The builder procedures default it to 1; the Scene doesn't carry
  today's `Layer_Params` rule that an opacity of 0 means 1;
- a blend: one of the 11 Porter-Duff composite operations the canvas has
  today (Copy, Source_In, Destination_Out, Xor, Lighter...), or source-over
  with one of the 16 blend modes, so the canvas maps onto it without loss.
  A Porter-Duff operation is bounded: it acts where the draw (or a layer's
  or a run's content) covers, at least 1/510, and leaves every pixel it
  doesn't cover as it was, whatever size a backend makes the layer. Unlike
  HTML canvas's unbounded operations, Copy or Source_In don't clear
  uncovered pixels; a `Scene_Clear` or a mask does that. A layer or a run
  has no shape apart from its content, so its content's alpha is its
  coverage: an edge pixel half covered takes the content's half-covered
  value, as a source image does under Copy. A clip narrows the shape, so
  its coverage c joins the draw's own f: the operation takes the source
  times f c, op(src f c, dst), as it takes a draw's anti-aliased edge.
  That equals dst (1 - c) + op(src f, dst) c for source-over, every blend
  mode (the blend is linear in the source's alpha), Destination_Over,
  Destination_Out, Lighter, Source_Atop and Xor; for Copy, Source_In,
  Source_Out, Destination_In and Destination_Atop (no PDF operation) a
  half-covered clip edge acts as a half-covered draw edge does;
- an optional mask (`Mask_Id`), read by that draw alone.

That's PDF's graphics state, where a soft mask, a blend mode and an opacity
apply to each painting operation separately (ISO 32000 11.6.3, 11.6.5).
Grouping consecutive draws into one masked layer would differ wherever they
overlap. A mask is rendered once per scene and read by every draw and layer
that names it.

```odin
Draw :: union {
	Fill,        // path, transform, paint, rule, edge (exact, aliased, feather)
	Stroke,      // path, transform, stroke style, paint; hairline: device width
	Glyphs,      // run, paint, stroke (none: filled)
	Markers,     // kind, radius and outline in device pixels, a range of points, fill and stroke paints
	Clear,       // rectangle, colour
	Clip_Push,   // Clip_Shape (below), intersected with the current clip
	Clip_Pop,
	Layer_Push,  // opacity, blend mode, isolated, knockout, mask; blur and filter in its transform's units
	Layer_Pop,
	Program,     // a custom program run into a store image (today's run_program)
	Image_Filter,  // an Image_Filter from one store image into another (today's filter_image)
	Backdrop_Blur, // the target under a path blurred and filled back in (today's layer_backdrop_blur)
	Target_Push,   // the draws to the matching pop go into a store or frame image
	Target_Pop,
}
```

```odin
Clip_Shape :: union {
	Clip_Rect, // [4]i32: whole device pixels x0, y0, x1, y1 (a scissor, PDF's re W n, SVG overflow)
	Clip_Path, // path, transform, rule
	Clip_Run,  // glyph run: the union of its glyphs (PDF's text clip modes)
}
```

Structure is nesting in the draw list, not render targets:

- **Clips** are a stack of coverage. Each push intersects the current clip
  until its pop. A rectangle is its own case rather than a four-point path,
  because it is the common one and both backends cut to it without
  rasterizing it: the GPU as a scissor, the CPU by clamping rows and
  columns. It is whole pixels, so nothing is partly covered; a rectangle with
  fractional edges is a `Clip_Path`, whose edge pixels get their exact
  coverage. A text clip is a `Clip_Run`; a `Glyphs` draw only paints. A clip by path or run has exact coverage like a fill's, and draws
  multiply theirs by it. It cuts what the draws paint and nothing else: a
  clip doesn't make a layer, so clipped draws stay separate draws with their
  own opacity and blend, as PDF and SVG define them. On the canvas this is
  `clip_path` (in the save/restore state), the one way to clip by path; a
  layer pushed under a clip starts unclipped and its composite is what the
  clip cuts, so a group is clipped once, as a whole (SVG's clip-path on a
  group: `clip_path`, then the layer; on one paint, no layer). Both backends render
  each clip's coverage, times its parent's, into an image (RGBA8 for now,
  coverage in every channel) just before its first draw, bounded to the
  clip, its parent, the target and what is drawn under it, and a clipped
  draw reads one texel of it at its pixel. Images live from that render
  to their last reader: the CPU lends their memory by lifetime, the GPU
  reuses one whose last reader has passed, so only the clips open at once
  hold memory. A clip that is an axis-aligned rectangle a pixel or more
  across (under none or another such) needs no image: it narrows its
  draws' scissor, which on both backends integrates exact anti-aliased
  fill coverage over `pixel ∩ scissor` rather than multiplying a second
  ramp, while inside a layer the scissor is the draws' own (a single-draw
  identity isolated layer is elided, and multi-draw layers still composite
  once under the outer clip so overlapping draws do not conflate). One that
  covers whole everything drawn under it (exact containment by ocurves) is
  dropped, its draws reading its parent (and draws it split joined again).
- **Layers** are a range of draws composited as one: opacity, a blend as a
  draw's, isolated or not, knockout or not (PDF transparency groups and
  SVG's group opacity, mix-blend-mode and filters), and an optional mask.
- **Masks** (`Scene_Mask`) are a draw range outside `main`, read as alpha or
  as luminance (Rec.709 or PDF weights). A luminance mask's group is first
  composited over its backdrop colour (PDF's /BC, black by default). An
  optional 256-entry transfer table (PDF's /TR, sampled by the caller) maps
  the value. It subsumes inversion (a track matte's invert is a reversed
  table). A mask is drawn in device space, once, whatever the clips of the
  draws that read it: those clip what the draw paints, not the mask. It
  covers the union of its readers' clipped bounds, at most the target. A
  luminance mask keeps its group's premultiplied colour and each read takes
  its luminance there, which is the straight colour's times alpha: no pass
  of its own (v0.1.13). Only a transfer table needs one, once.
- **Patterns** are draw ranges a paint refers to, drawn per lattice cell.
  A cell's draws are in cell space (their transforms map into it); the
  cell's transform maps cell space to the device, and its clip rectangle
  (PDF's BBox) and steps are in cell space, the rectangle at any origin.
- **Building order.** Dependencies come first: a scene's mask and pattern
  draw ranges are appended before its `main` draws, and `main` stays the
  last range of `draws` (the builder asserts it, so a range can't fall
  inside `main` by accident).
- **Dependency order.** Masks and pattern cells may refer to each other
  (PDF nests soft masks, and a pattern may paint with a pattern or under a
  mask), so their order is kept in the one table they share, `draws`: a
  mask's or a cell's draws may name only masks and patterns whose draw
  ranges end before theirs starts. Dependencies then come first, no cycle
  (through either table) can be written, and a backend compiles every mask
  and cell in one forward pass. `main` may name any. A scene that breaks the
  order is rejected when it's compiled, not drawn wrong.

How a layer materialises is the backend's choice. Both backends start from
today's offscreen images: `Layer_Stack`'s planning, pooling and group fold
move from the canvas into the compile step, as shared code that a backend
may call, with layers and masks bounded tightly. The CPU could instead
composite a layer band by band, in a band-sized buffer (a filter that needs
neighbouring pixels, such as blur, lighting or morphology, would still need a
full image), but only if the transparency profile in step 4 still shows the
layer passes dominating once masks render once.

### Strokes

A stroke is expanded in its path's units, then transformed, as ovg does
today: width, dashes (with their phase) and joins are measured before the
transform, so a non-uniform transform gives an elliptical pen (PDF 8.5.3,
SVG). A hairline stroke is the exception: its width is in device pixels, for
PDF's line width 0 and for UI rules.

### Glyphs

A run is a list of glyphs, each an outline path and a transform from the
glyph's units (font units) to the run's space (PDF's user space). The run
has its own transform from that space to the device. A stroked run (PDF text
render mode 1, SVG stroked text) is outlined between the two: in the run's
space, after the glyph's transform and before the run's, so its pen behaves
like any stroke's. A run may mix fonts and sizes. A clip by run is the union of
every glyph in it, so PDF's text clip over a whole BT/ET object, across
several fonts and Tj calls, is one run. A run refers to one paint, and to one
stroke style if stroked.

A run's coverage is the union of its glyphs' coverages, `1 - (1 - c1)(1 - c2)...`
per pixel, each glyph's coverage read through its own winding (non-zero) first.
It is not one winding summed across glyphs: two overlapping glyphs with
opposite contour orientations (mixed fonts) would cancel, and even-odd would
punch holes. A translucent run then paints once, so overlapping glyphs don't
darken twice, as ovg's grouped runs do today. Fonts stay out
of the Scene: the caller prepares outlines. odpdf would do that once per
document, from oglyph. ovg's `Font` and `Text_Layout` become one producer
of runs, with their outlines kept as paths (or kept shapes) for the font's
life. Hairline glyph outlines are a stroke mode of the run.

A glyph's transform is exactly what the caller gives. Placing glyphs on a
sub-pixel grid is the caller's decision, made before it builds the Scene:
odpdf rounds each glyph's device origin to a quarter pixel for its still
pages, and a UI or a video that moves text leaves positions as they are.
How a backend reuses a glyph's coverage is its own business and appears
nowhere in the Scene: the CPU covers each (outline, linear transform, phase
to 1/1024 px) once a frame and copies it, as v0.1.15's glyph table does, so
glyphs a caller put on one grid share an entry.

### Filters

A layer carries a blur (a standard deviation) and a filter graph or chain of
graphs (`Filter_Id` plus `filter_count`, where 0 counts as 1 when `filter != 0`),
both in the user space of its transform (`Layer_Push.transform`), as
`Layer_Params.filter` or `Layer_Params.filters` takes them under the current
transform. Each graph is a `Scene_Filter` row: ranges of `filter_primitives`,
`filter_refs`, `filter_values`, `filter_images` and `filter_draws`, its region
and whether it works in sRGB. A primitive's merge inputs, kernel or transfer
values and feImage index into its own graph's ranges (`filter_images` for
`Filter_Op.Image`, `filter_draws` for `Filter_Op.Draw` recorded via
`layer_filter_draw_begin`/`layer_filter_draw_end`), so a graph is rows and
ranges, with no pointer, and two layers may share one. Sequential graphs in a
chain run in order on the layer's image in one pass. A filtered or blurred layer
is isolated and composites source-over (an SVG filter makes a group), with any
blend mode and mask.

### Motion blur

Per draw, as today: a moving draw names a `motions` row, where it was when
the shutter opened (`set_motion`'s argument: from where the draw is at the
middle of the shutter, in device space, to where it was). A surface is a run
of consecutive draws with the same motion, none included: each starts
nearer than everything drawn before it, as each `set_motion` call does, so a
still draw over a moving one hides that motion, and a group's draws around
a moving child are two surfaces, as a restore makes them. No nearness is
stored. Rows count only when the canvas records motion blur; mask and
pattern draws don't move. Only the GPU backend and its CPU reference
implement velocity twins.

### Programs and external work

`Program` runs a registered program (`Program_Id`) into a store image (a
Scene image row holding an `Image`, RGBA8 or RGBA16F) at its place in the
draw list: its uniform block a range of `bytes`, up to four channels (Scene
image rows, 0 for none), its flags. Clips, transforms and layers don't apply
to it; later draws read its output. It is today's `run_program`. A Scene
holds no host callback: host work between draws is the host's own pass
between two frames.

### Contract

- The result doesn't depend on the band count, the thread count or the work
  pool: same scene, same pixels. Parity tests and odpdf's render jury rely
  on it.
- Aliased edges (`edge = .Aliased`) take each pixel's centre, nudged a 64th
  of a pixel right and down, as today, so an edge through the centre falls
  on the same side in every shape. Every aliased fill uses this one rule,
  image fills included, so aliased shapes sharing an edge (images tiled as
  strips, a map's adjacent regions) partition the pixels between them: no
  gap and no overlap. Tests hold both backends to it.
- A backend renders one scene at a time. Scenes render in parallel on
  separate backends, one per thread. Persistent images belong to a backend;
  borrowed views belong to the scene, so separate backends can draw the same
  borrowed pixels.
- Compiling a scene checks it once, up front: every index in range, every
  range inside its table, every required handle set, masks and patterns in
  dependency order, and clip and layer pushes and pops balanced within each
  draw range on its own (`main`, each mask's, each pattern cell's). A scene that fails is rejected whole with the first
  offending draw named; past the check, the backends read the tables
  without bounds checks.

### Correctness

Each part of the contract has a test against exact truth, not against an
earlier output of ovg or against another renderer:

- coverage: exact areas of fills, strokes and glyph runs (the run's union,
  not a summed winding), within one 8-bit level, on both backends;
- aliased edges: the centre rule, and shapes sharing an edge partitioning
  the pixels with no gap or overlap;
- composites and blend modes: the Porter-Duff and blend-mode formulas
  evaluated in floats on known colours, per draw and per layer;
- masks: alpha and luminance (both weightings) on translucent colours, the
  backdrop colour and the transfer table, against the formula;
- groups: isolated and non-isolated, knockout and not, against PDF 11.4's
  equations;
- clips: rectangle, path and run, nested, against the product of their
  exact coverages.

Parity between the backends (`tools/gpu_parity`) is a second check on
top, not the reference. Where ovg differs from a reference renderer (resvg,
a PDF juror) and the specification decides, ovg follows the specification
and the difference is documented, not matched with a path of its own.

### Lifetimes and threads

- A Scene is built on any thread and owns its tables. Clearing it keeps their
  capacity, so a builder reused frame to frame allocates nothing once it's
  warm.
- `render(backend, &scene, target)` reads it and nothing else. Borrowed views
  and caller-kept shapes must live until it returns.
- The memory a render works in is the backend's, sized when it compiles the
  scene: layer and mask targets, velocity twins and scratch take their
  lifetimes (first and last draw that uses them) from that pass, and
  targets whose lifetimes don't overlap share memory (on the CPU, one block
  packed as v0.1.15's transient images are; on the GPU, textures reused by
  size within the render). Blocks kept from render to render grow by at
  least half again, so a need that varies doesn't reallocate each time.
  None of this is in the Scene.
- Recording canvases and `Player` become unnecessary: a Scene *is* a
  recorded frame. Build it on one thread and render it on another, with the
  same ordering rule a player has today. `Shared_Images` becomes persistent
  `Image`s that any thread makes.

## Canvas as a builder

`Canvas` keeps its API where callers rely on it (save, restore, transforms,
scissor, global alpha, composite operations, `fill_path`, `stroke_path`, the
image calls, `Layer_Stack`) and appends to a Scene instead of a `Frame`:

- the current transform is added as a transform row when a draw uses it, and
  deduplicated against the last one;
- a `Paint` becomes a `Scene_Paint` row, with the current transform's index
  and the global alpha folded in;
- a scissor becomes a `Clip_Push` of a `Clip_Rect` (a rotated scissor, a
  `Clip_Path` of its rectangle);
- `layer_push` and `layer_pop` become `Layer_Push` and `Layer_Pop`, and
  the draws between `layer_mask_begin` and the pop move to a mask range
  outside `main`, which the layer names;
- `flush` renders the Scene through the canvas's backend, then clears it.

Callers that build Scenes themselves (odpdf, whose display list is already
this shape) skip the canvas. The svg and lottie packages can move to the
Scene directly, which removes their use of `Layer_Stack`'s targets.

### Step 2 in detail (built)

**Two parts inside the canvas.** Today's `Canvas` is the recorder: commands,
paint rows, shape words, clips, layer machinery. It becomes a private
`Recorder`, the only thing `scene_record` draws onto, and the public
`Canvas` becomes the builder: the state stack (transform, scissor, alpha,
operation, motion), the Scene it appends to, the image store and backend it
shares with the recorder, and the few maps below. `flush` checks the Scene,
records it onto the recorder (`scene_record`, the planner until step 3
replaces it), flushes the recorder to the backend and clears the Scene. One
path: every canvas frame is a Scene.

**Order of ranges.** A Scene's mask and pattern ranges come before `main`,
but a canvas records a mask after its layer is pushed, and a bracket while
layers are open. The builder keeps `main`'s draws in a buffer of their own
and puts the table together at `flush`: mask ranges, then `main`. A
bracket begun while a layer or clip is open moves to just before the
outermost layer or clip push open at its begin (inside any bracket around
it), after everything drawn before that push, in the order brackets began:
so it can't pass a store image's earlier drawing, program or filter that it
reads, and a pattern inside an SVG group or a shader child inside a
composite keeps its place relative to the others. A hoisted bracket reads
nothing of the layer it leaves (that layer isn't drawn yet), so the result
is the same. Clips and scissors still open at `flush` are pushed again at
the start of the next Scene, so a clip held across a flush still holds.

**Images the canvas makes.** `layer_image_begin` and `pattern_begin` /
`pattern_next` / `pattern_end` return images the caller paints with at
once, while the Scene names a `Frame_Image` row. They return a virtual
id (as layer stand-ins are today), which the builder maps to the frame
image when a paint, a program channel or a filter names it;
`pattern_begin` plans and trims the tile via `pattern_tile_plan` and sets
per-tile repeat and `Image_Sampling` (`Nearest` or `Area` on the virtual
id) while `pattern_next` places each copy's clip and transform and
`pattern_end` returns the paint. `set_render_target(img)` is a bracket into a store image. An
image operation while a bracket is open (`filter_image`, `run_program`,
which ignore the target anyway) closes the bracket and
opens it again after, so an image can be drawn, filtered and drawn into
again (oatty does this).

**Paints and slots.** A `Paint` becomes a Scene paint row and the global
alpha the draw's opacity. `Paint_Slot` keeps the row it made while the
state it depends on holds, as it keeps a recorder row today.

**Scissors.** An axis-aligned scissor is a `Clip_Rect` when it is whole
pixels and a `Clip_Path` of its rectangle otherwise (exact, and the
recorder takes it as a scissor again); a rotated one is a `Clip_Path`.
Decided: a scissor open at `layer_push` also cuts the layer's drawing (the
builder pushes it inside the layer as well), as on the canvas today.

**Recorded frames.** A recording canvas (`canvas_init_recording`,
`canvas_take`) hands over its Scene, with the image and program operations
made while it was built; the `Player` records that Scene onto its own
recorder (open question 1).

**What it costs until step 3.** Every canvas frame is built as a Scene and
then recorded: one more pass over the draws and the Scene's tables held
alongside the recorder's until the frame is flushed. It is measured before
it is kept (the UI-like frame on both backends, the svg and Lottie suites,
onimite's suite, odpdf's corpus through its canvas), with the gate that
every render is byte-identical to before except where the scissor's
one-pixel ramp along a rotated axis becomes exact coverage. Step 3 then
compiles the Scene without the recorder's second copy.

### Step 3: compile the Scene, no replay

Step 2 records each Scene by replaying it through the Recorder's drawing
calls, so every canvas frame converts its data twice: the builder copies
paths into Scene verbs and points and paints into Scene paints, then the
replay turns them back into `Path` and `Paint` for calls that build words
and paint rows from those. On the bench's SVG scene recording doubles
(0.92 to 1.84 ms). The paint row per draw it also shows was already
v0.1.16's (the canvas made one per draw; Rainier's 111k rows are that), so
it isn't step 2's cost; a cache of rows by paint was tried and measured
slower (2.3 ms), as nearly every paint there is drawn once.

Step 3 makes one form of each kind of data flow from the builder to the
backend's tables, with no conversion back:

- **Geometry:** words are built from Scene verbs and points (and kept
  shapes and glyph words as they are). A canvas `Path` is read once, into
  the Scene; nothing turns it back into a `Path`.
- **Paint:** a backend paint row is made from a `Scene_Paint` and the state
  it's drawn under. A canvas `Paint` is converted once, into the Scene; the
  layer and mask machinery's own paints take the same form.
- **Planning:** the layer, mask, clip and target planning `scene_record`
  does now stays, reading the Scene's tables directly. `Frame` stays the
  backends' input for now; the Recorder's drawing calls go once nothing
  calls them.

Callers that build Scenes themselves (odpdf; svg and Lottie later) skip
the canvas's copy. For canvas callers that copy is the Scene's cost; how
far canvas recording may sit above v0.1.16 is decided from the measured
replay-free compile, with the renders as step 2's and memory no worse.
Paint rows shared across draws of one paint come later, as a flat array
indexed by paint.

**Measured (built: geometry from Scene verbs and points, 56-byte draws,
main written once, a per-font glyph table).** Against v0.1.16 on real
consumers, total time is within about 1%: onimite v0.1.12's renders within
noise, odpdf's hayro corpus 4.08 to 4.12 s and Rainier 677 to 676 ms, a UI
frame's GPU total the same and its software total 1% longer. Memory grows
where the Scene is held beside the Recorder's tables (Rainier 400 to 423
MB peak, hayro 153 to 164 MB), which step 4 takes back. The bench's SVG
scene recording stays above (0.91 to 1.60 ms) and is tracked, not gated:
no consumer's total shows it. **The margin, decided:** canvas callers'
total time within about 2% of v0.1.16 on the real consumers. Measuring
them found what the bench did not: a radial paint's focal circle moved by
SVG's rule on the way back to a canvas paint (PDF cones drew as centred
radials), and draws under a path clip with no scissor visiting the whole
raster (the software backend now cuts draws to their clip's cell).

The paint form needs no new type: a row from a `Scene_Paint` is the
canvas `Paint`'s row. What costs is a row per draw, which step 4 removes.

### Step 4: a paint row per Scene paint

A backend paint row (`Params`, 14 vectors, 224 bytes) mixes the paint with
three things that belong to the draw: the scissor (rows 0-2 and 8), the
clip (the `.w` lanes of rows 0-4) and the opacity (multiplied into the
colours and the image tint). So every draw makes its own row, even where
its paint is the same as the last draw's: Rainier's 111k rows, about 25 MB,
and the same again in the backends' copy.

Step 4 splits them:

- **Paint rows, one per Scene paint** (and per drawing mode where
  `scene_record` changes a paint: an uncoloured pattern cell's white, a
  knockout's shape pass, a cell's base transform): the paint matrix in
  drawing coordinates, the colours as the paint has them, type, spread,
  focal point, image fields, and the image or ramp it samples. Made when a
  draw first names the paint, then named by every draw of it: `scene_record`
  keeps a flat array indexed by paint id, each entry the row and the mode
  it was made in.
- **State rows, one per run of draws under the same state:** five
  vectors, 80 bytes: the scissor's inverse matrix (rows 0-2, `.xyz`), the
  clip (row 0 `.w`: 1 clipped, -1 cut away, 0 none) and its cell (rows 1-2
  `.w`, row 4 `.yz`), the scissor's extent and ramp scale (row 3), the
  opacity (row 4 `.x`). A draw takes the last row when its state is the
  same; the clip seal writes the cells into them.
- **An instance names both.** The GPU instance gains a `uvec4 state`
  (only `.x` read): std430 pads the struct to 112 bytes, and
  `Shader_Instance` gets the same field, so the strides match. The
  `States` buffer is declared before `#ifdef MOTION`, so a still variant
  binds Shapes, Members, Paints and States and a motion variant adds
  Motions last. The shape units read scissor and clip from the state row
  and multiply the opacity into the colour they compute; the software
  backend's fast paths read both rows.

Rows are shared by identity, not by value: a Scene caller names one paint
for every draw of it (odpdf's adapter, one per colour or gradient it
sets), and a canvas caller shares through `Paint_Slot`, which keeps the
row a slot made. Nothing interns paints by comparing them, which would be
a cache.

Filters and the software backend's quads keep their 14-vector uniform
blocks as they are. The paint row keeps 14 vectors at first, its scissor
and clip lanes unused by shape draws; giving paint rows only the 10
vectors a paint uses, and filters their own block, is a layout change
measured on its own after.

Its gate: parity on Vulkan and Metal, and the renders within one level of
step 3's, each difference listed with its cause. Applying the opacity
after the paint, rather than inside its colours and ramp, can round a
level differently (an 8-bit ramp no longer holds the opacity). Memory and
recording time are measured on the bench, odpdf, onimite and a UI frame
against step 3.

**Built.** Parity 86/86 on RADV and on Metal (M4). Against step 3 the
svg and Lottie suites and the clip-heavy SVGs render identically; 522 of
odpdf's 534 hayro pages are identical and 12 image pages differ by one
level, each nearer v0.1.16 than step 3 was (two now match it): an image
paint's row is made in drawing coordinates directly, not through each
draw's transform and back. A group's members are now drawn whole (paint
under state) and its tint is a row of its own under no state, so
translucent text is cut by a clip path, which v0.1.16 and step 3 drew
outside it (test_translucent_text_clipped).

Cost against step 3, median of three alternating runs: onimite v0.1.12's
renders within noise (svg_demo 3.75 to 3.85 s, lottie_demo 2.28 to 2.06,
media_demo 0.87 to 0.88, suite on the GPU 6.88 to 6.90; peaks equal);
odpdf's hayro corpus 4.28 to 4.25 s and Rainier 730 to 711 ms, peaks 158
to 156 and 419 to 417 MB; a UI frame's totals equal (GPU 2.37 to 2.38
ms, software 34.15 to 34.06). The bench's recording (tracked): canvas 9.26
to 9.29 ms, svg scene 1.60 to 1.67, svg text 0.27 to 0.29, lottie 3.01 to
3.04.

Memory barely moves because a canvas caller's paints are still one per
draw: the builder makes a Scene paint per call unless the caller shares a
`Paint_Slot`, and odpdf's adapter doesn't. Rows are shared where Scene
paints are, so the 25 MB of Rainier's per-draw rows goes when odpdf builds
Scenes naming one paint per colour or gradient (step 5), and their size
when the paint row shrinks to the paint's 10 vectors.

### Step 5: odpdf builds Scenes

odpdf's adapter (render.odin) builds a Scene from its display list and
calls `draw_scene`: a paint row per (PDF paint, context), so Rainier's
first page names 6,594 paints for 112,297 draws, where the canvas made a
row per draw. Its first run found what the Scene path rejected or drew
slowly, and ovg changed:

- **Isolation is decided from the range.** A non-isolated group whose
  draws all composite Normal and source-over, with no clears and no such
  group inside, comes out the same as the isolated group (PDF 11.4.8: over
  its backdrop B it is I + (1 - a_g) B, and taking B back out leaves I),
  so it is drawn as one, in one pass; knockout groups alike
  (`scene_backdrop_groups`). PDF's /I defaults to false, so nearly every
  group was drawn in passes before. The truth test's Normal cases check
  both ways against PDF's compositing.
- **Patterns as PDF has them.** Copies overlap when a step is shorter than
  the clip rectangle: every copy that reaches the tile is drawn into it,
  in lattice order. A tile holds only the part of the lattice its painters
  can reach when that is less than a step (a step longer than the canvas),
  so no tile is larger than what it's painted over and the 4096-pixel
  limit is gone. Patterns and masks can be read inside cells: a pattern's
  tile is planned from where it's painted (the device, or a cell's tile,
  at the finest scale), and a mask read in a cell is drawn there in cell
  space, with its own paints even in an uncoloured cell.
- **A black mask backdrop is no backdrop.** odpdf passes /BC for every
  luminosity mask, black by default; black adds nothing to the colour the
  luminance is read from, so such a mask is drawn where it's read rather
  than in a pass of its own over the canvas.
- `scene_add_shape` adds a kept shape as a path (the builder uses it).

Measured against odpdf's canvas path on v0.1.16, the hayro corpus at 72
dpi (three passes, median of five alternating runs) and Rainier's first
page at 100 dpi: hayro 1.301 to 1.312 s a pass, peak 153 to 135 MB;
Rainier 609 to 562 ms, 437 to 410 MB. Per file: mask_alpha 0.28 ms both,
issue629 2.84 to 2.73 ms, tile_clamp_bug 60.2 to 67.4 ms, which is its
Multiply draws inside non-isolated groups composited against the
backdrop, as the canvas path never did (0.2% of its pixels differ, by up
to 64 levels). Before these changes the Scene path took 1.56 s and 184 MB
on hayro, and left 11 pages blank.

Renders against b1ff241d: 515 of 534 pages identical, 8 within 2 levels
(groups now drawn in one pass), and the 11 formerly rejected pattern pages
drawn, as close to pdfium as the canvas path's were. pdftc_100k_1894's
striped backgrounds sit differently from odpdf's old tiles, which rounded
the step to whole device pixels: against the page rendered at 8 times the
resolution and averaged down, 10.3% of the Scene's pixels are over 8
levels off, 15.8% of the canvas path's and 28.5% of pdfium's.

### Step 4b: the paint row shrinks to the paint (built)

The paint row was 14 vectors (224 bytes) in a layout from before the
Scene. Rows 0-2 and 8 were unused since step 4, row 11's .yzw and row 12
were the image blur filter's, and rows 9 and 10 carried nanovg's
encodings: extent, radius and feather described every gradient as a box
gradient (a linear one offset by 1e5 units), and stroke_mult and
stroke_thr were the quads' stroke ramp, which shape draws ignore.

A paint row is now 5 vectors, 80 bytes, the size of a state row
(`pack_paint_row`, common.glsl):

| row | .x | .y | .z | .w |
|---|---|---|---|---|
| 0 | m00 | m01 | m10 | m11 |
| 1 | tx | ty | flags | lod |
| 2 | inner colour |  |  |  |
| 3 | outer colour |  |  |  |
| 4 | radial: r0, width or r, fr; image: width, height | | focal fx | fy |

- **Matrix (rows 0-1):** the affine map from drawing coordinates into the
  paint's space, two rows rather than three with a discarded `.z`. A
  linear gradient's normalisation is folded into it, so its t is x. An
  image keeps its size in row 4, not folded in: a 1:1 image's matrix stays
  whole numbers, which the software backend's direct blit compares.
- **flags:** the shader type (bits 0-4), texture type (5-6), spread
  (7-8), Gradient_Clip (9-11), focal (12) and one-centre radial (13), one
  integer lane exact in an f32. The shader unpacks it per fragment, the
  software backend once per draw (`paint_row_type`, `paint_row_tex_type`).
  The luminance read's weights are constants chosen by texture type, and
  the bounded image read only discards transparent texels: no lane of
  their own.
- **Degenerate gradients:** a linear gradient shorter than 1e-4 units
  steps along y at its start and a one-centre radial's width is at least
  1e-6 units, as before, so nothing divides by 0.

Quads (clears, the motion twins, image filters) read a block of their
own: on the GPU the vec4s of the one `Paints` buffer from their index on,
after the frame's paint rows, as long as each needs (a clear's colour, a
filter's 14 vectors); on the CPU the uniform they had. One buffer keeps
the binding per render pass (SHADER_BUFFERS is unchanged); a quad unit is
compiled with QUAD_UNIT and reads `Q()`, a shape unit `P()`. Filters keep
their layout. `Params` is the paint's fields alone: 92 bytes, from 160.

**Measured** against v0.1.18:

- **Renders.** Parity 86/86 on RADV and on Metal (M4). The svg and
  Lottie suites pass; 54 of 64 svg renders and 72 of 78 Lottie renders
  are identical, the others nearer resvg's references than before
  (linearGradient_gradientTransform now matches its reference exactly,
  mean error 0.30 to 0). odpdf's 534 pages: 494 identical, most of the
  rest within 3 levels; the largest is issue968 (0.77% of pixels, up to
  107 levels), where hard-stepped gradients' band edges move by a
  fraction of a pixel, and hayro agrees with the new edges (mean 48 to
  10.6 levels on those pixels; pdfium 56 to 60).
- **Truth.** test_sw_gradient_t_exact: a linear gradient one unit long,
  scaled 200 times, was 1.4 levels off its exact t; now within 1.
- **Memory.** Per paint: the row 224 to 80 bytes (the software backend's
  rows and the GPU buffer), `Params` 160 to 92 (frames and recorded
  frames). A canvas caller making a row per draw (Rainier through the
  canvas, 111k draws) held about 42.6 MB of them and now holds about 19
  MB. Scene callers share rows: odpdf's peaks are unchanged.
- **Time.** Within noise on odpdf's corpus and Rainier and on the bench's
  canvas recording (the machine was loaded; onimite times the tag).

### Step 6: the Scene compiled into the frame (A, decided in review)

**Why now.** Recording a Scene still replays it draw by draw through the
Recorder's drawing calls (`scene_record` driving `rec_fill_shape`,
`push_shape_at`, `rec_layer_push` and the rest), each of which saves and
restores canvas state, culls, makes a state row, appends an instance and
checks whether it merges with the last command. A design app's GPU frames
(1,268 draws) spend 0.23 ms a flush there, about 2,700 instructions a
draw, and the builder already did part of that work (it culled the same
draws). Against v0.1.16, drawing its document got 0.07 to 0.23 ms faster
and the flush 0.24 to 0.34 ms slower: 0.05 to 0.26 ms a frame, 2 to 12% of
a 2 to 4 ms frame, past the margin. odpdf and onimite stay within it.

**Two ways.**
- *A, one compile into the frame tables (recommended).* One pass over the
  Scene writes `Frame` directly: paint rows packed from each `Scene_Paint`
  (and mode), state rows per run of draws under one clip, scissor and
  opacity (from the Scene's clip pushes, not canvas state), instances from
  the Scene's draws and paths, and a command wherever image, blend,
  scissor, group, clip or target changes. Layers, masks, pattern tiles and
  the groups drawn in passes are planned over Scene ranges by the layer
  stack's logic, which keeps its pooling and windows but loses its
  drawing-call API. Both backends read `Frame` as they do now. The
  planning exists once, and `Frame` is what a Scene compiles to: the flat
  tables the backends read, made in one pass rather than appended draw by
  draw.
- *B, each backend compiles the Scene.* What "Backends" below describes
  taken literally: the GPU and software backends each walk the Scene. The
  planning (layers, masks, tiles, groups, clip images, pools) would exist
  twice, kept equal by parity alone.

A keeps one semantic path. It changes "What goes": `Frame` stays, as the
compiled form; what goes is everything that makes it draw by draw.

**What goes, in order (each its own commit, renders gated identical):**
1. Paint rows from the Scene's paints: `scene_canvas_paint`,
   `rec_paint_row`, `params_from_paint` for Scene paints, and `Params`
   itself (`Frame.paints` holds packed rows; the canvas builder makes
   Scene paints already).
2. Instances and state rows from Scene draws: `rec_fill_shape(s)`,
   `rec_hairline_shape(s)`, `fill_built`, `rec_stroke_path`,
   `rec_draw_markers`, `push_*`, `Paint_Row`, and the per-draw save and
   restore. One compile path for every Scene: a draw is culled by its
   path's bounds against the target and scissor there (four floats), and
   the builder still culls early, which keeps offscreen paths out of the
   Scene.
3. Layers, masks, tiles and passes planned over Scene ranges: the
   `rec_layer_*` calls and `Layer_Stack`'s drawing API.
4. Dropped: the software backend reading its screen, so a frame there
   takes no root layer for a blend at the top. lottie_launch's +50% in
   software, which suggested it, was inverted track mattes taking passes
   of their own (fixed in v0.1.19); the Difference layer itself measured
   no slower.
5. `Canvas`'s `using rec: Recorder` and the public procs taking a
   `^Recorder`: the compile's state is the canvas's own, and those take a
   `^Canvas`.

**Stays:** `Frame` and `Recorded_Frame` (recording canvases and `Player`
are a separate ledger item, with onimite), clip images, the software
backend's direct fills and copies (`sw_fill_solid`, `sw_match_blit_image`,
read from paint rows by lane, as since step 4b). Those are what odpdf's
pages draw most: over hayro's corpus (436 files, 536 pages at 72 dpi, odpdf
on v0.1.21, 2026-11-29) its render pass takes a median 1,426 ms with them
and 2,329 ms with every draw through the shaders (`no_fast_paths`), 63%
slower, at the same peak memory.

**Built** in v0.1.20: 1 (9b3f12a), 2 (4633697), 3 (e4d1a10) and 5
(1d84b00); 4 was dropped, as above. What 2 and 3 name went as a per-draw
path through canvas paints and state: `Paint_Row`, `rec_draw_markers` and
the `rec_layer_*` calls remain as the compile's own private steps (5 made
the Recorder private), not a second way.

**Gate.** Commits 1 to 3 and 5: renders byte-identical to the one before (parity
on RADV and Metal, svg, Lottie, odpdf's 534 pages, onimite's frames);
then measured on the design app's frames (document plus flush against
v0.1.16, within the 2% margin), odpdf's corpus and Rainier, onimite and
the bench, memory included.

## Backends

As drafted, each backend compiled the Scene itself (way B under step 6).
Step 6 took A instead: one compile writes `Frame`, which both backends
read, so the planning below exists once, in that compile.

**GPU.** Compiling a Scene builds:

- paths into ocurves grids, grouped by index, so a path drawn 5,000 times
  is built once (today's frame glyphs, generalised), and kept shapes as
  today;
- paints into uniform rows;
- layers into offscreen passes, through `Layer_Stack`'s logic moved behind
  the boundary;
- views into texture uploads;
- draws into rows, as the planner does today.

Today's shaders carry over, plus what the new semantics need, shared by
both backends. Reading a mask per draw (a mask texture in the shape shader)
belongs to step 4; the rest to step 5:

- the non-separable and separable blend modes per draw, which need the
  backdrop: a draw with one becomes a small layer, copying the backdrop under
  its bounds, as layers with a blend mode do today;
- non-isolated groups, which start from the backdrop and remove it when
  compositing. Built today from what both backends have (scene_group): the
  group drawn onto a copy of its backdrop B (G), drawn again into a
  transparent image with blend modes off for its alpha a_g (A, which G
  can't give back over an opaque backdrop), B with A drawn Destination_Out
  for (1 - a_g) B (T), and one arithmetic composite G - T for the group's
  own colour, all RGBA16F; no new shader;
- knockout groups, which track each element's shape apart from the group's
  opacity. Built from the same pieces (scene_knockout): per element (a draw,
  or a layer and its range), its shape S (drawn white, opaque, unmasked) and
  X, the element drawn onto the group's starting backdrop C0 with its own
  opacity, blend mode and mask. As f C_t = X - (1 - f) C0, the result R
  (starting as C0) becomes R (1 - f) + X - (1 - f) C0: S drawn
  Destination_Out, then the difference added (an isolated group's C0 is
  transparent, leaving X). A non-isolated knockout group's alpha knocks out
  alike and its backdrop is removed as above. Each element's images go back
  to the pool once read (`layer_image_release`). Clips directly inside a
  knockout group wait for clips as coverage.

Parity holds the CPU backend to the result.

**CPU (the software backend).** It runs the frame the Scene compiles to,
per band of rows on the work pool:
- coverage by its exact quadratic accumulation (`sw_build_pieces`,
  `sw_accumulate_cells`);
- a solid colour, or an image whose texels land one per pixel at whole
  pixels, written directly under any coverage (`sw_fill_solid`, and the
  copy for a rectangle), matched from the frame's paint and state rows
  by lane (step 4b), which stay (step 6, with what they're worth);
- every other paint and blend through the GPU's shaders on oksl's JIT;
- a glyph run as a group, so a translucent run paints once, each glyph's
  coverage worked out once a frame per phase (v0.1.15's glyph table);
- clips as coverage images, read by the shaders' clip_coverage and by the
  direct fills and 1:1 copies per pixel (a full span's clip texels, mostly
  whole or none, are written or skipped as the span would be);
- each mask rendered once per mask index, and read per draw by the shared
  shaders, as on the GPU.

**Measured and set aside: a native CPU renderer.** A prototype (steps 3 and
4) compiled fills, strokes and glyph runs into one flat edge table per scene
and resolved them per band in Odin, with no binning, against today's backend
drawing the same scenes captured from odpdf (one core):

| page | today | native |
| --- | --- | --- |
| font_type1_10 (text) | 5.4 ms | 3.9 ms |
| font_truetype_slow_post_lookup (text) | 9.9 ms | 8.1 ms |
| integration_coat_of_arms (849 vector draws) | 19.8 ms | 18.4 ms |
| stream_flate_bpc_1, image_inline_8 (images) | 18.3, 7.0 ms | no gain |

It was within 1 level of today, and of exact areas. It took about 750
lines for fills, strokes and glyph runs alone, and clips, layers, masks and
blends would have added to them, for 1 to 2 ms a page. Along the way:
- exact edges beat chords: chords shifted by two-thirds of their deviation
  lose no area (bias within ±0.08 levels), but at a one-level accuracy bar
  (1/128 to 1/256 px) they cost 8 to 13% more instructions than solving each
  row once;
- an Odin image sampler reproducing oksl's sampling exactly gave identical
  pixels and was 37 to 49% slower than the JIT on image-heavy pages, as the
  native shading ovg had before v0.0.75 lost to the JIT. On those pages the
  shader itself is 63 to 70% of the time; oksl v0.1.5's faster bound-image
  sampling took 5 to 13% off their cycles with no change in ovg;
- glyph edges need no per-edge boxes: a glyph is small, and accumulation
  skips an edge outside the band's rows by itself. Boxes per edge were a
  quarter of the time.

**Parity.** Both backends run the same paint shaders; the CPU's coverage is
exact areas and the GPU's is grids, held together by `tools/gpu_parity`
within its tolerance.

## What stays, at first

- **On today's code:** filters, custom programs, external callbacks and
  motion blur run as they do; the Scene carries their data (above). A
  filter's input is a layer image, and today's filter code runs on it.
  Programs and externals target images, as today.
- **Fonts and text layout**, oglyph, ocurves' booleans, and path utilities.
- **The GPU backend's shaders and planner**, which now read the Scene's
  compiled form.

## What goes: the removal ledger

One way to draw: every path below is a second way, a shim or an
intermediate form kept only until its replacement lands. Each goes in the
step named, with no compatibility layer; downstream adapts on upgrade.
Keep this list current: an entry is added when a shim is made and struck
when it goes.

**Shims (go before the next tag):** none open.

**Intermediate forms (go when the Scene compiles into the frame, step 6;
`Frame` stays, as what a Scene compiles to):**

- ~~The software backend's pattern matching for its direct cases
  (`sw_match_blit_image`, `sw_fill_solid`'s checks), read from the Scene's
  paints and transforms instead~~: stays. Step 6 kept `Frame` as what a
  Scene compiles to, so the direct cases are matched from its rows, and
  they make odpdf's corpus 1.63 times as fast (step 6's Stays).

**Second ways (go when their callers have moved):**

- ~~The SDL_GPU backend (`sdlgpu/`, `tools/sdlgpu_parity`) and the SDL
  window (`sdlsoft/`, `tools/sdlsoft_demo`) beside gpu/~~: removed in
  v0.1.21, with `Program_Desc`'s SDL fields (vertex and fragment SPIR-V,
  MSL and DXBC; its gpu fields are now `spirv` and `msl`),
  `SHADER_BUFFERS`, `SHADER_SAMPLERS` and `shader_bindings_ok` (the binding
  order is test_shaders_compile's check now), and the vertex shaders' SDL
  halves.
- ~~The shaders' default-layout declarations (`#ifndef OPLAT`: loose
  samplers, storage buffers) for the software backend's CPU programs~~:
  removed when the software backend moved to `.Oplat` too. Its CPU
  programs take a push block of their own (push.glsl's `CPU` variants:
  what gpu/'s vertex shader works out per instance or quad, set per call),
  spans and texture tables; `tools/scenes`' custom program is one
  compile for both backends.

- `Paint_Slot` and `paint_gen`'s slot use: sharing a paint across canvas
  calls. A caller that shares paints builds a Scene (`draw_scene`), which
  names each paint once. `paint_gen` stays only if the state row cache
  still needs it.
- ~~Recording canvases (`canvas_init_recording`, `Recorded_Frame`),
  `Player` and `Shared_Images`~~: removed by the Player replacement
  (below). Every canvas records and a `Renderer` on the backend's thread
  draws its frames, so the image store's and programs' `recording`
  branches, `flush`, a canvas's `screenshot` and `read_image`,
  `software_backend_image`, `image_set_info`, `vgg.image_borrow_texture`
  and `vgg.image_texture` on a canvas went with them. `canvas_take` stays,
  handing a canvas's `Frame` to its renderer.
- In odpdf: ~~render.odin's conversion of its display list into canvas
  calls~~ (its Scene adapter builds a Scene and calls `draw_scene`); its display list
  (`interp.Display`), on odpdf's own ledger, once the interpreter builds the
  Scene itself; its per-page shape building. Its decoding of images at
  about the drawn size stays, so a huge scan is never held whole.

**Gone:** the Recorder as a public type and every public proc taking one
(step 6.5: state, images, programs, `screenshot` and the rest take a
`^Canvas`; the `rec_*` calls and the layer stack's helpers are the
package's own; the canvas keeps its fields, `width`, `images`, `backend`,
`limits` and the like, through `using`), the Recorder's canvas-paint drawing calls (step 6.3:
`rec_fill_path`, `rec_fill_shape(s)`, `rec_hairline_shape(s)`,
`rec_stroke_path`, `fill_built`, `push_shape_at`, `push_words_at`,
`push_words_instance`, `rec_paint_row`, `params_from_paint`,
`scene_canvas_paint`): a Scene's draws compile into instances with rows
made from its paints (6.1, 6.2), the layer stack's and filters' own
draws fill with rows made directly (`fill_path_row`, `image_row`,
`color_row`), and the layer stack's calls and markers are the package's
own. `Params` as the frame's paints and public type (step 6.1:
`Frame.paints` and `Recorded_Frame.paints` hold packed rows, packed once
when the row is made), the 14-vector paint row (step 4b: 5 vectors, quads' blocks of
their own), `Layer_Params.clip_path` and `clip_rule` (v0.1.16),
`set_composite_blend_func`/`_separate`, box gradients, `rec_*` slots
(`Paint_Slot` on the Recorder), `scene_record` and `Scene_Renderer` as
public API (`draw_scene` is the one way); `layer_stack_begin` and
`layer_stack_end` and the ignored `ls: ^Layer_Stack` of the canvas's layer
calls and of svg and Lottie's `draw` (`Layer_Stack` is the canvas's own;
`target_size` gives the size of what the canvas draws into).

## Staging

Each step is measured on odpdf's 233 files, its per-page cases (the coat of
arms; dense small text such as font_truetype_slow_post_lookup and
font_type1_10), the svg and Lottie suites, a UI-like frame on both backends,
and parity. Each is released on its own.

1. Done: v0.1.11.
2. This document, reviewed.
3. Done, set aside: a native CPU renderer for fills, strokes and glyph runs
   (measured above).
4. **Transparency, measured first.** Profile odpdf's transparency pages
   (tile_clamp_bug, mask_bc, fireworks) to split their cost into mask
   re-rendering, oversized layer targets, the composite and blend filter
   passes, and backdrop copies. Then the Scene types and `Canvas` building
   Scenes, compiled by both backends onto today's machinery, with each mask
   rendered once per index and read per draw by the shared shaders, and
   layers and masks bounded tightly. A CPU-only layer compositor only if the
   profile still shows the layer passes dominating after that.

   Done in v0.1.13, before the Scene types. The profile found
   tile_clamp_bug's four Multiply layers at the canvas size though they
   draw a tenth of it, and every luminance mask paying two filter passes
   (8 to 11 ns a pixel each on the CPU) before it was read. Blend layers now
   cover their window, through a copy of the backdrop under it, and a
   luminance mask is read as luminance where it's drawn. Per pass at 72
   dpi, in instructions: tile_clamp_bug 3.45 G to 2.01 G (hayro 0.47 G),
   mask_bc 0.251 G to 0.073 G (0.025 G), fireworks 0.295 G to 0.201 G
   (0.037 G). A blend in the shape shader would save at most the blend
   pass left, 2.8 of tile_clamp_bug's 88 ms, and isn't built. Rendering
   each mask once needs every reader known before the mask is drawn, so it
   waits for the Scene: fireworks draws 4 masks 64 times, about 4 of its
   11.7 ms.
   After it, on today's layers: v0.1.14 widened the CPU's 1:1 image copy;
   v0.1.15 added the glyph table, lifetime-shared transient memory and two
   clip shortcuts (a topographic map at 100 dpi, 15.7 G to 13.0 G
   instructions; removing its clip layers entirely measured 8.2 G, which is
   what the Scene's clips are for).

   Next, the Scene itself: its types as above, the up-front check, the
   exact-truth tests under "Correctness", and `Canvas` building Scenes onto
   today's machinery, with clips as coverage on the CPU and masks rendered
   once per index.
5. **Blend modes per draw, isolation and knockout, and the GPU's new shader
   work for them (see Backends),** with layer planning moved behind the
   boundary. The new image formats (`Luma8` a texture-type branch on both
   backends) and borrowed views (oksl's `Channel_Image` already takes a row
   stride). The svg and Lottie suites and parity pass through the new path.
6. Apps migrate: odpdf writes its adapter and the others follow through the
   canvas. Then the "What goes" list is deleted.

## The Player replacement (built)

Status: built from this draft, written from onimite's requirements
(onimite-5d, 2026-11-30: "How onimite uses ovg's Player, recording
canvases and Shared_Images", answered with file:line against its working
copy) and the reviews below. The build departs from the draft in one
place: a renderer never reuses an owner (**Ids**, **A canvas's end**).

**What it replaces.** A canvas today is one of two kinds. A direct canvas
owns a backend and does its image and program work at once. A recording
canvas (`canvas_init_recording`) has none: its image store logs that work
as ops, `canvas_take` hands each frame over as a `Recorded_Frame`, and a
`Player`, one per recording canvas, replays the ops on a mirror of the
canvas's images and renders the frame on the backend's thread.
`Shared_Images` lets players share one backing per key. That is a second
path through the image store (its `recording` branches in alloc, realloc,
update, remove, shared images and stand-ins), through programs, through
`read_image`, and through `flush` against `canvas_take`.

**What onimite needs.** Only `onimite render` records:
- Builders are pool tasks, each with its own script state and recording
  canvas, and one Player each on one backend. They record ahead of the
  render loop by at most the builder count, and the loop plays frames
  once each, in frame order.
- The render thread fills what a recording only names: decoded video
  frames (written between `player_apply` and `player_render`, then
  converted by a recorded program), o3d renders as the host's own pass
  into the player's images, CPU custom programs, and the motion blur and
  NV12 passes after the render.
- Media decodes (by key, borrowed pixels) and SVG/Lottie bitmaps (by pixel
  address) are shared through one `Shared_Images`. onimite frees media
  keys once the frame that last used them has played.
- Feedback shaders keep their buffers' ids on a builder and their pixels
  in that builder's player, so a feedback frame forces a single builder.

What the two paths cost now:
- Every image and program is backed once per player. With N builders,
  what their pools and programs hold is on the backend N times; only
  keyed images are shared.
- A recording canvas has no backend, so it records as if it drew on none.
  Its layer pools reuse images within a frame even when the frames play on
  the software backend, whose `transient_by_lifetime` wants a fresh image
  each use.
- `player_apply` drops image and program creation errors, so a backend
  failure never reaches the caller.
- onimite casts the player's backend and output to gpu/'s types and reads
  the player's store directly for its render-side writes.

**Draft: renderers on the backend's thread; every canvas records.**
- **A renderer** (`Renderer`, on the backend's thread) holds the
  backings of every image and program its canvases name, and its keyed
  images. It replaces `Player` and `Shared_Images`. It draws through a
  `vg.Backend` the caller made and still owns (`vgg.backend(&g)`,
  `vg.software_backend(&sw)`), so a caller that needs the backend itself
  (onimite's GPU motion blur on its `vgg.Gpu_Backend`) keeps its own
  pointer and casts nothing. Several renderers may share one backend, on
  its thread, as a canvas and a player share one now: onimite's app canvas
  and a render's builders each have their own. Everything that touches
  backings is a renderer's: `renderer_screenshot`, `renderer_read_image`,
  `renderer_update_image` and `renderer_image_pixels` (an image's bytes on
  a backend with `memory_images`, today's `vg.software_backend_image`)
  take a `^Renderer`, never a canvas, so the thread boundary is in the
  types. `renderer_update_image` copies the pixels before it returns (a
  decoder's frame may be released right after), and on the render thread
  it is the direct way to write an image: a direct caller writing video
  frames there makes one copy, not one into the frame and another at the
  render.
- **A canvas** (any thread) is made against a renderer
  (`vg.canvas_init(&c, renderer_target(&r))`, as it takes
  `vgg.backend(&g)` now). It records: image work and program registration
  are ops in its frame, and it never calls the backend. It copies the
  renderer's capabilities when it is made (`transient_by_lifetime`,
  `memory_images`, programs, limits) and its owner index from the target,
  and keeps no pointer to the renderer, so the two can be destroyed in
  either order. A
  frame is recorded as the backend that draws it wants (on the software
  backend that changes what recorded frames hold: onimite frame-hashes its
  `--software` renders across the port), and what can be checked without
  the backend is checked at the call (`.Unsupported_Operation` without
  programs, an update out of bounds or of another format). A canvas that
  logs work and is never taken grows its frame: take it or don't log
  (onimite's scout logs nothing).
- **Ids** carry their owner: `{owner, idx, gen}`. `renderer_target(&r)`,
  on the render thread, takes the renderer's next owner index and returns
  a plain value, `Target{caps, owner}`, with no pointer back; a caller
  makes one target per canvas (onimite: one per builder, in its
  `Build_Run`), and `vg.canvas_init(&c, target)` touches no shared state.
  A target stays valid until `renderer_release_canvas`, whether or not its
  canvas ever records a frame (a builder made near a range's end,
  onimite's scout); that runs on the same thread, so the count needs no
  lock or atomic. Owners aren't reused (built; the draft had a free list):
  a new canvas's slot table starts its generations over, so a reused owner
  would let a dead canvas's ids name the next canvas's images. A renderer
  hands out at most 65,535 owners in its life, asserted; a renderer per
  render (onimite's) or per document session stays far under it. Each canvas issues its
  ids from its own slot table, so recording takes no lock, and the
  renderer keeps a slot table per owner (`r.owners[owner].images[idx]`): a
  lookup is two flat indexes, with no per-canvas cap from a range and no
  hash map. An id packs into 8 bytes, `owner: u16, idx: u16, gen: u32`,
  asserting that a canvas keeps fewer than 65,536 images alive at once: a
  `Command` carries two image ids and a render target, and a
  `Program_Run` nine, so 12 bytes would grow every frame's commands and
  runs.
- **Frames.** `canvas_take(&c, &frame)` hands a `Frame` over (the compiled
  tables, the ops and their pixels: `Recorded_Frame` renamed, now that
  every canvas records; what a backend receives becomes `Backend_Frame`).
  `renderer_render(&r, &frame, output)` applies its ops and draws it;
  `renderer_apply` and `renderer_draw` are its two halves, for a caller
  that writes into images in between (decoded video, whose recorded YUV
  program then runs inside the draw). `renderer_draw` into a `vgg.Output`
  with a recorder records into the caller's recorder and does not submit,
  as `player_render` does, so a caller's own passes after it (motion blur,
  an NV12 conversion) share the submit. One canvas's frames render in the
  order taken; different canvases' frames in whatever order the caller
  plays them. `renderer_flush(&r, &c, output)` renders the canvas's frame
  as it stands: it lends the canvas's arrays to `renderer_apply` and
  `renderer_draw` and clears them after, the work of `canvas_take` plus
  `renderer_render` without swapping the arrays into a frame (which would
  double a direct canvas's peak array capacity). A direct canvas is a
  canvas whose caller renders at once, on the same path.
- **Keyed images** (`create_image_shared` now): a canvas logs a
  create-if-missing op under the key. The renderer keeps one entry per
  key, and a canvas's id for a keyed image is an alias that resolves by
  key: it holds the key and caches the entry's slot and generation,
  looking the key up again only when they no longer match, so a key
  released and made again serves the aliases canvases kept. Deleting a
  keyed id (`delete_image`) drops only that canvas's alias, never the key:
  one canvas's eviction or teardown can't pull a texture from another's
  queued frames. A keyed create either borrows stable pixels (immutable
  assets, no copy), copies them where the image builds mips or its rows
  have a stride (as now), or has no source at all: an empty keyed image,
  for state that several canvases share and the render writes. Two
  canvases naming one key with different infos is an error the apply
  returns, not a silent bind. `renderer_release(&r, key)` frees a key's
  backing at once, through the backend's delete, which waits for the GPU as
  `delete_image` does now; that no frame still to render uses it is the
  caller's to know, as with `shared_images_remove`, since the renderer
  can't see frames queued on recording threads. Releasing a key that was
  never made (or is already released) does nothing.
- **SVG and Lottie bitmaps.** `vgsvg.renderer_bind` and
  `vglottie.renderer_bind` make plain images by default, which
  `renderer_unbind` frees: a long-lived renderer (the preview, the svg and
  Lottie suites, an app that reloads documents) leaks nothing, and a
  document's freed pixels can't stay bound. Keyed bitmaps, shared by
  every canvas of a renderer, are an opt-in (`shared = true`) for callers
  whose renderer lives as long as the documents (onimite's render), keyed
  by a serial each document takes when it loads, never by its pixels'
  address, which the heap may hand to the next document. They go with
  `renderer_destroy`: svg and lottie don't expose the keys, so a shared
  bitmap lives as long as its renderer.
- **Borrowed textures** (`vgg.image_borrow_texture` now, which onimite's
  render/core.odin calls) are keyed: `vgg.borrow_texture(&r, key, texture,
  info)` binds or repoints a caller's texture under a key on the render
  thread, and a canvas names it with an empty keyed image of that key and
  info. The canvas has the image's info to draw it by (paint rows, image
  levels, render targets read it while recording). A new size or format
  is a new key: `realloc_image` on a keyed id is `.Unsupported_Operation`,
  and a caller resizing one deletes it (dropping its alias) and makes an
  empty keyed image under the new key, so the apply never allocates or
  frees a shared or borrowed backing on a canvas's behalf. The apply
  reports a key whose size or format doesn't match. No image belongs to
  the renderer alone, so there is no owner 0 and no `set_info`.
  `vgg.image_texture` takes the renderer instead of a canvas.
- **Sampling flags** (`.Nearest`, `.Repeat_X`, `.Repeat_Y`, `.Flip_Y`)
  belong to a canvas's entry for an image, not to its backing: both
  backends sample by the entry's flags (gpu/ reads the backing's now), so
  two canvases can sample one keyed image differently, and changing them
  touches no pixels. `vg.image_set_flags(c, id, flags)` changes them,
  logged like any image work; it replaces `vg.image_set_info`, and a size
  or format change stays `realloc_image`'s. onimite toggles `.Nearest` as
  a user zooms into a picture, whose pixels are written once, and a
  borrowed texture keeps its key across such a toggle. (Sampling state on
  the paint instead of the image is the other shape; it would change
  every image draw's API, so not in this step.)
- **A host's own pass** reads an image as the value it holds:
  `vg.image_pixels` gives its pixels to write on a backend with
  `memory_images` (onimite's CPU 3D), and `backing.handle` is its
  `gpu.Texture` on gpu/.
- **Programs** work the same way: per-owner ids, and an optional key so
  that canvases registering the same program make one backend program.
  `create_program` copies the desc's code and entry names into the frame,
  so a caller may free its shader bytes right after the call, as on a
  direct canvas now (a recording canvas borrows them until replay today).
  A keyed program keeps its first registration's `cpu` module, so a key
  is only for programs whose module outlives every canvas that registers
  it; others stay per canvas.
- **A canvas's end.** `renderer_release_canvas(&r, owner)` frees what one
  canvas made and didn't release (its images and programs, not keys it
  aliased). The caller promises that no frame of that owner renders after
  the call: frames recorded and dropped unplayed are fine, as their ops
  never applied. The owner is never handed out again, so a dead canvas's
  ids name nothing. A renderer that lives as long as its canvases (one per
  render) needs no `release_canvas`: `renderer_destroy` frees all of it.
- **Errors.** `renderer_render`, `renderer_apply` and `renderer_flush`
  return the first failure and, given a caller's slice, the ids of every
  image and program they couldn't make, with no allocation when nothing
  fails, instead of dropping them. A failed id is reported once and stays
  unbacked (draws of it draw nothing); it isn't retried each frame. A
  caller that reported creation errors at the call (onimite: codes and
  names) maps the failed ids back to its own records at the render.

**Feedback across builders** (onimite's lead mode; the user's call before
anyone builds it). Empty keyed images make the buffers shareable, and
frames playing in order put frame N's writes before N+1's reads. That is
necessary, not sufficient: every per-frame decision must become a function
of the frame index, not of a builder's state. That means keys independent
of the builder (program hash, occurrence, pass, parity, size), parity from
the frame, has_last and start-over decided without frame N-1's tree (or
building it), catch-up recorded once by the range's first builder, and
keys released only by the render loop. If any of those disagree between
builders the pixels are silently wrong, so: a proof of concept with frame
hashes against today's lead path first, and only if feedback renders are
measured build-bound.

**What goes:** `canvas_init_recording`; the image store's recording mode
and its branches (every canvas logs); `Player` and its procs;
`Shared_Images`; the recording-only program path; `vgg.image_texture` and
`vgg.image_borrow_texture` on a canvas; `vg.image_set_info` (a canvas
changes an image's size or format through `realloc_image`, and its
sampling flags through `vg.image_set_flags`).

**Costs to measure before keeping it:**
- A direct canvas's uploads go through its frame: `update_image` copies
  non-stable pixels into the frame, and the render uploads them from
  there, a second copy where a direct canvas makes one now. A direct
  caller can write with `renderer_update_image` on the render thread
  instead, one copy, as onimite's preview will for video frames (3.1 MB
  of I420 or 8.3 MB of RGBA per 1080p clip a frame otherwise).
- Peak memory more than the copy's time: the frame's pixels hold every
  non-stable upload of a frame at once until it renders, where a direct
  canvas uploaded each at once and let the caller reuse its buffer. To
  measure: odpdf's peak RSS on image-heavy pages, oui's uploads, Lottie's
  image assets. If it moves the needle: a stable upload for direct
  callers (the caller keeps the pixels alive until the render, nothing
  copied into the frame), or the software backend taking a whole image's
  bytes from the frame instead of copying them.
- Every canvas's setup changes: `renderer_init` and `defer
  renderer_destroy` beside `canvas_init` for a single-canvas caller, three
  lines, and `flush(&c)` becomes `renderer_flush(&r, &c)`. onimite
  estimates its port at 150-180 lines touched and 20-30 deleted; the
  removal is mostly ovg's.
- Non-keyed images stay one backing per canvas (onimite's frame-image
  pools, video images, feedback buffers, layer pools per builder): this
  step deduplicates keyed images and keyed programs, and the frame-image
  step after it the pools.
- The renderer's tables hold an entry per canvas id, as each player does
  now, minus the duplicates.

**Not in this step:**
- The layer pools as frame images the renderer allocates by lifetime (one
  pool for every canvas, not one per canvas). That is the memory step
  after this one, alongside caller-owned texture placement in oplat.
- Handing over the Scene instead of the compiled frame: compiling stays
  on the recording thread, where builders run it in parallel.

**Alternatives considered:**
- One store with a shared, locked table of global ids and image infos:
  every recording thread would take the lock to issue ids and to read
  infos, which paint images do per draw, and the table would be written
  by several threads.
- Images made only on the render thread (the Scene's earlier sketch:
  persistent ids the renderer's thread creates): recording threads would
  wait on the render thread, or queue to it, for every new image, and
  onimite's builders make images mid-frame (media decodes, frame images).
- Id ranges per canvas in one table (`[k*R, (k+1)*R)`): a fixed cap per
  canvas or a sparse table, where an owner field costs nothing.

**onimite's port, as the draft would have it** (its review, 2026-11-30):
- One renderer per render, on the loop thread, instead of a player per
  builder and a `Shared_Images`; the app's own canvas keeps its own
  renderer on the same `Gpu_Backend`. A renderer per render needs no
  `release_canvas`: it is destroyed after the builders are joined.
- Builders' canvases are made against it: the loop makes one target per
  builder (`renderer_target`) and `Build_Run` carries it.
- Its SVG and Lottie documents bind with `shared = true`, as its render's
  renderer outlives them; the preview's bind plain images.
- The loop calls `renderer_apply`, writes the video frames
  (`renderer_update_image`), then `renderer_draw` into its NV12 target's
  recorder, then its blur and conversion, then submits.
- The direct path (preview, frame commands) writes video frames with
  `renderer_update_image` on its thread, not through the canvas.
- On the CPU, the shared lock on the 3D tables is taken around the draw
  (onimite took it in `view3d_job_run_software` itself).
- Media and SVG/Lottie images stay keyed; evictions call
  `renderer_release`.
- render/core.odin's borrowed picture textures move to
  `vgg.borrow_texture` under keys, each named on the window canvas by an
  empty keyed image, keyed by a per-picture serial (a texture handle can
  be reused); its zoom's `.Nearest` toggle goes through
  `vg.image_set_flags`, keeping the pictures' pixels.
- Render-side writes use frame ids as they are.

The preview's direct renderers and `render_frame` keep working through
`renderer_flush`.

**Settled in review (2026-11-30, a pasted review of the draft):**
- Names: the renderer lives in core, with its procs in the flat namespace
  (`Renderer`, `renderer_render`, `renderer_apply`, `renderer_draw`,
  `renderer_flush`, `renderer_apply_canvas`, `renderer_create_image`,
  `renderer_target`, `renderer_release`,
  `renderer_release_canvas`, `renderer_screenshot`, `renderer_read_image`,
  `renderer_update_image`, `renderer_image_pixels`), as canvas_*, path_*
  and scene_* are. A package of its own (`ovg/renderer`) was decided and
  then dropped (the user, 2026-11-30): package ovg's own tests render,
  and a test importing a package that imports ovg is an import cycle Odin
  rejects. `Recorded_Frame` becomes `Frame`, and the backend's view of
  one `Backend_Frame`. The canvas stays in core too.
- Keyed images: borrowed stable pixels for immutable assets, empty
  keyed images for shared state the render writes, and the copy where
  mips or strides need one.
- The direct canvas's second copy: judged by peak memory as well as time,
  on image-heavy odpdf pages first.

**Settled in onimite's review (2026-11-30):** the apply/draw split loses
nothing of onimite's video, YUV program, 3D, blur or NV12 passes, given
that `renderer_update_image` copies before it returns, `renderer_draw`
doesn't submit and the backend stays the caller's; keyed deletes drop only
the alias, releasing an absent key does nothing, and aliases resolve by
key; several renderers may share a backend; keyed programs only where the
render owns the CPU side; `release_canvas` allows dropped frames and
leaves no stale ids (built by never reusing an owner); errors come back
from `renderer_flush` too, once per failed id.

**Settled in a second pasted review (2026-11-30):** borrowed textures are
keyed, so a canvas always has the info it draws by; the software
backend's image bytes are the renderer's (`renderer_image_pixels`);
SVG and Lottie bitmaps are plain images by default and keyed by a document
serial only on opt-in; `renderer_target` hands out one owner per call on
the render thread, so nothing is shared while recording; ids are 8 bytes.

**For the build** (from that review):
- The software backend indexes its images as one flat table
  (`images.entries.slots[id.key.idx]` in `sw_twins`, `sw_lend`,
  `sw_unlend`): with per-owner tables those passes index by owner and
  slot.
- `Program_Run` names its program by `Program_Id`, not a `u32` handle
  swapped in and out around the render, so the owner and generation
  survive.
- The builder's map to `Scene_Image_Id` is keyed by `Image_Backing`.

**Measured in the build (2026-12-01):** the direct canvas's second copy
moved the needle, so the direct path got its apply point. odpdf (05cabc9,
hayro's corpus, ported in scratch) rendered all 534 pages byte-identically
on the build, with its corpus time within noise (+0.4%), but its images
were held twice until each page drew: per-file peak RSS at 72 dpi rose by
a median of 0 and at most 6.1 MiB, and at 200 dpi by up to 55.6 MiB
(flate_predictor_bpc_1, 185.6 to 241.2 MiB, +30%; tile_clamp_bug +15.5,
issue391 +11.2). `renderer_apply_canvas(&r, &c)` applies what a canvas has
logged, early, on the render thread (the direct path's counterpart of
`canvas_take` then `renderer_apply`), so odpdf creates each image empty,
applies, and writes it with `renderer_update_image`: one copy, as before
the build. With that, and one more apply after a page's deletes (deletes
apply with the next work, so a page's images would otherwise live through
the next page's decoding), odpdf's pages stay byte-identical, its corpus
time is +0.3% (7 alternating rounds, load 3-4) and its peak RSS 147 MiB
against 148; at 200 dpi the worst files are within 0.4 MiB of before.
Pixels given to `create_image` still go through the frame, the one path
for a canvas recording on another thread. The alternative, the software
backend adopting whole-image uploads from the frame, was rejected: gpu/
would keep the copy, and the frame would carry per-upload blocks in the
software backend's alignment, allocated on the canvas's thread and freed
on the renderer's. `renderer_update_image` refuses a partial update of a
`Generate_Mipmaps` image, as `update_image` does.

**Decided (the user, 2026-11-30, from a pasted review):** feedback across
builders stays out of this build, with a proof of concept by frame hashes
only if feedback renders are measured build-bound; and odpdf's GPU and
software disagreements are fixed first, for a known-good parity and
odpdf baseline before this refactor touches the canvas, the image store,
both backends, svg, lottie and the tools.

## Decided in review

- **Patterns** are draw ranges outside `main`, with only `main` painted.
- **Box gradients** are removed: no app used them, only one of ovg's
  parity scenes, and a feathered rounded rectangle draws a UI shadow.
- **No `Luma16`** until a caller needs it: odpdf converts 16-bit samples to
  8 while decoding.
- **Kept shapes stay**, as `Scene_Path.shape`. Building grids per scene would
  give up the GPU's resident buffers and the 4 to 20 times faster zoomed-out
  levels that maps rely on; callers that don't use them (odpdf) leave it
  nil.

- **Every index is a one-based `*_Id` handle** (`Path_Id` through `Lut_Id`,
  and `Scene_Image_Id`), read as `table[id - 1]`: 0 is none for an optional
  one and a missing field, rejected by the check, for a required one.
- **Clips have a rectangle case** (`Clip_Rect`) beside paths and glyph
  runs.
- **Masks and patterns are in dependency order**, by position in `draws`:
  each names only those whose draws come before its own, so compiling is one
  forward pass and cycles can't be written, even through both tables.
- **Derived state stays out of the Scene**: image and target lifetimes,
  glyph-reuse keys and compiled rows are the backend's, worked out when it
  compiles a scene.
- **Glyph transforms are exact**: snapping is the caller's choice before it
  builds the Scene; reuse of coverage is internal to the backend.
- **Tests are against exact truth** (see "Correctness"), with parity on
  top; a difference from a reference renderer is documented, never matched
  by a path of its own.

## Open questions

1. **The `Player` replacement.** Drafted above ("The Player replacement"),
   for review with onimite and the user.
2. **Clips by path on the GPU.** Decided: a coverage image per clip,
   bounded to the draws it clips, read by texelFetch in the shape units (a
   one-bit stencil is aliased without multisampling, and would fail both
   the exact-coverage clip tests and parity). One atlas for every clip of
   a frame was built first and measured: 381 clips on a topographic map
   held 190 Mpx (1.9 GB) at once, so images go by lifetime instead. R8
   images, a quarter of the memory, wait for Gray8 render targets.
3. **Drawing into images.** Decided: A, and built (`Frame_Image`,
   `Target_Push`, `Target_Pop`; brackets begin where no clip or layer is
   open, for now). Apps draw into images every
   frame (`set_render_target`, `layer_image_begin`, pattern tiles) and read
   them later in the same frame, while a Scene draws into one target. The
   canvas can't build Scenes until a Scene can say "these draws go into
   that image". Two shapes:

   - **A. Targets inside one Scene** (recommended). A third kind of Scene
     image, `Frame_Image{width, height, format}`, is an image made for this
     render only: the backend allocates it and shares its memory by lifetime
     as it does layers, and nothing outlives the render. `Target_Push{image,
     origin, clear}` and `Target_Pop` bracket the draws that go into a
     store image or a frame image, in `main`, at their place. Inside, the
     drawing state starts afresh, as `layer_image_begin`'s does: no open
     clip or layer reaches in, pushes and pops balance within the
     bracket, and an image target keeps no velocity. A paint, a program
     channel or a filter's feImage may read a frame image only after its
     `Target_Pop`, which the check enforces (`Dependency_Order`), and a
     target can't be read inside its own bracket. Store images are read
     in draw order, so a frame can draw into one, read it, and draw into it
     again (feedback, as `Scene_Program` already does). One Scene stays one
     whole frame: the canvas builds one, a recorded frame crosses threads
     as one, and a backend plans every target's lifetime in one pass.
     Masks and pattern cells stay ranges outside `main`, rendered first; a
     frame image is their general form, and they may later become frame
     images drawn by a bracket.
   - **B. Several Scenes per frame**, each into one target, run in order:
     each Scene stays single-target and could compile in parallel. But the
     canvas would build a list of Scenes and split it at each target
     switch, images made for one render would have to be shared across
     them (or become store images, with no lifetime sharing), the
     cross-thread hand-off becomes an ordered graph, and `Scene_Program`
     already writes store images from inside one Scene's draws.

   Also decided with it, for the canvas as a builder:
   - Markers (`fill_markers`, `draw_markers`): a `Scene_Markers` draw
     naming a range of marker instances, as a run names its glyphs, so a
     backend keeps drawing them as one instanced batch.
   - Custom blend factors: removed instead. Nothing called
     `set_composite_blend_func` or its separate form outside one test, so
     a Scene blends by Porter-Duff operation and blend mode only.
   - Rotated scissors become `Clip_Path` (exact coverage, not the
     scissor's one-pixel ramp along each rotated axis). Scissors have a
     second difference: a canvas scissor set before `layer_push` also cuts
     the layer's drawing, while a Scene clip pushed before a layer cuts
     only its composite; the two differ where a blur or filter spreads
     across the scissor's edge. The builder keeps the canvas's meaning by
     putting the clip inside the layer as well, or the canvas takes the
     Scene's meaning. Decided: the builder keeps the canvas's meaning.
   - `filter_image`, `layer_backdrop_blur` and hairlines of kept shapes:
     done, as `Scene_Image_Filter`, `Scene_Backdrop_Blur` and a hairline
     `Scene_Stroke` of a kept path; markers as `Scene_Markers`.

## Device images (removal ledger)

Canvas-owned image tables, per-frame pixel-op replay, keyed image
aliases, `Pixel_View`, and `Image_Flag.Transient` are replaced by
backend-allocated device images (`Image_Maker`, `make_image`,
`image_destroy`) and internal per-frame targets/uploads in
`Backend_Frame`:

| removed API | replacement |
| --- | --- |
| `create_image`, `create_image_shared` | `Image_Maker` (`image_maker_init` / `make_image` / `image_maker_destroy`) on any thread, or `renderer_make_image` on the render thread |
| `create_image_empty`, `create_image_shared_empty` | `renderer_create_target` (or `Frame_Image` in a `Scene`) |
| `update_image`, `renderer_update_image`, `realloc_image` | whole-image `make_image(&m, src, flags, reuse)` with `reuse` from `image_reusable` (cycling a small ring of backings) |
| `delete_image`, `renderer_release` | `image_destroy` (any thread, once the last frame drawing the image is submitted) |
| `renderer_create_image` | `renderer_make_image` |
| `vgg.image_texture`, `vgg.image_store_texture` | a texture image's `backing.handle`, or track caller-owned `gpu.Texture` directly |
| `vgg.borrow_texture` | `vgg.wrap_texture` (the result is the `Image`) |
| `Pixel_View` | `Image` (device image) or `Frame_Image` (per-frame render target) |
| `Image_Flag.Transient` | internal per-frame targets (`Backend_Frame.frame_images`) / `Scene`'s `Frame_Image` |
| `Image_Flag.Nearest`, `.Repeat_X`, `.Repeat_Y`, `.Flip_Y`, `image_set_flags` | per-draw `Image_Sampling` / `Image_Repeat` / `flip_y` on `paint_image*`, `run_program` (`channel_sampling`, `channel_repeat`), and `Scene_Image_Paint` |
| `Image_Id`, `Device_Image`, `Backend_Image`, the renderer's image table | `Image`: one value (info, backing, upload point), made and destroyed from any thread |
| `image_publish` | none: `make_image`'s result is drawn as it is |
| `image_replace` | make the next image (`reuse` from `image_reusable` for a stream) and draw that; the caller's own slot holds the current one |
| stale-handle skip (a frame drawing a replaced or destroyed id drew nothing) | none: drawing a destroyed image is the caller's bug; keep it until its last frame is submitted |
| `renderer_destroy` freeing published images | the caller destroys its images |
| `run_external`, `External_Proc`, `Cmd_Run_External`, `Scene_External` | none: the host drives its own passes between ovg frames (one frame into a device image, the host's pass on its own recorder or the same lanes, then the frame that draws it) |
| `Program_Cpu_Proc` + `cpu_user` | `Program_Desc.cpu: ^oksl.Module`; the software backend runs it in bands on the render's lanes |
| `Software_Backend.pool` | lanes: call `renderer_draw` / `renderer_render` / `renderer_flush` from every lane of a lane program (oplat `work`); a plain thread draws alone |
| `svg.renderer_bind(..., ^vg.Canvas, ...)` / `lottie.renderer_bind(..., ^vg.Canvas, ...)` | `svg.renderer_bind(..., ^vg.Renderer, ...)` / `lottie.renderer_bind(..., ^vg.Renderer, ...)` (and matching `renderer_unbind` / `renderer_destroy`) |
