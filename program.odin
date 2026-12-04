package ovg

import "deps:oksl"

// Custom fragment programs: a host-supplied fragment shader (and its CPU
// twin for the software backend) run over a whole image, like a filter.
// The host compiles it (with oksl, say) and registers the blobs; the CPU
// program's inputs are oksl's bound images, so a host passes them straight
// to oksl.run.
//
// A run is a recorded command executed in order when the frame renders: the
// target image is cleared, then every pixel is shaded from a uniform block
// (copied into the frame) and up to PROGRAM_MAX_CHANNELS input images. The
// result is premultiplied RGBA, so draw it with an image paint flagged
// Premultiplied. An RGBA16F target keeps the program's values unclamped
// (feedback buffers read back by later runs).
//
// The GPU backend (gpu/, on oplat) takes the fragment shader alone
// (`spirv`, `msl`), compiled by oksl in oplat's layout, whose fixed rule
// gives its loose uniforms and channels a push block: a pointer to the
// uniform block (Odin's struct layout), then each channel's texture and
// sampler handles. It reads uv 0..1 from the top-left at location 0; the
// backend's own vertex shader covers the target. Sampler filtering and
// wrapping follow each channel image's flags (Nearest, Repeat_X,
// Repeat_Y); unbound channels read transparent black.

PROGRAM_MAX_CHANNELS :: 4

// The input images a CPU program reads, channel by channel. An oksl CPU
// program (in oplat's layout, as every oksl compile is) with loose uniforms
// and channels runs on them through oksl.fixed_push(&fp, module, uniforms,
// images[:]): channel k is `images[k]`, filtered and wrapped as its image's
// flags say (Nearest, Repeat_X, Repeat_Y), as the GPU's samplers are, and
// its size (textureSize, texelFetch's bounds, an implicit mip level) is the
// image's own. Texels are as stored (Gray8 and Gray16 are (g, 0, 0, 1)); an
// unbound channel's entry is empty, and oksl reads a transparent black
// texel there. The software backend has no mipmaps and images have one
// layer.
Program_Sampler :: struct {
	images: [PROGRAM_MAX_CHANNELS]oksl.Channel_Image,
}

// The CPU program: shades a `width x height` image into `out` (`format`
// texels: RGBA8, or RGBA16F stored as is; `stride` bytes per row,
// top-down, premultiplied). `out` starts cleared; pixels the program leaves
// alone stay that way.
Program_Cpu_Proc :: #type proc(user: rawptr, uniforms: []u8, width, height: int, out: []u8, stride: int, format: Pixel_Format, sampler: Program_Sampler)

// What a backend needs to run a program. Backends take the parts they
// understand (gpu/: SPIR-V or MSL; software: `cpu`) and copy what they
// keep, so the blobs only need to live through `create_program`.
Program_Desc :: struct {
	// The fragment shader as oksl compiles it (above); entry point
	// names nil mean "main".
	spirv:        []u8,
	spirv_entry:  cstring,
	msl:          []u8,
	msl_entry:    cstring,
	// Size of the fragment uniform block in bytes.
	uniform_size: int,
	// Fragment samplers the program declares (channels 0 ..< num_samplers).
	num_samplers: int,
	cpu:          Program_Cpu_Proc,
	cpu_user:     rawptr,
}

// A backend's handle for a registered program.
Backend_Program :: struct {
	handle: u32,
	user:   rawptr,
}

// A canvas's program: its key carries the canvas's owner index and the
// program's slot, as an Image_Id's does.
Program_Id :: struct {
	key: Key,
}

// What a canvas knows of one of its programs while it records.
@(private)
Program_Record :: struct {
	num_samplers: int,
}

program_id_valid :: #force_inline proc "contextless" (id: Program_Id) -> bool {
	return id.key.gen != 0
}

Program_Flag :: enum u8 {
	// Write alpha 1 everywhere (Shadertoy ignores the alpha it outputs).
	Opaque,
}
Program_Flags :: bit_set[Program_Flag;u8]

// Runs `Frame.runs[run]`.
Cmd_Run_Program :: struct {
	run: u32,
}

// A program run (`run_program`): one row of `Frame.runs`; its backend
// program is Backend_Frame.programs[run].
Program_Run :: struct {
	program:          Program_Id,
	target:           Image_Id,
	// The uniform block: a range of `Frame.bytes`.
	uniforms:         Range,
	channels:         [PROGRAM_MAX_CHANNELS]Image_Id,
	channel_sampling: [PROGRAM_MAX_CHANNELS]Image_Sampling,
	channel_repeat:   [PROGRAM_MAX_CHANNELS]Image_Repeat,
	flags:            Program_Flags,
}

// A program registered (or deleted) on a canvas, for the renderer to make:
// its desc with the code it carries copied into the frame's
// program_bytes (the ranges), so the caller's blobs need only live through
// create_program.
Program_Op :: struct {
	key:         Key,
	desc:        Program_Desc,
	spirv:       Range,
	msl:         Range,
	// Entry point names, each with its NUL; empty for "main".
	spirv_entry: Range,
	msl_entry:   Range,
	// The program was deleted: the renderer frees its backend program (or
	// drops the canvas's name for a shared one).
	delete:      bool,
	// A shared program (create_program_shared), one backend program per
	// `shared_key` in the renderer.
	shared:      bool,
	shared_key:  u64,
}

// Op `op`'s desc, its code in frame `f`'s program_bytes.
@(private)
program_op_desc :: proc(f: ^Frame, op: Program_Op) -> Program_Desc {
	d := op.desc
	bytes :: proc(f: ^Frame, r: Range) -> []u8 {
		return f.program_bytes[r.start:][:r.count] if r.count > 0 else nil
	}
	name :: proc(f: ^Frame, r: Range) -> cstring {
		return cstring(&f.program_bytes[r.start]) if r.count > 0 else nil
	}
	d.spirv, d.msl = bytes(f, op.spirv), bytes(f, op.msl)
	d.spirv_entry, d.msl_entry = name(f, op.spirv_entry), name(f, op.msl_entry)
	return d
}

// Registers a program. `.Unsupported_Operation` when the renderer's
// backend can't run custom programs. The renderer makes its backend program
// when the frame is applied; one it can't make there is reported by the
// render, and its runs draw nothing. The desc's code is copied, so it need
// only live through this call.
create_program :: proc(c: ^Canvas, desc: Program_Desc) -> (Program_Id, Error) {
	return program_log(c, desc, 0, false)
}

// A program every canvas of a renderer registering `key` shares: the first
// frame naming the key makes one backend program, which the others' ids
// name, and it lives as long as the renderer. A key names one program for
// the renderer's life, so the first registration's code, `cpu` and
// `cpu_user` stay: share only programs whose CPU side lives as long as the
// renderer (not a builder's data). delete_program drops only the canvas's
// name for it.
create_program_shared :: proc(c: ^Canvas, desc: Program_Desc, key: u64) -> (Program_Id, Error) {
	return program_log(c, desc, key, true)
}

@(private = "file")
program_log :: proc(c: ^Canvas, desc: Program_Desc, shared_key: u64, shared: bool) -> (Program_Id, Error) {
	if desc.num_samplers < 0 || desc.num_samplers > PROGRAM_MAX_CHANNELS || desc.uniform_size < 0 {
		return {}, .General
	}
	if !c.target.programs {
		return {}, .Unsupported_Operation
	}
	keep :: proc(c: ^Canvas, b: []u8) -> Range {
		r := Range{u32(len(c.program_bytes)), u32(len(b))}
		append(&c.program_bytes, ..b)
		return r
	}
	keep_name :: proc(c: ^Canvas, n: cstring) -> Range {
		if n == nil {
			return {}
		}
		r := keep(c, transmute([]u8)string(n))
		append(&c.program_bytes, 0)
		r.count += 1
		return r
	}
	slot := slot_map_insert(&c.programs, Program_Record{num_samplers = desc.num_samplers})
	key := Key{c.target.owner << 16 | slot.idx, slot.gen}
	ensure(slot.idx < PROGRAM_SLOTS, "a canvas keeps fewer than PROGRAM_SLOTS programs alive")
	op := Program_Op{key = key, desc = desc, shared = shared, shared_key = shared_key}
	op.desc.spirv, op.desc.msl, op.desc.spirv_entry, op.desc.msl_entry = nil, nil, nil, nil
	op.spirv, op.msl = keep(c, desc.spirv), keep(c, desc.msl)
	op.spirv_entry, op.msl_entry = keep_name(c, desc.spirv_entry), keep_name(c, desc.msl_entry)
	append(&c.program_ops, op)
	return {key}, nil
}

@(private)
PROGRAM_SLOTS :: 1 << 16

@(private)
program_id_owner :: #force_inline proc "contextless" (key: Key) -> u32 {
	return key.idx >> 16
}

@(private)
program_id_slot :: #force_inline proc "contextless" (key: Key) -> Key {
	return {key.idx & (PROGRAM_SLOTS - 1), key.gen}
}

// The program's record on this canvas, nil for another canvas's or a
// deleted one.
@(private)
program_record :: proc(c: ^Canvas, id: Program_Id) -> ^Program_Record {
	if program_id_owner(id.key) != c.target.owner {
		return nil
	}
	return slot_map_get(&c.programs, program_id_slot(id.key))
}

// Frees a program once the frames recorded with it have rendered: the
// renderer frees its backend program when this frame is applied.
delete_program :: proc(c: ^Canvas, id: Program_Id) {
	if program_id_owner(id.key) != c.target.owner {
		return
	}
	if _, ok := slot_map_remove(&c.programs, program_id_slot(id.key)); !ok {
		return
	}
	append(&c.program_ops, Program_Op{key = id.key, delete = true})
}

// Overwrites `target` (an RGBA8 or RGBA16F image) with the program's output when the
// frame is flushed. `uniforms` is copied; `channels[n]` is the image bound
// to channel n (zero ids read transparent black) and must not be the
// target. Transforms, scissor and the current render target do not apply.
@(private)
rec_run_program :: proc(
	c: ^Canvas,
	id: Program_Id,
	target: Image_Id,
	uniforms: []u8,
	channels: []Image_Id = nil,
	flags: Program_Flags = {},
	channel_sampling: [PROGRAM_MAX_CHANNELS]Image_Sampling = {},
	channel_repeat: [PROGRAM_MAX_CHANNELS]Image_Repeat = {},
) -> Error {
	if program_record(c, id) == nil {
		return .General
	}
	info, ok := image_info(target)
	if !ok {
		return .Image_Id_Not_Found
	}
	if info.format != .RGBA8 && info.format != .RGBA16F {
		return .Unsupported_Format
	}
	for ch in channels {
		if ch.key == target.key && image_id_valid(ch) {
			// A GPU pass can't sample the texture it renders into.
			return .Unsupported_Operation
		}
	}
	cmd := Program_Run {
		program          = id,
		target           = target,
		flags            = flags,
		channel_sampling = channel_sampling,
		channel_repeat   = channel_repeat,
	}
	// Uniform blocks start 16-byte aligned, as GPU uploads like.
	for len(c.bytes) % 16 != 0 {
		append(&c.bytes, 0)
	}
	cmd.uniforms = {u32(len(c.bytes)), u32(len(uniforms))}
	append(&c.bytes, ..uniforms)
	for ch, i in channels[:min(len(channels), PROGRAM_MAX_CHANNELS)] {
		cmd.channels[i] = ch
	}
	append(&c.runs, cmd)
	append(&c.commands, Command{type = Cmd_Run_Program{u32(len(c.runs) - 1)}})
	return nil
}

// Host work run at its place in the frame (`run_external`). `gpu` is the
// backend's handle for the frame's GPU work (gpu/: the `^gpu.Recorder`,
// outside any pass, after a barrier from ovg's work); nil on the software
// backend.
// `images` is the renderer's store the frame's images live in
// (`image_store_info`, `image_store_get(..).image.pixels` on the software
// backend, `ovg/gpu.image_store_texture`).
External_Proc :: #type proc(user: rawptr, gpu: rawptr, images: ^Image_Store)

// Calls `fn(user, gpu, images)`.
Cmd_Run_External :: struct {
	fn:   External_Proc,
	user: rawptr,
}

// Runs `fn(user, gpu, images)` when the frame renders, after the commands recorded
// before it and before those after it: GPU work the host records there
// (3D renders into canvas images, say) reads what earlier commands made
// and later draws read its output. The images it touches are the host's
// own business (`images` holds them): ovg
// neither tracks them nor bounds layers by them, and layer stand-ins don't
// apply. On gpu/ `fn` records into the recorder it gets, without
// submitting it, and orders its own work with barriers; ovg puts a barrier
// before it and after it. `user` must stay valid until the frame has
// rendered, and every renderer_draw of the frame calls `fn` again.
@(private)
rec_run_external :: proc(c: ^Canvas, fn: External_Proc, user: rawptr) {
	if fn != nil {
		append(&c.commands, Command{type = Cmd_Run_External{fn, user}})
	}
}

frame_bytes :: #force_inline proc "contextless" (f: Backend_Frame, r: Range) -> []u8 {
	return f.bytes[r.start:][:r.count]
}

