// What a unit and its vertex shader read under oplat's gpu/ layout (OPLAT;
// oplat's GPU_LAYOUT.md): the fields of one push block `ovg_push`, which both
// stages declare. Its pointers reach the frame's tables in the backend's
// frame memory and the shape store; its handles are the draw's two
// textures and their samplers. The gpu backend (gpu/) prepends it, after
// the unit's #defines; the Odin side is its Quad_Draw and Shape_Draw.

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

#ifdef QUAD_UNIT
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
