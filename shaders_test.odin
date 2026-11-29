package ovg

import "core:strings"
import "core:testing"
import "deps:oksl"

// Every fragment unit and its motion variant the software backend shades
// with compiles for oksl's CPU program as it compiles them: the shape
// units' uv and data uniforms, the quad units' quad_tc, no stage inputs
// (their positions from gl_FragCoord), and samplers and storage buffers a
// prefix of what the software backend binds, in its order (common.glsl).
@(test)
test_shaders_compile :: proc(t: ^testing.T) {
	samplers_bound := [2]string{"tex", "glyphtex"}
	buffers_bound := [5]string{"Paints", "Shapes", "Members", "States", "Motions"}
	prefix :: proc(have, want: []string) -> bool {
		if len(have) > len(want) {
			return false
		}
		for h, i in have {
			if h != want[i] {
				return false
			}
		}
		return true
	}
	for src, u in SHADER_SOURCES {
		if u == .Main || u == .Resolve_Velocity {
			// Run by the software backend's own Odin: clears, and a copy.
			continue
		}
		for k in 0 ..< (2 if src.motion else 1) {
			prelude := strings.concatenate({shader_cpu_defines(u), shader_prelude(u, k == 1, context.temp_allocator)}, context.temp_allocator)
			cpu, errors, ok := oksl.compile(src.source, {profile = .Glsl, prelude = prelude, no_spirv = true, no_msl = true})
			if !testing.expectf(t, ok, "%v (motion %v) on the CPU: %s", u, k == 1, oksl.format_errors(errors, context.temp_allocator)) {
				continue
			}
			if src.shapes {
				_, has_uv := oksl.find_uniform(cpu, "uv")
				_, has_data := oksl.find_uniform(cpu, "data")
				testing.expectf(t, has_data && (has_uv || u != .Shape), "%v: uv %v, data %v uniforms", u, has_uv, has_data)
			} else {
				_, has_tc := oksl.find_uniform(cpu, "quad_tc")
				testing.expectf(t, has_tc || u == .Filter, "%v: quad_tc %v", u, has_tc)
			}
			testing.expectf(t, len(cpu.stage_inputs) == 0, "%v: stage inputs %v", u, cpu.stage_inputs)
			buffers := make([]string, len(cpu.storage_buffers), context.temp_allocator)
			for sb, i in cpu.storage_buffers {
				buffers[i] = sb.name
			}
			samplers := cpu.channel_names[:cpu.num_samplers]
			testing.expectf(t, prefix(samplers, samplers_bound[:]) && prefix(buffers, buffers_bound[:]), "%v: binds %v and %v", u, samplers, buffers)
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
			vp, fp := shader_gpu_preludes(u, k == 1, context.temp_allocator)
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
