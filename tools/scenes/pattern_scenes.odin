package scenes

import vg "../.."

// Patterns whose lattice doesn't land on whole pixels, so the tile is
// resampled where it's painted, on both backends alike:
// - a cell of four half-transparent squares whose copies overlap, a step of
//   11.25 pixels under a 15 pixel clip (a PDF tiling pattern whose step is
//   shorter than its BBox, folded into the tile);
// - a plain cell at 100/72 its size, as a page at 100 dpi paints a pattern
//   laid out at 72.
scene_pattern_resampled :: proc(c: ^vg.Canvas, r: ^Resources) {
	s: vg.Scene
	vg.scene_init(&s)
	defer vg.scene_destroy(&s)
	quad :: proc(s: ^vg.Scene, x, y, w, h: f32) -> vg.Path_Id {
		return vg.scene_add_path(s, {.Move, .Line, .Line, .Line, .Close}, {{x, y}, {x + w, y}, {x + w, y + h}, {x, y + h}})
	}
	// Premultiplied, as Scene colours are.
	solid :: proc(s: ^vg.Scene, color: [4]f32) -> vg.Scene_Look {
		return vg.scene_look(vg.scene_add_paint(s, vg.Scene_Solid{color}))
	}
	id := vg.scene_add_transform(&s, vg.TRANSFORM_IDENTITY)
	overlap := vg.scene_add_draws(&s, {
		vg.Scene_Fill{path = quad(&s, 0, 0, 10, 10), transform = id, look = solid(&s, {0.25, 0.25, 0.25, 0.5})},
		vg.Scene_Fill{path = quad(&s, 10, 0, 10, 10), transform = id, look = solid(&s, {0.5, 0, 0, 0.5})},
		vg.Scene_Fill{path = quad(&s, 0, 10, 10, 10), transform = id, look = solid(&s, {0, 0, 0.5, 0.5})},
		vg.Scene_Fill{path = quad(&s, 10, 10, 10, 10), transform = id, look = solid(&s, {0, 0.25, 0, 0.5})},
	})
	append(&s.patterns, vg.Pattern_Cell{draws = overlap, transform = vg.scene_add_transform(&s, {0.75, 0, 0, 0.75, 8, 8}), step = {15, 15}, clip = {0, 0, 20, 20}})
	overlap_paint := vg.scene_look(vg.scene_add_paint(&s, vg.Scene_Pattern_Paint{pattern = vg.Pattern_Id(len(s.patterns))}))
	plain := vg.scene_add_draws(&s, {
		vg.Scene_Fill{path = quad(&s, 0, 0, 6, 6), transform = id, look = solid(&s, {0.49, 0.23, 0.93, 1})},
		vg.Scene_Fill{path = quad(&s, 6, 6, 6, 6), transform = id, look = solid(&s, {0.96, 0.45, 0.71, 1})},
	})
	append(&s.patterns, vg.Pattern_Cell{draws = plain, transform = vg.scene_add_transform(&s, {100.0 / 72, 0, 0, 100.0 / 72, 136, 8}), step = {12, 12}, clip = {0, 0, 12, 12}})
	plain_paint := vg.scene_look(vg.scene_add_paint(&s, vg.Scene_Pattern_Paint{pattern = vg.Pattern_Id(len(s.patterns))}))
	vg.scene_draw(&s, vg.Scene_Fill{path = quad(&s, 8, 8, 120, 176), transform = id, look = overlap_paint})
	vg.scene_draw(&s, vg.Scene_Fill{path = quad(&s, 136, 8, 112, 176), transform = id, look = plain_paint})
	problem := vg.draw_scene(c, &s)
	assert(problem == {}, "the resampled pattern scene draws")
}
