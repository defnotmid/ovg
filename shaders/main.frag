// Quads that fill with one colour (clears, a twin's reset), after
// common.glsl: their block's first vec4, premultiplied. MOTION: a target
// with a velocity twin, whose second colour target takes still and
// farthest at the colour's alpha (a clear's Copy blend on both).

layout(location = 0) in vec2 ftcoord;
layout(location = 1) in vec2 fpos;
layout(location = 2) flat in uint fpaint;

layout(location = 0) out vec4 color;
#ifdef MOTION
layout(location = 1) out vec4 motion;
#endif

void main() {
    paint_index = fpaint;
    vec4 c = Q(0);
    color = c;
#ifdef MOTION
    motion = vec4(0.0, 0.0, 0.0, c.a);
#endif
}
