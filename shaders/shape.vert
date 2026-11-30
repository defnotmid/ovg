// ovg's vertex shader for shape instances and groups, in GLSL ES 3.0 as
// oksl compiles it: a quad over the instance's bounds, grown by a pixel. A
// draw of N instances is 6 N vertices from 6 times its first, and
// gl_VertexID counts the draw's first vertex in, so gl_VertexID / 6 is the
// instance's row in `ovg_push.instances` (push.glsl: the frame's instances,
// then its groups' records).

// Shape units.
layout(location = 0) out vec2 rc;
// Drawing coordinates.
layout(location = 1) out vec2 fpos;
layout(location = 2) flat out vec4 fuv;
// The instance's data, its w the instance's index, with bit 31 set when its
// quad reaches out of its scissor.
layout(location = 3) flat out uvec4 fdata;
// The instance's state row.
layout(location = 4) flat out uint fstate;

void main() {
    uint id = uint(gl_VertexID) / 6u;
    // Two triangles: (0,0) (1,0) (1,1), (0,0) (1,1) (0,1).
    uint k = uint(gl_VertexID) % 6u;
    Shape_Instance s = ovg_push.instances[id];
    float cx = (k == 1u || k == 2u || k == 4u) ? 1.0 : 0.0;
    float cy = (k == 2u || k == 4u || k == 5u) ? 1.0 : 0.0;
    vec2 epp = s.t.zw;
    vec2 r = vec2(mix(s.bounds.x - epp.x, s.bounds.z + epp.x, cx), mix(s.bounds.y - epp.y, s.bounds.w + epp.y, cy));
    vec2 d = vec2(s.m.x * r.x + s.m.z * r.y + s.t.x, s.m.y * r.x + s.m.w * r.y + s.t.y);
    rc = r;
    fpos = d;
    fuv = s.uv;
    // Whether any corner of the quad lies outside the scissor.
    vec2 lo = vec2(s.bounds.x - epp.x, s.bounds.y - epp.y);
    vec2 hi = vec2(s.bounds.z + epp.x, s.bounds.w + epp.y);
    vec2 c0 = vec2(s.m.x * lo.x + s.m.z * lo.y, s.m.y * lo.x + s.m.w * lo.y) + s.t.xy - ovg_push.view.zw;
    vec2 ex = vec2(s.m.x * (hi.x - lo.x), s.m.y * (hi.x - lo.x));
    vec2 ey = vec2(s.m.z * (hi.y - lo.y), s.m.w * (hi.y - lo.y));
    vec2 qmin = min(min(c0, c0 + ex), min(c0 + ey, c0 + ex + ey));
    vec2 qmax = max(max(c0, c0 + ex), max(c0 + ey, c0 + ex + ey));
    bool cut = any(lessThan(qmin, s.clip.xy)) || any(greaterThan(qmax, s.clip.zw));
    fdata = uvec4(s.data.xyz, id | (cut ? 0x80000000u : 0u));
    fstate = s.state.x;
    vec2 p = d - ovg_push.view.zw;
    gl_Position = vec4(2.0 * p.x / ovg_push.view.x - 1.0, 1.0 - 2.0 * p.y / ovg_push.view.y, 0.0, 1.0);
}
