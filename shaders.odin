package ovg

import "core:strings"
import cv "deps:ocurves"

// The backends' shading is GLSL ES 3.0 (shaders/), compiled by oksl when a
// backend starts: no shader toolchain, and nothing compiled ahead of time
// to keep in step with ocurves' curves.glsl, which comes from the same
// package as the words it reads. A unit is one fragment shader; the quad
// and shape vertex shaders draw them.

// The fragment units, each but the last three with a motion-blur variant
// that writes its target's velocity twin beside the colour.
Shader_Unit :: enum u8 {
	// Quads of one colour: clears, a twin's reset.
	Main,
	// Quads of image filters, apart so that the draws' shader doesn't
	// carry them.
	Filter,
	// Shape instances: fills, and hairlines (hairline_shape) in the same
	// draws.
	Shape,
	// Instances whose pixel footprint is a box (no rotation or skew).
	Shape_Box,
	// Groups (Cmd_Draw_Shapes.group): one record, its pixels compositing
	// the instances.
	Shape_Group,
	// Groups of markers (fill_markers).
	Marker_Group,
	// Motion blur: a layer's motion onto its target's twin
	// (Cmd_Composite_Velocity), and the screen's twin resolved into the
	// velocity and nearness textures.
	Composite_Velocity,
	Resolve_Velocity,
}

// A unit's source, whether it reads shapes (curves.glsl and shapes.glsl
// ahead of it, after common.glsl), its #defines, whether it has a motion
// variant (MOTION defined too), and its vertex shader's #defines: the
// outputs its fragment stage doesn't read, which the vertex shader then
// doesn't write (an output nothing reads is a pipeline's mismatch, and a
// Vulkan validation warning).
Shader_Source :: struct {
	source:  string,
	shapes:  bool,
	defines: string,
	motion:  bool,
	vertex_defines: string,
}

SHADER_SOURCES := [Shader_Unit]Shader_Source {
	.Main               = {#load("shaders/main.frag", string), false, "", true, ""},
	.Filter             = {#load("shaders/filter.frag", string), false, "", false, ""},
	.Shape              = {#load("shaders/shape.frag", string), true, "", true, ""},
	.Shape_Box          = {#load("shaders/shape.frag", string), true, "#define SHAPE_BOX\n", true, ""},
	.Shape_Group        = {#load("shaders/group.frag", string), true, "", true, "#define NO_FSTATE\n"},
	.Marker_Group       = {#load("shaders/markers.frag", string), true, "", true, "#define NO_FSTATE\n"},
	.Composite_Velocity = {#load("shaders/velocity.frag", string), false, "", false, ""},
	.Resolve_Velocity   = {#load("shaders/velocity.frag", string), false, "#define RESOLVE\n", false, "#define NO_FPAINT\n"},
}

// The gpu backend's vertex shaders: quads and shape instances, pulled from
// the unit's push block by gl_VertexID (shaders/push.glsl).
SHADER_QUAD_VERT :: #load("shaders/quad.vert", string)
SHADER_SHAPE_VERT :: #load("shaders/shape.vert", string)

@(private = "file")
SHADER_COMMON :: #load("shaders/common.glsl", string)
@(private = "file")
SHADER_SHAPES :: #load("shaders/shapes.glsl", string)
@(private = "file")
SHADER_PUSH :: #load("shaders/push.glsl", string)

// The vertex shader that draws unit `u`: shapes.glsl's units pull shape
// instances, the others quads.
shader_vertex :: proc "contextless" (u: Shader_Unit) -> string {
	return SHADER_SHAPE_VERT if SHADER_SOURCES[u].shapes else SHADER_QUAD_VERT
}

// The prelude unit `u`'s fragment shader compiles after (oksl's
// Options.prelude), under oplat's layout (oksl's .Oplat; oplat's
// GPU_LAYOUT.md), with `motion` its motion variant's: the gpu backend's,
// or with `cpu` the software backend's CPU program's, whose push block
// holds what the vertex shader would work out (shaders/push.glsl); in
// `allocator`. A quad unit reads its block (common.glsl's Q), a shape unit
// its paint row.
shader_prelude :: proc(u: Shader_Unit, motion, cpu: bool, allocator := context.allocator) -> string {
	src := SHADER_SOURCES[u]
	parts := [8]string{src.defines, "#define MOTION\n" if motion else "", "" if src.shapes else "#define QUAD_UNIT\n", "#define CPU\n" if cpu else "", SHADER_PUSH, SHADER_COMMON, cv.GLSL if src.shapes else "", SHADER_SHAPES if src.shapes else ""}
	return strings.concatenate(parts[:], allocator)
}

// The prelude of the vertex shader that draws unit `u` on the GPU
// (shader_vertex), declaring the unit's push block (shaders/push.glsl); in
// `allocator`.
shader_vertex_prelude :: proc(u: Shader_Unit, allocator := context.allocator) -> string {
	src := SHADER_SOURCES[u]
	return strings.concatenate({"" if src.shapes else "#define QUAD_UNIT\n", src.vertex_defines, SHADER_PUSH}, allocator)
}
