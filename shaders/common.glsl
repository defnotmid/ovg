// What every fragment shader of ovg's backends shares, in GLSL ES 3.0 as
// oksl compiles it: the paints and the paint's colour. Each backend
// compiles each unit with this ahead of it (oksl's Options.prelude): the
// gpu backend under oplat's layout (OPLAT), the software backend for oksl's
// CPU program in oksl's default layout.
//
// A shape draw's paint is a row of `paints`, five vec4 (ovg.Params packed
// by ovg.pack_paint_row), so draws with different paints share one draw
// call. A quad unit (QUAD_UNIT: clears, filters, the motion passes) reads
// its block instead: on the GPU the vec4s of `paints` from its index on,
// after the frame's rows; on the CPU a uniform. In the default layout a
// unit's samplers and storage buffers are loose, and the software backend
// binds them in declaration order: `tex`, `glyphtex`, then `paints` and the
// shape units' buffers (shapes.glsl). Under oplat's layout (OPLAT) they are
// fields of the unit's push block `ovg_push` instead (gpu.glsl): the macros
// below name either.

const int FILL_GRADIENT = 0;
const int FILL_IMAGE = 1;
const int FILL_IMAGE_LUMINANCE = 2;
const int FILL_IMAGE_GRADIENT = 3;
const int FILTER_IMAGE = 4;
const int FILL_COLOR = 5;
const int FILL_GRADIENT_CONIC = 8;
const int FILL_IMAGE_GRADIENT_CONIC = 9;
const int FILL_IMAGE_BOUNDED = 23;
const int FILTER_COLOR_MATRIX = 10;
const int FILTER_BLEND = 11;
const int FILTER_COMPOSITE = 12;
const int FILTER_COLOR_SPACE = 13;
const int FILTER_COMPONENT_TRANSFER = 14;
const int FILTER_MORPHOLOGY = 15;
const int FILTER_LIGHTING = 16;
const int FILTER_TILE = 17;
const int FILTER_DISPLACEMENT = 18;
const int FILTER_CONVOLVE = 19;
const int FILTER_TURBULENCE = 20;
const int FILTER_BLOOM_BRIGHT = 21;
const int FILTER_BLOOM_ADD = 22;

const float TAU = 6.28318530717958647692528676655900577;

#ifdef OPLAT
#define TEX_LOD(p, l) textureLod(ovg_push.tex, ovg_push.tex_smp, p, l)
#define TEX_FETCH(p) texelFetch(ovg_push.tex, p, 0)
#define GLYPH_LOD(p, l) textureLod(ovg_push.glyphtex, ovg_push.glyph_smp, p, l)
#define GLYPH_FETCH(p) texelFetch(ovg_push.glyphtex, p, 0)
#define PAINT_ROW(i) ovg_push.paints[i]
#else
uniform sampler2D tex;
uniform sampler2D glyphtex;
#define TEX_LOD(p, l) textureLod(tex, p, l)
#define TEX_FETCH(p) texelFetch(tex, p, 0)
#define GLYPH_LOD(p, l) textureLod(glyphtex, p, l)
#define GLYPH_FETCH(p) texelFetch(glyphtex, p, 0)
#define PAINT_ROW(i) paints.rows[i]
#endif

// The fragment's paint row, or its quad block's first vec4 (set by each
// unit's main).
uint paint_index;

vec4 apply_tt(vec4 color, int tt) {
    if (tt == 1) return vec4(color.xyz * color.w, color.w);
    if (tt == 2) return vec4(color.x);
    return color;
}

#if defined(QUAD_FLAT_UNIFORMS)
// The software backend's quads (filters, the motion composite): their one
// block, a uniform.
uniform vec4 quad_paint[14];
vec4 Q(int i) { return quad_paint[i]; }
#elif defined(QUAD_UNIT)
#ifndef OPLAT
layout(std430) readonly buffer Paints { vec4 rows[]; } paints;
#endif
vec4 Q(int i) { return PAINT_ROW(paint_index + uint(i)); }
#else
#ifndef OPLAT
layout(std430) readonly buffer Paints { vec4 rows[]; } paints;
#endif
vec4 P(int i) { return PAINT_ROW(paint_index * 5u + uint(i)); }

// The paint row (ovg.pack_paint_row): the matrix's linear part (row 0),
// its translation, flags and mip level (row 1), the inner and outer
// colours, and a radial gradient's radii and focal centre or an image's
// size (row 4). The flags: shader type in bits 0-4, texture type 5-6,
// spread 7-8, Gradient_Clip 9-11, focal 12, radial 13.
int paint_flags() { return int(P(1).z); }
int shader_type() { return paint_flags() & 31; }
int tex_type() { return (paint_flags() >> 5) & 3; }
vec4 inner_col() { return P(2); }
vec4 outer_col() { return P(3); }

// Drawing coordinates into the paint's space.
vec2 paint_point(vec2 p) {
    return vec2(P(0).x * p.x + P(0).z * p.y + P(1).x, P(0).y * p.x + P(0).w * p.y + P(1).y);
}

vec4 apply_tex_type(vec4 color) {
    return apply_tt(color, tex_type());
}

// SVG spreadMethod: 0 pad, 1 reflect, 2 repeat.
float spread_t(float t) {
    int s = (paint_flags() >> 7) & 3;
    if (s == 1) {
        float m = t - 2.0 * floor(t * 0.5);
        return m > 1.0 ? 2.0 - m : m;
    }
    if (s == 2) return t - floor(t);
    return clamp(t, 0.0, 1.0);
}

// Two-point conical (focal) radial gradient: the largest t whose circle,
// from the focal circle (focal, fr) to the outer one (origin, r), passes
// through pt with a radius >= 0, and 1 where one does (else 0, with SVG's
// nearest t).
vec2 focal_t(vec2 pt) {
    float r = P(4).x;
    float fr = P(4).y;
    vec2 f = P(4).zw;
    vec2 cd = -f;
    float dr = r - fr;
    vec2 pd = pt - f;
    float a = dot(cd, cd) - dr * dr;
    float b = dot(pd, cd) + fr * dr;
    float c = dot(pd, pd) - fr * fr;
    if (abs(a) < 1e-6) {
        if (abs(b) <= 1e-12) return vec2(0.0, 0.0);
        float t = c / (2.0 * b);
        return vec2(t, fr + t * dr >= 0.0 ? 1.0 : 0.0);
    }
    float d = b * b - a * c;
    float sq = sqrt(max(d, 0.0));
    float hi = a > 0.0 ? (b + sq) / a : (b - sq) / a;
    if (fr + hi * dr >= 0.0) return vec2(hi, d >= 0.0 ? 1.0 : 0.0);
    float lo = a > 0.0 ? (b - sq) / a : (b + sq) / a;
    return vec2(lo, d >= 0.0 && fr + lo * dr >= 0.0 ? 1.0 : 0.0);
}

// The gradient's t at fpos after the spread, and 0 where the paint's
// Gradient_Clip (before the start, after the end, outside the cone)
// leaves it unpainted, else 1. A linear gradient's t is the paint space's
// x; a one-centre radial's (|p| - r0) / width (row 4 .xy).
vec2 gradient_t(vec2 fpos) {
    vec2 pt = paint_point(fpos);
    int flags = paint_flags();
    int clip = (flags >> 9) & 7;
    float t;
    bool hit = true;
    if ((flags & (1 << 12)) != 0) {
        vec2 ft = focal_t(pt);
        t = ft.x;
        hit = (clip & 4) == 0 || ft.y != 0.0;
    } else if ((flags & (1 << 13)) != 0) {
        t = (length(pt) - P(4).x) / P(4).y;
    } else {
        t = pt.x;
    }
    if ((clip & 1) != 0 && t < 0.0) hit = false;
    if ((clip & 2) != 0 && t > 1.0) hit = false;
    return vec2(spread_t(t), hit ? 1.0 : 0.0);
}

float conic_fraction(vec2 fpos) {
    vec2 pt = paint_point(fpos);
    return (-atan(pt.x, pt.y) / TAU) + 0.5;
}

// The level an image paint samples (Params.image_lod, made on the CPU once
// a paint): what a GPU's derivatives pick. A texture without levels reads
// level 0 at any lod.
float image_lod() { return P(1).w; }

// An image paint's texture coordinates at fpos: its units over its size.
vec2 image_point(vec2 fpos) {
    return paint_point(fpos) / P(4).xy;
}

// The paint's colour at `fpos` for the fill types (gradients, images, solid
// colours). Gradient ramps are sampled at level 0.
vec4 fill_color(int type, vec2 fpos) {
    if (type == FILL_GRADIENT) {
        vec2 g = gradient_t(fpos);
        return mix(inner_col(), outer_col(), g.x) * g.y;
    } else if (type == FILL_IMAGE_GRADIENT) {
        // The ramp is the stops; inner_col carries the paint's alpha.
        vec2 g = gradient_t(fpos);
        return TEX_LOD(vec2(g.x, 0.0), 0.0) * (inner_col() * g.y);
    } else if (type == FILL_IMAGE) {
        return apply_tex_type(TEX_LOD(image_point(fpos), image_lod())) * inner_col();
    } else if (type == FILL_GRADIENT_CONIC) {
        return mix(inner_col(), outer_col(), conic_fraction(fpos));
    } else if (type == FILL_IMAGE_GRADIENT_CONIC) {
        return TEX_LOD(vec2(conic_fraction(fpos), 0.0), 0.0) * inner_col();
    } else if (type == FILL_IMAGE_LUMINANCE) {
        // A premultiplied image's luminance (Shader_Type.Fill_Image_Luminance).
        vec3 w = tex_type() == 1 ? vec3(0.3, 0.59, 0.11) : vec3(0.2125, 0.7154, 0.0721);
        return vec4(clamp(dot(TEX_LOD(image_point(fpos), image_lod()).xyz, w), 0.0, 1.0)) * inner_col();
    } else if (type == FILL_IMAGE_BOUNDED) {
        // An image that covers only where it isn't transparent
        // (Shader_Type.Fill_Image_Bounded).
        vec4 c = apply_tex_type(TEX_LOD(image_point(fpos), image_lod()));
        if (c.a < 1.0 / 510.0) {
            discard;
        }
        return c * inner_col();
    }
    return inner_col();
}
#endif

// A layer's or a group's motion `g` (a twin pixel), faded by `opacity` and
// cut to the coverage `a` it composites with where that is less (a clip or
// mask): what it adds to the twin (premultiplied source-over).
vec4 twin_composite(vec4 g, float a, float opacity) {
    return g * (g.a > a ? opacity * a / g.a : opacity);
}
