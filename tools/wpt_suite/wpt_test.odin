package wpt_suite

import "core:os"
import "core:strings"
import "core:testing"

import vg "../.."

test_rgba_solid :: proc(r, g, b, a: u8) -> []u8 {
	px := make([]u8, WPT_PIXEL_COUNT * 4)
	for i in 0 ..< WPT_PIXEL_COUNT {
		p := i * 4
		px[p] = r
		px[p + 1] = g
		px[p + 2] = b
		px[p + 3] = a
	}
	return px
}

@(test)
test_wpt_fuzzy_parser :: proc(t: ^testing.T) {
	wpt_root := "/wpt"
	file_path := "/wpt/svg/test.svg"

	// Named ranges
	{
		r, ok := parse_fuzzy_content(wpt_root, file_path, "maxDifference=10-15; totalPixels=200-300")
		defer delete(r.target)
		testing.expect(t, ok)
		testing.expect(t, !r.has_target)
		testing.expect_value(t, r.diff, Fuzzy_Range{10, 15})
		testing.expect_value(t, r.pixels, Fuzzy_Range{200, 300})
	}
	// Single values named (reversed order)
	{
		r, ok := parse_fuzzy_content(wpt_root, file_path, "totalPixels=300;maxDifference=15")
		defer delete(r.target)
		testing.expect(t, ok)
		testing.expect_value(t, r.diff, Fuzzy_Range{15, 15})
		testing.expect_value(t, r.pixels, Fuzzy_Range{300, 300})
	}
	// Shorthand ranges and single numbers
	{
		r, ok := parse_fuzzy_content(wpt_root, file_path, "15;300")
		defer delete(r.target)
		testing.expect(t, ok)
		testing.expect_value(t, r.diff, Fuzzy_Range{15, 15})
		testing.expect_value(t, r.pixels, Fuzzy_Range{300, 300})
	}
	{
		r, ok := parse_fuzzy_content(wpt_root, file_path, "0-12; 1-49")
		defer delete(r.target)
		testing.expect(t, ok)
		testing.expect_value(t, r.diff, Fuzzy_Range{0, 12})
		testing.expect_value(t, r.pixels, Fuzzy_Range{1, 49})
	}
	// Per-reference prefix (relative and root-relative)
	{
		r, ok := parse_fuzzy_content(wpt_root, file_path, "references/opt1-ref.svg:0-5;0-20")
		defer delete(r.target)
		testing.expect(t, ok)
		testing.expect(t, r.has_target)
		testing.expect_value(t, r.target, "/wpt/svg/references/opt1-ref.svg")
		testing.expect_value(t, r.diff, Fuzzy_Range{0, 5})
		testing.expect_value(t, r.pixels, Fuzzy_Range{0, 20})
	}
	{
		r, ok := parse_fuzzy_content(wpt_root, file_path, "/images/ref.svg:maxDifference=1-3;totalPixels=4-8")
		defer delete(r.target)
		testing.expect(t, ok)
		testing.expect(t, r.has_target)
		testing.expect_value(t, r.target, "/wpt/images/ref.svg")
		testing.expect_value(t, r.diff, Fuzzy_Range{1, 3})
		testing.expect_value(t, r.pixels, Fuzzy_Range{4, 8})
	}
}

@(test)
test_wpt_xml_namespaces_and_unsupported_css :: proc(t: ^testing.T) {
	// Multiple XHTML namespace forms: html:, custom h:, and default xmlns on element.
	svg_a := `<svg xmlns="http://www.w3.org/2000/svg" xmlns:h="http://www.w3.org/1999/xhtml">
		<h:link rel="match" href="/images/ok-ref.svg"/>
		<h:link rel="mismatch" href="bad-ref.svg"/>
		<meta xmlns="http://www.w3.org/1999/xhtml" name="fuzzy" content="/images/ok-ref.svg:0-2;0-10"/>
		<style>@FONT-FACE { font-family: Foo; src: url(foo.woff); }</style>
		<rect width="10" height="10" fill="green"/>
	</svg>`
	m := scan_svg_metadata(transmute([]u8)svg_a, "/wpt/svg/t.svg", "/wpt")
	defer destroy_svg_meta(&m)
	testing.expect_value(t, len(m.links), 2)
	testing.expect_value(t, m.links[0].kind, Link_Kind.Match)
	testing.expect_value(t, m.links[0].target, "/wpt/images/ok-ref.svg")
	testing.expect_value(t, m.links[1].kind, Link_Kind.Mismatch)
	testing.expect_value(t, m.links[1].target, "/wpt/svg/bad-ref.svg")
	testing.expect_value(t, len(m.fuzzy), 1)
	testing.expect_value(t, m.fuzzy[0].target, "/wpt/images/ok-ref.svg")
	testing.expect(t, m.unsupported_css)
	testing.expect(t, !m.has_script)
	testing.expect(t, !m.has_wait_class)

	// External <link rel="stylesheet">
	svg_b := `<svg xmlns="http://www.w3.org/2000/svg" xmlns:html="http://www.w3.org/1999/xhtml">
		<html:link rel="stylesheet" href="/fonts/ahem.css"/>
		<html:link rel="match" href="ref.svg"/>
	</svg>`
	mb := scan_svg_metadata(transmute([]u8)svg_b, "/wpt/svg/b.svg", "/wpt")
	defer destroy_svg_meta(&mb)
	testing.expect(t, mb.unsupported_css)

	// <?xml-stylesheet?> processing instruction
	svg_c := `<?xml-stylesheet href="sheet.css" type="text/css"?><svg xmlns="http://www.w3.org/2000/svg" xmlns:html="http://www.w3.org/1999/xhtml" class="foo reftest-wait"><html:link rel="match" href="ref.svg"/></svg>`
	mc := scan_svg_metadata(transmute([]u8)svg_c, "/wpt/svg/c.svg", "/wpt")
	defer destroy_svg_meta(&mc)
	testing.expect(t, mc.unsupported_css)
	testing.expect(t, mc.has_wait_class)
}

@(test)
test_wpt_reftest_graph_rules :: proc(t: ^testing.T) {
	Fake_Provider :: struct {
		imgs: map[string][]u8,
	}
	get_fake :: proc(user: rawptr, path: string) -> ([]u8, bool) {
		fp := (^Fake_Provider)(user)
		img, ok := fp.imgs[path]
		return img, ok
	}

	green := test_rgba_solid(0, 128, 0, 255)
	defer delete(green)
	near_green := test_rgba_solid(0, 130, 0, 255)
	defer delete(near_green)
	red := test_rgba_solid(255, 0, 0, 255)
	defer delete(red)

	prov := Fake_Provider{imgs = make(map[string][]u8)}
	defer delete(prov.imgs)
	prov.imgs["/t.svg"] = green
	prov.imgs["/r_red.svg"] = red
	prov.imgs["/r_green.svg"] = green
	prov.imgs["/r_near.svg"] = near_green
	prov.imgs["/r_chain_mid.svg"] = green
	prov.imgs["/r_chain_leaf.svg"] = green

	metas := make(map[string]Svg_Meta)
	defer {
		for _, &m in metas {
			destroy_svg_meta(&m)
		}
		delete(metas)
	}

	// Multiple match (OR): fails r_red, passes r_green; plus mismatch r_red (must differ).
	{
		mt := Svg_Meta{}
		append(&mt.links, Reftest_Link{kind = .Match, target = strings.clone("/r_red.svg"), raw = strings.clone("r_red.svg")})
		append(&mt.links, Reftest_Link{kind = .Match, target = strings.clone("/r_green.svg"), raw = strings.clone("r_green.svg")})
		append(&mt.links, Reftest_Link{kind = .Mismatch, target = strings.clone("/r_red.svg"), raw = strings.clone("r_red.svg")})
		metas["/t.svg"] = mt
		vis := make(map[string]bool)
		defer delete(vis)
		res := eval_reftest_node("/t.svg", &metas, get_fake, &prov, &vis)
		testing.expect(t, res.passed)
		destroy_svg_meta(&metas["/t.svg"])
		delete_key(&metas, "/t.svg")
	}

	// Multiple mismatch (AND): fails if any mismatch matches identically.
	{
		mt := Svg_Meta{}
		append(&mt.links, Reftest_Link{kind = .Mismatch, target = strings.clone("/r_red.svg"), raw = strings.clone("r_red.svg")})
		append(&mt.links, Reftest_Link{kind = .Mismatch, target = strings.clone("/r_green.svg"), raw = strings.clone("r_green.svg")})
		metas["/t.svg"] = mt
		vis := make(map[string]bool)
		defer delete(vis)
		res := eval_reftest_node("/t.svg", &metas, get_fake, &prov, &vis)
		testing.expect(t, !res.passed)
		destroy_svg_meta(&metas["/t.svg"])
		delete_key(&metas, "/t.svg")
	}

	// Chained reference: /t.svg -> /r_chain_mid.svg -> /r_chain_leaf.svg
	{
		mt := Svg_Meta{}
		append(&mt.links, Reftest_Link{kind = .Match, target = strings.clone("/r_chain_mid.svg"), raw = strings.clone("r_chain_mid.svg")})
		rm := Svg_Meta{}
		append(&rm.links, Reftest_Link{kind = .Match, target = strings.clone("/r_chain_leaf.svg"), raw = strings.clone("r_chain_leaf.svg")})
		metas["/t.svg"] = mt
		metas["/r_chain_mid.svg"] = rm
		vis := make(map[string]bool)
		defer delete(vis)
		res := eval_reftest_node("/t.svg", &metas, get_fake, &prov, &vis)
		testing.expect(t, res.passed)

		// Now break the chain leaf (make it red) -> whole chain must fail.
		prov.imgs["/r_chain_leaf.svg"] = red
		res2 := eval_reftest_node("/t.svg", &metas, get_fake, &prov, &vis)
		testing.expect(t, !res2.passed)
		prov.imgs["/r_chain_leaf.svg"] = green

		destroy_svg_meta(&metas["/t.svg"])
		destroy_svg_meta(&metas["/r_chain_mid.svg"])
		delete_key(&metas, "/t.svg")
		delete_key(&metas, "/r_chain_mid.svg")
	}

	// Per-ref fuzzy matching inclusive bounds check
	{
		mt := Svg_Meta{}
		append(&mt.links, Reftest_Link{kind = .Match, target = strings.clone("/r_near.svg"), raw = strings.clone("r_near.svg")})
		append(&mt.fuzzy, Fuzzy_Rule{
			has_target = true,
			target     = strings.clone("/r_near.svg"),
			diff       = {2, 2},
			pixels     = {WPT_PIXEL_COUNT, WPT_PIXEL_COUNT},
		})
		metas["/t.svg"] = mt
		vis := make(map[string]bool)
		defer delete(vis)
		res := eval_reftest_node("/t.svg", &metas, get_fake, &prov, &vis)
		testing.expect(t, res.passed)
		testing.expect_value(t, res.max_diff, 2)
		testing.expect_value(t, res.diff_pixels, WPT_PIXEL_COUNT)
		destroy_svg_meta(&metas["/t.svg"])
		delete_key(&metas, "/t.svg")
	}
}

@(test)
test_wpt_suite_end_to_end_smoke :: proc(t: ^testing.T) {
	// Write a tiny temporary WPT-like fixture tree under os.temp_dir(), run run_suite, and clean up.
	td, _ := os.temp_dir(context.temp_allocator)
	base_dir := strings.clone(join_tmp({td, "ovg_wpt_unit_smoke"}))
	defer delete(base_dir)
	svg_dir := strings.clone(join_tmp({base_dir, "svg"}))
	defer delete(svg_dir)
	sub_dir := strings.clone(join_tmp({base_dir, "svg", "basic"}))
	defer delete(sub_dir)
	img_dir := strings.clone(join_tmp({base_dir, "images"}))
	defer delete(img_dir)
	os.make_directory(base_dir)
	os.make_directory(svg_dir)
	os.make_directory(sub_dir)
	os.make_directory(img_dir)
	defer {
		for name in ([?]string{
			"good.svg",
			"good-ref.svg",
			"bad.svg",
			"bad-ref.svg",
			"blank.svg",
			"blank-ref.svg",
		}) {
			os.remove(join_tmp({sub_dir, name}))
		}
		os.remove(img_dir)
		os.remove(sub_dir)
		os.remove(svg_dir)
		os.remove(base_dir)
	}

	write_f :: proc(p, content: string) {
		_ = os.write_entire_file(p, transmute([]u8)content)
	}
	write_f(join_tmp({sub_dir, "good-ref.svg"}),
		`<svg xmlns="http://www.w3.org/2000/svg"><rect width="100" height="100" fill="green"/></svg>`)
	write_f(join_tmp({sub_dir, "good.svg"}),
		`<svg xmlns="http://www.w3.org/2000/svg" xmlns:html="http://www.w3.org/1999/xhtml"><html:link rel="match" href="good-ref.svg"/><rect x="0" y="0" width="100" height="100" fill="#008000"/></svg>`)
	write_f(join_tmp({sub_dir, "bad-ref.svg"}),
		`<svg xmlns="http://www.w3.org/2000/svg"><rect width="100" height="100" fill="green"/></svg>`)
	write_f(join_tmp({sub_dir, "bad.svg"}),
		`<svg xmlns="http://www.w3.org/2000/svg" xmlns:html="http://www.w3.org/1999/xhtml"><html:link rel="match" href="bad-ref.svg"/><rect width="100" height="100" fill="red"/></svg>`)
	write_f(join_tmp({sub_dir, "blank-ref.svg"}),
		`<svg xmlns="http://www.w3.org/2000/svg"/>`)
	write_f(join_tmp({sub_dir, "blank.svg"}),
		`<svg xmlns="http://www.w3.org/2000/svg" xmlns:html="http://www.w3.org/1999/xhtml"><html:link rel="match" href="blank-ref.svg"/></svg>`)

	fonts: vg.Font_Collection
	vg.font_collection_init(&fonts, vg.DEFAULT_FONT_DATA)
	defer vg.font_collection_destroy(&fonts)

	opts := Options{root = base_dir}
	inputs := [1]string{sub_dir}
	rep := run_suite(inputs[:], opts, &fonts)
	defer destroy_report(&rep)

	testing.expect_value(t, len(rep.results), 3)
	for r in rep.results {
		switch r.rel {
		case "svg/basic/good.svg":
			testing.expect(t, r.passed)
			testing.expect(t, !r.blank_pass)
		case "svg/basic/bad.svg":
			testing.expect(t, !r.passed)
			testing.expect_value(t, r.max_diff, 255)
			testing.expect_value(t, r.diff_pixels, 10000)
		case "svg/basic/blank.svg":
			testing.expect(t, r.passed)
			testing.expect(t, r.blank_pass)
		case:
			testing.expectf(t, false, "unexpected test result %s", r.rel)
		}
	}
}
