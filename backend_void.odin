package ovg

import "core:mem"
import work "deps:oplat/work"

// Null backend: draws nothing, remembers the size of the last frame. For
// tests that only inspect recorded commands.
Void_Backend :: struct {
	width, height:       u32,
	last_frame_commands: int,
}

void_backend :: proc(b: ^Void_Backend) -> Backend {
	return {
		data = b,
		set_size = proc(data: rawptr, width, height: u32, dpi: f32) {
			b := (^Void_Backend)(data)
			b.width, b.height = width, height
		},
		render = proc(data: rawptr, output: Render_Output, images: ^Image_Store, frame: Backend_Frame) -> Error {
			b := (^Void_Backend)(data)
			if lane, _ := work.lane_here(); lane == 0 {
				b.last_frame_commands = len(frame.commands)
			}
			return nil
		},
		screenshot = proc(data: rawptr, allocator: mem.Allocator) -> (Screenshot, Error) {
			return {}, .Unsupported_Operation
		},
		create_program = proc(data: rawptr, desc: Program_Desc) -> (Backend_Program, Error) {
			return {}, nil
		},
		delete_program = proc(data: rawptr, program: Backend_Program) {},
		maker_init = proc(data: rawptr, allocator: mem.Allocator) -> (rawptr, Error) {
			return nil, nil
		},
		maker_make = proc(data: rawptr, state: rawptr, src: Image_Source, flags: Image_Flags, reuse: Image) -> (Image, Error) {
			info := Image_Info{flags, src.width, src.height, src.format}
			return {info = info}, nil
		},
		maker_destroy = proc(data: rawptr, state: rawptr) {},
		create_target = proc(data: rawptr, info: Image_Info) -> (Image, Error) {
			return {info = info}, nil
		},
		retire_image = proc(data: rawptr, img: Image) {},
		current_point = proc(data: rawptr) -> u64 { return 0 },
	}
}
