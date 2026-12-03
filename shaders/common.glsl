// What every fragment shader of ovg's backends shares, in GLSL ES 3.0 as
// oksl compiles it: the paints and the paint's colour. Both backends
// compile each unit under oplat's layout with this ahead of it (oksl's
// Options.prelude), after push.glsl: the gpu backend for the GPU, the
// software backend (CPU) for oksl's CPU program.
//
// A shape draw's paint is a row of `paints`, five vec4 (ovg.Params packed
// by ovg.pack_paint_row), so draws with different paints share one draw
// call. A quad unit (QUAD_UNIT: clears, filters, the motion passes) reads
// its block instead: the vec4s of `paints` from its index on (on the GPU
// after the frame's rows; on the CPU the pass's own block). The textures,
// samplers and tables are fields of the unit's push block `ovg_push`
// (push.glsl).

const int FILL_GRADIENT = 0;
const int FILL_IMAGE = 1;
const int FILL_IMAGE_LUMINANCE = 2;
const int FILL_IMAGE_GRADIENT = 3;
const int FILTER_IMAGE = 4;
const int FILL_COLOR = 5;
const int FILL_IMAGE_PATTERN = 6;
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
const int FILTER_PATTERN_PREFILTER = 24;

const float TAU = 6.28318530717958647692528676655900577;

#define TEX_LOD(p, l) textureLod(ovg_push.tex, ovg_push.tex_smp, p, l)
#define TEX_FETCH(p) texelFetch(ovg_push.tex, p, 0)
#define GLYPH_LOD(p, l) textureLod(ovg_push.glyphtex, ovg_push.glyph_smp, p, l)
#define GLYPH_FETCH(p) texelFetch(ovg_push.glyphtex, p, 0)
#define PAINT_ROW(i) ovg_push.paints[i]

// The fragment's paint row, or its quad block's first vec4 (set by each
// unit's main).
uint paint_index;

vec4 apply_tt(vec4 color, int tt) {
    if (tt == 1) return vec4(color.xyz * color.w, color.w);
    if (tt == 2) return vec4(color.x);
    return color;
}

// Pairs up to 4 adjacent texels overlapping `[c - h, c + h]` along one axis
// into up to 2 bilinear tap coordinates `u` and normalized weights `w`.
void pattern_axis_taps2(float c, float h, float inv_tex, out vec2 u, out vec2 w) {
    if (h <= 1e-4) {
        u = vec2(c * inv_tex, 0.0);
        w = vec2(1.0, 0.0);
        return;
    }
    float a = c - h;
    float b = c + h;
    float k0 = floor(a);
    float w0a = max(0.0, min(b, k0 + 1.0) - max(a, k0));
    float w0b = max(0.0, min(b, k0 + 2.0) - max(a, k0 + 1.0));
    float w1a = max(0.0, min(b, k0 + 3.0) - max(a, k0 + 2.0));
    float w1b = max(0.0, min(b, k0 + 4.0) - max(a, k0 + 3.0));
    float s0 = w0a + w0b;
    float s1 = w1a + w1b;
    float inv_total = 1.0 / (s0 + s1);
    w = vec2(s0, s1) * inv_total;
    u = vec2(
        (k0 + 0.5 + (s0 > 0.0 ? w0b / s0 : 0.0)) * inv_tex,
        (k0 + 2.5 + (s1 > 0.0 ? w1b / s1 : 0.0)) * inv_tex
    );
}

// Pairs up to 6 adjacent texels overlapping `[c - h, c + h]` along one axis
// into up to 3 bilinear tap coordinates `u` and normalized weights `w`.
void pattern_axis_taps(float c, float h, float inv_tex, out vec3 u, out vec3 w) {
    if (h <= 1e-4) {
        u = vec3(c * inv_tex, 0.0, 0.0);
        w = vec3(1.0, 0.0, 0.0);
        return;
    }
    float a = c - h;
    float b = c + h;
    float k0 = floor(a);
    float w0a = max(0.0, min(b, k0 + 1.0) - max(a, k0));
    float w0b = max(0.0, min(b, k0 + 2.0) - max(a, k0 + 1.0));
    float w1a = max(0.0, min(b, k0 + 3.0) - max(a, k0 + 2.0));
    float w1b = max(0.0, min(b, k0 + 4.0) - max(a, k0 + 3.0));
    float w2a = max(0.0, min(b, k0 + 5.0) - max(a, k0 + 4.0));
    float w2b = max(0.0, min(b, k0 + 6.0) - max(a, k0 + 5.0));
    float s0 = w0a + w0b;
    float s1 = w1a + w1b;
    float s2 = w2a + w2b;
    float inv_total = 1.0 / (s0 + s1 + s2);
    w = vec3(s0, s1, s2) * inv_total;
    u = vec3(
        (k0 + 0.5 + (s0 > 0.0 ? w0b / s0 : 0.0)) * inv_tex,
        (k0 + 2.5 + (s1 > 0.0 ? w1b / s1 : 0.0)) * inv_tex,
        (k0 + 4.5 + (s2 > 0.0 ? w2b / s2 : 0.0)) * inv_tex
    );
}

// Samples a repeating pattern tile of size `tex_size` at texel coordinate `c`
// averaged over a pixel footprint `(du_tex, dv_tex)` in tile texels:
// axis-aligned footprints integrate exact texel overlaps paired into 1..2
// bilinear reads per axis (up to 4 taps at 3x), or 1..3 (up to 9 taps) on
// wider aligned footprints; rotated/skewed or wider footprints fall back to
// the `sx x sy` sub-pixel bilinear grid.
vec4 sample_pattern_footprint(vec2 c, vec2 du_tex, vec2 dv_tex, vec2 tex_size, int sx, int sy) {
    vec2 inv_tex = 1.0 / tex_size;
    bool aligned = (abs(du_tex.y) <= 1e-4 && abs(dv_tex.x) <= 1e-4) || (abs(du_tex.x) <= 1e-4 && abs(dv_tex.y) <= 1e-4);
    if (aligned) {
        vec2 h = 0.5 * (abs(du_tex) + abs(dv_tex));
        vec2 k0 = floor(c - h);
        vec2 k1 = max(ceil(c + h) - 1.0, k0);
        if (k1.x - k0.x <= 3.0 && k1.y - k0.y <= 3.0) {
            vec2 ux, wx, uy, wy;
            pattern_axis_taps2(c.x, h.x, inv_tex.x, ux, wx);
            pattern_axis_taps2(c.y, h.y, inv_tex.y, uy, wy);
            vec4 sum = TEX_LOD(vec2(ux.x, uy.x), 0.0) * (wx.x * wy.x);
            if (wx.y > 0.0) sum += TEX_LOD(vec2(ux.y, uy.x), 0.0) * (wx.y * wy.x);
            if (wy.y > 0.0) {
                sum += TEX_LOD(vec2(ux.x, uy.y), 0.0) * (wx.x * wy.y);
                if (wx.y > 0.0) sum += TEX_LOD(vec2(ux.y, uy.y), 0.0) * (wx.y * wy.y);
            }
            return sum;
        }
        if (k1.x - k0.x <= 5.0 && k1.y - k0.y <= 5.0) {
            vec3 ux, wx, uy, wy;
            pattern_axis_taps(c.x, h.x, inv_tex.x, ux, wx);
            pattern_axis_taps(c.y, h.y, inv_tex.y, uy, wy);
            vec4 sum = TEX_LOD(vec2(ux.x, uy.x), 0.0) * (wx.x * wy.x);
            if (wx.y > 0.0) sum += TEX_LOD(vec2(ux.y, uy.x), 0.0) * (wx.y * wy.x);
            if (wx.z > 0.0) sum += TEX_LOD(vec2(ux.z, uy.x), 0.0) * (wx.z * wy.x);
            if (wy.y > 0.0) {
                sum += TEX_LOD(vec2(ux.x, uy.y), 0.0) * (wx.x * wy.y);
                if (wx.y > 0.0) sum += TEX_LOD(vec2(ux.y, uy.y), 0.0) * (wx.y * wy.y);
                if (wx.z > 0.0) sum += TEX_LOD(vec2(ux.z, uy.y), 0.0) * (wx.z * wy.y);
            }
            if (wy.z > 0.0) {
                sum += TEX_LOD(vec2(ux.x, uy.z), 0.0) * (wx.x * wy.z);
                if (wx.y > 0.0) sum += TEX_LOD(vec2(ux.y, uy.z), 0.0) * (wx.y * wy.z);
                if (wx.z > 0.0) sum += TEX_LOD(vec2(ux.z, uy.z), 0.0) * (wx.z * wy.z);
            }
            return sum;
        }
    }
    vec2 du = du_tex * inv_tex;
    vec2 dv = dv_tex * inv_tex;
    float step_x = 1.0 / float(sx);
    float step_y = 1.0 / float(sy);
    vec2 start = c * inv_tex + du * (0.5 * step_x - 0.5) + dv * (0.5 * step_y - 0.5);
    vec2 dx = du * step_x;
    vec2 dy = dv * step_y;
    vec4 sum = vec4(0.0);
    for (int iy = 0; iy < sy; iy++) {
        vec2 p = start + dy * float(iy);
        for (int ix = 0; ix < sx; ix++) {
            sum += TEX_LOD(p, 0.0);
            p += dx;
        }
    }
    return sum * (step_x * step_y);
}

#ifdef QUAD_UNIT
vec4 Q(int i) { return PAINT_ROW(paint_index + uint(i)); }
#else
vec4 P(int i) { return PAINT_ROW(paint_index * 5u + uint(i)); }

// The paint row (ovg.pack_paint_row): the matrix's linear part (row 0),
// its translation, flags and mip level (row 1), the inner and outer
// colours, and a radial gradient's radii and focal centre or an image's
// size (row 4). The flags: shader type in bits 0-4, texture type 5-6,
// spread 7-8, Gradient_Clip 9-11, focal 12, radial 13, nearest 14,
// samples_x - 1 in 15-16, samples_y - 1 in 17-18.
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
// A nearest image's are its texel's centre, the texel picked here: a GPU
// sampler rounds a coordinate to a few bits under the texel before it
// picks one, and the CPU picks from the exact product, so a pixel whose
// coordinate fell on or near a texel's edge got a different texel on each
// (whole rows of another colour across a resampled pattern tile). The
// coordinate in texels is rounded to a 256th first, so the two backends'
// last bits (a GPU may fuse a multiply and an add the CPU rounds apart)
// land on the same side of an edge: a pixel on an edge takes the texel
// after it. A texel's centre is that texel on any sampler.
vec2 image_point(vec2 fpos) {
    vec2 p = paint_point(fpos) / P(4).xy;
    if ((paint_flags() & (1 << 14)) != 0) {
        vec2 n = vec2(textureSize(ovg_push.tex, 0));
        vec2 t = floor(floor(p * n * 256.0 + 0.5) / 256.0);
        p = (t + 0.5) / n;
    }
    return p;
}

// Samples a supersampled pattern tile or Area-sampled frame image at `fpos`.
vec4 sample_pattern(vec2 fpos) {
    vec2 inv_ext = 1.0 / P(4).xy;
    vec2 du = vec2(P(0).x, P(0).y) * inv_ext;
    vec2 dv = vec2(P(0).z, P(0).w) * inv_ext;
    vec2 base = paint_point(fpos) * inv_ext;
    vec2 tex_size = vec2(textureSize(ovg_push.tex, 0));
    int flags = paint_flags();
    int sx = ((flags >> 15) & 3) + 1;
    int sy = ((flags >> 17) & 3) + 1;
    return sample_pattern_footprint(base * tex_size, du * tex_size, dv * tex_size, tex_size, sx, sy);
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
    } else if (type == FILL_IMAGE_PATTERN) {
        return apply_tex_type(sample_pattern(fpos)) * inner_col();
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
