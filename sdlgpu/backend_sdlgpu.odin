// SDL_GPU backend for ovg: Vulkan on Linux and Windows, Metal on macOS,
// through SDL3's GPU API, with its shaders compiled by oksl at `init`
// (ovg's shaders.odin).
//
// `init` creates a headless device, or borrows the host's (e.g. the one its
// window renders with). Every flush records one command buffer; up to
// `frames_in_flight` of them stay running when it returns.
package ovg_sdlgpu

import "base:runtime"
import "core:mem"
import sdl "vendor:sdl3"

import cv "deps:ocurves"
import vg ".."
import "deps:oksl"

// The fragment shaders (vg.Shader_Unit), each with its motion-blur
// variant where it has one (render.odin).
Frag :: vg.Shader_Unit

// Motion blur (vg.canvas_motion_blur): a frame's velocity, in pixels (the
// shutter's middle minus its opening), and nearness (larger is nearer), as
// `velocity_textures` gives them; and the twins of the targets drawn with
// motion, each pixel (a * velocity, a * nearness, a) by coverage.
VELOCITY_FORMAT :: sdl.GPUTextureFormat.R16G16_FLOAT
NEARNESS_FORMAT :: sdl.GPUTextureFormat.R16_FLOAT
TWIN_FORMAT :: sdl.GPUTextureFormat.R16G16B16A16_FLOAT

MAX_FRAMES_IN_FLIGHT :: 4

// A GPU texture backing one canvas image (`Backend_Image.user`).
Image :: struct {
	texture:  ^sdl.GPUTexture,
	format:   sdl.GPUTextureFormat,
	width:    u32,
	height:   u32,
	flags:    vg.Image_Flags,
	// Its mip levels, level 0 included (vg.image_level_count).
	levels:   u32,
	// The caller's texture (image_borrow_texture), never released here.
	borrowed: bool,
	// The bytes of its last update, and the transfer buffer of updates that
	// repeat that size (`update`).
	update_size: u32,
	transfer:    ^sdl.GPUTransferBuffer,
}

// A backend-owned texture kept across frames, with the frame it was last
// used in.
Cached_Texture :: struct {
	image:     Image,
	last_used: u64,
}

// A caller-owned texture to render the screen into, passed to `vg.flush`
// with `output`. With `command_buffer` set the frame is recorded into it
// and the caller submits (needed for swapchain textures, which belong to
// the command buffer that acquired them); otherwise the backend submits
// and waits.
Output :: struct {
	texture:        ^sdl.GPUTexture,
	format:         sdl.GPUTextureFormat,
	width:          u32,
	height:         u32,
	command_buffer: ^sdl.GPUCommandBuffer,
}

output :: proc(o: ^Output) -> vg.Render_Output {
	return vg.Render_Output(uintptr(o))
}

SDL_Backend :: struct {
	allocator:        mem.Allocator,
	device:           ^sdl.GPUDevice,
	owns_device:      bool,
	// Where the memory it lets go of waits (retired.odin); nil: released at once.
	retired:          ^Retired,
	vert:             ^sdl.GPUShader,
	// Shape instances (shapes.odin): quads pulled from `instance_stream`,
	// coverage from the shapes in `shapes`.
	shape_vert:       ^sdl.GPUShader,
	// Each fragment shader, [1] its motion variant.
	frags:            [Frag][2]^sdl.GPUShader,
	shapes:           Shape_Store,
	screen_width:     u32,
	screen_height:    u32,
	// Default screen target, rendered into when `flush` gets no output.
	offscreen:        ^Image,
	// The texture the last frame rendered its screen into (for screenshot).
	last_screen:      Image,
	// The frame's vertices and paints, uploaded once per frame.
	vertex_stream:    Stream,
	paint_stream:     Stream,
	// The frame's draw states (vg.Draw_State) as the shaders read them.
	state_stream:     Stream,
	instance_stream:  Stream,
	// Motion blur: the instances' motions (row for row), the twins of the
	// frame's twinned targets (`twin_of`), and the velocity and nearness of
	// the last frame drawn with motion (`velocity_textures`).
	motion_stream:    Stream,
	twins:            [dynamic]Cached_Texture,
	twin_of:          [dynamic]Twin_Of,
	velocity:         ^Image,
	nearness:         ^Image,
	motion_frame:     bool,
	// The intermediates of image filters (`scratch_image`);
	// unused ones are freed after a while.
	scratch:          [dynamic]Cached_Texture,
	// Counts `render` calls.
	frame:            u64,
	// Frames `render` may leave running on the GPU when it returns (0, the
	// default: it waits for each frame; at most MAX_FRAMES_IN_FLIGHT - 1).
	// Reading a frame back waits for its own copy, which the queue orders
	// after the frame.
	frames_in_flight: int,
	fences:           [MAX_FRAMES_IN_FLIGHT]^sdl.GPUFence,
	fence_head:       int,
	fence_count:      int,
	pipelines:        map[Pipeline_Key]^sdl.GPUGraphicsPipeline,
	// By Repeat_X | Repeat_Y << 1 | Nearest << 2.
	samplers:         [8]^sdl.GPUSampler,
	white:            ^Image,
	// Bound to custom program channels that have no image.
	transparent:      ^Image,
	// SPIR-V or MSL, whichever the device takes.
	shader_format:    sdl.GPUShaderFormat,
	// The planned frame (render.odin): the quads the backend adds, their
	// blocks (vec4s after the frame's paint rows), and the rows that draw
	// them all.
	verts:            [dynamic]Vertex,
	quads:            [dynamic][4]f32,
	rows:             [dynamic]Row,
	// Each frame shape instance's shape, as a word offset in `shapes`, and
	// its scissor's pixels (target pixels x0, y0, x1, y1).
	shape_offsets:    [dynamic]u32,
	shape_clips:      [dynamic][4]f32,
	// The frame's own words as the shader reads them (store_place): each
	// fill's grid built from its pieces once, however many instances draw
	// it, and whole shapes as they are; each instance's offset in them, and
	// the instances by their words (start, instance) to find shared ones.
	frame_words:      [dynamic]u32,
	frame_at:         [dynamic]u32,
	frame_order:      [dynamic][2]u32,
	grid_builder:     cv.Builder,
	// The frame's group records, after its instances, and their grids
	// (render.odin, plan_group).
	groups:           [dynamic]vg.Shader_Instance,
	group_words:      [dynamic]u32,
	group_grid:       vg.Group_Grid_Scratch,
	// What the last `render` recorded.
	stats:            Frame_Stats,
}

// A frame's twinned target: its texture, and its twin's index in
// `SDL_Backend.twins`.
Twin_Of :: struct {
	target: ^sdl.GPUTexture,
	twin:   int,
}

// Counts of the GPU work one frame recorded.
Frame_Stats :: struct {
	draws:          int,
	pipeline_binds: int,
	render_passes:  int,
	// Shape instances drawn, words of shapes uploaded to the store,
	// whether the store started over in a fresh buffer (1) this frame, and
	// whether it grew into a larger one, keeping what it held (1).
	shape_instances: int,
	shape_upload_words: int,
	shape_restarts: int,
	shape_grows: int,
}

// Prepares the backend on `device`, or on a new headless device when nil
// (SDL's video subsystem is initialized; without a display the
// `offscreen` video driver is used). On failure what was made is released
// (an owned device too): `destroy` is not needed. A device shared between threads
// takes a `retired` table (retired.odin).
init :: proc(b: ^SDL_Backend, device: ^sdl.GPUDevice = nil, allocator := context.allocator, retired: ^Retired = nil) -> (err: vg.Error) {
	b^ = {
		allocator = allocator,
		device    = device,
		retired   = retired,
		scratch   = make([dynamic]Cached_Texture, allocator),
		pipelines = make(map[Pipeline_Key]^sdl.GPUGraphicsPipeline, allocator),
		verts     = make([dynamic]Vertex, allocator),
		quads     = make([dynamic][4]f32, allocator),
		rows      = make([dynamic]Row, allocator),
		shape_offsets = make([dynamic]u32, allocator),
		shape_clips = make([dynamic][4]f32, allocator),
		frame_words = make([dynamic]u32, allocator),
		frame_at = make([dynamic]u32, allocator),
		frame_order = make([dynamic][2]u32, allocator),
		grid_builder = {curves = make([dynamic]cv.Curve, allocator)},
		groups = make([dynamic]vg.Shader_Instance, allocator),
		group_words = make([dynamic]u32, allocator),
		twins = make([dynamic]Cached_Texture, allocator),
		twin_of = make([dynamic]Twin_Of, allocator),
	}
	defer if err != nil {
		destroy(b)
	}
	if b.device == nil {
		if .VIDEO not_in sdl.WasInit({.VIDEO}) && !sdl.Init({.VIDEO}) {
			sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "offscreen")
			if !sdl.Init({.VIDEO}) {
				return .General
			}
		}
		b.device = sdl.CreateGPUDevice({.SPIRV, .MSL, .DXBC}, false, nil)
		if b.device == nil {
			return .General
		}
		b.owns_device = true
	}

	formats := sdl.GetGPUShaderFormats(b.device)
	switch {
	case .SPIRV in formats: b.shader_format = {.SPIRV}
	case .MSL in formats: b.shader_format = {.MSL}
	case .DXBC in formats: b.shader_format = {.DXBC}
	case: return .Unsupported_Operation
	}
	shaders_init(b) or_return
	store_init(b)

	for &s, i in b.samplers {
		filter: sdl.GPUFilter = .NEAREST if i & 4 != 0 else .LINEAR
		s = sdl.CreateGPUSampler(
			b.device,
			{
				min_filter = filter,
				mag_filter = filter,
				// Between the two levels a minified image's lod picks
				// (Image_Flag.Generate_Mipmaps); textures of one level
				// read it at any lod.
				mipmap_mode = .LINEAR,
				max_lod = f32(vg.IMAGE_MAX_LEVELS),
				address_mode_u = .REPEAT if i & 1 != 0 else .CLAMP_TO_EDGE,
				address_mode_v = .REPEAT if i & 2 != 0 else .CLAMP_TO_EDGE,
				address_mode_w = .CLAMP_TO_EDGE,
			},
		)
		if s == nil {
			return .General
		}
	}

	b.white = create_texture(b, 1, 1, .R8G8B8A8_UNORM, {.SAMPLER}) or_return
	pixel := [4]u8{255, 255, 255, 255}
	upload(b, b.white, pixel[:], 0, 0, 1, 1) or_return
	b.transparent = create_texture(b, 1, 1, .R8G8B8A8_UNORM, {.SAMPLER}) or_return
	zero := [4]u8{}
	upload(b, b.transparent, zero[:], 0, 0, 1, 1) or_return
	return nil
}

destroy :: proc(b: ^SDL_Backend) {
	if b.device == nil {
		// init failed before having a device: only the tables to free.
		delete(b.pipelines)
		delete(b.scratch)
		delete(b.verts)
		delete(b.quads)
		delete(b.rows)
		delete(b.shape_offsets)
		delete(b.shape_clips)
		delete(b.frame_words)
		delete(b.frame_at)
		delete(b.frame_order)
		cv.builder_destroy(&b.grid_builder)
		delete(b.groups)
		delete(b.group_words)
		vg.group_grid_scratch_destroy(&b.group_grid)
		delete(b.twins)
		delete(b.twin_of)
		b^ = {}
		return
	}
	_ = sdl.WaitForGPUIdle(b.device)
	for i in 0 ..< b.fence_count {
		sdl.ReleaseGPUFence(b.device, b.fences[(b.fence_head + i) % MAX_FRAMES_IN_FLIGHT])
	}
	for _, p in b.pipelines {
		sdl.ReleaseGPUGraphicsPipeline(b.device, p)
	}
	delete(b.pipelines)
	for t in b.scratch {
		retire_texture(b.device, b.retired, t.image.texture)
	}
	delete(b.scratch)
	for t in b.twins {
		retire_texture(b.device, b.retired, t.image.texture)
	}
	delete(b.twins)
	delete(b.twin_of)
	release_image(b, b.velocity)
	release_image(b, b.nearness)
	for s in b.samplers {
		if s != nil {
			sdl.ReleaseGPUSampler(b.device, s)
		}
	}
	release_image(b, b.white)
	release_image(b, b.transparent)
	release_image(b, b.offscreen)
	stream_release(b, &b.vertex_stream)
	stream_release(b, &b.paint_stream)
	stream_release(b, &b.state_stream)
	stream_release(b, &b.instance_stream)
	stream_release(b, &b.motion_stream)
	// Always: the map allocates on its first shape, but a frame of only its
	// own words still fills `pending` and makes the buffers.
	store_destroy(b)
	for variants in b.frags {
		for s in variants {
			if s != nil {
				sdl.ReleaseGPUShader(b.device, s)
			}
		}
	}
	for s in ([]^sdl.GPUShader{b.vert, b.shape_vert}) {
		if s != nil {
			sdl.ReleaseGPUShader(b.device, s)
		}
	}
	delete(b.verts)
	delete(b.quads)
	delete(b.rows)
	delete(b.shape_offsets)
	delete(b.shape_clips)
	delete(b.frame_words)
	delete(b.frame_at)
	delete(b.frame_order)
	cv.builder_destroy(&b.grid_builder)
	delete(b.groups)
	delete(b.group_words)
	vg.group_grid_scratch_destroy(&b.group_grid)

	if b.owns_device {
		// The table can't outlive the device its objects came from.
		retired_release(b.device, b.retired)
		sdl.DestroyGPUDevice(b.device)
	}
	b^ = {}
}

backend :: proc(b: ^SDL_Backend) -> vg.Backend {
	return {
		data = b,
		set_size = sdl_set_size,
		render = sdl_render,
		alloc_image = sdl_alloc_image,
		update_image = sdl_update_image,
		delete_image = sdl_delete_image,
		screenshot = sdl_screenshot,
		read_image = sdl_read_image,
		create_program = sdl_create_program,
		delete_program = sdl_delete_program,
	}
}

// A custom program (`Backend_Program.user`): its shaders and one pipeline
// per (target format, opaque).
Program :: struct {
	vert:         ^sdl.GPUShader,
	frag:         ^sdl.GPUShader,
	uniform_size: int,
	num_samplers: int,
	pipelines:    [dynamic]Program_Pipeline,
}

Program_Pipeline :: struct {
	format:   sdl.GPUTextureFormat,
	opaque:   bool,
	pipeline: ^sdl.GPUGraphicsPipeline,
}

@(private = "file")
sdl_create_program :: proc(data: rawptr, desc: vg.Program_Desc) -> (vg.Backend_Program, vg.Error) {
	b := (^SDL_Backend)(data)
	vert_code, frag_code: []u8
	vert_entry, frag_entry: cstring
	if .SPIRV in b.shader_format {
		vert_code, frag_code, vert_entry, frag_entry = desc.vert_spirv, desc.frag_spirv, desc.vert_spirv_entry, desc.frag_spirv_entry
	} else if .DXBC in b.shader_format {
		vert_code, frag_code, vert_entry, frag_entry = desc.vert_dxbc, desc.frag_dxbc, desc.vert_dxbc_entry, desc.frag_dxbc_entry
	} else {
		vert_code, frag_code, vert_entry, frag_entry = desc.vert_msl, desc.frag_msl, desc.vert_msl_entry, desc.frag_msl_entry
	}
	if len(vert_code) == 0 || len(frag_code) == 0 {
		return {}, .Unsupported_Operation
	}
	vert := sdl.CreateGPUShader(
		b.device,
		{
			code_size = len(vert_code),
			code = raw_data(vert_code),
			entrypoint = vert_entry if vert_entry != nil else "main",
			format = b.shader_format,
			stage = .VERTEX,
			num_uniform_buffers = 1,
		},
	)
	frag := sdl.CreateGPUShader(
		b.device,
		{
			code_size = len(frag_code),
			code = raw_data(frag_code),
			entrypoint = frag_entry if frag_entry != nil else "main",
			format = b.shader_format,
			stage = .FRAGMENT,
			num_samplers = u32(desc.num_samplers),
			num_uniform_buffers = 1 if desc.uniform_size > 0 else 0,
		},
	)
	if vert == nil || frag == nil {
		if vert != nil {sdl.ReleaseGPUShader(b.device, vert)}
		if frag != nil {sdl.ReleaseGPUShader(b.device, frag)}
		return {}, .Shader_Compile
	}
	p := new(Program, b.allocator)
	p^ = {
		vert         = vert,
		frag         = frag,
		uniform_size = desc.uniform_size,
		num_samplers = desc.num_samplers,
		pipelines    = make([dynamic]Program_Pipeline, b.allocator),
	}
	return {user = p}, nil
}

@(private = "file")
sdl_delete_program :: proc(data: rawptr, program: vg.Backend_Program) {
	b := (^SDL_Backend)(data)
	p := (^Program)(program.user)
	if p == nil {
		return
	}
	for pp in p.pipelines {
		sdl.ReleaseGPUGraphicsPipeline(b.device, pp.pipeline)
	}
	delete(p.pipelines)
	sdl.ReleaseGPUShader(b.device, p.vert)
	sdl.ReleaseGPUShader(b.device, p.frag)
	free(p, b.allocator)
}

// The texture behind a canvas image, for compositing it in host UI code.
// nil if the id is unknown.
image_texture :: proc(c: ^vg.Canvas, id: vg.Image_Id) -> ^sdl.GPUTexture {
	return image_store_texture(&c.images, id)
}

// The texture behind an image of a store: a canvas's or a player's
// (`vg.Player.images`), e.g. the one a `vg.run_external` callback gets.
image_store_texture :: proc(images: ^vg.Image_Store, id: vg.Image_Id) -> ^sdl.GPUTexture {
	entry := vg.image_store_get(images, id)
	if entry == nil || entry.image.user == nil {
		return nil
	}
	return (^Image)(entry.image.user).texture
}

// An image of canvas `c` (on this backend) that draws `texture`, which stays
// the caller's: removing the image (vg.delete_image) leaves the texture, and
// the texture must outlive the frames that draw the image. Given an image
// this made before (`id`), it points that image at `texture` instead, with
// no allocation, so an image can follow a texture that changes from frame
// to frame (another renderer's output). The texture is sampled as `format`
// with `flags`.
image_borrow_texture :: proc(c: ^vg.Canvas, id: vg.Image_Id, texture: ^sdl.GPUTexture, width, height: u32, format: vg.Pixel_Format, flags: vg.Image_Flags = {}) -> vg.Image_Id {
	b := (^SDL_Backend)(c.backend.data)
	info := vg.Image_Info{flags, width, height, format}
	img := Image {
		texture  = texture,
		format   = texture_format(format),
		width    = width,
		height   = height,
		flags    = flags,
		borrowed = true,
	}
	if entry := vg.image_store_get(&c.images, id); entry != nil && entry.image.user != nil && (^Image)(entry.image.user).borrowed {
		(^Image)(entry.image.user)^ = img
		vg.image_set_info(c, id, info)
		return id
	}
	p := new(Image, b.allocator)
	p^ = img
	return vg.image_store_add(&c.images, info, {user = p})
}

// The default screen texture of the last frame flushed without an output.
offscreen_texture :: proc(b: ^SDL_Backend) -> ^sdl.GPUTexture {
	return b.offscreen.texture if b.offscreen != nil else nil
}

// Motion blur (vg.canvas_motion_blur): the last frame's velocity
// (VELOCITY_FORMAT: pixels, the shutter's middle minus its opening) and
// nearness (NEARNESS_FORMAT, larger is nearer) at each screen pixel, each
// the draws' over the pixel by their coverage over still, farthest ground,
// as o3d's record_motion_blur takes them: in the frame's command buffer
// (`Output.command_buffer`) after the flush, or any later one. Nil after a
// frame without.
velocity_textures :: proc(b: ^SDL_Backend) -> (velocity, nearness: ^sdl.GPUTexture) {
	if !b.motion_frame || b.velocity == nil || b.nearness == nil {
		return nil, nil
	}
	return b.velocity.texture, b.nearness.texture
}

@(private = "file")
sdl_set_size :: proc(data: rawptr, width, height: u32, dpi: f32) {
	b := (^SDL_Backend)(data)
	b.screen_width, b.screen_height = width, height
}

// ---- images ---------------------------------------------------------------------

@(private)
create_texture :: proc(b: ^SDL_Backend, w, h: u32, format: sdl.GPUTextureFormat, usage: sdl.GPUTextureUsageFlags, levels: u32 = 1) -> (^Image, vg.Error) {
	tex := sdl.CreateGPUTexture(
		b.device,
		{
			type = .D2,
			format = format,
			usage = usage,
			width = max(w, 1),
			height = max(h, 1),
			layer_count_or_depth = 1,
			num_levels = levels,
			sample_count = ._1,
		},
	)
	if tex == nil {
		return nil, .General
	}
	img := new(Image, b.allocator)
	img^ = {texture = tex, format = format, width = w, height = h, levels = levels}
	return img, nil
}

@(private)
release_image :: proc(b: ^SDL_Backend, img: ^Image) {
	if img == nil {
		return
	}
	// SDL defers the release until submitted work no longer uses it.
	if !img.borrowed {
		retire_texture(b.device, b.retired, img.texture)
	}
	if img.transfer != nil {
		sdl.ReleaseGPUTransferBuffer(b.device, img.transfer)
	}
	free(img, b.allocator)
}

// The bytes of a texel of the formats images upload to (texture_format).
@(private)
texel_bytes :: proc "contextless" (f: sdl.GPUTextureFormat) -> u32 {
	#partial switch f {
	case .R8_UNORM:
		return 1
	case .R16_FLOAT, .R16_UNORM:
		return 2
	case .R16G16B16A16_FLOAT:
		return 8
	}
	return 4
}

// The texture format storing `f`.
texture_format :: proc "contextless" (f: vg.Pixel_Format) -> sdl.GPUTextureFormat {
	switch f {
	case .Gray8:
		return .R8_UNORM
	case .Gray16:
		return .R16_UNORM
	case .RGBA16F:
		return .R16G16B16A16_FLOAT
	case .RGBA8:
	}
	return .R8G8B8A8_UNORM
}

@(private = "file")
sdl_alloc_image :: proc(data: rawptr, info: vg.Image_Info) -> (vg.Backend_Image, vg.Error) {
	// What this puts on the temp allocator goes when it returns.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b := (^SDL_Backend)(data)
	format := texture_format(info.format)
	usage: sdl.GPUTextureUsageFlags = {.SAMPLER}
	if sdl.GPUTextureSupportsFormat(b.device, format, .D2, {.SAMPLER, .COLOR_TARGET}) {
		usage += {.COLOR_TARGET}
	}
	img, err := create_texture(b, info.width, info.height, format, usage, u32(vg.image_level_count(info)))
	if err != nil {
		return {}, err
	}
	img.flags = info.flags
	// New textures are undefined (garbage on Metal), and partly updated
	// images sample their untouched texels: every level cleared.
	if .COLOR_TARGET in usage {
		cmd := sdl.AcquireGPUCommandBuffer(b.device)
		if cmd == nil {
			release_image(b, img)
			return {}, .General
		}
		for l in 0 ..< img.levels {
			target := sdl.GPUColorTargetInfo{texture = img.texture, mip_level = l, load_op = .CLEAR, store_op = .STORE}
			pass := sdl.BeginGPURenderPass(cmd, &target, 1, nil)
			if pass == nil {
				_ = sdl.CancelGPUCommandBuffer(cmd)
				release_image(b, img)
				return {}, .General
			}
			sdl.EndGPURenderPass(pass)
		}
		if !sdl.SubmitGPUCommandBuffer(cmd) {
			release_image(b, img)
			return {}, .General
		}
	} else {
		w, h := max(info.width, 1), max(info.height, 1)
		zero := make([]u8, vg.image_chain_bytes({info.flags, w, h, info.format}), context.temp_allocator)
		if uerr := upload(b, img, zero, 0, 0, w, h); uerr != nil {
			release_image(b, img)
			return {}, uerr
		}
	}
	return {user = img}, nil
}

@(private = "file")
sdl_update_image :: proc(data: rawptr, image: ^vg.Backend_Image, info: vg.Image_Info, src: vg.Image_Source, x, y: u32) -> vg.Error {
	// What this puts on the temp allocator goes when it returns.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b := (^SDL_Backend)(data)
	img := (^Image)(image.user)
	bpp := vg.bytes_per_pixel(info.format)
	stride := vg.image_source_stride(src)
	if img.levels > 1 {
		// The whole image (image_store_update allows no less): its levels
		// built as the software backend builds them, all uploaded.
		chain := make([]u8, vg.image_chain_bytes(info), context.temp_allocator)
		for row in 0 ..< src.height {
			copy(chain[row * src.width * bpp:][:src.width * bpp], src.data[row * stride:][:src.width * bpp])
		}
		vg.image_levels_build(info, chain)
		return update(b, img, chain, 0, 0, src.width, src.height)
	}
	if stride == src.width * bpp {
		return update(b, img, src.data[:src.width * src.height * bpp], x, y, src.width, src.height)
	}
	packed := make([]u8, int(src.width * src.height * bpp), context.temp_allocator)
	for row in 0 ..< src.height {
		copy(packed[row * src.width * bpp:][:src.width * bpp], src.data[row * stride:][:src.width * bpp])
	}
	return update(b, img, packed, x, y, src.width, src.height)
}

// An update of `img`: one of the same size as its last goes through a transfer
// buffer the image keeps, any other through one made for it. Each transfer
// buffer is a GPU allocation of its own, too dear for every frame of a video,
// and most images are filled once and should keep nothing. When its buffers
// are all in flight SDL adds another of that size, and frees them only with
// the release; so another size drops them, and an image keeps no more than
// its updates of this size had in flight at once.
@(private = "file")
update :: proc(b: ^SDL_Backend, img: ^Image, pixels: []u8, x, y, w, h: u32) -> vg.Error {
	size := u32(len(pixels))
	// A borrowed image's struct is overwritten when it follows a new texture.
	if size != img.update_size || img.borrowed {
		img.update_size = size
		if img.transfer != nil {
			sdl.ReleaseGPUTransferBuffer(b.device, img.transfer)
			img.transfer = nil
		}
		return upload(b, img, pixels, x, y, w, h)
	}
	if img.transfer == nil {
		img.transfer = sdl.CreateGPUTransferBuffer(b.device, {usage = .UPLOAD, size = size})
		if img.transfer == nil {
			return .Out_Of_Memory
		}
	}
	return upload_through(b, img, img.transfer, pixels, x, y, w, h)
}

// Copies tightly packed pixels into a region of `img` through a transfer buffer
// made for them.
@(private)
upload :: proc(b: ^SDL_Backend, img: ^Image, pixels: []u8, x, y, w, h: u32) -> vg.Error {
	transfer := sdl.CreateGPUTransferBuffer(b.device, {usage = .UPLOAD, size = u32(len(pixels))})
	if transfer == nil {
		return .Out_Of_Memory
	}
	defer sdl.ReleaseGPUTransferBuffer(b.device, transfer)
	return upload_through(b, img, transfer, pixels, x, y, w, h)
}

// The copy, with its own command buffer, submitted before any later frame. The
// map cycles, leaving alone what an earlier copy has yet to read.
@(private = "file")
upload_through :: proc(b: ^SDL_Backend, img: ^Image, transfer: ^sdl.GPUTransferBuffer, pixels: []u8, x, y, w, h: u32) -> vg.Error {
	mapped := sdl.MapGPUTransferBuffer(b.device, transfer, true)
	if mapped == nil {
		return .Out_Of_Memory
	}
	mem.copy(mapped, raw_data(pixels), len(pixels))
	sdl.UnmapGPUTransferBuffer(b.device, transfer)

	cmd := sdl.AcquireGPUCommandBuffer(b.device)
	if cmd == nil {
		return .General
	}
	pass := sdl.BeginGPUCopyPass(cmd)
	if pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		return .General
	}
	// A texture with levels takes its whole chain (vg.image_level), each
	// level after the one before.
	offset: u32
	lw, lh := w, h
	for l in 0 ..< img.levels {
		sdl.UploadToGPUTexture(
			pass,
			{transfer_buffer = transfer, offset = offset, pixels_per_row = lw, rows_per_layer = lh},
			{texture = img.texture, mip_level = l, x = x, y = y, w = lw, h = lh, d = 1},
			false,
		)
		offset += lw * lh * texel_bytes(img.format)
		lw, lh = max(lw >> 1, 1), max(lh >> 1, 1)
	}
	sdl.EndGPUCopyPass(pass)
	if !sdl.SubmitGPUCommandBuffer(cmd) {
		return .General
	}
	return nil
}

@(private = "file")
sdl_delete_image :: proc(data: rawptr, image: vg.Backend_Image, id: vg.Image_Id) {
	b := (^SDL_Backend)(data)
	release_image(b, (^Image)(image.user))
}

// Copies a texture back to the CPU as RGBA8, top-down (half-float
// textures: as stored).
read_texture :: proc(b: ^SDL_Backend, img: Image, allocator := context.allocator) -> (pixels: []u8, err: vg.Error) {
	bpp: u32
	#partial switch img.format {
	case .R8_UNORM:
		bpp = 1
	case .R16_FLOAT:
		bpp = 2
	case .R16G16B16A16_FLOAT:
		bpp = 8
	case:
		bpp = 4
	}
	size := img.width * img.height * bpp
	transfer := sdl.CreateGPUTransferBuffer(b.device, {usage = .DOWNLOAD, size = size})
	if transfer == nil {
		return nil, .Out_Of_Memory
	}
	defer sdl.ReleaseGPUTransferBuffer(b.device, transfer)

	cmd := sdl.AcquireGPUCommandBuffer(b.device)
	if cmd == nil {
		return nil, .General
	}
	pass := sdl.BeginGPUCopyPass(cmd)
	if pass == nil {
		_ = sdl.CancelGPUCommandBuffer(cmd)
		return nil, .General
	}
	sdl.DownloadFromGPUTexture(
		pass,
		{texture = img.texture, w = img.width, h = img.height, d = 1},
		{transfer_buffer = transfer, pixels_per_row = img.width, rows_per_layer = img.height},
	)
	sdl.EndGPUCopyPass(pass)
	fence := sdl.SubmitGPUCommandBufferAndAcquireFence(cmd)
	if fence == nil {
		return nil, .General
	}
	_ = sdl.WaitForGPUFences(b.device, true, &fence, 1)
	sdl.ReleaseGPUFence(b.device, fence)

	mapped := ([^]u8)(sdl.MapGPUTransferBuffer(b.device, transfer, false))
	if mapped == nil {
		return nil, .General
	}
	defer sdl.UnmapGPUTransferBuffer(b.device, transfer)
	alloc_err: mem.Allocator_Error
	pixels, alloc_err = make([]u8, int(img.width * img.height * max(bpp, 4)), allocator)
	if alloc_err != nil {
		return nil, .Out_Of_Memory
	}
	n := int(img.width * img.height)
	#partial switch img.format {
	case .R8_UNORM:
		for i in 0 ..< n {
			v := mapped[i]
			pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = v, v, v, 255
		}
	case .B8G8R8A8_UNORM:
		for i in 0 ..< n {
			pixels[i * 4 + 0] = mapped[i * 4 + 2]
			pixels[i * 4 + 1] = mapped[i * 4 + 1]
			pixels[i * 4 + 2] = mapped[i * 4 + 0]
			pixels[i * 4 + 3] = mapped[i * 4 + 3]
		}
	case:
		copy(pixels, mapped[:size])
	}
	return pixels, nil
}

@(private = "file")
sdl_read_image :: proc(data: rawptr, image: vg.Backend_Image, info: vg.Image_Info, allocator: mem.Allocator) -> ([]u8, vg.Error) {
	b := (^SDL_Backend)(data)
	img := (^Image)(image.user)
	if .Transient in info.flags {
		return nil, .Unsupported_Operation
	}
	if img == nil || (info.format != .RGBA8 && info.format != .RGBA16F) {
		return nil, .Unsupported_Format
	}
	return read_texture(b, img^, allocator)
}

@(private = "file")
sdl_screenshot :: proc(data: rawptr, allocator: mem.Allocator) -> (vg.Screenshot, vg.Error) {
	b := (^SDL_Backend)(data)
	if b.last_screen.texture == nil {
		return {}, .Unsupported_Operation
	}
	pixels, err := read_texture(b, b.last_screen, allocator)
	if err != nil {
		return {}, err
	}
	return {pixels, b.last_screen.width, b.last_screen.height}, nil
}

// ---- shaders ---------------------------------------------------------------------------

// Compiles the vertex shaders and every fragment unit (and its motion
// variant) to the device's SPIR-V or MSL.
@(private = "file")
shaders_init :: proc(b: ^SDL_Backend) -> vg.Error {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	b.vert = compile_shader(b, vg.SHADER_QUAD_VERT, "", .Vertex) or_return
	b.shape_vert = compile_shader(b, vg.SHADER_SHAPE_VERT, "", .Vertex) or_return
	for src, u in vg.SHADER_SOURCES {
		for k in 0 ..< (2 if src.motion else 1) {
			b.frags[u][k] = compile_shader(b, src.source, vg.shader_prelude(u, k == 1, context.temp_allocator), .Fragment) or_return
		}
	}
	return nil
}

// One shader for the device, its bindings checked against what the
// renderer binds.
@(private = "file")
compile_shader :: proc(b: ^SDL_Backend, source, prelude: string, stage: oksl.Stage) -> (^sdl.GPUShader, vg.Error) {
	spirv := b.shader_format == {.SPIRV}
	dxbc := b.shader_format == {.DXBC}
	m, _, ok := oksl.compile(source, {profile = .Glsl, stage = stage, prelude = prelude, no_cpu = true, no_spirv = !spirv, no_msl = spirv || dxbc, dxbc = dxbc})
	if !ok {
		return nil, .Shader_Compile
	}
	defer oksl.destroy(m)
	if stage == .Fragment {
		buffers := make([]string, len(m.storage_buffers), context.temp_allocator)
		for sb, i in m.storage_buffers {
			buffers[i] = sb.name
		}
		if !vg.shader_bindings_ok(m.channel_names[:m.num_samplers], buffers) {
			return nil, .Shader_Compile
		}
	}
	code := mem.slice_to_bytes(m.spirv) if spirv else m.dxbc if dxbc else transmute([]u8)m.msl
	s := sdl.CreateGPUShader(b.device, {
		code_size = len(code),
		code = raw_data(code),
		entrypoint = oksl.SPIRV_ENTRY if spirv else oksl.DXBC_ENTRY if dxbc else oksl.MSL_ENTRY,
		format = b.shader_format,
		stage = .VERTEX if stage == .Vertex else .FRAGMENT,
		num_samplers = u32(m.num_samplers),
		num_storage_buffers = u32(len(m.storage_buffers)),
		num_uniform_buffers = u32(m.num_uniform_buffers),
	})
	if s == nil {
		return nil, .Shader_Compile
	}
	return s, nil
}
