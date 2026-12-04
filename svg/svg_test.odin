package svg

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"

import vg ".."
import cv "deps:ocurves"
import work "deps:oplat/work"

// SVG import: parsing into the document tables, then drawing on the
// software backend and reading pixels back.

@(private = "file")
Fx :: struct {
	backend: vg.Software_Backend,
	renderer: vg.Renderer,
	canvas:  vg.Canvas,
	r:       Renderer,
	fonts:   vg.Font_Collection,
	doc:     Document,
	text:    Layout,
}

@(private = "file")
fx_open :: proc(s: ^Fx, markup: string) -> Error {
	vg.software_backend_init(&s.backend)
	vg.renderer_init(&s.renderer, vg.software_backend(&s.backend))
	vg.canvas_init(&s.canvas, vg.renderer_target(&s.renderer))
	vg.font_collection_init(&s.fonts)
	err: Error
	s.doc, err = parse(transmute([]u8)markup, {fonts = &s.fonts})
	layout(&s.doc, &s.fonts, &s.text)
	renderer_bind(&s.r, &s.renderer, &s.doc)
	return err
}

@(private = "file")
fx_close :: proc(s: ^Fx) {
	renderer_destroy(&s.r, &s.renderer)
	layout_destroy(&s.text)
	destroy(&s.doc)
	vg.canvas_destroy(&s.canvas)
	vg.renderer_destroy(&s.renderer)
	vg.software_backend_destroy(&s.backend)
	vg.font_collection_destroy(&s.fonts)
}

// Draws the document at its size on white (premultiplied output).
@(private = "file")
fx_draw :: proc(s: ^Fx, overrides: []Override = nil) {
	w, h := u32(s.doc.width), u32(s.doc.height)
	vg.set_size(&s.canvas, w, h)
	vg.clear_rect(&s.canvas, 0, 0, w, h, vg.WHITE)
	draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY, overrides)
	vg.renderer_flush(&s.renderer, &s.canvas)
}

@(private = "file")
px :: proc(s: ^Fx, x, y: int) -> [4]u8 {
	i := (y * int(s.backend.width) + x) * 4
	p := s.backend.pixels
	return {p[i], p[i + 1], p[i + 2], p[i + 3]}
}

@(private = "file")
close_to :: proc(a, b: [4]u8, tol := 2) -> bool {
	for i in 0 ..< 4 {
		if abs(int(a[i]) - int(b[i])) > tol {
			return false
		}
	}
	return true
}

@(test)
test_svg_parse_tables :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 200 100" width="400">
		<style>.blue { fill: #0000ff } #big { stroke-width: 4 }</style>
		<defs>
			<linearGradient id="base" x1="0" x2="1"><stop offset="0" stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient>
			<linearGradient id="derived" xlink:href="#base" gradientUnits="userSpaceOnUse" x2="50"/>
			<symbol id="sym" viewBox="0 0 10 10"><rect id="cell" width="10" height="10"/></symbol>
		</defs>
		<g fill="green" color="#123456">
			<rect id="big" class="blue" x="10" y="10" width="50" height="20" stroke="currentColor"/>
			<circle cx="100" cy="50" r="20" fill="url(#derived)"/>
			<use xlink:href="#sym" x="150" y="10" width="40" height="40"/>
			<use xlink:href="#big" y="50"/>
		</g>
		<text x="10" y="90" font-size="12" dx="2">A <tspan font-weight="bold">B</tspan></text>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	// width 400 with a 2:1 viewBox: the height follows its aspect.
	testing.expect_value(t, s.doc.width, 400)
	testing.expect_value(t, s.doc.height, 200)
	testing.expect_value(t, s.doc.nodes[0].transform, vg.Transform2D{2, 0, 0, 2, 0, 0})

	big := find(&s.doc, "big")
	testing.expect(t, big >= 0)
	sh := s.doc.shapes[s.doc.nodes[big].data]
	// Class rule beats the inherited fill; the id rule sets the width;
	// currentColor follows the inherited color.
	testing.expect_value(t, sh.style.fill.color, vg.Color{0, 0, 1, 1})
	testing.expect_value(t, sh.style.stroke_width, 4)
	testing.expect(t, close_to({u8(sh.style.stroke.color.r * 255 + 0.5), u8(sh.style.stroke.color.g * 255 + 0.5), u8(sh.style.stroke.color.b * 255 + 0.5), 255}, {0x12, 0x34, 0x56, 255}, 0))
	testing.expect_value(t, s.doc.nodes[big].bbox, vg.Rect{10, 10, 50, 20})

	// The derived gradient keeps the base's stops and x1 but its own units and x2.
	testing.expect_value(t, len(s.doc.servers), 1)
	g := s.doc.servers[0]
	testing.expect(t, !g.bbox_units)
	testing.expect_value(t, g.v[2], 50)
	testing.expect_value(t, g.stops.count, 2)

	// The <use> of #big draws the rect's own node; the symbol's use maps
	// its viewBox into 40 x 40 and draws the symbol's content, converted
	// outside the drawing.
	cell := find(&s.doc, "cell")
	testing.expect(t, cell >= 0)
	instances, big_use, sym_use := 0, -1, -1
	for n, i in s.doc.nodes {
		if n.id >= 0 && s.doc.ids[n.id] == "big" {
			instances += 1
		}
		if n.kind == .Use && n.data == big {
			big_use = i
		}
		if n.kind == .Use && n.data == s.doc.nodes[cell].parent {
			sym_use = i
		}
	}
	testing.expect_value(t, instances, 1)
	testing.expect(t, big_use >= 0 && sym_use >= 0)
	testing.expect_value(t, s.doc.nodes[big_use].transform, vg.Transform2D{1, 0, 0, 1, 0, 50})
	sym := s.doc.nodes[sym_use]
	testing.expect_value(t, sym.transform, vg.Transform2D{4, 0, 0, 4, 0, 0})
	testing.expect(t, .Clip_Rect in sym.flags)
	testing.expect_value(t, s.doc.nodes[s.doc.nodes[cell].parent].parent, -1)

	// Text: one chunk, "A " and "B" (whitespace collapsed, bold span).
	testing.expect_value(t, len(s.doc.texts), 1)
	testing.expect_value(t, len(s.doc.pieces), 2)
	testing.expect_value(t, s.doc.pieces[0].text, "A ")
	testing.expect_value(t, s.doc.pieces[0].dx, 2)
	testing.expect_value(t, s.doc.pieces[1].weight, 700)
}

// Uses draw definitions by reference: uses starting from the same style
// share one, a use of a use refers to a use, a symbol's content converts
// once; an id names one node, which overrides and bounding boxes follow
// through the uses. Kept attributes and groups for editors.
@(test)
test_use_references :: proc(t: ^testing.T) {
	keep := [?]string{"inkscape:label", "inkscape:groupmode", "class"}
	doc, err := parse(transmute([]u8)string(`<svg xmlns="http://www.w3.org/2000/svg" xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" width="100" height="40">
		<defs>
			<rect id="cell" width="10" height="10"/>
			<symbol id="sym" viewBox="0 0 10 10"><use id="inner" href="#cell"/></symbol>
		</defs>
		<g id="layer" inkscape:label="Cells" inkscape:groupmode="layer" class="a b">
			<use id="u1" href="#cell" fill="red"/>
			<use id="u2" href="#cell" x="20" fill="red"/>
			<use id="u3" href="#cell" x="40" fill="blue"/>
			<use id="u4" href="#u1" x="60"/>
			<use id="s1" href="#sym" y="20" width="20" height="20"/>
			<use id="s2" href="#sym" x="30" y="20" width="20" height="20"/>
		</g>
		<g><rect x="90" width="5" height="5"/></g>
	</svg>`), {keep_attributes = keep[:], keep_groups = true})
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	node :: proc(doc: ^Document, id: string) -> Node {
		return doc.nodes[find(doc, id)]
	}
	u1, u2, u3, u4 := node(&doc, "u1"), node(&doc, "u2"), node(&doc, "u3"), node(&doc, "u4")
	testing.expect(t, u1.kind == .Use && u2.kind == .Use && u3.kind == .Use && u4.kind == .Use)
	testing.expect_value(t, u2.data, u1.data)
	// Blue inherits into the rect: a definition of its own, with the id.
	testing.expect(t, u3.data != u1.data && doc.nodes[u3.data].id == doc.nodes[u1.data].id)
	testing.expect_value(t, u4.data, find(&doc, "u1"))
	s1, s2 := node(&doc, "s1"), node(&doc, "s2")
	sym_use := doc.nodes[s1.first_child]
	testing.expect_value(t, sym_use.kind, Node_Kind.Use)
	testing.expect_value(t, doc.nodes[s2.first_child].data, sym_use.data)
	testing.expect_value(t, doc.nodes[sym_use.data].parent, -1)
	// Three definitions of #cell (red, blue, and black in the symbol), and
	// the last rect.
	testing.expect_value(t, len(doc.shapes), 4)
	// #inner sits in the symbol's content: where s1 puts it.
	b, ok := element_bbox(&doc, "inner")
	testing.expect(t, ok)
	testing.expect_value(t, b, vg.Rect{0, 20, 20, 20})
	box, _ := element_bbox(&doc, "u4")
	testing.expect_value(t, box, vg.Rect{60, 0, 10, 10})

	layer := find(&doc, "layer")
	kept: [3]string
	for a in doc.attributes {
		if a.node == layer {
			kept[a.name] = a.value
		}
	}
	testing.expect_value(t, kept, [3]string{"Cells", "layer", "a b"})
	// keep_groups: the group around the last rect has a node.
	last := doc.nodes[len(doc.nodes) - 1]
	testing.expect(t, last.kind == .Shape && doc.nodes[last.parent].kind == .Group && last.parent != 0)
}

@(test)
test_use_references_draw :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="40">
		<defs>
			<rect id="cell" width="10" height="10"/>
			<symbol id="sym" viewBox="0 0 10 10"><use href="#cell"/></symbol>
		</defs>
		<use id="u1" href="#cell" fill="red"/>
		<use href="#cell" x="20" fill="red"/>
		<use href="#cell" x="40" fill="blue"/>
		<use href="#u1" x="60"/>
		<use href="#sym" y="20" width="20" height="20"/>
		<use href="#sym" x="30" y="20" width="20" height="20"/>
	</svg>`)
	fx_draw(&s)
	RED, BLUE, BLACK, WHITE :: [4]u8{255, 0, 0, 255}, [4]u8{0, 0, 255, 255}, [4]u8{0, 0, 0, 255}, [4]u8{255, 255, 255, 255}
	testing.expect(t, close_to(px(&s, 5, 5), RED))
	testing.expect(t, close_to(px(&s, 25, 5), RED))
	testing.expect(t, close_to(px(&s, 45, 5), BLUE))
	testing.expect(t, close_to(px(&s, 65, 5), RED))
	testing.expect(t, close_to(px(&s, 15, 35), BLACK))
	testing.expect(t, close_to(px(&s, 45, 35), BLACK))
	testing.expect(t, close_to(px(&s, 15, 5), WHITE))
	// An override of #cell reaches every use of every definition of it.
	ovs := [?]Override{{id = "cell", fill = vg.Color{0, 1, 0, 1}}}
	fx_draw(&s, ovs[:])
	for q in ([][2]int{{5, 5}, {25, 5}, {45, 5}, {65, 5}, {15, 35}, {45, 35}}) {
		testing.expect(t, close_to(px(&s, q.x, q.y), {0, 255, 0, 255}))
	}
}

@(test)
test_use_before_target :: proc(t: ^testing.T) {
	// Uses before their target (an editor's clones below the original).
	src := `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="20">
		<use id="u1" href="#cell" x="20"/>
		<g fill="blue"><use id="u2" href="#cell" x="40"/></g>
		<rect id="cell" width="10" height="10"/>
		<use id="u3" href="#cell" x="60"/>
	</svg>`
	doc, err := parse(transmute([]u8)string(src))
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	// The definition u1 made is the drawing's node of #cell, as if u1 came
	// after it; u2's style differs (blue inherits): its own, outside.
	cell := find(&doc, "cell")
	testing.expect_value(t, doc.nodes[cell].parent, 0)
	u1, u2, u3 := doc.nodes[find(&doc, "u1")], doc.nodes[find(&doc, "u2")], doc.nodes[find(&doc, "u3")]
	testing.expect_value(t, u1.data, cell)
	testing.expect_value(t, u3.data, cell)
	testing.expect(t, u2.kind == .Use && u2.data != cell && doc.nodes[u2.data].parent == -1)
	testing.expect_value(t, len(doc.shapes), 2)
	box, _ := element_bbox(&doc, "cell")
	testing.expect_value(t, box, vg.Rect{0, 0, 10, 10})
	box, _ = element_bbox(&doc, "u1")
	testing.expect_value(t, box, vg.Rect{20, 0, 10, 10})

	s: Fx
	defer fx_close(&s)
	fx_open(&s, src)
	fx_draw(&s)
	BLUE, BLACK, WHITE :: [4]u8{0, 0, 255, 255}, [4]u8{0, 0, 0, 255}, [4]u8{255, 255, 255, 255}
	for q in ([][2]int{{5, 5}, {25, 5}, {65, 5}}) {
		testing.expect(t, close_to(px(&s, q.x, q.y), BLACK))
	}
	testing.expect(t, close_to(px(&s, 45, 5), BLUE))
	testing.expect(t, close_to(px(&s, 15, 5), WHITE))
}

@(test)
test_svg_parse_errors :: proc(t: ^testing.T) {
	_, err := parse(transmute([]u8)string("<html></html>"))
	testing.expect_value(t, err, Error.Not_Svg)
	doc, err2 := parse(transmute([]u8)string(`<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><blink/><rect width="5" height="5" text-decoration="underline"/></svg>`))
	defer destroy(&doc)
	testing.expect_value(t, err2, Error.None)
	testing.expect_value(t, len(doc.warnings), 2)
}

@(test)
test_svg_draw_shapes_and_overrides :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
		<rect id="a" x="0" y="0" width="20" height="20" fill="#ff0000"/>
		<g id="g" fill="#0000ff"><rect x="20" y="0" width="20" height="20"/></g>
		<rect id="hidden" x="0" y="0" width="10" height="10" fill="#00ff00" visibility="hidden"/>
	</svg>`)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 15, 15), {255, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 30, 10), {0, 0, 255, 255}))
	testing.expect(t, close_to(px(&s, 5, 5), {255, 0, 0, 255}))

	// Overrides: a fill on the group reaches the inheriting child, opacity
	// and a local transform on #a, visibility forces #hidden on.
	ovs := [?]Override {
		{id = "g", fill = vg.Color{0, 0, 0, 1}},
		{id = "a", opacity = 0.5, transform = vg.transform_translation(0, 10)},
		{id = "hidden", visible = true},
	}
	fx_draw(&s, ovs[:])
	testing.expect(t, close_to(px(&s, 30, 10), {0, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 15, 5), {255, 255, 255, 255}))
	testing.expect(t, close_to(px(&s, 15, 15), {255, 128, 128, 255}))
	testing.expect(t, close_to(px(&s, 5, 5), {0, 255, 0, 255}))
}

@(test)
test_svg_draw_clip_mask_gradient :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="60" height="20">
		<clipPath id="c" clipPathUnits="objectBoundingBox"><rect width="0.5" height="1"/></clipPath>
		<mask id="m"><rect x="20" y="0" width="20" height="20" fill="#808080"/></mask>
		<linearGradient id="lg"><stop offset="0" stop-color="#000"/><stop offset="1" stop-color="#fff"/></linearGradient>
		<rect width="20" height="20" fill="#ff0000" clip-path="url(#c)"/>
		<rect x="20" width="20" height="20" fill="#0000ff" mask="url(#m)"/>
		<rect x="40" width="20" height="20" fill="url(#lg)"/>
	</svg>`)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 4, 10), {255, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 15, 10), {255, 255, 255, 255}))
	// A 50% grey luminance mask (sRGB luminance of #808080 is 0.502).
	testing.expect(t, close_to(px(&s, 30, 10), {127, 127, 255, 255}, 3))
	// The gradient runs over the shape's box: dark at its left, light at its right.
	l, r := px(&s, 41, 10), px(&s, 58, 10)
	testing.expect(t, l[0] < 30 && r[0] > 225)
}

@(test)
test_svg_filter_region :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	// A flood would cover the whole canvas: the region cuts it to the
	// shape's box grown by 10%.
	fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<filter id="f"><feFlood flood-color="#00ff00"/></filter>
		<rect x="40" y="40" width="20" height="20" fill="#000" filter="url(#f)"/>
	</svg>`)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 50, 50), {0, 255, 0, 255}))
	testing.expect(t, close_to(px(&s, 39, 50), {0, 255, 0, 255}))
	testing.expect(t, close_to(px(&s, 35, 50), {255, 255, 255, 255}))
	testing.expect(t, close_to(px(&s, 5, 5), {255, 255, 255, 255}))
}

@(test)
test_zero_length_caps :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
		<path d="M10 10 L10 10" stroke="#000" stroke-width="10" stroke-linecap="round"/>
		<path d="M30 10 Z" stroke="#000" stroke-width="10" stroke-linecap="butt"/>
	</svg>`)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 10, 10), {0, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 13, 10), {0, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 30, 10), {255, 255, 255, 255}))
}

@(test)
test_svg_css_colors :: proc(t: ^testing.T) {
	c, ok := vg.css_color_parse("rgb(255, 0, 0)")
	testing.expect(t, ok && c == vg.Color{1, 0, 0, 1})
	c, ok = vg.css_color_parse("cornflowerblue")
	testing.expect(t, ok && close_to({u8(c.r * 255 + 0.5), u8(c.g * 255 + 0.5), u8(c.b * 255 + 0.5), 255}, {100, 149, 237, 255}, 0))
	c, ok = vg.css_color_parse("hsla(120, 100%, 50%, 0.5)")
	testing.expect(t, ok && c == vg.Color{0, 1, 0, 0.5})
	_, ok = vg.css_color_parse("notacolor")
	testing.expect(t, !ok)
}

// An element keeps every attribute in a small file (core:encoding/xml
// before Odin dev-2026-12 kept the first 8 in a file under 2 KB).
@(test)
test_svg_many_attributes :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
		<rect id="r" x="5" y="5" width="30" height="30" rx="4" ry="4" fill="none" stroke="#0000ff" stroke-width="2" stroke-dasharray="0 6" stroke-linecap="round" stroke-linejoin="round" stroke-miterlimit="8" stroke-opacity="0.5" stroke-dashoffset="1" data-a="1" data-b="2" data-c="3" data-d="4" data-e="5" data-f="6" data-g="7" data-h="8" data-i="9" data-j="10" fill-rule="evenodd"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	st := s.doc.shapes[s.doc.nodes[find(&s.doc, "r")].data].style
	testing.expect_value(t, st.stroke.color, vg.Color{0, 0, 1, 1})
	testing.expect_value(t, st.dash.count, 2)
	testing.expect_value(t, st.cap, vg.Line_Cap.Round)
	testing.expect_value(t, st.join, vg.Line_Join.Round)
	testing.expect_value(t, st.miter_limit, 8)
	testing.expect_value(t, st.stroke_opacity, 0.5)
	testing.expect_value(t, st.dash_offset, 1)
	testing.expect_value(t, st.fill_rule, vg.Fill_Rule.Even_Odd)
}

// display="none" with an id is kept, off: drawn only when an override shows it.
@(test)
test_svg_display_none_override :: proc(t: ^testing.T) {
	src := `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 10 10">
		<g id="alt" display="none"><rect x="0" y="0" width="10" height="10" fill="#00ff00"/></g>
		<rect id="gone" display="none" x="0" y="0" width="1" height="1" fill="#ff0000"/>
	</svg>`
	doc, err := parse(transmute([]u8)src)
	testing.expect_value(t, err, Error.None)
	defer destroy(&doc)
	_, has_alt := doc.id_map["alt"]
	_, has_gone := doc.id_map["gone"]
	testing.expect(t, has_alt && has_gone)
}


// An override showing a visibility="hidden" group shows what inherits its
// visibility; a child with its own visibility="hidden" stays hidden.
@(test)
test_svg_visible_override :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
		<g id="eyes" visibility="hidden">
			<rect width="20" height="20" fill="red"/>
			<rect x="20" width="20" height="20" fill="blue" visibility="hidden"/>
		</g></svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 10, 10), {255, 255, 255, 255}))
	ovs := [?]Override{{id = "eyes", visible = true}}
	fx_draw(&s, ovs[:])
	testing.expect(t, close_to(px(&s, 10, 10), {255, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 30, 10), {255, 255, 255, 255}))
}

// An element kept with display="none" (for an override to show) is not in
// its parent's bounding box: a bounding-box flood on the group covers only
// the visible rect.
@(test)
test_svg_off_bbox :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<filter id="f" x="0" y="0" width="1" height="1"><feFlood flood-color="blue"/></filter>
		<g filter="url(#f)">
			<rect width="20" height="20" fill="red"/>
			<rect id="alt" x="60" y="60" width="20" height="20" display="none"/>
		</g></svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 10, 10), {0, 0, 255, 255}))
	testing.expect(t, close_to(px(&s, 50, 50), {255, 255, 255, 255}))
}

// Blur under a non-uniform scale is per axis: stdDeviation 2 under
// scale(4, 1) is sigma 8 across and 2 down (resvg), not 5 both ways.
@(test)
test_svg_blur_axis_scale :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80">
		<filter id="b" filterUnits="userSpaceOnUse" x="-100" y="-100" width="400" height="400"><feGaussianBlur stdDeviation="2"/></filter>
		<g transform="scale(4,1)"><rect x="10" y="20" width="5" height="20" filter="url(#b)"/></g></svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	// 4 px below the bottom edge (y = 40): about 2 sigma at sigma 2.
	below := px(&s, 50, 44)
	// 8 px right of the right edge (x = 60): 1 sigma at sigma 8.
	right := px(&s, 68, 30)
	testing.expectf(t, below.r > 245, "below the edge: %v", below)
	testing.expectf(t, right.r < 230, "right of the edge: %v", right)
}

// Once warm, drawing a document allocates nothing: shapes, gradients, a
// dashed stroke, group opacity, a clip, a mask, a filter, text and an
// override that moves every frame.
@(test)
test_svg_no_allocation_when_warm :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">
		<defs>
			<linearGradient id="g"><stop offset="0" stop-color="red"/><stop offset="0.5" stop-color="lime" stop-opacity="0.5"/><stop offset="1" stop-color="blue"/></linearGradient>
			<clipPath id="c"><circle cx="20" cy="20" r="18"/></clipPath>
			<mask id="m"><rect width="64" height="64" fill="white"/><circle cx="40" cy="40" r="8" fill="black"/></mask>
			<filter id="f"><feGaussianBlur stdDeviation="1.5"/><feOffset dx="2" dy="2"/></filter>
		</defs>
		<g id="spin" opacity="0.8"><rect width="40" height="40" fill="url(#g)" stroke="black" stroke-dasharray="3 2"/></g>
		<g clip-path="url(#c)"><rect width="64" height="64" fill="orange"/></g>
		<g mask="url(#m)" filter="url(#f)"><circle cx="40" cy="40" r="16" fill="purple"/></g>
		<text x="4" y="60" font-size="10">Warm <tspan font-weight="bold">text</tspan></text>
		</svg>`)
	testing.expect_value(t, err, Error.None)
	draw :: proc(s: ^Fx, i: int) {
		ovs := [?]Override{{id = "spin", transform = vg.transform_rotation(f32(i) * 0.05)}}
		fx_draw(s, ovs[:])
	}
	for i in 0 ..< 30 {
		draw(&s, i)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	{
		context.allocator = mem.tracking_allocator(&track)
		for i in 0 ..< 30 {
			draw(&s, i)
		}
	}
	testing.expect_value(t, track.total_allocation_count, 0)
}

// Every property has a row: a unique name the lookup finds, a parser and a
// copy (props).
@(test)
test_svg_prop_table :: proc(t: ^testing.T) {
	for info, prop in props {
		testing.expectf(t, info.name != "" && info.apply != nil && info.copy != nil, "%v: incomplete row", prop)
		found, ok := prop_from_name(info.name)
		testing.expectf(t, ok && found == prop, "%q finds %v", info.name, found)
	}
}

// A clip path uses its text's outlines whatever the text's own fill
// (fill="none" included), as it does for shapes (both are filled white
// when parsed into a clip).
@(test)
test_svg_clip_text_fill_none :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="60">
		<clipPath id="c"><text x="4" y="50" font-size="60" fill="none">H</text></clipPath>
		<rect width="80" height="60" fill="blue" clip-path="url(#c)"/></svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	blue := 0
	for y in 0 ..< 60 {
		for x in 0 ..< 80 {
			if p := px(&s, x, y); p.b > 200 && p.r < 50 {
				blue += 1
			}
		}
	}
	testing.expectf(t, blue > 100, "clipped area: %d blue pixels", blue)
}

// A render called by three lanes (oplat's work.run_lanes) draws what one
// thread draws: a frame's runs, a group, a two-pass blur and feTurbulence.
// Lane 0 records the frame; the others only join its render.
@(test)
test_sw_lanes_bands_match :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="128">
		<filter id="f"><feTurbulence baseFrequency="0.05" numOctaves="2"/></filter>
		<filter id="b"><feGaussianBlur stdDeviation="3"/></filter>
		<rect width="64" height="128" filter="url(#f)"/>
		<g opacity="0.5"><circle cx="32" cy="40" r="20" fill="#08f" filter="url(#b)"/>
		<rect x="8" y="70" width="48" height="40" rx="6" fill="#f80"/></g></svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	alone := slice.clone(s.backend.pixels, context.temp_allocator)
	work.run_lanes(3, proc(data: rawptr) {
		s := (^Fx)(data)
		if lane, _ := work.lane_here(); lane == 0 {
			fx_draw(s)
		} else {
			vg.renderer_flush(&s.renderer, &s.canvas)
		}
	}, &s)
	testing.expect(t, slice.equal(alone, s.backend.pixels))
}

@(test)
test_limits_svg :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	s: Limits_Fx
	limits_fx_open(&s)
	defer limits_fx_close(&s)
	b := strings.builder_make(context.temp_allocator)

	// 2000 nested groups: past Depth, the rest is skipped.
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">`)
	for _ in 0 ..< 2000 {
		strings.write_string(&b, "<g>")
	}
	strings.write_string(&b, `<rect width="10" height="10"/>`)
	for _ in 0 ..< 2000 {
		strings.write_string(&b, "</g>")
	}
	strings.write_string(&b, "</svg>")
	testing.expect(t, strings.contains(hostile(t, &s, strings.to_string(b)), "nesting depth"))

	// <use> fan-out, ten copies a level: 10^7 elements asked for.
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><rect id="a0" width="1" height="1"/>`)
	for level in 1 ..= 7 {
		strings.write_string(&b, `<g id="a`)
		strings.write_int(&b, level)
		strings.write_string(&b, `">`)
		for _ in 0 ..< 10 {
			strings.write_string(&b, `<use href="#a`)
			strings.write_int(&b, level - 1)
			strings.write_string(&b, `"/>`)
		}
		strings.write_string(&b, "</g>")
	}
	strings.write_string(&b, `</defs><use href="#a7"/></svg>`)
	testing.expect(t, strings.contains(hostile(t, &s, strings.to_string(b)), "SVG elements"))

	// <mask> DAG fan-out, ten masked rects per level: 10^7 passes asked for.
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><mask id="m0"><rect width="64" height="64" fill="white"/></mask>`)
	for level in 1 ..= 7 {
		strings.write_string(&b, `<mask id="m`)
		strings.write_int(&b, level)
		strings.write_string(&b, `">`)
		for _ in 0 ..< 10 {
			strings.write_string(&b, `<rect width="64" height="64" fill="white" mask="url(#m`)
			strings.write_int(&b, level - 1)
			strings.write_string(&b, `)"/>`)
		}
		strings.write_string(&b, "</mask>")
	}
	strings.write_string(&b, `</defs><rect width="64" height="64" mask="url(#m7)"/></svg>`)
	// Lower limits than the defaults: what matters is that they hold.
	low := vg.DEFAULT_LIMITS
	low[.Svg_Effect_Passes] = 256
	low[.Svg_Nodes_Drawn] = 5_000
	limited: bit_set[vg.Limit]
	hostile(t, &s, strings.to_string(b), &limited, &low)
	testing.expect(t, .Svg_Effect_Passes in limited)

	// The same with patterns, two per level, 28 levels.
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><pattern id="p0" width="9" height="9" patternUnits="userSpaceOnUse"><rect width="4" height="4" fill="red"/></pattern>`)
	for level in 1 ..< 28 {
		fmt.sbprintf(&b, `<pattern id="p%d" width="9" height="9" patternUnits="userSpaceOnUse"><rect width="9" height="9" fill="url(#p%d)"/><rect width="9" height="9" fill="url(#p%d)"/></pattern>`, level, level - 1, level - 1)
	}
	strings.write_string(&b, `</defs><rect width="64" height="64" fill="url(#p27)"/></svg>`)
	limited = {}
	hostile(t, &s, strings.to_string(b), &limited, &low)
	testing.expect(t, .Svg_Effect_Passes in limited)

	// One big mask at each of many uses: nodes, not passes, run out.
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><mask id="m">`)
	for _ in 0 ..< 200 {
		strings.write_string(&b, `<rect width="1" height="1" fill="white"/>`)
	}
	strings.write_string(&b, `</mask></defs>`)
	for _ in 0 ..< 200 {
		strings.write_string(&b, `<rect width="1" height="1" mask="url(#m)"/>`)
	}
	strings.write_string(&b, `</svg>`)
	limited = {}
	hostile(t, &s, strings.to_string(b), &limited, &low)
	testing.expect(t, .Svg_Nodes_Drawn in limited)

	// Chains of definitions: the parser and each draw stop at the depth.
	for kind in ([?][2]string{{"clipPath", "clip-path"}, {"mask", "mask"}}) {
		strings.builder_reset(&b)
		strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs>`)
		for i in 0 ..< 50_000 {
			fmt.sbprintf(&b, `<%s id="d%d" %s="url(#d%d)"><rect width="9" height="9"/></%s>`, kind[0], i, kind[1], i + 1, kind[0])
		}
		fmt.sbprintf(&b, `</defs><rect width="9" height="9" %s="url(#d0)"/></svg>`, kind[1])
		testing.expect(t, strings.contains(hostile(t, &s, strings.to_string(b)), "nesting depth"))
	}
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><mask id="m0"><rect width="9" height="9"/></mask></defs>`)
	for i in 1 ..< 20 {
		fmt.sbprintf(&b, `<defs><mask id="m%d">`, i)
		for _ in 0 ..< 200 {
			strings.write_string(&b, `<g opacity=".9">`)
		}
		fmt.sbprintf(&b, `<rect width="9" height="9" mask="url(#m%d)"/>`, i - 1)
		for _ in 0 ..< 200 {
			strings.write_string(&b, `</g>`)
		}
		fmt.sbprintf(&b, `</mask></defs><rect width="1" height="1" mask="url(#m%d)"/>`, i)
	}
	strings.write_string(&b, `</svg>`)
	limited = {}
	hostile(t, &s, strings.to_string(b), &limited)
	testing.expect(t, .Depth in limited)

	// A filter's copy per element counts: 20 primitives on 100 elements.
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><defs><filter id="f" primitiveUnits="objectBoundingBox">`)
	for _ in 0 ..< 20 {
		strings.write_string(&b, `<feOffset dx="0.1"/>`)
	}
	strings.write_string(&b, `</filter></defs>`)
	for _ in 0 ..< 100 {
		strings.write_string(&b, `<rect width="1" height="1" filter="url(#f)"/>`)
	}
	strings.write_string(&b, `</svg>`)
	few := vg.DEFAULT_LIMITS
	few[.Svg_Elements] = 1000
	testing.expect(t, strings.contains(hostile(t, &s, strings.to_string(b), nil, &few), "SVG elements"))

	// Malformed `<![` in element body returns .Xml without hanging.
	bad_cdata, bad_err := parse(transmute([]u8)string(`<svg xmlns="http://www.w3.org/2000/svg"><![bad</svg>`))
	destroy(&bad_cdata)
	testing.expect_value(t, bad_err, Error.Xml)
	for spaced in ([?]string{`<svg xmlns="http://www.w3.org/2000/svg">< ![<</svg>`, `<svg xmlns="http://www.w3.org/2000/svg"><! [<</svg>`}) {
		spaced_doc, spaced_err := parse(transmute([]u8)spaced)
		destroy(&spaced_doc)
		testing.expect_value(t, spaced_err, Error.Xml)
	}

	// Dashes too fine to count draw the stroke undashed (dashed when
	// parsed).
	testing.expect(t, strings.contains(hostile(t, &s, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><path d="M0 32 H64" stroke="black" stroke-width="4" stroke-dasharray="1e-7"/></svg>`), "dashes per stroke"))
	testing.expect_value(t, s.backend.pixels[(32 * 64 + 32) * 4], 0)

	octaves := `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><filter id="f"><feTurbulence baseFrequency="0.05" numOctaves="1000000000"/></filter><rect width="64" height="64" filter="url(#f)"/></svg>`
	testing.expect(t, strings.contains(hostile(t, &s, octaves), "octaves"))

	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><filter id="f">`)
	for _ in 0 ..< 1000 {
		strings.write_string(&b, `<feOffset dx="0.01"/>`)
	}
	strings.write_string(&b, `</filter><rect width="10" height="10" filter="url(#f)"/></svg>`)
	testing.expect(t, strings.contains(hostile(t, &s, strings.to_string(b)), "filter primitives"))

	// A descendant selector that cannot match backtracks over every
	// ancestor pairing: C(200, 4) steps for this one (selectors have at
	// most 6 parts).
	strings.builder_reset(&b)
	strings.write_string(&b, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><style>.nope g g g g rect { fill: red }</style>`)
	for _ in 0 ..< 200 {
		strings.write_string(&b, "<g>")
	}
	strings.write_string(&b, `<rect width="10" height="10"/>`)
	for _ in 0 ..< 200 {
		strings.write_string(&b, "</g>")
	}
	strings.write_string(&b, "</svg>")
	testing.expect(t, strings.contains(hostile(t, &s, strings.to_string(b)), "CSS selector steps"))
}

// An SVG's filled geometry as one path, under its transforms, skipping what
// draws nothing; an element's subtree by id.
@(test)
test_svg_element_path :: proc(t: ^testing.T) {
	markup := `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="200" height="100" viewBox="0 0 100 50">
	<defs><rect id="tile" width="4" height="4"/></defs>
	<g id="mark" transform="translate(10 5)">
		<rect width="20" height="10"/>
		<circle cx="40" cy="5" r="5" fill-rule="evenodd"/>
		<use xlink:href="#tile" x="60"/>
	</g>
	<rect x="0" y="40" width="5" height="5" display="none"/>
	<rect x="10" y="40" width="5" height="5" visibility="hidden"/>
	<rect x="20" y="40" width="5" height="5" fill="none" stroke="black"/>
	<rect x="30" y="40" width="5" height="5" opacity="0"/>
	<g id="shown"><rect x="90" y="40" width="5" height="5"/></g>
	<g id="spare" display="none"><rect x="40" y="40" width="5" height="5"/><rect x="50" y="40" width="5" height="5" display="none"/></g>
</svg>`
	doc, err := parse(transmute([]u8)string(markup))
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	p: vg.Path
	defer vg.path_destroy(&p)

	rule, mixed, found := element_path(&doc, &p)
	testing.expect(t, found && mixed)
	_, n := flat_area(&p)
	testing.expect_value(t, n, 4) // the mark's three shapes and the shown rect
	// Document coordinates: the viewBox scales by 2.
	testing.expect(t, filled(&p, 2 * (10 + 10), 2 * (5 + 5), .Non_Zero)) // rect
	testing.expect(t, filled(&p, 2 * (10 + 40), 2 * (5 + 5), .Non_Zero)) // circle
	testing.expect(t, filled(&p, 2 * (10 + 62), 2 * (5 + 2), .Non_Zero)) // use
	testing.expect(t, filled(&p, 2 * 92, 2 * 42, .Non_Zero))
	for x in ([?]f32{2, 12, 22, 32}) {
		testing.expect(t, !filled(&p, 2 * x, 2 * 42, .Non_Zero))
	}

	vg.path_reset(&p)
	rule, mixed, found = element_path(&doc, &p, "shown")
	testing.expect(t, found && !mixed && rule == .Non_Zero)
	_, n = flat_area(&p)
	testing.expect_value(t, n, 1)

	vg.path_reset(&p)
	_, _, found = element_path(&doc, &p, "mark")
	_, n = flat_area(&p)
	testing.expect(t, found)
	testing.expect_value(t, n, 3)
	testing.expect(t, filled(&p, 2 * (10 + 10), 2 * (5 + 5), .Non_Zero))

	// Asked for by id, a display="none" element gives its geometry (not
	// that of its own hidden children).
	vg.path_reset(&p)
	_, _, found = element_path(&doc, &p, "spare")
	_, n = flat_area(&p)
	testing.expect(t, found)
	testing.expect_value(t, n, 1)

	_, _, found = element_path(&doc, &p, "nope")
	testing.expect(t, !found)
}

// SVG text joins the path when the document's layout is given.
@(test)
test_svg_element_path_text :: proc(t: ^testing.T) {
	fonts: vg.Font_Collection
	vg.font_collection_init(&fonts)
	defer vg.font_collection_destroy(&fonts)
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="200" height="100"><g transform="translate(100 0)"><text id="t" x="10" y="60" font-size="40">Hi</text></g></svg>`
	doc, _ := parse(transmute([]u8)string(markup), {fonts = &fonts})
	defer destroy(&doc)
	text: Layout
	defer layout_destroy(&text)
	layout(&doc, &fonts, &text)
	p: vg.Path
	defer vg.path_destroy(&p)
	element_path(&doc, &p)
	testing.expect(t, vg.path_is_empty(&p)) // no layout, no text
	rule, mixed, found := element_path(&doc, &p, "t", &text)
	testing.expect(t, found && !mixed && rule == .Non_Zero)
	_, n := flat_area(&p)
	testing.expect(t, n >= 2)
	f: vg.Flat_Path
	defer vg.flat_path_destroy(&f)
	vg.path_flatten(&p, &f)
	for q in f.points {
		testing.expect(t, q.x >= 110 && q.x < 200 && q.y > 20 && q.y <= 60.5)
	}
}

// SVG 2 wrapped text: shape-inside's rect less shape-padding, lines
// placed from its top and those reaching below it not drawn; inline-size
// from the text's x, y, each line centred by text-anchor; white-space's
// newlines and line-height as a percentage and as a number.
@(test)
test_svg_wrapped_text :: proc(t: ^testing.T) {
	fonts: vg.Font_Collection
	vg.font_collection_init(&fonts)
	defer vg.font_collection_destroy(&fonts)
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200">
<rect id="r" x="10" y="20" width="100" height="30" display="none"/>
<text style="font-size:10px;line-height:150%;shape-inside:url(#r);shape-padding:5">aaa bbb ccc ddd eee fff ggg hhh</text>
<text x="50" y="80" style="font-size:10px;inline-size:40px;text-anchor:middle">aa bb cc dd ee</text>
<text x="0" y="120" style="font-size:10px;line-height:2;white-space:pre-line">a
   b</text>
</svg>`
	doc, err := parse(transmute([]u8)string(markup), {fonts = &fonts})
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.texts), 3)
	w := doc.texts[0].wrap
	testing.expect(t, w.inside && w.width == 90 && w.x == 15 && w.y == 25 && w.bottom == 45 && w.line_height == 15)
	l: vg.Text_Layout
	defer vg.text_layout_destroy(&l)
	pieces: [dynamic]vg.Text_Piece
	defer delete(pieces)
	tp: vg.Text_Path
	defer vg.text_path_destroy(&tp)
	lay :: proc(fonts: ^vg.Font_Collection, doc: ^Document, i: int, l: ^vg.Text_Layout, pieces: ^[dynamic]vg.Text_Piece, tp: ^vg.Text_Path) {
		tx := &doc.texts[i]
		layout_chunk(fonts, doc, &doc.chunks[tx.chunks.start], {}, 0, l, pieces, tp, &tx.wrap)
	}
	lay(&fonts, &doc, 0, &l, &pieces, &tp)
	testing.expect(t, len(l.lines) >= 2 && abs(l.lines[1].y - l.lines[0].y - 15) < 0.01)
	first_line := l.lines[0].count
	// Only the first line's box (25 to 40) fits above 45.
	text: Layout
	defer layout_destroy(&text)
	layout(&doc, &fonts, &text)
	drawn: u32
	for run in text.runs[text.texts[0].start:][:text.texts[0].count] {
		drawn += run.glyphs.count
	}
	testing.expect_value(t, int(drawn), first_line)
	// inline-size: lines of at most 40 px, each centred on x = 50.
	w = doc.texts[1].wrap
	testing.expect(t, !w.inside && w.width == 40)
	lay(&fonts, &doc, 1, &l, &pieces, &tp)
	testing.expect(t, len(l.lines) >= 2)
	for line in l.lines {
		testing.expect(t, abs(l.glyphs[line.first].x - (50 - line.width / 2)) < 0.01)
	}
	// pre-line: the newline breaks the line, the spaces after it go; the
	// lines two font sizes apart.
	testing.expect_value(t, doc.pieces[doc.chunks[doc.texts[2].chunks.start].pieces.start].text, "a\nb")
	testing.expect_value(t, doc.texts[2].wrap.line_height, 20)
	lay(&fonts, &doc, 2, &l, &pieces, &tp)
	testing.expect(t, len(l.lines) == 2 && abs(l.lines[1].y - l.lines[0].y - 20) < 0.01)
}

@(test)
test_svg_css_and_override_edge_cases :: proc(t: ^testing.T) {
	// CSS comments in selector/body, inline !important beating stylesheet !important,
	// Override.fill reaching <symbol> via <use>, Override.stroke on stroke="none",
	// and font-size="0" producing zero glyphs without NaN.
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
	<style>
		/* lead */ rect/*mid*/#r1 { /* body */ fill: #0000ff !important; }
	</style>
	<defs>
		<symbol id="sym" viewBox="0 0 20 20">
			<rect width="20" height="20"/>
		</symbol>
	</defs>
	<rect id="r1" x="0" y="0" width="20" height="20" style="fill: #ff0000 !important"/>
	<use id="u1" href="#sym" x="20" y="0" width="20" height="20"/>
	<text x="5" y="15" font-size="0" style="line-height: 10px">Hidden</text>
</svg>`
	s: Fx
	defer fx_close(&s)
	testing.expect_value(t, fx_open(&s, markup), Error.None)
	testing.expect_value(t, len(s.text.glyphs), 0)

	overrides := [?]Override{
		{id = "u1", fill = vg.Color{1, 0, 0, 1}},
	}
	fx_draw(&s, overrides[:])

	red := [4]u8{255, 0, 0, 255}
	testing.expect(t, close_to(px(&s, 10, 10), red))
	testing.expect(t, close_to(px(&s, 30, 10), red))
}

// Ordinary files that use a definition many times: every use is drawn. The
// limits are far above these.
@(test)
test_svg_many_uses :: proc(t: ^testing.T) {
	b := strings.builder_make()
	defer strings.builder_destroy(&b)
	HEAD :: `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">`
	defs := [?]string{
		`<defs><pattern id="d" width="4" height="4" patternUnits="userSpaceOnUse"><rect width="4" height="4" fill="red"/></pattern></defs>`,
		`<defs><mask id="d"><rect width="64" height="64" fill="white"/></mask></defs>`,
	}
	uses := [?]string{`fill="url(#d)"`, `fill="red" mask="url(#d)"`}
	for def, k in defs {
		strings.builder_reset(&b)
		strings.write_string(&b, HEAD)
		strings.write_string(&b, def)
		for i in 0 ..< 400 {
			fmt.sbprintf(&b, `<rect x="%d" y="%d" width="1" height="1" %s/>`, i % 64, i / 64, uses[k])
		}
		strings.write_string(&b, `</svg>`)
		s: Fx
		defer fx_close(&s)
		testing.expect_value(t, fx_open(&s, strings.to_string(b)), Error.None)
		fx_draw(&s)
		testing.expect_value(t, s.r.limited, bit_set[vg.Limit]{})
		for i in 0 ..< 400 {
			testing.expectf(t, close_to(px(&s, i % 64, i / 64), {255, 0, 0, 255}), "%s, rect %d: %v", uses[k], i, px(&s, i % 64, i / 64))
		}
	}

	// Parsing only: the elements budget counts elements, not uses.
	strings.builder_reset(&b)
	strings.write_string(&b, HEAD)
	strings.write_string(&b, `<defs><clipPath id="c"><rect width="64" height="64"/></clipPath><mask id="m"><rect width="64" height="64" fill="white"/></mask></defs>`)
	for _ in 0 ..< 20_000 {
		strings.write_string(&b, `<rect width="1" height="1" clip-path="url(#c)"/><g mask="url(#m)"/>`)
	}
	strings.write_string(&b, `</svg>`)
	doc, err := parse(b.buf[:])
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.warnings), 0)

	// A filter resolved per element, on ordinary element counts.
	strings.builder_reset(&b)
	strings.write_string(&b, HEAD)
	strings.write_string(&b, `<defs><filter id="f" primitiveUnits="objectBoundingBox"><feOffset dx="0.1" result="a"/><feGaussianBlur stdDeviation="0.05"/><feOffset dy="0.1"/><feBlend in="a"/><feOffset dx="0"/></filter></defs>`)
	for _ in 0 ..< 1000 {
		strings.write_string(&b, `<rect width="1" height="1" filter="url(#f)"/>`)
	}
	strings.write_string(&b, `</svg>`)
	fdoc, ferr := parse(b.buf[:])
	defer destroy(&fdoc)
	testing.expect_value(t, ferr, Error.None)
	testing.expect_value(t, len(fdoc.warnings), 0)
}

// CSS comments: inside a declaration, and between the parts of a selector
// (they separate nothing).
@(test)
test_svg_css_comments :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	testing.expect_value(t, fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">
	<style>rect/*c*/#a { fill: #00f } #b { /* x */ fill: /* y */ #00f; /* z */ }</style>
	<rect id="a" width="20" height="20" fill="#f00"/>
	<rect id="b" x="20" width="20" height="20" fill="#f00"/>
</svg>`), Error.None)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 10, 10), {0, 0, 255, 255}))
	testing.expect(t, close_to(px(&s, 30, 10), {0, 0, 255, 255}))
}

// Hostile input (limits.odin): each file finishes quickly, cut short with the
// limit recorded, instead of crashing, hanging or exhausting memory. These
// documents grow large arrays: the heap allocator, as programs use (the test
// runner's rollback stack copies a whole block on every resize).

@(private = "file")
Limits_Fx :: struct {
	backend: vg.Software_Backend,
	renderer: vg.Renderer,
	canvas:  vg.Canvas,
}

@(private = "file")
limits_fx_open :: proc(s: ^Limits_Fx) {
	vg.software_backend_init(&s.backend)
	vg.renderer_init(&s.renderer, vg.software_backend(&s.backend))
	vg.canvas_init(&s.canvas, vg.renderer_target(&s.renderer))
	vg.set_size(&s.canvas, 64, 64)
}

@(private = "file")
limits_fx_close :: proc(s: ^Limits_Fx) {
	vg.canvas_destroy(&s.canvas)
	vg.renderer_destroy(&s.renderer)
	vg.software_backend_destroy(&s.backend)
}

@(private = "file")
has_warning :: proc(warnings: []string, part: string) -> bool {
	for w in warnings {
		if strings.contains(w, part) {
			return true
		}
	}
	return false
}

// Parses and draws `markup`; returns its warnings joined (temp allocator).
@(private = "file")
hostile :: proc(t: ^testing.T, s: ^Limits_Fx, markup: string, limited: ^bit_set[vg.Limit] = nil, limits: ^vg.Limits = nil, loc := #caller_location) -> string {
	fonts: vg.Font_Collection
	vg.font_collection_init(&fonts)
	defer vg.font_collection_destroy(&fonts)
	doc, err := parse(transmute([]u8)markup, {fonts = &fonts, limits = limits})
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None, loc = loc)
	r: Renderer
	defer renderer_destroy(&r, &s.renderer)
	text: Layout
	layout(&doc, &fonts, &text)
	defer layout_destroy(&text)
	renderer_bind(&r, &s.renderer, &doc)
	vg.clear_rect(&s.canvas, 0, 0, 64, 64, vg.WHITE)
	draw(&s.canvas, &r, &doc, &text)
	vg.renderer_flush(&s.renderer, &s.canvas)
	if limited != nil {
		limited^ = r.limited
	}
	return strings.join(doc.warnings[:], "\n", context.temp_allocator)
}

// The fill of `p` at (x, y) under `rule`.
@(private = "file")
filled :: proc(p: ^vg.Path, x, y: f32, rule: vg.Fill_Rule) -> bool {
	s, ok := vg.shape_from_path(p)
	if !ok {
		return false
	}
	defer vg.shape_destroy(&s)
	w := cv.winding(s.data, (vg.Vec2{x, y} - s.origin) / s.extent)
	return cv.fill_inside(w, rule)
}

// Total |area| of the polylines of `p` and its contour count.
@(private = "file")
flat_area :: proc(p: ^vg.Path) -> (area: f32, contours: int) {
	f: vg.Flat_Path
	defer vg.flat_path_destroy(&f)
	vg.path_flatten(p, &f)
	for ct in f.contours {
		pts := f.points[ct.first:][:ct.count]
		s: f32 = 0
		for k in 0 ..< len(pts) {
			p0, p1 := pts[k], pts[(k + 1) % len(pts)]
			s += (p1.x - p0.x) * (p1.y + p0.y)
		}
		area += abs(s) * 0.5
	}
	return area, len(f.contours)
}

expect_marker :: proc(
	t: ^testing.T,
	inst: Marker_Instance,
	ref: vg.Vec2,
	want_pos: vg.Vec2,
	want_rad, want_scale: f32,
	want_clip := true,
	loc := #caller_location,
) {
	pos := vg.transform_point(inst.transform, ref.x, ref.y)
	scale := linalg.length(vg.Vec2{inst.transform[0], inst.transform[1]})
	ang := math.atan2(inst.transform[1], inst.transform[0])
	diff := math.mod(ang - want_rad + math.PI, math.TAU)
	if diff < 0 {
		diff += math.TAU
	}
	diff -= math.PI
	testing.expectf(t, linalg.length(pos - want_pos) < 1e-3, "pos %v != %v", pos, want_pos, loc = loc)
	testing.expectf(t, abs(diff) < 1e-3, "angle %.5f != %.5f", ang, want_rad, loc = loc)
	testing.expectf(t, abs(scale - want_scale) < 1e-3, "scale %.4f != %.4f", scale, want_scale, loc = loc)
	testing.expect_value(t, inst.clip, want_clip, loc = loc)
}

@(test)
test_svg_markers_spec :: proc(t: ^testing.T) {
	// Geometry, orientation, scaling, refX/refY, overflow, CSS vs attr.
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200">
		<style>.cssm { marker: url(#u1); }</style>
		<marker id="u1" markerWidth="6" markerHeight="6" refX="0" refY="0" markerUnits="userSpaceOnUse" orient="auto">
			<rect width="6" height="6" fill="red"/>
		</marker>
		<marker id="sw" markerWidth="4" markerHeight="4" refX="right" refY="bottom" viewBox="0 0 10 10" orient="auto-start-reverse" overflow="visible">
			<rect width="10" height="10" fill="blue"/>
		</marker>
		<marker id="ang_turn" orient="0.25turn"><rect width="2" height="2"/></marker>
		<marker id="ang_grad" orient="100grad"><rect width="2" height="2"/></marker>
		<marker id="ang_rad" orient="1.5rad"><rect width="2" height="2"/></marker>
		<marker id="ang_neg" orient="-45"><rect width="2" height="2"/></marker>
		<marker id="inh" overflow="inherit"><rect width="2" height="2"/></marker>

		<!-- 0..2: path vertices (3) -->
		<path d="M 10,20 L 30,20 L 30,40" stroke="black" marker-start="url(#u1)" marker-mid="url(#u1)" marker-end="url(#u1)"/>
		<!-- 3..6: closed wrap-around (4) -->
		<path d="M 0,0 L 10,0 L 10,10 Z" class="cssm" marker="url(#ang_neg)"/>
		<!-- 7..11: two consecutive zero-length segments (A, 0, 0, B) -> 5 -->
		<path d="M 0,0 L 10,0 L 10,0 L 10,0 L 10,10" class="cssm"/>
		<!-- 12..17: repeated Z (SVG 2 paths.html 9.3.4: extra Z is a closed zero-length subpath) -> 6 -->
		<path d="M 0,0 L 10,0 L 10,10 Z Z" class="cssm"/>
		<!-- 18..19: auto-start-reverse + strokeWidth=3 + viewBox 10->4 (scale 3 * 0.4 = 1.2) + refX/refY keywords -->
		<path d="M 10,50 L 40,50" stroke-width="3" marker-start="url(#sw)" marker-end="url(#sw)"/>
		<!-- 0 instances when markerUnits=strokeWidth and stroke-width=0 -->
		<path d="M 10,60 L 40,60" stroke-width="0" marker-start="url(#sw)" marker-end="url(#sw)"/>
		<!-- 20..22: 180-deg reversal: in - pi/2 (rotationally invariant) -->
		<path d="M 0,0 L 10,0 L 0,0" class="cssm"/>
		<!-- 23..26: angle units + overflow="inherit" under root <svg> (visible) -->
		<path d="M 0,0 L 10,0" marker-start="url(#ang_turn)" marker-end="url(#ang_grad)"/>
		<path d="M 0,0 L 10,0" marker-start="url(#ang_rad)" marker-end="url(#ang_neg)"/>
		<!-- 27..31: rect (5) -->
		<rect x="10" y="10" width="20" height="10" class="cssm"/>
		<!-- 32..36: circle (5) -->
		<circle cx="20" cy="20" r="10" class="cssm"/>
		<!-- 37..41: ellipse (5) -->
		<ellipse cx="20" cy="20" rx="8" ry="4" class="cssm"/>
		<!-- 42: overflow=inherit -->
		<path d="M 5,5 L 15,5" marker-start="url(#inh)"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	inst := s.doc.marker_instances[:]
	testing.expect_value(t, len(inst), 43)

	// Path vertices
	expect_marker(t, inst[0], {}, {10, 20}, 0, 1)
	expect_marker(t, inst[1], {}, {30, 20}, math.PI / 4, 1)
	expect_marker(t, inst[2], {}, {30, 40}, math.PI / 2, 1)

	// Closed wrap-around (-135 deg in, 0 deg out -> -67.5 deg) & CSS marker wins over ignored attr
	d67_5: f32 = -67.5 * math.RAD_PER_DEG
	d157_5: f32 = 157.5 * math.RAD_PER_DEG
	expect_marker(t, inst[3], {}, {0, 0}, d67_5, 1)
	expect_marker(t, inst[4], {}, {10, 0}, math.PI / 4, 1)
	expect_marker(t, inst[5], {}, {10, 10}, d157_5, 1)
	expect_marker(t, inst[6], {}, {0, 0}, d67_5, 1)

	// Consecutive zero-length segments (A, 0, 0, B): vertex 2 between zeros bisects 0 and pi/2 = pi/4
	expect_marker(t, inst[7], {}, {0, 0}, 0, 1)
	expect_marker(t, inst[8], {}, {10, 0}, 0, 1)
	expect_marker(t, inst[9], {}, {10, 0}, math.PI / 4, 1)
	expect_marker(t, inst[10], {}, {10, 0}, math.PI / 2, 1)
	expect_marker(t, inst[11], {}, {10, 10}, math.PI / 2, 1)

	// Repeated Z starts a new closed zero-length subpath (ovg's choice: zero-length
	// direction propagation stops at subpath boundaries, giving angle 0 at vertices 4
	// and 5 rather than the preceding subpath's -3*pi/4 from SVG 2 paths.html 9.4)
	expect_marker(t, inst[12], {}, {0, 0}, d67_5, 1)
	expect_marker(t, inst[15], {}, {0, 0}, d67_5, 1)
	expect_marker(t, inst[16], {}, {0, 0}, 0, 1)
	expect_marker(t, inst[17], {}, {0, 0}, 0, 1)

	// auto-start-reverse, strokeWidth=3, viewBox 10->4, refX="right"(10) refY="bottom"(10), overflow=visible
	expect_marker(t, inst[18], {10, 10}, {10, 50}, math.PI, 1.2, false)
	expect_marker(t, inst[19], {10, 10}, {40, 50}, 0, 1.2, false)

	// 180-deg reversal (in - pi/2 = out + pi/2)
	expect_marker(t, inst[20], {}, {0, 0}, 0, 1)
	expect_marker(t, inst[21], {}, {10, 0}, -math.PI / 2, 1)
	expect_marker(t, inst[22], {}, {0, 0}, math.PI, 1)

	// Angle units (orient overrides auto; markerUnits=strokeWidth with default stroke-width=1; viewBox-less 3x3)
	expect_marker(t, inst[23], {}, {0, 0}, math.PI / 2, 1)
	expect_marker(t, inst[24], {}, {10, 0}, math.PI / 2, 1)
	expect_marker(t, inst[25], {}, {0, 0}, 1.5, 1)
	expect_marker(t, inst[26], {}, {10, 0}, -45 * math.RAD_PER_DEG, 1)

	// rect (5 vertices, wrap-around bisectors)
	expect_marker(t, inst[27], {}, {10, 10}, -math.PI / 4, 1)
	expect_marker(t, inst[28], {}, {30, 10}, math.PI / 4, 1)
	expect_marker(t, inst[29], {}, {30, 20}, 3 * math.PI / 4, 1)
	expect_marker(t, inst[30], {}, {10, 20}, -3 * math.PI / 4, 1)
	expect_marker(t, inst[31], {}, {10, 10}, -math.PI / 4, 1)

	// circle (5 vertices starting at cx+r, cy)
	expect_marker(t, inst[32], {}, {30, 20}, math.PI / 2, 1)
	expect_marker(t, inst[33], {}, {20, 30}, math.PI, 1)
	expect_marker(t, inst[34], {}, {10, 20}, -math.PI / 2, 1)
	expect_marker(t, inst[35], {}, {20, 10}, 0, 1)
	expect_marker(t, inst[36], {}, {30, 20}, math.PI / 2, 1)

	// ellipse (5 vertices starting at cx+rx, cy)
	expect_marker(t, inst[37], {}, {28, 20}, math.PI / 2, 1)
	expect_marker(t, inst[38], {}, {20, 24}, math.PI, 1)
	expect_marker(t, inst[39], {}, {12, 20}, -math.PI / 2, 1)
	expect_marker(t, inst[40], {}, {20, 16}, 0, 1)
	expect_marker(t, inst[41], {}, {28, 20}, math.PI / 2, 1)

	// overflow="inherit" under root <svg> (initial visible)
	expect_marker(t, inst[42], {}, {5, 5}, 0, 1, false)

	// Self-referencing marker caches (two host paths share one content node) and
	// mutual recursion via <use> and <pattern> terminates with expected instances.
	r: Fx
	defer fx_close(&r)
	rerr := fx_open(&r, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
		<defs>
			<marker id="self" markerWidth="6" markerHeight="6" refX="3" refY="3" markerUnits="userSpaceOnUse">
				<rect x="0" y="0" width="6" height="6" fill="red"/>
				<path d="M 1,1 L 5,1" marker-start="url(#self)"/>
			</marker>
			<marker id="m1" markerWidth="6" markerHeight="6" refX="3" refY="3" markerUnits="userSpaceOnUse">
				<use href="#p"/>
			</marker>
			<path id="p" d="M 0,3 L 6,3" stroke="blue" stroke-width="4" marker-start="url(#m1)"/>
			<pattern id="pat" patternUnits="userSpaceOnUse" width="10" height="10">
				<path d="M 2,5 L 8,5" stroke="green" marker-start="url(#m2)"/>
			</pattern>
			<marker id="m2" markerWidth="6" markerHeight="6" refX="3" refY="3" markerUnits="userSpaceOnUse">
				<rect x="0" y="0" width="6" height="6" fill="url(#pat)"/>
			</marker>
		</defs>
		<path id="h1" d="M 5,5 L 15,5" marker-start="url(#self)"/>
		<path id="h2" d="M 25,5 L 35,5" marker-start="url(#self)"/>
		<path id="h3" d="M 10,25 L 30,25" marker-start="url(#m1)" marker-end="url(#m2)"/>
	</svg>`)
	testing.expect_value(t, rerr, Error.None)
	// h1 -> #self, h2 -> #self (reused!), h3 -> #m1 (start) + #m2 (end) inside whose pat -> no m2
	testing.expect_value(t, len(r.doc.marker_instances), 4)
	testing.expect_value(t, r.doc.marker_instances[0].content, r.doc.marker_instances[1].content)
	expect_marker(t, r.doc.marker_instances[0], {3, 3}, {5, 5}, 0, 1)
	expect_marker(t, r.doc.marker_instances[1], {3, 3}, {25, 5}, 0, 1)
	expect_marker(t, r.doc.marker_instances[2], {3, 3}, {10, 25}, 0, 1)
	expect_marker(t, r.doc.marker_instances[3], {3, 3}, {30, 25}, 0, 1)
	fx_draw(&r)
	testing.expect(t, close_to(px(&r, 5, 5), {255, 0, 0, 255}))
	testing.expect(t, close_to(px(&r, 25, 5), {255, 0, 0, 255}))
	testing.expect(t, close_to(px(&r, 10, 25), {0, 0, 255, 255}))
}

@(test)
test_svg_context_paint_spec :: proc(t: ^testing.T) {
	// Documents without context-fill / context-stroke produce zero use_paints.
	plain: Fx
	defer fx_close(&plain)
	perr := fx_open(&plain, `<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20">
		<defs><rect id="u" width="10" height="10"/></defs>
		<use href="#u" fill="red"/>
	</svg>`)
	testing.expect_value(t, perr, Error.None)
	testing.expect_value(t, len(plain.doc.use_paints), 0)

	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="60">
		<defs>
			<linearGradient id="lg" x1="0" y1="0" x2="1" y2="0">
				<stop offset="0" stop-color="#ff0000"/>
				<stop offset="1" stop-color="#0000ff"/>
			</linearGradient>
			<marker id="m" markerWidth="10" markerHeight="10" refX="5" refY="5" markerUnits="userSpaceOnUse">
				<rect x="0" y="0" width="10" height="10" fill="context-stroke"/>
			</marker>
			<rect id="plainbox" width="5" height="5"/>
			<rect id="box" x="10" y="10" width="30" height="30" fill="context-fill" stroke="context-stroke" stroke-width="4"/>
		</defs>
		<rect x="0" y="0" width="10" height="10" fill="context-fill"/>
		<path d="M 10,50 L 30,50" stroke="#00ff00" stroke-width="0" marker-end="url(#m)"/>
		<use href="#plainbox" x="90" y="0" fill="red"/>
		<use href="#box" fill="#ff00ff" stroke="#00ffff"/>
		<g transform="translate(45,0)">
			<use href="#box" fill="url(#lg)" stroke="none"/>
		</g>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	// Only the two <use> nodes targeting #box (not #plainbox) emit Use_Paint rows.
	testing.expect_value(t, len(s.doc.use_paints), 2)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 5, 5), {255, 255, 255, 255}))
	testing.expect(t, close_to(px(&s, 30, 50), {0, 255, 0, 255}))
	testing.expect(t, close_to(px(&s, 25, 25), {255, 0, 255, 255}))
	testing.expect(t, close_to(px(&s, 10, 25), {0, 255, 255, 255}))
	testing.expect(t, px(&s, 58, 25).r > px(&s, 58, 25).b)
	testing.expect(t, px(&s, 82, 25).b > px(&s, 82, 25).r)
}

@(test)
test_svg_paint_order_spec :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80">
		<rect x="5" y="5" width="20" height="20" fill="#ff0000" stroke="#0000ff" stroke-width="10" paint-order="stroke"/>
		<rect x="35" y="5" width="20" height="20" fill="#ff0000" stroke="#0000ff" stroke-width="10" paint-order="stroke stroke"/>
		<text x="10" y="70" font-size="40" fill="#ff0000" stroke="#0000ff" stroke-width="8" paint-order="normal">H</text>
		<text x="65" y="70" font-size="40" fill="#ff0000" stroke="#0000ff" stroke-width="8" paint-order="stroke fill">H</text>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	// Shapes: stroke-first puts fill on top at overlap (7, 15); duplicate value ignored -> normal (stroke on top).
	testing.expect(t, close_to(px(&s, 7, 15), {255, 0, 0, 255}))
	testing.expect(t, close_to(px(&s, 37, 15), {0, 0, 255, 255}))

	// Text: paint-order="stroke fill" exposes red fill pixels over thick stroke; normal occludes them with blue stroke.
	red_normal, red_ordered := 0, 0
	for y in 30 ..< 80 {
		for x in 0 ..< 60 {
			c := px(&s, x, y)
			if c.r > 200 && c.b < 50 {red_normal += 1}
		}
		for x in 60 ..< 120 {
			c := px(&s, x, y)
			if c.r > 200 && c.b < 50 {red_ordered += 1}
		}
	}
	testing.expectf(t, red_ordered > red_normal && red_ordered > 50, "text paint-order: normal red=%d, ordered red=%d", red_normal, red_ordered)
}

@(test)
test_svg_convolve_and_morphology_spec :: proc(t: ^testing.T) {
	render :: proc(t: ^testing.T, s: ^Fx, markup: string) {
		err := fx_open(s, markup)
		testing.expect_value(t, err, Error.None)
		fx_draw(s)
	}

	base: Fx
	defer fx_close(&base)
	render(t, &base, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
		<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8"/>
	</svg>`)

	// feMorphology: omitted, zero, negative, single-axis zero, extra values,
	// or unit-suffixed radii all disable the primitive and pass the input through.
	morph_cases := [?]string {
		`<feMorphology/>`,
		`<feMorphology radius=""/>`,
		`<feMorphology radius="0"/>`,
		`<feMorphology radius="-3"/>`,
		`<feMorphology radius="5 0"/>`,
		`<feMorphology radius="1 2 3"/>`,
		`<feMorphology radius="5px"/>`,
	}
	for fe in morph_cases {
		s: Fx
		defer fx_close(&s)
		markup := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
			<filter id="f">%s</filter>
			<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8" filter="url(#f)"/>
		</svg>`, fe)
		render(t, &s, markup)
		testing.expect_value(t, len(s.doc.filter_prims), 1)
		if len(s.doc.filter_prims) == 1 {
			testing.expect_value(t, s.doc.filter_prims[0].op, vg.Filter_Op.Morphology)
			testing.expect_value(t, s.doc.filter_prims[0].radius, vg.Vec2{0, 0})
		}
		testing.expectf(t, slice.equal(s.backend.pixels, base.backend.pixels), "feMorphology pass-through %s", fe)
	}

	// feConvolveMatrix: mismatched kernelMatrix count and 8-value kernels with
	// defaulted order parse as .Convolve_Matrix and pass the input through.
	k9 := `kernelMatrix="0.1 0.1 0.1 0.1 0.1 0.1 0.1 0.1 0.1"`
	k8 := `kernelMatrix="0.1 0.1 0.1 0.1 0.1 0.1 0.1 0.1"`
	convolve_invalid := [?]string {
		fmt.tprintf(`<feConvolveMatrix order="0" %s/>`, k8),
		fmt.tprintf(`<feConvolveMatrix order="-2" %s/>`, k8),
		fmt.tprintf(`<feConvolveMatrix order="4 -2" %s/>`, k8),
		`<feConvolveMatrix order="3 3"/>`,
		`<feConvolveMatrix order="3 3" kernelMatrix=""/>`,
		`<feConvolveMatrix order="3 3" kernelMatrix="1 2"/>`,
		`<feConvolveMatrix order="3 3" kernelMatrix="1 2 3 4 5 6 7 8 9 10"/>`,
	}
	for fe in convolve_invalid {
		s: Fx
		defer fx_close(&s)
		markup := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
			<filter id="f">%s</filter>
			<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8" filter="url(#f)"/>
		</svg>`, fe)
		render(t, &s, markup)
		testing.expect_value(t, len(s.doc.filter_prims), 1)
		if len(s.doc.filter_prims) == 1 {
			testing.expect_value(t, s.doc.filter_prims[0].op, vg.Filter_Op.Convolve_Matrix)
		}
		testing.expectf(t, slice.equal(s.backend.pixels, base.backend.pixels), "feConvolveMatrix pass-through %s", fe)
	}

	// Kernel larger than CONVOLVE_MAX_KERNEL warns, stays .Convolve_Matrix, and passes through.
	{
		sb := strings.builder_make(context.temp_allocator)
		for i in 0 ..< 49 {
			if i > 0 {strings.write_byte(&sb, ' ')}
			strings.write_string(&sb, "0.1")
		}
		s: Fx
		defer fx_close(&s)
		markup := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
			<filter id="f"><feConvolveMatrix order="7 7" kernelMatrix="%s"/></filter>
			<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8" filter="url(#f)"/>
		</svg>`, strings.to_string(sb))
		render(t, &s, markup)
		testing.expect(t, len(s.doc.warnings) > 0)
		testing.expect_value(t, len(s.doc.filter_prims), 1)
		if len(s.doc.filter_prims) == 1 {
			testing.expect_value(t, s.doc.filter_prims[0].op, vg.Filter_Op.Convolve_Matrix)
		}
		testing.expect(t, slice.equal(s.backend.pixels, base.backend.pixels))
	}

	// Chained invalid convolution passes in1 (feFlood) through.
	{
		s: Fx
		defer fx_close(&s)
		render(t, &s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
			<filter id="f"><feFlood flood-color="#0080ff"/><feConvolveMatrix/></filter>
			<rect x="8" y="8" width="24" height="24" fill="black" filter="url(#f)"/>
		</svg>`)
		testing.expect_value(t, px(&s, 20, 20), [4]u8{0, 128, 255, 255})
	}

	// Default 3x3 convolution reference: unparseable order (SVG 2 syntax),
	// out-of-range order and targetX (ovg's choice), and divisor="0" all match.
	conv_ref: Fx
	defer fx_close(&conv_ref)
	render(t, &conv_ref, fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
		<filter id="f"><feConvolveMatrix %s/></filter>
		<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8" filter="url(#f)"/>
	</svg>`, k9))
	for fe in ([5]string {
		fmt.tprintf(`<feConvolveMatrix order="1.5" %s/>`, k9),
		fmt.tprintf(`<feConvolveMatrix order="3 3 3" %s/>`, k9),
		// ovg's choice: out-of-range integer order takes the initial value 3.
		fmt.tprintf(`<feConvolveMatrix order="0" %s/>`, k9),
		fmt.tprintf(`<feConvolveMatrix order="-2" %s/>`, k9),
		fmt.tprintf(`<feConvolveMatrix order="3 -1" %s/>`, k9),
	}) {
		s: Fx
		defer fx_close(&s)
		markup := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
			<filter id="f">%s</filter>
			<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8" filter="url(#f)"/>
		</svg>`, fe)
		render(t, &s, markup)
		testing.expect_value(t, len(s.doc.filter_prims), 1)
		if len(s.doc.filter_prims) == 1 {
			testing.expect_value(t, s.doc.filter_prims[0].order, [2]u8{3, 3})
		}
		testing.expectf(t, slice.equal(s.backend.pixels, conv_ref.backend.pixels), "feConvolveMatrix order fallback %s", fe)
	}
	for fe in ([3]string {
		fmt.tprintf(`<feConvolveMatrix divisor="0" %s/>`, k9),
		fmt.tprintf(`<feConvolveMatrix targetX="-1" %s/>`, k9),
		fmt.tprintf(`<feConvolveMatrix targetX="3" %s/>`, k9),
	}) {
		s: Fx
		defer fx_close(&s)
		markup := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
			<filter id="f">%s</filter>
			<rect x="8" y="8" width="24" height="24" fill="#2080c0" opacity="0.8" filter="url(#f)"/>
		</svg>`, fe)
		render(t, &s, markup)
		testing.expect_value(t, len(s.doc.filter_prims), 1)
		if len(s.doc.filter_prims) == 1 {
			testing.expect_value(t, s.doc.filter_prims[0].divisor, f32(0))
			testing.expect_value(t, s.doc.filter_prims[0].target, [2]u8{1, 1})
		}
		testing.expectf(t, slice.equal(s.backend.pixels, conv_ref.backend.pixels), "feConvolveMatrix fallback %s", fe)
	}
}

@(test)
test_svg_transform_origin_parse :: proc(t: ^testing.T) {
	Valid_Case :: struct {
		src:  string,
		want: Transform_Origin,
	}
	valid := [?]Valid_Case {
		// 1 value: keyword or <length-percentage>, other axis defaults to 50%.
		{"center", {{50, .Percent}, {50, .Percent}}},
		{"LEFT", {{0, .Percent}, {50, .Percent}}},
		{"right", {{100, .Percent}, {50, .Percent}}},
		{"top", {{50, .Percent}, {0, .Percent}}},
		{"Bottom", {{50, .Percent}, {100, .Percent}}},
		{"25%", {{25, .Percent}, {50, .Percent}}},
		{"12px", {{12, .Px}, {50, .Percent}}},
		{"0", {{0, .None}, {50, .Percent}}},
		// 2 values: ordered and swapped keywords.
		{"left top", {{0, .Percent}, {0, .Percent}}},
		{"right bottom", {{100, .Percent}, {100, .Percent}}},
		{"top left", {{0, .Percent}, {0, .Percent}}},
		{"bottom right", {{100, .Percent}, {100, .Percent}}},
		{"top center", {{50, .Percent}, {0, .Percent}}},
		{"center left", {{0, .Percent}, {50, .Percent}}},
		{"center right", {{100, .Percent}, {50, .Percent}}},
		{"25% top", {{25, .Percent}, {0, .Percent}}},
		{"left 2em", {{0, .Percent}, {2, .Em}}},
		{"100px 50%", {{100, .Px}, {50, .Percent}}},
		// 3 values: optional Z <length> (not percentage).
		{"center center 10px", {{50, .Percent}, {50, .Percent}}},
		{"20 30 -5mm", {{20, .None}, {30, .None}}},
	}
	for c in valid {
		got, ok := parse_transform_origin(c.src)
		testing.expectf(t, ok && got == c.want, "parse_transform_origin(%q): got %v ok=%v, want %v", c.src, got, ok, c.want)
	}

	invalid := [?]string {
		"",
		"bogus",
		"top 25%",
		"25% left",
		"10px right",
		"left right",
		"top bottom",
		"50%, 50%",
		"center center 10%",
		"center center top",
		"10px 20px 30px 40px",
	}
	for s in invalid {
		_, ok := parse_transform_origin(s)
		testing.expectf(t, !ok, "parse_transform_origin(%q) should fail", s)
	}
}

@(test)
test_svg_transform_origin_spec :: proc(t: ^testing.T) {
	render :: proc(t: ^testing.T, s: ^Fx, markup: string) {
		err := fx_open(s, markup)
		testing.expect_value(t, err, Error.None)
		fx_draw(s)
	}
	expect_same :: proc(t: ^testing.T, label, want_svg, got_svg: string) {
		a, b: Fx
		defer fx_close(&a)
		defer fx_close(&b)
		render(t, &a, want_svg)
		render(t, &b, got_svg)
		testing.expectf(t, slice.equal(a.backend.pixels, b.backend.pixels), "%s pixels mismatch", label)
	}

	// Keywords, percentages, lengths, em, CSS style / <style> rule on shapes.
	Shape_Case :: struct {
		label, attr_str, ox, oy: string,
		want_pt:                 vg.Vec2,
	}
	shape_cases := [?]Shape_Case {
		{"center", `transform="rotate(45)" transform-origin="center"`, "50", "50", {50, 50}},
		{"bottom", `transform="rotate(45)" transform-origin="bottom"`, "50", "100", {50, 100}},
		{"right bottom", `transform="rotate(45)" transform-origin="right bottom"`, "100", "100", {100, 100}},
		{"top left", `transform="rotate(45)" transform-origin="top left"`, "0", "0", {0, 0}},
		{"25% top", `transform="rotate(45)" transform-origin="25% top"`, "25", "0", {25, 0}},
		{"50% 50%", `transform="rotate(45)" transform-origin="50% 50%"`, "50", "50", {50, 50}},
		{"px", `transform="rotate(45)" transform-origin="60px 40px"`, "60", "40", {60, 40}},
		{"user units", `transform="rotate(45)" transform-origin="60 40"`, "60", "40", {60, 40}},
		{"em", `font-size="10" transform="rotate(45)" transform-origin="2em 3em"`, "20", "30", {20, 30}},
		{"style attr", `style="transform: rotate(45); transform-origin: 60px 40px"`, "60", "40", {60, 40}},
	}
	for c in shape_cases {
		want := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
			<rect id="r" x="30" y="30" width="40" height="40" fill="green" transform="translate(%s %s) rotate(45) translate(-%s -%s)"/>
		</svg>`, c.ox, c.oy, c.ox, c.oy)
		got := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
			<rect id="r" x="30" y="30" width="40" height="40" fill="green" %s/>
		</svg>`, c.attr_str)
		expect_same(t, c.label, want, got)

		// Verify exact folded transform matrix fixes the origin point.
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, got)
		testing.expect_value(t, err, Error.None)
		rn := find(&s.doc, "r")
		testing.expect(t, rn >= 0)
		if rn >= 0 {
			mapped := vg.transform_point(s.doc.nodes[rn].transform, c.want_pt.x, c.want_pt.y)
			testing.expectf(t, abs(mapped.x - c.want_pt.x) < 1e-4 && abs(mapped.y - c.want_pt.y) < 1e-4, "%s fixed point: got %v want %v", c.label, mapped, c.want_pt)
		}
	}

	// CSS <style> rule, inherit (with em resolved on parent), non-inheritance,
	// invalid fallback, and no-op when transform is absent.
	expect_same(t, "style rule & inherit", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<rect x="20" y="20" width="20" height="20" fill="red" transform="translate(30 30) rotate(90) translate(-30 -30)"/>
		<rect x="20" y="20" width="20" height="20" fill="blue" transform="rotate(90)"/>
		<rect x="60" y="60" width="10" height="10" fill="black"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<style>.o { transform-origin: 3em 3em; }</style>
		<g font-size="10" class="o">
			<rect x="20" y="20" width="20" height="20" fill="red" font-size="20" transform="rotate(90)" transform-origin="inherit"/>
			<rect x="20" y="20" width="20" height="20" fill="blue" transform="rotate(90)" transform-origin="invalid"/>
			<rect x="60" y="60" width="10" height="10" fill="black" transform-origin="center"/>
		</g>
	</svg>`)

	// Gradients: objectBoundingBox ([0, 1] space) and userSpaceOnUse (viewport).
	expect_same(t, "gradient objectBoundingBox 0.5 0.5", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<radialGradient id="g" gradientTransform="translate(0.5 0.5) scale(2) translate(-0.5 -0.5)">
			<stop offset="0" stop-color="black"/><stop offset="0.375" stop-color="green"/>
		</radialGradient>
		<rect x="10" y="10" width="80" height="80" fill="url(#g)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<radialGradient id="g" gradientTransform="scale(2)" transform-origin="0.5 0.5">
			<stop offset="0" stop-color="black"/><stop offset="0.375" stop-color="green"/>
		</radialGradient>
		<rect x="10" y="10" width="80" height="80" fill="url(#g)"/>
	</svg>`)
	expect_same(t, "gradient objectBoundingBox center", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<radialGradient id="g" gradientTransform="translate(0.5 0.5) scale(2) translate(-0.5 -0.5)">
			<stop offset="0" stop-color="black"/><stop offset="0.375" stop-color="green"/>
		</radialGradient>
		<rect x="10" y="10" width="80" height="80" fill="url(#g)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<radialGradient id="g" gradientTransform="scale(2)" transform-origin="center">
			<stop offset="0" stop-color="black"/><stop offset="0.375" stop-color="green"/>
		</radialGradient>
		<rect x="10" y="10" width="80" height="80" fill="url(#g)"/>
	</svg>`)
	expect_same(t, "gradient userSpaceOnUse", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<radialGradient id="g" gradientUnits="userSpaceOnUse" gradientTransform="translate(50 50) scale(2) translate(-50 -50)">
			<stop offset="0" stop-color="black"/><stop offset="0.3" stop-color="green"/>
		</radialGradient>
		<rect x="10" y="10" width="80" height="80" fill="url(#g)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<radialGradient id="g" gradientUnits="userSpaceOnUse" gradientTransform="scale(2)" transform-origin="center">
			<stop offset="0" stop-color="black"/><stop offset="0.3" stop-color="green"/>
		</radialGradient>
		<rect x="10" y="10" width="80" height="80" fill="url(#g)"/>
	</svg>`)

	// Patterns: both objectBoundingBox and userSpaceOnUse operate in user space (viewport).
	expect_same(t, "pattern objectBoundingBox", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<pattern id="p" patternUnits="objectBoundingBox" patternContentUnits="objectBoundingBox" width="1" height="1"
		         patternTransform="translate(50 50) scale(2) translate(-50 -50)">
			<rect x="0" y="0" width="0.5" height="0.5" fill="grey"/>
			<rect x="0.5" y="0.5" width="0.5" height="0.5" fill="green"/>
		</pattern>
		<rect x="10" y="10" width="80" height="80" fill="url(#p)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<pattern id="p" patternUnits="objectBoundingBox" patternContentUnits="objectBoundingBox" width="1" height="1"
		         patternTransform="scale(2)" transform-origin="center">
			<rect x="0" y="0" width="0.5" height="0.5" fill="grey"/>
			<rect x="0.5" y="0.5" width="0.5" height="0.5" fill="green"/>
		</pattern>
		<rect x="10" y="10" width="80" height="80" fill="url(#p)"/>
	</svg>`)
	expect_same(t, "pattern userSpaceOnUse", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<pattern id="p" patternUnits="userSpaceOnUse" width="100" height="100"
		         patternTransform="translate(50 50) scale(2) translate(-50 -50)">
			<rect x="25" y="25" width="25" height="25" fill="grey"/>
			<rect x="50" y="50" width="25" height="25" fill="green"/>
		</pattern>
		<rect x="10" y="10" width="80" height="80" fill="url(#p)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<pattern id="p" patternUnits="userSpaceOnUse" width="100" height="100"
		         patternTransform="scale(2)" transform-origin="center">
			<rect x="25" y="25" width="25" height="25" fill="grey"/>
			<rect x="50" y="50" width="25" height="25" fill="green"/>
		</pattern>
		<rect x="10" y="10" width="80" height="80" fill="url(#p)"/>
	</svg>`)

	// clipPath: userSpaceOnUse and objectBoundingBox (cl.transform applies after bbox).
	expect_same(t, "clipPath userSpaceOnUse", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<clipPath id="c" transform="translate(50 50) rotate(36) translate(-50 -50)">
			<rect x="30" y="30" width="40" height="40"/>
		</clipPath>
		<rect width="100" height="100" fill="green" clip-path="url(#c)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<clipPath id="c" transform="rotate(36)" transform-origin="center">
			<rect x="30" y="30" width="40" height="40"/>
		</clipPath>
		<rect width="100" height="100" fill="green" clip-path="url(#c)"/>
	</svg>`)
	expect_same(t, "clipPath objectBoundingBox", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<clipPath id="c" clipPathUnits="objectBoundingBox" transform="translate(50 50) scale(2) translate(-50 -50)">
			<rect x="0.3" y="0.3" width="0.4" height="0.4"/>
		</clipPath>
		<rect width="100" height="100" fill="green" clip-path="url(#c)"/>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<clipPath id="c" clipPathUnits="objectBoundingBox" transform="scale(2)" transform-origin="center">
			<rect x="0.3" y="0.3" width="0.4" height="0.4"/>
		</clipPath>
		<rect width="100" height="100" fill="green" clip-path="url(#c)"/>
	</svg>`)

	// textPath referencing a <path> with transform + transform-origin.
	expect_same(t, "textPath ref", `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="100" height="100">
		<path id="tp" d="M 20 50 L 80 50" fill="none" stroke="gray" transform="translate(50 50) rotate(90) translate(-50 -50)"/>
		<text font-size="14"><textPath xlink:href="#tp">Hello</textPath></text>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="100" height="100">
		<path id="tp" d="M 20 50 L 80 50" fill="none" stroke="gray" transform="rotate(90)" transform-origin="center"/>
		<text font-size="14"><textPath xlink:href="#tp">Hello</textPath></text>
	</svg>`)

	// Root <svg> with viewBox + transform: explicit transform-origin and
	// omitted transform-origin (defaults to 50% 50% of {w, h} per CSS Transforms 1).
	expect_same(t, "root svg transform-origin with viewBox", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<g transform="translate(25 75) scale(0.5) translate(-25 -75) scale(2)">
			<rect x="10" y="10" width="30" height="30" fill="blue"/>
		</g>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 50 50" transform="scale(0.5)" transform-origin="25% 75%">
		<rect x="10" y="10" width="30" height="30" fill="blue"/>
	</svg>`)
	expect_same(t, "root svg transform default 50% 50%", `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<g transform="translate(50 50) scale(0.5) translate(-50 -50) scale(2) translate(-10 -20)">
			<rect x="30" y="50" width="20" height="10" fill="blue"/>
		</g>
	</svg>`, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="10 20 50 50" transform="scale(0.5)">
		<rect x="30" y="50" width="20" height="10" fill="blue"/>
	</svg>`)
}

// Fractional tile sizes, fractional phase seams and rotated tiles match exact
// replicated pixel area coverage rather than nearest-neighbour texel snapping.
@(test)
test_pattern_fractional_seam_and_transform :: proc(t: ^testing.T) {
	periodic_cov :: proc(x: int, p, off, a, b: f32) -> f32 {
		x0, x1 := f32(x), f32(x + 1)
		k0 := int(math.floor((x0 - off - b) / p))
		k1 := int(math.ceil((x1 - off - a) / p))
		cov: f32
		for k in k0 ..= k1 {
			base := off + f32(k) * p
			lo, hi := max(x0, base + a), min(x1, base + b)
			if hi > lo {
				cov += hi - lo
			}
		}
		return clamp(cov, 0, 1)
	}

	// 1. 1.5px border seam across a 60x37.5 tile: exact 64/255/64 over transparent at y = 36, 37, 38.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="90" height="96" viewBox="0 0 60 64">
			<pattern id="p" patternUnits="userSpaceOnUse" width="40" height="25">
				<rect x="0" y="0" width="40" height="25" fill="none" stroke="#00ff00" stroke-width="1"/>
			</pattern>
			<rect x="0" y="0" width="60" height="64" fill="url(#p)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 90, 96)
		vg.clear_rect(&s.canvas, 0, 0, 90, 96, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		for pair in ([3][2]int{{36, 64}, {37, 255}, {38, 64}}) {
			g := int(px(&s, 45, pair[0]).g)
			testing.expectf(t, abs(g - pair[1]) <= 1, "svg seam y=%d: got %d, want %d", pair[0], g, pair[1])
		}
	}

	// 2. Fractional tile size (10.33 scaled 1.5x -> 15.495 px period) with 5.165x5.165 rect.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="96" height="96" viewBox="0 0 64 64">
			<pattern id="p" patternUnits="userSpaceOnUse" width="10.33" height="10.33">
				<rect width="5.165" height="5.165" fill="#00ff00"/>
			</pattern>
			<rect width="64" height="64" fill="url(#p)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 96, 96)
		vg.clear_rect(&s.canvas, 0, 0, 96, 96, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		worst: f32
		for y in 0 ..< 96 {
			cy := periodic_cov(y, 15.495, 0, 0, 7.7475)
			for x in 0 ..< 96 {
				want := periodic_cov(x, 15.495, 0, 0, 7.7475) * cy * 255
				got := f32(px(&s, x, y).g)
				worst = max(worst, abs(got - want))
			}
		}
		// Accuracy sweep (1/16-px phases, integer/fractional periods): 3x pre-filter adds up to 3/255 (mean 0.09/255) over direct on axis-aligned tiles (3.0 here).
		testing.expectf(t, worst <= 4, "svg fractional tile size is %.1f levels off", worst)
	}

	// 3. Fractional phase shift via patternTransform, plus rotate(30) seam-free interior vs rotated geometry.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">
			<pattern id="p" patternUnits="userSpaceOnUse" width="20" height="20" patternTransform="translate(0.394 0.567)">
				<rect width="10" height="10" fill="#00ff00"/>
			</pattern>
			<rect width="64" height="64" fill="url(#p)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 64, 64)
		vg.clear_rect(&s.canvas, 0, 0, 64, 64, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		worst: f32
		for y in 0 ..< 64 {
			cy := periodic_cov(y, 20, 0.567, 0, 10)
			for x in 0 ..< 64 {
				want := periodic_cov(x, 20, 0.394, 0, 10) * cy * 255
				worst = max(worst, abs(f32(px(&s, x, y).g) - want))
			}
		}
		testing.expectf(t, worst <= 2, "svg fractional phase is %.1f levels off", worst)
	}
	{
		// Solid 20x20 fill inside a rotate(30) pattern must cover 100% seamlessly (no cracks between rotated tiles).
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64">
			<pattern id="p" patternUnits="userSpaceOnUse" width="20" height="20" patternTransform="rotate(30)">
				<rect width="20" height="20" fill="#00ff00"/>
			</pattern>
			<rect width="64" height="64" fill="url(#p)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 64, 64)
		vg.clear_rect(&s.canvas, 0, 0, 64, 64, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		worst: int
		for y in 0 ..< 64 {
			for x in 0 ..< 64 {
				p := px(&s, x, y)
				worst = max(worst, int(p.r), abs(int(p.g) - 255), int(p.b), abs(int(p.a) - 255))
			}
		}
		testing.expect_value(t, worst, 0)
	}
}

@(test)
test_pattern_large_cell_and_single_copy :: proc(t: ^testing.T) {
	// 1. Fractional 277.78x277.78 shading pattern over 277.78x277.78 rect:
	// interior gradient is exact, right/bottom edges avoid double-coverage
	// darkening on green/alpha, and wrap contribution stays within 24 levels.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="278" height="278">
			<defs>
				<linearGradient id="g" x1="0" y1="0" x2="1" y2="1">
					<stop offset="0" stop-color="#0000ff"/>
					<stop offset="1" stop-color="#ff0000"/>
				</linearGradient>
				<pattern id="p" patternUnits="userSpaceOnUse" width="277.78" height="277.78">
					<rect width="277.78" height="277.78" fill="url(#g)"/>
				</pattern>
			</defs>
			<rect width="278" height="278" fill="#ffffff"/>
			<rect width="277.78" height="277.78" fill="url(#p)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 278, 278)
		vg.clear_rect(&s.canvas, 0, 0, 278, 278, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		mid := px(&s, 139, 139)
		mgrad_t := (139.5 + 139.5) / (2 * 277.78)
		testing.expectf(t, abs(int(mid.r) - int(math.round(mgrad_t * 255))) <= 1 && mid.g == 0 && abs(int(mid.b) - int(math.round((1 - mgrad_t) * 255))) <= 1,
			"svg shading interior (139, 139) got %v", mid)
		p := px(&s, 277, 100)
		cov := f32(0.78)
		grad_t := (277 + cov * 0.5 + 100.5) / (2 * 277.78)
		want_r := int(math.round((cov * grad_t + (1 - cov)) * 255))
		want_g := int(math.round((1 - cov) * 255))
		want_b := int(math.round((cov * (1 - grad_t) + (1 - cov)) * 255))
		testing.expectf(t, abs(int(p.r) - want_r) <= 2 && abs(int(p.g) - want_g) <= 2 && abs(int(p.b) - want_b) <= 2,
			"svg shading edge (277, 100) got %v, want {%d, %d, %d, 255}", p, want_r, want_g, want_b)
		cn := px(&s, 277, 277)
		ccov := cov * cov
		cgrad_t := (277 + cov * 0.5 + 277 + cov * 0.5) / (2 * 277.78)
		cw_r := int(math.round((ccov * cgrad_t + (1 - ccov)) * 255))
		cw_g := int(math.round((1 - ccov) * 255))
		cw_b := int(math.round((ccov * (1 - cgrad_t) + (1 - ccov)) * 255))
		testing.expectf(t, abs(int(cn.r) - cw_r) <= 2 && abs(int(cn.g) - cw_g) <= 2 && abs(int(cn.b) - cw_b) <= 2,
			"svg shading corner (277, 277) got %v, want {%d, %d, %d, 255}", cn, cw_r, cw_g, cw_b)
	}

	// 2. Multi-copy fractional 300.5 and 300.3 cells (>256px) across 700x32 rect: bounded within 22/255.
	for period in ([2]f32{300.5, 300.3}) {
		s: Fx
		defer fx_close(&s)
		edge := period * 0.5
		src := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="700" height="32">
			<defs>
				<pattern id="p" patternUnits="userSpaceOnUse" width="%v" height="%v">
					<rect x="0" y="0" width="%v" height="%v" fill="#0000ff"/>
					<rect x="%v" y="0" width="%v" height="%v" fill="#ff0000"/>
				</pattern>
			</defs>
			<rect width="700" height="32" fill="url(#p)"/>
		</svg>`, period, period, edge, period, edge, edge, period)
		err := fx_open(&s, src)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 700, 32)
		vg.clear_rect(&s.canvas, 0, 0, 700, 32, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		p := px(&s, 300, 16)
		want_r := clamp(min(f32(301), period) - max(f32(300), edge), 0, 1) * 255
		testing.expectf(t, abs(f32(p.r) - want_r) <= 22 && p.g == 0, "svg large multi-copy (%.1f) seam at x=300: %v want r=%.1f", period, p, want_r)
	}

	// 3. Whole-cell <pattern width="1" height="1"> over fractional <rect x="0.5" y="0.5" width="20" height="20"/>:
	// no double-coverage darkening on any of the four 0.5-covered edges.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="24" height="24">
			<defs>
				<pattern id="p" patternUnits="objectBoundingBox" width="1" height="1" patternContentUnits="objectBoundingBox">
					<rect width="1" height="1" fill="#00ff00"/>
				</pattern>
			</defs>
			<rect width="24" height="24" fill="#000000"/>
			<rect x="0.5" y="0.5" width="20" height="20" fill="url(#p)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		vg.set_size(&s.canvas, 24, 24)
		vg.clear_rect(&s.canvas, 0, 0, 24, 24, vg.TRANSPARENT)
		draw(&s.canvas, &s.r, &s.doc, &s.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s.renderer, &s.canvas)
		for pt in ([4][2]int{{0, 10}, {20, 10}, {10, 0}, {10, 20}}) {
			p := px(&s, pt[0], pt[1])
			testing.expectf(t, abs(int(p.g) - 128) <= 2, "edge %v got %v, want g~128", pt, p)
		}
	}
}

// A single-copy pattern with overlapping opaque layers (red under green) must
// isolate its cell in a tile rather than drawing directly through the outer
// anti-aliased shape clip, which would leak red along soft edges.
@(test)
test_pattern_single_copy_layered_no_conflation :: proc(t: ^testing.T) {
	for center in ([2]f32{100, 100.5}) {
		pat_src := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200">
			<defs>
				<pattern id="p" patternUnits="objectBoundingBox" width="1" height="1" patternContentUnits="objectBoundingBox">
					<rect width="1" height="1" fill="#ff0000"/>
					<rect width="1" height="1" fill="#00ff00"/>
				</pattern>
			</defs>
			<circle cx="%v" cy="%v" r="80" fill="url(#p)"/>
		</svg>`, center, center)
		ref_src := fmt.tprintf(`<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200">
			<circle cx="%v" cy="%v" r="80" fill="#00ff00"/>
		</svg>`, center, center)
		s_pat, s_ref: Fx
		defer fx_close(&s_pat)
		defer fx_close(&s_ref)
		testing.expect_value(t, fx_open(&s_pat, pat_src), Error.None)
		testing.expect_value(t, fx_open(&s_ref, ref_src), Error.None)
		vg.set_size(&s_pat.canvas, 200, 200)
		vg.set_size(&s_ref.canvas, 200, 200)
		vg.clear_rect(&s_pat.canvas, 0, 0, 200, 200, vg.TRANSPARENT)
		vg.clear_rect(&s_ref.canvas, 0, 0, 200, 200, vg.TRANSPARENT)
		draw(&s_pat.canvas, &s_pat.r, &s_pat.doc, &s_pat.text, vg.TRANSFORM_IDENTITY)
		draw(&s_ref.canvas, &s_ref.r, &s_ref.doc, &s_ref.text, vg.TRANSFORM_IDENTITY)
		vg.renderer_flush(&s_pat.renderer, &s_pat.canvas)
		vg.renderer_flush(&s_ref.renderer, &s_ref.canvas)
		max_diff := 0
		for y in 0 ..< 200 {
			for x in 0 ..< 200 {
				a := px(&s_pat, x, y)
				b := px(&s_ref, x, y)
				max_diff = max(max_diff, abs(int(a.r) - int(b.r)), abs(int(a.g) - int(b.g)), abs(int(a.b) - int(b.b)), abs(int(a.a) - int(b.a)))
			}
		}
		testing.expectf(t, max_diff == 0, "cx=%v layered pattern leaked bottom layer: max diff %d", center, max_diff)
	}
}

// An SVG pattern whose period is much larger than the shape painted with it
// trims the tile to the painted reach while matching plain clipped rectangles.
@(test)
test_svg_pattern_large_cell_small_shape :: proc(t: ^testing.T) {
	s_pat, s_ref: Fx
	defer fx_close(&s_pat)
	defer fx_close(&s_ref)
	err := fx_open(&s_pat, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="1960 1960 80 80">
		<defs>
			<pattern id="p" patternUnits="userSpaceOnUse" x="0" y="0" width="2000" height="2000">
				<rect x="0" y="0" width="2000" height="2000" fill="#2040c0"/>
				<rect x="1985" y="1985" width="15" height="15" fill="#e03020"/>
				<rect x="0" y="0" width="15" height="15" fill="#20c050"/>
			</pattern>
		</defs>
		<rect x="1980.25" y="1980.25" width="40" height="40" fill="url(#p)"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	err = fx_open(&s_ref, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="1960 1960 80 80">
		<defs><clipPath id="cp"><rect x="1980.25" y="1980.25" width="40" height="40"/></clipPath></defs>
		<g clip-path="url(#cp)">
			<rect x="0" y="0" width="2000" height="2000" fill="#2040c0"/>
			<rect x="1985" y="1985" width="15" height="15" fill="#e03020"/>
			<rect x="2000" y="2000" width="2000" height="2000" fill="#2040c0"/>
			<rect x="2000" y="2000" width="15" height="15" fill="#20c050"/>
			<rect x="2000" y="0" width="2000" height="2000" fill="#2040c0"/>
			<rect x="0" y="2000" width="2000" height="2000" fill="#2040c0"/>
		</g>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	vg.set_size(&s_pat.canvas, 80, 80)
	vg.set_size(&s_ref.canvas, 80, 80)
	vg.clear_rect(&s_pat.canvas, 0, 0, 80, 80, vg.TRANSPARENT)
	vg.clear_rect(&s_ref.canvas, 0, 0, 80, 80, vg.TRANSPARENT)
	draw(&s_pat.canvas, &s_pat.r, &s_pat.doc, &s_pat.text, vg.TRANSFORM_IDENTITY)
	draw(&s_ref.canvas, &s_ref.r, &s_ref.doc, &s_ref.text, vg.TRANSFORM_IDENTITY)
	vg.renderer_flush(&s_pat.renderer, &s_pat.canvas)
	vg.renderer_flush(&s_ref.renderer, &s_ref.canvas)
	max_diff := 0
	for y in 0 ..< 80 {
		for x in 0 ..< 80 {
			a := px(&s_pat, x, y)
			b := px(&s_ref, x, y)
			max_diff = max(max_diff, abs(int(a.r) - int(b.r)), abs(int(a.g) - int(b.g)), abs(int(a.b) - int(b.b)), abs(int(a.a) - int(b.a)))
		}
	}
	testing.expectf(t, max_diff <= 2, "trimmed large-cell SVG pattern diff %d", max_diff)
}

// `<feImage>` referencing document elements (`#id`, inside and outside `<defs>`,
// with x/y, protruding subregion, opacity, transforms, objectBoundingBox
// gradients, and chained filters), data-URI SVG images, and cyclic refs per
// Filter Effects 1 §9.10 & SVG 2 §15.2.
@(test)
test_svg_fe_image_element_and_cycles :: proc(t: ^testing.T) {
	// 1. Element ref with protruding subregion x/y, opacity, transform, OBB gradient,
	//    and reference to an element outside <defs>.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
			<defs>
				<linearGradient id="lg" x1="0" y1="0" x2="1" y2="0">
					<stop offset="0" stop-color="#00ff00"/>
					<stop offset="1" stop-color="#0000ff"/>
				</linearGradient>
				<filter id="f1">
					<feImage href="#r_grad" x="20" y="30"/>
				</filter>
				<rect id="r_grad" x="0" y="0" width="80" height="80" fill="url(#lg)"/>
				<filter id="f_skew" x="0" y="0" width="1" height="1">
					<feImage href="#r_xform"/>
				</filter>
				<rect id="r_xform" x="0" y="0" width="20" height="20" fill="#00c000"/>
			</defs>
			<!-- Region [10..90] x [10..90]; r_grad placed at (20,30) clipped to [20..90] x [30..90]. -->
			<rect x="20" y="20" width="60" height="60" fill="red" filter="url(#f1)"/>
			<rect id="outside" x="80" y="10" width="10" height="10" fill="#0080ff"/>
			<rect x="0" y="0" width="20" height="20" fill="red" filter="url(#f_skew)" transform="translate(10 0) rotate(90 10 10)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		// r_grad placed at (20,30) has green at its left edge and protrudes at y=22.
		left := px(&s, 22, 40)
		above := px(&s, 40, 22)
		outside := px(&s, 85, 15)
		rot := px(&s, 20, 10)
		testing.expectf(t, left.g > 220 && left.r == 0, "left green=%v", left)
		testing.expectf(t, above == {255, 255, 255, 255}, "protruding y=30 clipped row 22=%v", above)
		testing.expectf(t, outside == {0, 128, 255, 255}, "outside defs=%v", outside)
		testing.expectf(t, rot.g > 180 && rot.r == 0, "rotated feImage=%v", rot)
	}

	// 2. Chained `<feImage>` (outer filter references element whose own filter uses `<feImage>`).
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="60" height="60">
			<defs>
				<filter id="f1" x="0" y="0" width="1" height="1"><feImage href="#r2"/></filter>
				<rect id="r2" width="40" height="40" fill="red" filter="url(#f2)"/>
				<filter id="f2" x="0" y="0" width="1" height="1"><feImage href="#r3"/></filter>
				<rect id="r3" x="15" y="15" width="30" height="30" fill="#00ff00"/>
			</defs>
			<rect x="10" y="10" width="40" height="40" fill="blue" filter="url(#f1)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		testing.expect_value(t, px(&s, 30, 30), [4]u8{0, 255, 0, 255})
		testing.expect_value(t, px(&s, 12, 12), [4]u8{255, 255, 255, 255})
	}

	// 3. External/data-URI SVG image in `<feImage>`.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="60" height="60">
			<defs>
				<filter id="fsvg" x="0" y="0" width="1" height="1">
					<feImage href="data:image/svg+xml,&lt;svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 10 10'&gt;&lt;rect width='10' height='10' fill='#00aa44'/&gt;&lt;/svg&gt;"/>
				</filter>
			</defs>
			<rect x="10" y="10" width="40" height="40" fill="red" filter="url(#fsvg)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		testing.expect_value(t, px(&s, 30, 30), [4]u8{0, 170, 68, 255})
	}

	// 4. Circular references produce transparent black (keeping sibling filter output intact),
	//    and a broken cycle on one element does not poison the filter cache for a non-cyclic user.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="40">
			<defs>
				<filter id="fself" x="0" y="0" width="1" height="1">
					<feFlood flood-color="#0080ff" result="bg"/>
					<feImage href="#r_self" result="fg"/>
					<feMerge><feMergeNode in="bg"/><feMergeNode in="fg"/></feMerge>
				</filter>
				<filter id="fcycle_shared" x="0" y="0" width="1" height="1">
					<feImage href="#elem_cycle"/>
				</filter>
				<g id="elem_cycle" filter="url(#fcycle_shared)"><rect x="0" y="0" width="20" height="20" fill="red"/></g>
				<filter id="f_ok_after_cycle" x="0" y="0" width="1" height="1">
					<feImage href="#g_outer"/>
				</filter>
				<g id="g_outer" filter="none">
					<rect x="0" y="0" width="30" height="30" fill="#00aa44"/>
					<rect x="0" y="0" width="5" height="5" fill="red" filter="url(#f_ok_after_cycle)"/>
				</g>
			</defs>
			<rect id="r_self" x="5" y="5" width="30" height="30" fill="red" filter="url(#fself)"/>
			<rect x="45" y="5" width="30" height="30" fill="red" filter="url(#fcycle_shared)"/>
			<use href="#g_outer" x="85" y="5" visibility="hidden"/>
			<rect x="85" y="5" width="30" height="30" fill="red" filter="url(#f_ok_after_cycle)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		// Self-recursive feImage evaluates to transparent black, leaving feFlood blue intact.
		testing.expect_value(t, px(&s, 20, 20), [4]u8{0, 128, 255, 255})
		// Indirect cycle through elem_cycle evaluates to transparent black (white canvas).
		testing.expect_value(t, px(&s, 60, 20), [4]u8{255, 255, 255, 255})
		// Non-cyclic use of f_ok_after_cycle still renders g_outer's green rect despite the cycle inside g_outer.
		testing.expect_value(t, px(&s, 100, 20), [4]u8{0, 170, 68, 255})
	}
}

@(test)
test_svg_parse_filter_list :: proc(t: ^testing.T) {
	items := make([dynamic]Css_Filter_Item, context.temp_allocator)

	valid := [?]string {
		`blur(4)`,
		`blur(1mm)`,
		`blur()`,
		`blur(0)`,
		`brightness()`,
		`brightness(0%)`,
		`contrast(200%)`,
		`grayscale(0.5)`,
		`invert(1)`,
		`opacity(50%)`,
		`saturate(2)`,
		`sepia(0.75)`,
		`hue-rotate()`,
		`hue-rotate(0)`,
		`hue-rotate(45deg)`,
		`hue-rotate(45grad)`,
		`hue-rotate(1.5rad)`,
		`hue-rotate(0.25turn)`,
		`hue-rotate(-90deg)`,
		`drop-shadow(blue 4 5 6)`,
		`drop-shadow(4 5 6 blue)`,
		`drop-shadow(4 5)`,
		`drop-shadow(currentColor 10 20)`,
		`drop-shadow(rgb(10, 20, 30) -2mm 0.5em 1px)`,
		`url(#f1) grayscale() opacity(0.5) url("#f2")`,
		`BLUR(2px) Hue-Rotate(90deg)`,
	}
	for s in valid {
		testing.expectf(t, parse_filter_list(s, &items), "expected valid filter list: %q", s)
	}

	invalid := [?]string {
		``,
		`   `,
		`none`,
		`blur(-5)`,
		`blur(50%)`,
		`blur(4 2)`,
		`blur(4px, 2px)`,
		`brightness(-1)`,
		`contrast(10px)`,
		`grayscale(0.5) hue-rotate(random) opacity(0.5)`,
		`hue-rotate(45)`,
		`hue-rotate(10px)`,
		`drop-shadow()`,
		`drop-shadow(4)`,
		`drop-shadow(4 5 6 -1)`,
		`drop-shadow(red, 10, 15)`,
		`drop-shadow(blue 4 5 6 7)`,
		`drop-shadow(4 blue 5)`,
		`blur(4), opacity(0.5)`,
		`url()`,
		`unknown(1)`,
	}
	for s in invalid {
		testing.expectf(t, !parse_filter_list(s, &items), "expected invalid filter list: %q", s)
	}
}

@(test)
test_svg_css_filter_functions_and_chains :: proc(t: ^testing.T) {
	// 1. Color-adjust functions in order, hue-rotate angle units, and blur(1mm).
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="40">
			<rect x="0" y="0" width="30" height="40" fill="seagreen" filter="grayscale() opacity(0.5)"/>
			<rect x="30" y="0" width="30" height="40" fill="seagreen" filter="hue-rotate(0.25turn)"/>
			<rect x="60" y="0" width="30" height="40" fill="seagreen" filter="brightness(2)"/>
			<rect x="90" y="0" width="30" height="40" fill="seagreen" filter="contrast(200%) sepia(0.5)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		p0 := px(&s, 15, 20)
		testing.expectf(t, p0 == {185, 185, 185, 255}, "grayscale+opacity over white=%v", p0)
		p1 := px(&s, 45, 20)
		testing.expectf(t, abs(int(p1.r) - 87) <= 2 && abs(int(p1.g) - 116) <= 2 && abs(int(p1.b) - 184) <= 2, "0.25turn=%v", p1)
		p2 := px(&s, 75, 20)
		testing.expectf(t, p2 == {92, 255, 174, 255}, "brightness(2)=%v", p2)
	}

	// 2. Drop-shadow with currentColor, em/mm lengths, and negative-unit filter region check (unbounded).
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80">
			<circle cx="30" cy="30" r="15" fill="seagreen" color="blue" font-size="20" filter="drop-shadow(currentColor 0.5em 1em)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		// Shadow is shifted by (10, 20) -> centered at (40, 50) in pure blue, extending past r=15.
		testing.expect_value(t, px(&s, 40, 50), [4]u8{0, 0, 255, 255})
		testing.expect_value(t, px(&s, 30, 30), [4]u8{46, 139, 87, 255})
	}

	// 3. Chained url(#f) + CSS functions, and two url() filters with differing regions on rotated element.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80">
			<defs>
				<filter id="small" filterUnits="userSpaceOnUse" x="10" y="10" width="40" height="40"><feOffset/></filter>
				<filter id="large" filterUnits="userSpaceOnUse" x="0" y="0" width="60" height="60"><feOffset/></filter>
			</defs>
			<g filter="url(#small) url(#large)">
				<rect x="0" y="0" width="60" height="60" fill="red"/>
				<rect x="20" y="20" width="20" height="20" fill="blue"/>
			</g>
			<rect x="-10" y="-10" width="20" height="20" fill="seagreen" transform="translate(90 40) rotate(90)" filter="url(#large) grayscale(100%)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		testing.expect_value(t, px(&s, 30, 30), [4]u8{0, 0, 255, 255})
		testing.expect_value(t, px(&s, 15, 30), [4]u8{255, 0, 0, 255})
		testing.expect_value(t, px(&s, 5, 30), [4]u8{255, 255, 255, 255})
		rot := px(&s, 85, 45)
		testing.expectf(t, rot == {115, 115, 115, 255}, "rotated url+grayscale=%v", rot)
		testing.expect_value(t, px(&s, 95, 35), [4]u8{255, 255, 255, 255})
	}

	// 4. Missing url() or invalid function in list ignores the entire filter chain per Filter Effects 1 §5.
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
			<rect x="5" y="5" width="30" height="30" fill="seagreen" filter="grayscale(0.5) url(#missing) opacity(0.5)"/>
			<rect x="45" y="5" width="30" height="30" fill="red" filter="url(#also_missing)"/>
		</svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		testing.expect_value(t, px(&s, 20, 20), [4]u8{46, 139, 87, 255})
		testing.expect_value(t, px(&s, 60, 20), [4]u8{255, 0, 0, 255})
	}
}

@(test)
test_svg_viewport_option :: proc(t: ^testing.T) {
	check_size :: proc(t: ^testing.T, markup: string, vp: vg.Vec2, want_w, want_h: f32) -> (Document, bool) {
		doc, err := parse(transmute([]u8)markup, {viewport = vp})
		if !testing.expect_value(t, err, Error.None) {
			destroy(&doc)
			return {}, false
		}
		testing.expect_value(t, doc.width, want_w)
		testing.expect_value(t, doc.height, want_h)
		return doc, true
	}

	// Zero viewport preserves the standalone intrinsic rule.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 200 100"/>`, {}, 200, 100); ok {
		destroy(&doc)
	}
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg"/>`, {}, 100, 100); ok {
		destroy(&doc)
	}
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" width="50%" height="50%"/>`, {}, 100, 100); ok {
		destroy(&doc)
	}

	vp := vg.Vec2{800, 600}
	// Omitted width/height without viewBox resolve to 100% of the containing viewport.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg"><rect id="r" width="50%" height="25%"/></svg>`, vp, 800, 600); ok {
		ri := find(&doc, "r")
		if testing.expect(t, ri >= 0) {
			testing.expect_value(t, doc.nodes[ri].bbox, vg.Rect{0, 0, 400, 150})
		}
		destroy(&doc)
	}
	// Omitted width/height with viewBox="0 0 100 100" fills 800x600 and preserves aspect ratio.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"/>`, vp, 800, 600); ok {
		testing.expect_value(t, doc.nodes[0].transform, vg.Transform2D{6, 0, 0, 6, 100, 0})
		destroy(&doc)
	}
	// Percentage width/height resolve against the containing viewport.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" width="50%" height="25%"/>`, vp, 400, 150); ok {
		destroy(&doc)
	}
	// One explicit side keeps the other at 100% (auto) of the viewport.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" width="200"/>`, vp, 200, 600); ok {
		destroy(&doc)
	}
	// Explicit width and height ignore the viewport.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" width="200" height="150"/>`, vp, 200, 150); ok {
		destroy(&doc)
	}
	// Explicit "auto" resolves to 100% of the viewport.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" width="auto" height="auto"/>`, vp, 800, 600); ok {
		destroy(&doc)
	}
	// Zero explicit length stays 0.
	if doc, ok := check_size(t, `<svg xmlns="http://www.w3.org/2000/svg" width="0" height="100"/>`, vp, 0, 100); ok {
		destroy(&doc)
	}

	// Embedded SVG <image> must not inherit the outer containing viewport.
	{
		s: Fx
		defer fx_close(&s)
		vg.software_backend_init(&s.backend)
		vg.renderer_init(&s.renderer, vg.software_backend(&s.backend))
		vg.canvas_init(&s.canvas, vg.renderer_target(&s.renderer))
		vg.font_collection_init(&s.fonts)
		markup := `<svg xmlns="http://www.w3.org/2000/svg"><image x="0" y="0" width="50" height="50" href="data:image/svg+xml,&lt;svg xmlns='http://www.w3.org/2000/svg'&gt;&lt;rect width='50' height='50' fill='lime'/&gt;&lt;/svg&gt;"/></svg>`
		err: Error
		s.doc, err = parse(transmute([]u8)markup, {fonts = &s.fonts, viewport = vp})
		testing.expect_value(t, err, Error.None)
		layout(&s.doc, &s.fonts, &s.text)
		renderer_bind(&s.r, &s.renderer, &s.doc)
		fx_draw(&s)
		// Embedded SVG without width/height/viewBox uses intrinsic 100x100 scaled to 50x50 -> 50x50 rect occupies (0,0)-(25,25).
		testing.expect_value(t, px(&s, 12, 12), [4]u8{0, 255, 0, 255})
		testing.expect_value(t, px(&s, 37, 37), [4]u8{255, 255, 255, 255})
	}
}

@(test)
test_svg_zero_viewbox_disables_rendering :: proc(t: ^testing.T) {
	cases := [?]string{
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="0 0 0 80"><rect width="80" height="80" fill="red"/></svg>`,
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="0 0 80 0"><rect width="80" height="80" fill="red"/></svg>`,
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="0 0 0 0"><rect width="80" height="80" fill="red"/></svg>`,
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"><svg width="80" height="80" viewBox="0 0 0 80"><rect width="80" height="80" fill="red"/></svg></svg>`,
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"><symbol id="s" viewBox="0 0 0 80"><rect width="80" height="80" fill="red"/></symbol><use href="#s" width="80" height="80"/></svg>`,
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"><defs><pattern id="p" viewBox="0 0 0 80" width="80" height="80" patternUnits="userSpaceOnUse"><rect width="80" height="80" fill="red"/></pattern></defs><rect width="80" height="80" fill="url(#p) red"/></svg>`,
		`<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"><defs><marker id="m" viewBox="0 0 0 10" markerWidth="20" markerHeight="20" markerUnits="userSpaceOnUse"><rect width="20" height="20" fill="red"/></marker></defs><path d="M 10,40 L 70,40" stroke="none" marker-start="url(#m)"/></svg>`,
	}
	for markup in cases {
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, markup)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		testing.expect_value(t, px(&s, 40, 40), [4]u8{255, 255, 255, 255})
	}

	// Negative viewBox is invalid (treated as not specified, content still draws).
	{
		s: Fx
		defer fx_close(&s)
		err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80" viewBox="0 0 -10 80"><rect width="80" height="80" fill="lime"/></svg>`)
		testing.expect_value(t, err, Error.None)
		fx_draw(&s)
		testing.expect_value(t, px(&s, 40, 40), [4]u8{0, 255, 0, 255})
	}
}

@(test)
test_svg_paint_server_non_invertible_transform :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="80">
		<defs>
			<linearGradient id="lg" gradientTransform="scale(0)"><stop offset="0" stop-color="red"/></linearGradient>
			<radialGradient id="rg" gradientTransform="matrix(0,0,0,0,0,0)"><stop offset="0" stop-color="red"/></radialGradient>
			<pattern id="pat" width="40" height="40" patternUnits="userSpaceOnUse" patternTransform="scale(1 0)"><rect width="40" height="40" fill="red"/></pattern>
		</defs>
		<rect x="0" y="0" width="40" height="40" fill="url(#lg) lime"/>
		<rect x="40" y="0" width="40" height="40" fill="url(#rg) lime"/>
		<rect x="80" y="0" width="40" height="40" fill="url(#pat) lime"/>
		<rect x="0" y="40" width="40" height="40" fill="url(#lg)"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 20, 20), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 60, 20), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 100, 20), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 20, 60), [4]u8{255, 255, 255, 255})
}

@(test)
test_svg_paint_server_empty_transform_inheritance :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="120" height="40">
		<defs>
			<linearGradient id="lg_base" gradientTransform="translate(1,0)"><stop offset="0" stop-color="lime"/><stop offset="1" stop-color="red"/></linearGradient>
			<linearGradient id="lg" href="#lg_base" gradientTransform=""/>
			<radialGradient id="rg_base" gradientTransform="translate(0,-2)"><stop offset="0" stop-color="red"/><stop offset="1" stop-color="lime"/></radialGradient>
			<radialGradient id="rg" href="#rg_base" gradientTransform="   "/>
			<pattern id="pat_base" patternTransform="scale(2)"/>
			<pattern id="pat" href="#pat_base" viewBox="0 0 40 40" patternTransform="" width="100%" height="100%">
				<rect width="40" height="40" fill="red"/>
				<rect width="20" height="20" fill="lime"/>
			</pattern>
		</defs>
		<rect x="0" y="0" width="40" height="40" fill="url(#lg)"/>
		<rect x="40" y="0" width="40" height="40" fill="url(#rg)"/>
		<rect x="80" y="0" width="40" height="40" fill="url(#pat)"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect(t, close_to(px(&s, 20, 20), [4]u8{0, 255, 0, 255}, 1))
	testing.expect(t, close_to(px(&s, 60, 20), [4]u8{0, 255, 0, 255}, 1))
	testing.expect_value(t, px(&s, 110, 30), [4]u8{0, 255, 0, 255})
}

@(test)
test_svg_obb_absolute_units :: proc(t: ^testing.T) {
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<defs>
			<linearGradient id="g" gradientUnits="objectBoundingBox" x1="0" y1="0" x2="1in" y2="50%">
				<stop offset="0" stop-color="blue"/>
				<stop offset="1" stop-color="lime"/>
			</linearGradient>
		</defs>
		<rect width="100" height="100" fill="url(#g)"/>
	</svg>`
	doc, err := parse(transmute([]u8)markup)
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.servers), 1)
	testing.expect_value(t, doc.servers[0].v[2], 96)
	testing.expect_value(t, doc.servers[0].v[3], 0.5)
}

@(test)
test_svg_radial_gradient_negative_fr :: proc(t: ^testing.T) {
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<defs>
			<radialGradient id="rg" gradientUnits="userSpaceOnUse" cx="50" cy="50" r="50" fr="-25">
				<stop offset="0" stop-color="blue"/>
				<stop offset="1" stop-color="lime"/>
			</radialGradient>
		</defs>
		<rect width="100" height="100" fill="url(#rg)"/>
	</svg>`
	doc, err := parse(transmute([]u8)markup)
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.servers), 1)
	testing.expect_value(t, doc.servers[0].v[5], 0)
}

@(test)
test_svg_marker_180_reversal_quadrants :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<marker id="m" markerWidth="100" markerHeight="50" markerUnits="userSpaceOnUse" orient="auto" refX="50" refY="50">
			<path d="M50,-5L105,50h-110z" fill="lime"/>
		</marker>
		<g marker-start="url(#m)">
			<path d="M50,0v50z"/>
			<path d="M100,50h-50z"/>
			<path d="M50,100v-50z"/>
			<path d="M0,50h50z"/>
		</g>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	for pt in ([4][2]int{{50, 20}, {80, 50}, {50, 80}, {20, 50}}) {
		testing.expect_value(t, px(&s, pt[0], pt[1]), [4]u8{0, 255, 0, 255})
	}
}

@(test)
test_svg_current_color_fallback_and_context :: proc(t: ^testing.T) {
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="20">
		<defs>
			<g id="g" color="lime">
				<rect width="20" height="20" fill="context-fill" stroke="context-stroke" stroke-width="6"/>
			</g>
		</defs>
		<g fill="url(#missing) currentColor" color="red">
			<rect x="0" y="0" width="20" height="20" color="lime"/>
		</g>
		<g color="red">
			<use x="25" y="0" href="#g" fill="currentColor" stroke="none"/>
			<use x="55" y="0" href="#g" fill="none" stroke="currentColor"/>
		</g>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 10, 10), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 35, 10), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 55, 10), [4]u8{0, 255, 0, 255})
}

@(test)
test_svg_rotated_text_gradient_userspace :: proc(t: ^testing.T) {
	// Rotated glyphs must sample userSpaceOnUse paint in <text> user space:
	// with rotate="90" at x=60, the glyph spans x > 50 (lime), whereas glyph-local
	// x stays in [0, 10] (< 50, blue) if paint is wrongly rotated per glyph.
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<defs>
			<linearGradient id="g" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="100" y2="0">
				<stop offset="0" stop-color="blue"/>
				<stop offset="0.5" stop-color="blue"/>
				<stop offset="0.5" stop-color="lime"/>
				<stop offset="1" stop-color="lime"/>
			</linearGradient>
		</defs>
		<text x="60" y="60" font-family="DejaVu Sans" font-size="28" rotate="90" fill="url(#g)">I</text>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	saw_lime := false
	for y in 0 ..< 100 {
		for x in 0 ..< 100 {
			p := px(&s, x, y)
			// White background has p[0] == p[2]; lime-over-white keeps p[2] == p[0];
			// only the blue stop (x >= 50) yields p[2] > p[0].
			testing.expect(t, int(p[2]) <= int(p[0]) + 4)
			if p[1] > 200 && p[0] < 32 && p[2] < 32 {
				saw_lime = true
			}
		}
	}
	testing.expect(t, saw_lime)
}

@(test)
test_svg_textpath_path_attr_fallback :: proc(t: ^testing.T) {
	// Per SVG 2 §11.8.2, an empty, invalid, or segment-less `path` attribute on
	// <textPath> yields no usable geometry and falls back to `href`. A valid
	// `path` attribute overrides `href`.
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<defs><path id="p" d="M 0 50 H 80"/></defs>
		<text font-size="16">
			<textPath href="#p" path="">A</textPath>
			<textPath href="#p" path="invalid">B</textPath>
			<textPath href="#p" path="M 10 10">C</textPath>
			<textPath href="#p" path="M 0 10 H 40">D</textPath>
		</text>
	</svg>`
	doc, err := parse(transmute([]u8)markup)
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.text_paths), 4)
	for i in 0 ..< 3 {
		testing.expect_value(t, doc.geometry.pts[doc.geometry.contours[doc.text_paths[i].contours.start].start].y, 50)
	}
	testing.expect_value(t, doc.geometry.pts[doc.geometry.contours[doc.text_paths[3].contours.start].start].y, 10)
}

@(test)
test_svg_pathlength_zero_and_textpath_offset :: proc(t: ^testing.T) {
	// Per SVG 2 §9.6.1 / §11.8.2 / §13.5.6, pathLength="0" scales non-zero dashes and
	// user-unit startOffsets by +Infinity (solid stroke; off-path text),
	// positive pathLength scales user-unit startOffset by actual/pathLength,
	// and percentage startOffset is unaffected by pathLength.
	doc, err := parse(transmute([]u8)string(`<svg xmlns="http://www.w3.org/2000/svg" width="100" height="100">
		<defs>
			<path id="p_zero" d="M 0 20 H 100" pathLength="0"/>
			<path id="p_pos" d="M 0 50 H 100" pathLength="50"/>
		</defs>
		<text font-size="16">
			<textPath href="#p_zero" startOffset="10">A</textPath>
			<textPath href="#p_zero" startOffset="0">B</textPath>
			<textPath href="#p_pos" startOffset="10">C</textPath>
			<textPath href="#p_pos" startOffset="20%">D</textPath>
		</text>
	</svg>`))
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.text_paths), 4)
	testing.expect(t, math.is_inf(doc.text_paths[0].start, 1))
	testing.expect_value(t, doc.text_paths[1].start, 0)
	testing.expect_value(t, doc.text_paths[2].start, 20)
	testing.expect_value(t, doc.text_paths[3].start, 20)

	s: Fx
	defer fx_close(&s)
	err2 := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="100" height="20">
		<line x1="0" y1="10" x2="100" y2="10" stroke="lime" stroke-width="10" stroke-dasharray="10 10" pathLength="0"/>
	</svg>`)
	testing.expect_value(t, err2, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 15, 10), [4]u8{0, 255, 0, 255})
}

@(test)
test_svg_required_extensions_empty :: proc(t: ^testing.T) {
	// Per SVG 2 §5.6.4 / §5.6.1, an empty requiredExtensions="" evaluates to false on
	// rendered graphics elements, while never-rendered resource containers
	// (<clipPath>, gradients, etc.) remain usable unless their own children
	// fail conditional processing.
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
		<defs>
			<linearGradient id="g" requiredExtensions="">
				<stop offset="0" stop-color="lime"/>
			</linearGradient>
			<clipPath id="cp" requiredExtensions="">
				<rect x="40" y="0" width="40" height="40"/>
				<rect x="0" y="0" width="40" height="40" requiredExtensions=""/>
			</clipPath>
		</defs>
		<rect x="0" y="0" width="40" height="40" fill="red" requiredExtensions=""/>
		<rect x="0" y="0" width="80" height="40" fill="url(#g)" clip-path="url(#cp)"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 20, 20), [4]u8{255, 255, 255, 255})
	testing.expect_value(t, px(&s, 60, 20), [4]u8{0, 255, 0, 255})
}

@(test)
test_svg_ref_percent_decoded_id :: proc(t: ^testing.T) {
	// Per SVG 2 §16.1.7.4, WHATWG HTML Living Standard §7.4.6.4, and WHATWG URL
	// Standard §1.3 (RFC 3986 §2.1), percent-encoded octets in a same-document
	// fragment identifier decode when matching element IDs after trying raw id.
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
		<defs><rect id="ü_rect" width="40" height="40" fill="lime"/></defs>
		<use href="#%C3%BC_rect"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 20, 20), [4]u8{0, 255, 0, 255})
}

@(test)
test_svg_use_shadow_tree_css_scoping :: proc(t: ^testing.T) {
	// Per SVG 2 §5.5.3 (Style Scoping and Inheritance), CSS complex selectors inside a <use>
	// shadow tree do not match ancestors above the <use> target element.
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
		<style>
			.outer rect { fill: red; }
			.inner rect { fill: lime; }
		</style>
		<defs>
			<g class="outer">
				<g id="target" class="inner">
					<rect width="40" height="40"/>
				</g>
			</g>
		</defs>
		<g class="outer">
			<use href="#target" x="0" y="0"/>
		</g>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 20, 20), [4]u8{0, 255, 0, 255})
}

@(test)
test_svg_filter_negative_std_deviation_per_axis :: proc(t: ^testing.T) {
	// Filter Effects Module Level 1 §9.14 (feGaussianBlur) / §9.12 (feDropShadow)
	// does not state a per-axis rule for negative stdDeviation; ovg clamps each
	// negative axis to 0 consistently with the one-axis zero rule, matching WPT
	// feGaussianBlur/feDropShadow-negative-deviation, Chromium 158 (Blink), and
	// Zen (Gecko).
	markup := `<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40">
		<defs>
			<filter id="fb">
				<feGaussianBlur stdDeviation="-1"/>
				<feGaussianBlur stdDeviation="-1 -1"/>
				<feGaussianBlur stdDeviation="1 -1"/>
				<feGaussianBlur stdDeviation="-1 1"/>
			</filter>
			<filter id="fd">
				<feDropShadow stdDeviation="-1"/>
				<feDropShadow stdDeviation="-1 -1"/>
				<feDropShadow stdDeviation="1 -1"/>
				<feDropShadow stdDeviation="-1 1"/>
			</filter>
		</defs>
		<rect width="10" height="10" filter="url(#fb)"/>
		<rect width="10" height="10" filter="url(#fd)"/>
	</svg>`
	doc, err := parse(transmute([]u8)markup)
	defer destroy(&doc)
	testing.expect_value(t, err, Error.None)
	testing.expect_value(t, len(doc.filter_prims), 8)
	expected := [4][2]f32{{0, 0}, {0, 0}, {1, 0}, {0, 1}}
	for i in 0 ..< 4 {
		testing.expect_value(t, doc.filter_prims[i].std, expected[i])
		testing.expect_value(t, doc.filter_prims[4 + i].std, expected[i])
	}
}

@(test)
test_svg_url_quoted_whitespace :: proc(t: ^testing.T) {
	// Per SVG 2 §16.1.7 / §16.1.7.1 (Processing of URL references) and WHATWG
	// URL Standard §4.4 (via CSS Values and Units 3 §3.4.1), leading and
	// trailing spaces inside quoted url(' #id ') references are stripped while
	// spaces inside the id itself remain invalid.
	s: Fx
	defer fx_close(&s)
	err := fx_open(&s, `<svg xmlns="http://www.w3.org/2000/svg" width="80" height="40">
		<defs>
			<linearGradient id="g"><stop offset="0" stop-color="lime"/></linearGradient>
		</defs>
		<rect x="0" y="0" width="40" height="40" fill="url(' #g ') red"/>
		<rect x="40" y="0" width="40" height="40" fill="url(' # bad ') lime"/>
	</svg>`)
	testing.expect_value(t, err, Error.None)
	fx_draw(&s)
	testing.expect_value(t, px(&s, 20, 20), [4]u8{0, 255, 0, 255})
	testing.expect_value(t, px(&s, 60, 20), [4]u8{0, 255, 0, 255})
}
