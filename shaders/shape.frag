// Shape instances, after common.glsl, curves.glsl and shapes.glsl: the
// coverage of the pixel from the instance's curves through its paint, as
// the edge coverage of a path's vertices. Fills and hairlines draw in one
// draw, in order. SHAPE_BOX: instances without rotation or skew (the
// pixel's footprint a box), a leaner shader than the parallelogram one, so
// it runs with more waves. MOTION: a target with a velocity twin.
// SHAPE_INSIDE (the software backend's): pixels inside the fill, covered
// whole, with no coverage work.

// A hairline (ovg hairline_shape) is the shape's outline drawn fdata.z's
// width in pixels wide under any transform. The width is a positive normal
// float and a fill's fdata.z its flags (under 8), so the float's exponent
// bits tell them apart.
bool shape_is_hairline(uint z) {
    return (z & 0x7f800000u) != 0u;
}

void main() {
    shape_clip();
    paint_index = fdata.y;
    state_index = fstate;
    // The clip first: a pixel it cuts away takes no curve work.
    float clipped = clip_coverage();
    if (clipped < 1.0 / 510.0) {
        discard;
    }
    float coverage;
    uint flags = fdata.z;
#ifdef SHAPE_INSIDE
    // The software backend's pixels inside a fill whose footprint no piece
    // reaches (sw_coverage): covered whole.
    coverage = 1.0;
#else
    if (shape_is_hairline(fdata.z)) {
        coverage = curves_hairline(fdata.x, rc, fuv.xy, fuv.zw, uintBitsToFloat(fdata.z));
        flags = 0u;
    } else if ((fdata.z & 2u) != 0u) {
        // Aliased: the winding a 64th of a pixel right of and below the
        // centre, so an edge through the centre itself (common when pixel
        // art is scaled by a fraction) falls the same side in every shape,
        // whatever each one's rounding.
        int w = curves_winding(fdata.x, rc + (fuv.xy + fuv.zw) / 64.0);
        coverage = curves_fill_inside(w, shape_rule(fdata.z)) ? 1.0 : 0.0;
    } else {
        vec2 sc_rc = rc;
#ifdef SHAPE_BOX
        vec2 sc_uv = vec2(abs(fuv.x), abs(fuv.w));
#else
        vec4 sc_uv = fuv;
#endif
#ifdef CPU
        if (S(4).w != 0.0) {
#else
        if ((fdata.z & 8u) != 0u) {
#endif
            vec4 box = S(5);
            vec2 p0 = fpos - 0.5;
            vec2 p1 = fpos + 0.5;
            if (!(p0.x >= box.x && p0.y >= box.y && p1.x <= box.z && p1.y <= box.w)) {
                vec2 lo = max(p0, box.xy);
                vec2 hi = min(p1, box.zw);
                vec2 sw = max(vec2(0.0), hi - lo);
                float sc_area = sw.x * sw.y;
                if (sc_area < 1.0 / 510.0) {
                    discard;
                }
                clipped *= sc_area;
                if ((fdata.z & 4u) == 0u) {
                    vec2 dpos = 0.5 * (lo + hi) - fpos;
                    sc_rc = rc + dpos.x * RC_LINEAR.xy + dpos.y * RC_LINEAR.zw;
#ifdef SHAPE_BOX
                    sc_uv *= sw;
#else
                    sc_uv = vec4(fuv.xy * sw.x, fuv.zw * sw.y);
#endif
                }
            }
        }
#ifdef SHAPE_BOX
        coverage = curves_coverage(fdata.x, sc_rc, sc_uv, shape_rule(fdata.z));
#else
        coverage = curves_coverage_affine(fdata.x, sc_rc, sc_uv.xy, sc_uv.zw, shape_rule(fdata.z));
#endif
    }
#endif
    // A clip narrows the shape: its coverage is part of the draw's.
    coverage *= clipped;
    // Below half an 8-bit step the pixel is left alone: rounding leaves such
    // slivers where the shape is absent, and a blend like Copy would clear
    // them.
    if (coverage < 1.0 / 510.0) {
        discard;
    }
    vec4 c = fill_color(shader_type(), fpos);
    float op = opacity();
    float m = min(1.0, shape_ease(flags, coverage));
#ifdef SHAPE_INSIDE
    m *= scissor_mask(fpos);
#else
#ifdef CPU
    if (S(4).w == 0.0 || shape_is_hairline(fdata.z) || (fdata.z & 2u) != 0u) {
        m *= scissor_mask(fpos);
    }
#else
    if ((flags & 16u) == 0u) {
        m *= scissor_mask(fpos);
    }
#endif
#endif
    c = c * op * m;
    color = c;
#ifdef MOTION
    motion = motion_over(fdata.w & 0x7fffffffu, fpos, c.a, vec4(0.0));
#endif
}
