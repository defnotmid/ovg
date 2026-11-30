// What a unit reads under oplat's layout (oksl's .Oplat; oplat's
// GPU_LAYOUT.md): the fields of one push block `ovg_push`. Its pointers
// reach the frame's tables and the shapes' words; its handles are the
// draw's two textures and their samplers. Both backends put it ahead of the
// unit, after its #defines:
// - the gpu backend (gpu/): a unit and the vertex shader that draws it
//   declare it, and the vertex shader pulls its quad or instance by
//   gl_VertexID. The Odin side is gpu/'s Quad_Draw and Shape_Draw.
// - the software backend (CPU): oksl's CPU program has no vertex stage, so
//   what the vertex shader works out for a quad or an instance is in the
//   push block itself, set per call: a shape's uv, data, state and the map
//   from drawing coordinates to its shape units; a quad's map to its
//   texture coordinates and its block. `view`, which only a vertex shader
//   reads, isn't, which keeps the block within oksl's PUSH_MAX_BYTES.

// A shape instance (ovg Shader_Instance) and its motion (Shader_Motion), as
// shapes.glsl describes them.
struct Shape_Instance {
    vec4 m;
    vec4 t;
    vec4 bounds;
    vec4 uv;
    uvec4 data;
    vec4 clip;
    uvec4 state;
};

struct Shape_Motion {
    vec4 velocity;
    vec4 offset;
};

#if defined(QUAD_UNIT) && defined(CPU)
push Quad_Draw {
    // ftcoord at a pixel: gl_FragCoord.xy * quad_tc.xy + quad_tc.zw.
    vec4 quad_tc;
    // The quad's block (Q), a vec4 index into `paints`.
    uint block;
    texture2D tex;
    sampler tex_smp;
    texture2D glyphtex;
    sampler glyph_smp;
    readonly vec4* paints;
} ovg_push;
#elif defined(QUAD_UNIT)
// A quad: its corners in drawing coordinates (x0, y0, x1, y1), its texture
// coordinates at those corners, and its block (Q), a vec4 index into
// `paints`.
struct Quad_Row {
    vec4 rect;
    vec4 uv;
    uint block;
};

push Quad_Draw {
    readonly Quad_Row* quads;
    readonly vec4* paints;
    // Target size (xy) and the drawing coordinates of its top-left pixel (zw).
    vec4 view;
    texture2D tex;
    sampler tex_smp;
    texture2D glyphtex;
    sampler glyph_smp;
} ovg_push;
#elif defined(CPU)
push Shape_Draw {
    // The instance's uv, data and state row (shapes.glsl's fuv, fdata and
    // fstate).
    vec4 uv;
    uvec4 data;
    // ovg.Transform2D {a, b, c, d, e, f} from drawing coordinates to shape
    // units: rc_linear (a, b, c, d), rc_offset (e, f).
    vec4 rc_linear;
    vec2 rc_offset;
    uint state;
    texture2D tex;
    sampler tex_smp;
    texture2D glyphtex;
    sampler glyph_smp;
    // The frame's instances, or a group's records.
    readonly Shape_Instance* instances;
    readonly vec4* paints;
    // The shape's words (curves.FORMAT), or a group's.
    readonly uint* shapes;
    // The draws' states, five vec4 a row.
    readonly vec4* states;
    // Row for row with `instances`; read by the motion variants only.
    readonly Shape_Motion* motions;
} ovg_push;
#else
push Shape_Draw {
    // The frame's instances, then its groups' records.
    readonly Shape_Instance* instances;
    readonly vec4* paints;
    // The shape store's words (curves.FORMAT).
    readonly uint* shapes;
    // The draws' states, five vec4 a row.
    readonly vec4* states;
    // Row for row with `instances`; read by the motion variants only.
    readonly Shape_Motion* motions;
    vec4 view;
    texture2D tex;
    sampler tex_smp;
    texture2D glyphtex;
    sampler glyph_smp;
} ovg_push;
#endif
