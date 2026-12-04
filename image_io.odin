package ovg

import "base:runtime"
import "core:mem"
import image "deps:oicut/image"
import work "deps:oplat/work"

// Decoded straight-alpha RGBA8, owned by whoever decoded it.
Bitmap :: struct {
	pixels:        []u8,
	width, height: u32,
}

// Decodes PNG / JPEG / ... bytes to straight RGBA8 with `allocator`. Images
// over the budget's (or DEFAULT_LIMITS') Image_Pixels are not decoded.
//
// One thread's call, from anywhere: a lane of a lane program decodes by
// itself (oicut's decode is lane code, which every lane would have to
// call), as the SVG and Lottie parsers that call this do.
decode_image :: proc(data: []u8, allocator: mem.Allocator, budget: ^Budget = nil) -> (pixels: []u8, width, height: u32, ok: bool) {
	work.lane_alone()
	// The decoders' temp scratch (core's PNG, oicut's GIF) goes with the
	// call.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = allocator == context.temp_allocator)
	info, ierr := image.info(data)
	if ierr != nil {
		return
	}
	if budget != nil && budget_over(budget, .Image_Pixels, info.width * info.height) {
		return
	} else if budget == nil && info.width * info.height > DEFAULT_LIMITS[.Image_Pixels] {
		return
	}
	// Only the pixels go in `allocator`; the decoder's scratch is the
	// context's, freed before it returns.
	pixels = make([]u8, info.width * info.height * 4, allocator)
	if image.decode_into(data, pixels) != nil {
		delete(pixels, allocator)
		return nil, 0, 0, false
	}
	return pixels, u32(info.width), u32(info.height), true
}
