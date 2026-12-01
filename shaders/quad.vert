// ovg's vertex shader for quads (clears, filters, the motion passes), in
// GLSL ES 3.0 as oksl compiles it. Every vertex names its paint, a row of
// the fragment shaders' `paints`.
//
// oplat's clip space is +Y up with the framebuffer's first row at the top
// (GPU_LAYOUT.md), so y = 0 is the top in every target and images stay
// top-down. Quads are rows of `ovg_push.quads` (push.glsl), six vertices
// each.

layout(location = 0) out vec2 ftcoord;
layout(location = 1) out vec2 fpos;
// The quad's block (not written for units whose fragment stage doesn't read
// it: NO_FPAINT).
#ifndef NO_FPAINT
layout(location = 2) flat out uint fpaint;
#endif

void main() {
    // Two triangles: (0,0) (1,0) (1,1), (0,0) (1,1) (0,1).
    Quad_Row q = ovg_push.quads[uint(gl_VertexID) / 6u];
    uint k = uint(gl_VertexID) % 6u;
    bool cx = k == 1u || k == 2u || k == 4u;
    bool cy = k == 2u || k == 4u || k == 5u;
    vec2 vertex = vec2(cx ? q.rect.z : q.rect.x, cy ? q.rect.w : q.rect.y);
    vec2 tcoord = vec2(cx ? q.uv.z : q.uv.x, cy ? q.uv.w : q.uv.y);
    uint paint = q.block;
    ftcoord = tcoord;
    fpos = vertex;
#ifndef NO_FPAINT
    fpaint = paint;
#endif
    vec2 p = vertex - ovg_push.view.zw;
    gl_Position = vec4(2.0 * p.x / ovg_push.view.x - 1.0, 1.0 - 2.0 * p.y / ovg_push.view.y, 0.0, 1.0);
}
