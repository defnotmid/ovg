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
Scene_Image_Id :: distinct u32 // images[id - 1]: a Scene_Image, not the store's Image_Id
```

Zero is never a row. For an optional handle (a mask, a stroke style, a
motion, a transfer table) it means none, so a `Draw{}` has none of them. For
a required one (a draw's path, transform, paint or run) it means the field
was left out, which the check at compile time rejects instead of drawing
row 0. Distinct types also keep a path handle from being passed where a
transform is wanted. `Image_Id` keeps its own form (a slot key), as today.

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
	images:     [dynamic]Scene_Image,   // a persistent Image_Id or a borrowed view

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
	filters:           [dynamic]Scene_Filter,     // a filter graph: ranges of the four below, region, sRGB
	filter_primitives: [dynamic]Filter_Primitive,
	filter_refs:       [dynamic]Filter_Ref,       // merge inputs
	filter_values:     [dynamic]f32,              // transfer tables, convolution kernels
	filter_images:     [dynamic]Scene_Image_Id,   // feImage inputs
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
area-averaged when minified (today's mipmaps). The interpolate hint PDF
carries maps to it.

### Images

```odin
Scene_Image :: union {
	Image_Id,          // persistent: in the backend's store, for UI assets and GPU textures
	Pixel_View,        // borrowed for this render: format, data, width, height, stride
	Frame_Image,       // made for this render: width, height, RGBA8_Premul or RGBA16F
}
```

An image paint says how it reads its image: sampled (`Linear`, `Nearest`,
`Area`) and repeated along X, Y or both (clamped otherwise). Every paint of
one image reads it the same way, and a store image's flags must say it.

A frame image is drawn by `Target_Push` / `Target_Pop` brackets in `main`
(see Drawing into images) and read only after one: the backend allocates it
and shares its memory by lifetime, and nothing of it outlives the render.

Formats say what they mean (today's Gray8 samples as an alpha mask, and a
caller with an opaque grey scan stores it as RGBA, 4 times larger):

| format | samples as |
| --- | --- |
| `RGBA8_Premul` | as stored |
| `RGBA8_Straight` | premultiplied after sampling. Level 0 is filtered as stored, as a GPU sampler does; mip levels are built with colour weighted by alpha, so minified edges have no fringes |
| `Luma8` | (g, g, g, 1): a texture-type branch, as Gray8's mask is today |
| `Alpha8` | (1, 1, 1, a), so a stencil takes the paint's colour, as Gray8 does today |
| `RGBA16F` | as stored (layers, HDR) |

A `Pixel_View` is valid until the render that reads it returns. The caller
doesn't write it in between, and nothing is copied into a store. The GPU
backend uploads what a scene's views refer to as part of compiling it; the
CPU reads them in place. That is the frame-scoped borrow onimite didn't need
and odpdf does: its images are decoded per page, drawn, then dropped.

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
	External,    // the host's callback (today's run_external, 3D interop)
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
  draws' scissor, which ramps over one pixel there, so each pixel's
  coverage is its overlap with the rectangle, exactly; inside a layer the
  scissor is the draws' own, so the layer still starts unclipped. One that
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

A layer carries a blur (a standard deviation) and a filter graph
(`Filter_Id`, none: 0), both in the user space of its transform
(`Layer_Push.transform`), as `Layer_Params` takes them under the current
transform. A graph is a `Scene_Filter` row: ranges of `filter_primitives`,
`filter_refs`, `filter_values` and `filter_images`, its region and whether
it works in sRGB. A primitive's merge inputs, kernel or transfer values and
feImage index into its own graph's ranges, so a graph is rows and ranges,
with no pointer, and two layers may share one. The filter code is today's:
the layer's image runs through it. A filtered or blurred layer is isolated
and composites source-over (an SVG filter makes a group), with any blend
mode and mask.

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
Scene image row holding an `Image_Id`, RGBA8 or RGBA16F) at its place in the
draw list: its uniform block a range of `bytes`, up to four channels (Scene
image rows, 0 for none), its flags. Clips, transforms and layers don't apply
to it; later draws read its output. `External` calls the host's procedure
with its pointer at its place, between the draws before and after it. Both
are today's `run_program` and `run_external`; the pointer is the one thing
in a Scene a backend doesn't own, and it must outlive the render.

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
  `Image_Id`s that the renderer's thread creates.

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

**Images the canvas makes.** `layer_image_begin` and `layer_pattern_begin`
return an `Image_Id` the caller paints with at once, while the Scene names
a `Frame_Image` row. They return a virtual id (as layer stand-ins are
today), which the builder maps to the frame image when a paint, a program
channel or a filter names it; a pattern tile is a frame image read nearest
and repeating. `set_render_target(img)` is a bracket into a store image. An
image operation while a bracket is open (`filter_image`, `run_program`,
`run_external`, which ignore the target anyway) closes the bracket and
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
  `.Oplat` compile for both backends.

- `Paint_Slot` and `paint_gen`'s slot use: sharing a paint across canvas
  calls. A caller that shares paints builds a Scene (`draw_scene`), which
  names each paint once. `paint_gen` stays only if the state row cache
  still needs it.
- Recording canvases (`canvas_init_recording`, `canvas_take`,
  `Recorded_Frame`), `Player` and `Shared_Images`: a Scene is the frame
  handed to another thread. onimite's frame recording and feedback
  simulation move first.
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

1. **The `Player` replacement.** onimite records on one thread and plays on
   another today. A Scene handed across threads covers it, but its images
   created on the recording side need the same ordering rule players use.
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
