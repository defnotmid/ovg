package ovg_gpu

import "core:math"
import "core:slice"
import cv "deps:ocurves"
import gpu "deps:oplat/gpu"

import vg ".."

// The backend's copies of the shapes it draws, in one slab the shape
// shaders read through a pointer, found by shape id's slot: a shape is uploaded the first time
// it is drawn, after the shapes kept so far, and a frame's own words (paths
// filled this frame, group grids) follow them, in the space the last
// frame's took. Nothing is freed one by one: when a frame doesn't fit, the
// store starts over in a fresh slab holding what that frame draws (the old
// one is retired, freed once the frames reading it finish), so destroyed
// shapes cost nothing beyond it.
Shape_Store :: struct {
	slab:              gpu.Slab,
	// In 32-bit words: the store's, the end of the shapes kept, and the end
	// of the frame's words after them.
	capacity:          u32,
	kept:              u32,
	top:               u32,
	// By shape id slot (vg.shape_id_slots): the id placed there and the
	// offsets of its levels placed, while placed in this generation of the
	// store, which a restart ends, so starting over clears nothing.
	at:                [dynamic]Store_Place,
	gen:               u32,
	// Words placed but not yet uploaded.
	pending:           [dynamic]Pending_Shape,
	// The words the slab holds from earlier frames (its kept shapes'),
	// which a larger slab takes by copy: the store grows without uploading
	// again what the GPU has.
	held:              u32,
	// The slab a grow this frame copies from (store_record), retired.
	grow_from:         gpu.Slab,
}

@(private)
Store_Place :: struct {
	id:      u64,
	gen:     u32,
	// Per level (vg.shape_level: 0 the shape's own words), where its words
	// lie, PLACE_NONE when no frame of this generation drew it.
	offsets: [1 + vg.SHAPE_LEVELS]u32,
}

@(private = "file")
PLACE_NONE :: max(u32)

@(private = "file")
Pending_Shape :: struct {
	offset: u32,
	data:   []u32,
}

@(private)
store_init :: proc(b: ^Gpu_Backend) {
	b.shapes.at = make([dynamic]Store_Place, b.allocator)
	b.shapes.gen = 1
	b.shapes.pending = make([dynamic]Pending_Shape, b.allocator)
}

@(private)
store_destroy :: proc(b: ^Gpu_Backend) {
	st := &b.shapes
	if st.slab != 0 {
		gpu.slab_destroy(b.device, st.slab)
	}
	delete(st.at)
	delete(st.pending)
	st^ = {}
}

// Places the frame's shapes: each instance's word offset in the store
// (`b.shape_offsets`), placing the shapes new to it and the frame's own
// words to upload this frame. Returns where the group grids
// (`b.group_words`) go; false when the store can't be that large.
@(private)
store_place :: proc(b: ^Gpu_Backend, frame: vg.Backend_Frame) -> (grids: u32, ok: bool) {
	st := &b.shapes
	resize(&b.shape_offsets, len(frame.shapes))
	restart :: proc(st: ^Shape_Store) {
		st.gen = st.gen + 1 if st.gen + 1 != 0 else 1
		clear(&st.pending)
		st.kept, st.top, st.capacity = 0, 0, 0
	}
	if len(st.pending) > 0 {
		// The last frame was dropped before its upload: what it placed may
		// be gone, so start over.
		restart(st)
		b.stats.shape_restarts = 1
	}
	held := st.kept
	frame_words_build(b, frame)
	place :: proc(st: ^Shape_Store, data: []u32) -> u32 {
		offset := st.top
		if len(data) > 0 {
			append(&st.pending, Pending_Shape{offset, data})
			st.top += u32(len(data))
		}
		return offset
	}
	// Every shape the frame draws was built before it, so its slot is below
	// the count now; new places are zero, of no generation.
	if n := vg.shape_id_slots(); n > len(st.at) {
		resize(&st.at, max(n, 2 * len(st.at)))
	}
	for again in ([2]bool{false, true}) {
		st.top = st.kept
		for inst, i in frame.shapes {
			if inst.shape == nil {
				continue
			}
			p := &st.at[u32(inst.shape.id)]
			if p.id != inst.shape.id || p.gen != st.gen {
				p^ = {id = inst.shape.id, gen = st.gen}
				for &o in p.offsets {
					o = PLACE_NONE
				}
			}
			// Only the level the instance draws is placed.
			lo, hi, level := vg.shape_level(inst.shape, inst.transform)
			if p.offsets[level] == PLACE_NONE {
				p.offsets[level] = place(st, inst.shape.data[lo:hi])
			}
			b.shape_offsets[i] = p.offsets[level]
		}
		st.kept = st.top
		own := place(st, b.frame_words[:])
		grids = place(st, b.group_words[:])
		for inst, i in frame.shapes {
			if inst.shape == nil {
				b.shape_offsets[i] = own + b.frame_at[i]
			}
		}
		if st.top <= STORE_MAX_CAPACITY / 2 || again {
			break
		}
		// Past what a store holds: start over with only this frame's
		// shapes.
		restart(st)
		held = 0
		b.stats.shape_restarts = 1
	}
	// Past its capacity the store grows (store_upload), keeping what it holds.
	st.held = held
	return grids, st.top <= STORE_MAX_CAPACITY / 2
}

// The frame's own words as the shader reads them, into `b.frame_words`:
// each fill recorded as pieces (cv.pieces_append) gets its grid
// (cv.grid_append), and a whole shape (a hairline glyph's) is copied. A
// record many instances draw (a glyph's) is built once: the instances,
// sorted by where their words start, meet it in a row. `b.frame_at` holds
// each instance's offset.
@(private = "file")
frame_words_build :: proc(b: ^Gpu_Backend, frame: vg.Backend_Frame) {
	clear(&b.frame_words)
	clear(&b.frame_order)
	resize(&b.frame_at, len(frame.shapes))
	for inst, i in frame.shapes {
		b.frame_at[i] = 0
		if inst.shape == nil && inst.words.count > 0 {
			append(&b.frame_order, [2]u32{inst.words.start, u32(i)})
		}
	}
	slice.sort_by(b.frame_order[:], proc(x, y: [2]u32) -> bool {return x[0] < y[0]})
	last, at := max(u32), u32(0)
	for o in b.frame_order {
		if o[0] != last {
			last = o[0]
			at = u32(len(b.frame_words))
			r := frame.shapes[o[1]].words
			words := frame.shape_words[r.start:][:r.count]
			if cv.has_grid(words) {
				append(&b.frame_words, ..words)
			} else {
				// The canvas built the pieces, so they always make a grid.
				ok := cv.grid_append(&b.grid_builder, words, &b.frame_words)
				assert(ok, "a frame's pieces make a grid")
			}
		}
		b.frame_at[o[1]] = at
	}
}

// The words a fresh store holds for `top` placed: four times as many, a
// power of two, but at most STORE_MAX_CAPACITY (store_place refuses a frame
// of more than half that).
@(private)
store_capacity :: proc "contextless" (top: u32) -> u32 {
	return u32(min(math.next_power_of_two(int(max(4 * u64(top), 1 << 16))), STORE_MAX_CAPACITY))
}

// 2^29 words (2 GiB): the shaders index words with 32 bits, but a store
// that large is already past what a frame should draw.
@(private)
STORE_MAX_CAPACITY :: 1 << 29

// Stages the words placed since the last upload in the current slot (at
// the offset returned, -1 when none), making the larger slab they need when
// they pass the store's capacity: store_record records the copies. False
// when the device fails.
@(private)
store_stage :: proc(b: ^Gpu_Backend) -> (at: int, ok: bool) {
	st := &b.shapes
	st.grow_from = 0
	if st.top > st.capacity {
		capacity := store_capacity(st.top)
		slab, err := gpu.slab_create(b.device, .Gpu_Only, int(capacity) * 4)
		if err != .None {
			return -1, false
		}
		if st.held > 0 && st.slab != 0 {
			st.grow_from = st.slab
			b.stats.shape_grows = 1
		}
		retire(b, {slab = st.slab})
		st.slab, st.capacity = slab, capacity
	}
	total: u32
	for p in st.pending {
		total += u32(len(p.data))
	}
	b.stats.shape_upload_words += int(total)
	if total == 0 {
		return -1, true
	}
	at = stage(b, int(total) * 4)
	if at < 0 {
		return -1, false
	}
	words := ([^]u32)(raw_data(gpu.slab_cpu(b.device, b.slots[b.slot].slab)[at:]))
	// Each word placed went on at the top of the store, so the words wait
	// as one run of it: one copy.
	first := st.pending[0].offset
	n: u32
	for p in st.pending {
		assert(p.offset == first + n, "the store's pending words are one run")
		copy(words[n:][:len(p.data)], p.data)
		n += u32(len(p.data))
	}
	return at, true
}

// Records store_stage's copies into `r`: what a grown store held, from the
// slab it outgrew, and the staged words after it (the two don't overlap).
@(private)
store_record :: proc(b: ^Gpu_Backend, r: ^gpu.Recorder, at: int) {
	st := &b.shapes
	if st.grow_from != 0 {
		gpu.copy_buffer_to_buffer(r, gpu.slab_gpu(b.device, st.grow_from), gpu.slab_gpu(b.device, st.slab), int(st.held) * 4)
	}
	if at >= 0 {
		total: int
		for p in st.pending {
			total += len(p.data)
		}
		base := gpu.slab_gpu(b.device, b.slots[b.slot].slab)
		gpu.copy_buffer_to_buffer(r, base + gpu.Gpu_Ptr(at), gpu.slab_gpu(b.device, st.slab) + gpu.Gpu_Ptr(st.pending[0].offset * 4), total * 4)
	}
}
