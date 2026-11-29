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
// ahead of it, after common.glsl), its #defines and whether it has a
// motion variant (MOTION defined too).
Shader_Source :: struct {
	source:  string,
	shapes:  bool,
	defines: string,
	motion:  bool,
}

SHADER_SOURCES := [Shader_Unit]Shader_Source {
	.Main               = {#load("shaders/main.frag", string), false, "", true},
	.Filter             = {#load("shaders/filter.frag", string), false, "", false},
	.Shape              = {#load("shaders/shape.frag", string), true, "", true},
	.Shape_Box          = {#load("shaders/shape.frag", string), true, "#define SHAPE_BOX\n", true},
	.Shape_Group        = {#load("shaders/group.frag", string), true, "", true},
	.Marker_Group       = {#load("shaders/markers.frag", string), true, "", true},
	.Composite_Velocity = {#load("shaders/velocity.frag", string), false, "", false},
	.Resolve_Velocity   = {#load("shaders/velocity.frag", string), false, "#define RESOLVE\n", false},
}

// What the software backend defines ahead of unit `u`'s prelude. A shape
// unit's uv and data (shapes.glsl), the same at every pixel of an instance,
// are uniforms there, and a quad unit's one paint row (common.glsl), so
// oksl's CPU program works out the paint and the branches that follow from
// it once a call instead of at every pixel; a shape unit's rc and fpos come
// from gl_FragCoord (rc by the uniforms rc_linear and rc_offset), a quad
// unit's inputs from gl_FragCoord and the uniform quad_tc, instead of a
// column per stage input the backend fills.
shader_cpu_defines :: proc "contextless" (u: Shader_Unit) -> string {
	return "#define SHAPE_FLAT_UNIFORMS\n" if SHADER_SOURCES[u].shapes else "#define QUAD_FLAT_UNIFORMS\n"
}

// The vertex shaders: quads (position, texture coordinates, paint row) and
// shape instances (pulled from a storage buffer by gl_VertexID).
SHADER_QUAD_VERT :: #load("shaders/quad.vert", string)
SHADER_SHAPE_VERT :: #load("shaders/shape.vert", string)

@(private = "file")
SHADER_COMMON :: #load("shaders/common.glsl", string)
@(private = "file")
SHADER_SHAPES :: #load("shaders/shapes.glsl", string)
@(private = "file")
SHADER_GPU :: #load("shaders/gpu.glsl", string)

// The vertex shader that draws unit `u`: shapes.glsl's units pull shape
// instances, the others quads.
shader_vertex :: proc "contextless" (u: Shader_Unit) -> string {
	return SHADER_SHAPE_VERT if SHADER_SOURCES[u].shapes else SHADER_QUAD_VERT
}

// The samplers and storage buffers a fragment unit may read, in the order
// a backend binds them: a unit reads a prefix of each (shader_bindings_ok).
SHADER_SAMPLERS :: [2]string{"tex", "glyphtex"}
SHADER_BUFFERS :: [5]string{"Paints", "Shapes", "Members", "States", "Motions"}

// The prelude oksl compiles unit `u` after (its Options.prelude), with
// `motion` its motion variant's; in `allocator`.
shader_prelude :: proc(u: Shader_Unit, motion: bool, allocator := context.allocator) -> string {
	src := SHADER_SOURCES[u]
	// A quad unit reads its block (common.glsl's Q), a shape unit its paint row.
	parts := [6]string{src.defines, "#define MOTION\n" if motion else "", "" if src.shapes else "#define QUAD_UNIT\n", SHADER_COMMON, cv.GLSL if src.shapes else "", SHADER_SHAPES if src.shapes else ""}
	return strings.concatenate(parts[:], allocator)
}

// The preludes of unit `u` (`motion` its motion variant) under oplat's gpu/
// layout (oksl's .Oplat; oplat's GPU_LAYOUT.md), for the gpu backend: its
// fragment shader's, and the vertex shader's that draws it (shader_vertex),
// each declaring the unit's push block (shaders/gpu.glsl); in `allocator`.
shader_gpu_preludes :: proc(u: Shader_Unit, motion: bool, allocator := context.allocator) -> (vertex, fragment: string) {
	src := SHADER_SOURCES[u]
	quad := "" if src.shapes else "#define QUAD_UNIT\n"
	vertex = strings.concatenate({"#define OPLAT\n", quad, SHADER_GPU}, allocator)
	parts := [8]string{src.defines, "#define MOTION\n" if motion else "", quad, "#define OPLAT\n", SHADER_GPU, SHADER_COMMON, cv.GLSL if src.shapes else "", SHADER_SHAPES if src.shapes else ""}
	fragment = strings.concatenate(parts[:], allocator)
	return
}

// Whether a compiled unit's samplers (by name, in channel order) and storage
// buffers (block names, in binding order) are prefixes of what a backend
// binds.
shader_bindings_ok :: proc(samplers: []string, buffers: []string) -> bool {
	want_samplers, want_buffers := SHADER_SAMPLERS, SHADER_BUFFERS
	if len(samplers) > len(want_samplers) || len(buffers) > len(want_buffers) {
		return false
	}
	for s, i in samplers {
		if s != want_samplers[i] {
			return false
		}
	}
	for b, i in buffers {
		if b != want_buffers[i] {
			return false
		}
	}
	return true
}
