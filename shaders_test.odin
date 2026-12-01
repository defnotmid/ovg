package ovg

import "base:runtime"
import "core:testing"
import "deps:oksl"

// Every fragment unit and its motion variant the software backend shades
// compiles for oksl's CPU program as it compiles them: under oplat's
// layout, with the CPU's push block (push.glsl), 120 bytes for the shape
// units and 48 for the quad units, within oksl's PUSH_MAX_BYTES; with no
// stage inputs (their positions from gl_FragCoord) and no loose uniform,
// buffer or sampler.
@(test)
test_shaders_compile :: proc(t: ^testing.T) {
	for src, u in SHADER_SOURCES {
		if u == .Main || u == .Resolve_Velocity {
			// Run by the software backend's own Odin: clears, and a copy.
			continue
		}
		for k in 0 ..< (2 if src.motion else 1) {
			cpu, errors, ok := oksl.compile(src.source, {profile = .Glsl, prelude = shader_prelude(u, k == 1, true, context.temp_allocator), layout = .Oplat, no_spirv = true, no_msl = true})
			if !testing.expectf(t, ok, "%v (motion %v) on the CPU: %s", u, k == 1, oksl.format_errors(errors, context.temp_allocator)) {
				continue
			}
			want := 120 if src.shapes else 48
			testing.expectf(t, cpu.push.size == want, "%v: a push block of %v bytes", u, cpu.push.size)
			testing.expectf(t, len(cpu.stage_inputs) == 0 && len(cpu.storage_buffers) == 0 && len(cpu.uniforms) == 0 && cpu.num_samplers == 0, "%v: loose bindings", u)
			oksl.destroy(cpu)
		}
	}
}

// Every unit and its motion variant compiles under oplat's gpu/ layout,
// for SPIR-V and MSL, linked with the vertex shader that draws it (varyings
// matched by name, type and interpolation): both stages declare the unit's
// push block, 48 bytes for the quad units and 72 for the shape units (the
// gpu backend's Quad_Draw and Shape_Draw), read no loose uniform, buffer or
// input, and a motion variant writes its target's velocity twin at
// location 1. No GPU needed.
@(test)
test_shaders_compile_gpu :: proc(t: ^testing.T) {
	for src, u in SHADER_SOURCES {
		for k in 0 ..< (2 if src.motion else 1) {
			vp, fp := shader_vertex_prelude(u, context.temp_allocator), shader_prelude(u, k == 1, false, context.temp_allocator)
			p, errors, ok := oksl.compile_pipeline({vertex = shader_vertex(u), fragment = src.source, vertex_prelude = vp, fragment_prelude = fp}, {layout = .Oplat})
			if !testing.expectf(t, ok, "%v (motion %v): %s", u, k == 1, oksl.format_errors(errors, context.temp_allocator)) {
				continue
			}
			want := 72 if src.shapes else 48
			testing.expectf(t, p.fragment.push.size == want && p.vertex.push.size == want, "%v: push blocks of %v and %v bytes", u, p.vertex.push.size, p.fragment.push.size)
			testing.expectf(t, len(p.fragment.spirv) > 0 && len(p.fragment.msl) > 0 && len(p.vertex.spirv) > 0 && len(p.vertex.msl) > 0, "%v: SPIR-V and MSL", u)
			testing.expectf(t, len(p.fragment.storage_buffers) == 0 && len(p.fragment.uniforms) == 0 && len(p.vertex.stage_inputs) == 0, "%v: loose bindings", u)
			want_outputs := 2 if k == 1 || u == .Resolve_Velocity else 1
			testing.expectf(t, len(p.fragment.stage_outputs) == want_outputs, "%v (motion %v): %v outputs", u, k == 1, len(p.fragment.stage_outputs))
			oksl.destroy_pipeline(p)
		}
	}
}

// The software backend's push blocks (Sw_Shape_Push, Sw_Quad_Push) are,
// field for field, the CPU's that push.glsl declares, as oksl lays them
// out: the same names, offsets and sizes.
@(test)
test_sw_push_blocks :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, u: Shader_Unit, $T: typeid) {
		m, _, ok := oksl.compile(SHADER_SOURCES[u].source, {profile = .Glsl, prelude = shader_prelude(u, false, true, context.temp_allocator), layout = .Oplat, no_spirv = true, no_msl = true})
		if !testing.expectf(t, ok, "%v compiles", u) {
			return
		}
		defer oksl.destroy(m)
		info := runtime.type_info_base(type_info_of(T)).variant.(^runtime.Type_Info_Struct)
		testing.expectf(t, m.push.size == size_of(T) && len(m.push.fields) == int(info.field_count), "%v: %v bytes in %v fields, push block %v in %v", typeid_of(T), size_of(T), info.field_count, m.push.size, len(m.push.fields))
		for f in m.push.fields {
			k := 0
			for k < int(info.field_count) && info.names[k] != f.name {
				k += 1
			}
			if !testing.expectf(t, k < int(info.field_count), "%v has no field %s", typeid_of(T), f.name) {
				continue
			}
			testing.expectf(t, int(info.offsets[k]) == f.offset && info.types[k].size == f.size, "%v.%s at %v (%v bytes), push block's at %v (%v)", typeid_of(T), f.name, info.offsets[k], info.types[k].size, f.offset, f.size)
		}
	}
	check(t, .Shape, Sw_Shape_Push)
	check(t, .Filter, Sw_Quad_Push)
}
