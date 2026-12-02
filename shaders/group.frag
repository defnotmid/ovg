// A group (ovg Cmd_Draw_Shapes.group), after common.glsl, curves.glsl and
// shapes.glsl: a record over its instances' bounds, in cells (rc: cell
// units; fdata: its grid's word offset in `shapes`, the tint's paint row and
// the first instance). Each pixel composites the instances its cell lists,
// in order, each shaded as shape.frag would (its paint under its state),
// source-over, then takes the tint. MOTION: the members' motion accumulates beside their colour and
// composites as a layer's, the tint's alpha its opacity.

void main() {
#ifdef MOTION
    vec4 mo = vec4(0.0);
#endif
    shape_clip();
    uvec2 cl = group_cell(fdata.x);
    uint at = cl.x;
    uint lists = cl.y;
    vec4 acc = vec4(0.0);
    for (uint k = WORD(at); k < WORD(at + 1u); k++) {
        uint index = fdata.z + WORD(lists + k);
        Shape_Instance s = MEMBER(index);
        vec2 r;
        if (!member_point(s, r)) {
            continue;
        }
        paint_index = s.data.y;
        state_index = s.state.x;
        int rule = shape_rule(s.data.z);
        float coverage;
        if ((s.data.z & 2u) != 0u) {
            int w = curves_winding(s.data.x, r + (s.uv.xy + s.uv.zw) / 64.0);
            coverage = curves_fill_inside(w, rule) ? 1.0 : 0.0;
        } else {
            vec2 r_sub = r;
            vec4 uv_sub = s.uv;
            float sc_area = 1.0;
#ifdef CPU
            if (S(4).w != 0.0) {
#else
            if ((s.data.z & 8u) != 0u) {
#endif
                vec4 box = S(5);
                vec2 p0 = fpos - 0.5;
                vec2 p1 = fpos + 0.5;
                if (!(p0.x >= box.x && p0.y >= box.y && p1.x <= box.z && p1.y <= box.w)) {
                    vec2 lo = max(p0, box.xy);
                    vec2 hi = min(p1, box.zw);
                    vec2 sw = max(vec2(0.0), hi - lo);
                    sc_area = sw.x * sw.y;
                    if (sc_area < 1.0 / 510.0) {
                        continue;
                    }
                    if ((s.data.z & 4u) == 0u) {
                        vec2 dpos = 0.5 * (lo + hi) - fpos;
                        float det = s.m.x * s.m.w - s.m.z * s.m.y;
                        r_sub = r + vec2(s.m.w * dpos.x - s.m.z * dpos.y, s.m.x * dpos.y - s.m.y * dpos.x) / det;
                        uv_sub = vec4(s.uv.xy * sw.x, s.uv.zw * sw.y);
                    }
                }
            }
            if (s.m.y == 0.0 && s.m.z == 0.0) {
                coverage = curves_coverage(s.data.x, r_sub, vec2(abs(uv_sub.x), abs(uv_sub.w)), rule) * sc_area;
            } else {
                coverage = curves_coverage_affine(s.data.x, r_sub, uv_sub.xy, uv_sub.zw, rule) * sc_area;
            }
        }
        coverage *= clip_coverage();
        if (coverage < 1.0 / 510.0) {
            continue;
        }
        vec4 c = fill_color(shader_type(), fpos);
        float op = opacity();
        float m = min(1.0, shape_ease(s.data.z, coverage));
#ifdef CPU
        if (S(4).w == 0.0 || (s.data.z & 2u) != 0u) {
            m *= scissor_mask(fpos);
        }
#else
        if ((s.data.z & 16u) == 0u) {
            m *= scissor_mask(fpos);
        }
#endif
        c = c * op * m;
        acc = c + acc * (1.0 - c.a);
#ifdef MOTION
        mo = motion_over(index, fpos, c.a, mo);
#endif
    }
    if (acc.a < 1.0 / 510.0) {
        discard;
    }
    // The tint: a paint of the group's own, under no state (its members
    // carry theirs).
    paint_index = fdata.y;
    vec4 tint = fill_color(shader_type(), fpos);
    color = acc * tint;
#ifdef MOTION
    motion = twin_composite(mo, acc.a, tint.a);
#endif
}
