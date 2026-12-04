// Runs standalone web-platform-tests (WPT) SVG reftests with the software backend
// at WPT's 800x600 viewport over a white canvas at 1:1 (identity transform).
//
// Pinned WPT checkout (~/.cache/wpt, outside this repository):
//   commit: d4717eda0cb87a9e36c0e15b11f0f43f266321f3
//   fetch:
//     git clone --filter=blob:none --no-checkout --sparse https://github.com/web-platform-tests/wpt.git ~/.cache/wpt
//     git -C ~/.cache/wpt sparse-checkout set --cone \
//       svg css/filter-effects css/css-masking css/compositing css/css-transforms \
//       css/support fonts images resources docs/writing-tests
//     git -C ~/.cache/wpt checkout d4717eda0cb87a9e36c0e15b11f0f43f266321f3
//
// Usage:
//   odin run tools/wpt_suite -collection:deps=../.. -o:speed -- [-fonts:dir] [-dump:dir] [-root:dir] [-v] path...
//
// `-dump:dir` writes `<name>_test.png`, `<name>_ref.png`, and `<name>_diff.png`
// for failures. `-fonts:dir` walks recursively for `.ttf` and `.otf` files
// (defaulting to `<wpt_root>/fonts`).
//
// Quoted WPT rules (docs/writing-tests/file-names.md, reftests.md,
// print-reftests.md, crashtest.md in checkout d4717eda):
//
//   Test types (preceded by `-` and followed by `.`, last such element before
//   feature flags `.https`, `.h2`, `.www`, `.sub`, `.optional`, `.tentative`):
//     `-manual` (non-automated), `-visual` (visual), `-print` / `print/`
//     (print reftest), `-crash` / `crashtests/` (crashtest).
//
//   References & non-tests (reftests.md):
//     "Shared references are typically placed in `references` directories...
//     For references that are applicable only to a single test, it is
//     recommended to use the test name with a suffix of `-ref` as their
//     filename". Files in `support/` or `resources/`, `*-ref.*`/`ref-*.*`/
//     `*-notref.*`/`notref-*.*`, and intermediate files of a reference chain
//     (referenced by another file's match/mismatch link) are not counted as tests.
//
//   Reftests & Multiple References (reftests.md):
//     "A `match` test only passes if the two files render pixel-for-pixel
//     identically within a 800x600 window...; a `mismatch` test only passes if
//     they *don't* render identically."
//     "If a test has multiple links, then the test passes if:
//      * If there are any match references, at least one must match, and
//      * If there are any mismatch references, all must mismatch."
//     Links (`<link rel="match"|"mismatch">`) and `<meta name="fuzzy">` may use
//     any prefix bound to the XHTML namespace (`http://www.w3.org/1999/xhtml`).
//     Tests with `testharness.js`, `<script`, or `class="reftest-wait"` (which
//     delays screenshots until `TestRendered` removes `reftest-wait`), `.html`/
//     `.xht` tests or references, and `-print` tests are skipped by reason.
//
//   Fuzzy Matching (reftests.md):
//     `maxDifference = max_{x=[0,width) y=[0,height), c={r,g,b}}(|T - R|)` and
//     `totalPixels` is the count of differing pixels. `<meta name=fuzzy content=...>`
//     supports `maxDifference=A-B;totalPixels=C-D`, single values `N`,
//     shorthand `A-B;C-D`, and per-reference prefixes `ref.svg:A-B;C-D`
//     (unprefixed applies to any ref without a specific value; range checks are
//     inclusive).
package wpt_suite

import "core:encoding/xml"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import image "deps:oicut/image"
import work "deps:oplat/work"

import "../../svg"
import vg "../.."

WPT_WIDTH :: 800
WPT_HEIGHT :: 600
WPT_PIXEL_COUNT :: WPT_WIDTH * WPT_HEIGHT
XHTML_NS :: "http://www.w3.org/1999/xhtml"

WPT_PINNED_COMMIT :: "d4717eda0cb87a9e36c0e15b11f0f43f266321f3"
FALLBACK_FONT_NAME :: "Bitstream Vera Sans (ovg DEFAULT_FONT_DATA / assets/Vera.ttf)"

DEFAULT_SUBDIRS :: [5]string {
	"svg",
	"css/filter-effects",
	"css/css-masking",
	"css/compositing",
	"css/css-transforms",
}

FEATURE_FLAGS :: [?]string {
	".https",
	".h2",
	".www",
	".sub",
	".optional",
	".tentative",
	".any",
	".window",
	".worker",
}

Options :: struct {
	fonts_dir: string,
	dump_dir:  string,
	root:      string,
	verbose:   bool,
}

Skip_Reason :: enum {
	None,
	Html_Xht_Test,
	Html_Xht_Ref,
	Script_Or_Wait,
	Testharness,
	Print_Paged,
	No_Reftest_Link,
}

Link_Kind :: enum {
	Match,
	Mismatch,
}

Reftest_Link :: struct {
	kind:   Link_Kind,
	target: string, // cleaned canonical path (for matching/lookup)
	raw:    string,
}

Fuzzy_Range :: struct {
	min_v: int,
	max_v: int,
}

Fuzzy_Rule :: struct {
	diff:       Fuzzy_Range,
	pixels:     Fuzzy_Range,
	has_target: bool,
	target:     string, // empty for unprefixed rule
}

Svg_Meta :: struct {
	links:           [dynamic]Reftest_Link,
	fuzzy:           [dynamic]Fuzzy_Rule,
	has_script:      bool,
	has_wait_class:  bool,
	has_testharness: bool,
	unsupported_css: bool,
	parse_err:       bool,
}

File_Kind :: enum {
	Ignore,
	Non_Reftest_Excluded, // -manual, -visual, -crash, crashtests/, or reference/support/resources
	Print_Paged,
	Testharness,
	Html_Xht_Test,
	Svg_Candidate,
}

Pixel_Diff :: struct {
	max_diff:    int,
	diff_pixels: int,
}

Test_Result :: struct {
	rel:             string,
	dir:             string,
	passed:          bool,
	blank_pass:      bool,
	unsupported_css: bool,
	has_mismatch:    bool,
	max_diff:        int,
	diff_pixels:     int,
	ref_rel:         string,
	fail_note:       string,
}

Skip_Counts :: struct {
	counts: [Skip_Reason]int,
}

Suite_Report :: struct {
	results:        [dynamic]Test_Result,
	skips:          Skip_Counts,
	excluded_count: int,
	elapsed_ms:     f64,
}

Loader :: struct {
	wpt_root: string,
	cur_dir:  string,
}

load_file :: proc(user: rawptr, href: string, allocator: mem.Allocator) -> (data: []u8, ok: bool) {
	l := (^Loader)(user)
	clean_href := strip_query_frag(href)
	if clean_href == "" {
		return nil, false
	}
	path: string
	if strings.has_prefix(clean_href, "/") {
		if l.wpt_root == "" {
			return nil, false
		}
		path, _ = filepath.join({l.wpt_root, clean_href[1:]}, context.temp_allocator)
	} else {
		path, _ = filepath.join({l.cur_dir, clean_href}, context.temp_allocator)
	}
	path, _ = filepath.clean(path, context.temp_allocator)
	bytes, err := os.read_entire_file(path, allocator)
	return bytes, err == nil
}

strip_query_frag :: proc(s: string) -> string {
	end := len(s)
	if q := strings.index_byte(s, '?'); q >= 0 && q < end {
		end = q
	}
	if h := strings.index_byte(s, '#'); h >= 0 && h < end {
		end = h
	}
	return strings.trim_space(s[:end])
}

join_tmp :: proc(parts: []string) -> string {
	p, _ := filepath.join(parts, context.temp_allocator)
	return p
}

resolve_ref_path :: proc(wpt_root, from_file, href: string, allocator := context.allocator) -> string {
	clean_href := strip_query_frag(href)
	if clean_href == "" {
		return ""
	}
	joined: string
	if strings.has_prefix(clean_href, "/") {
		root := wpt_root if wpt_root != "" else "/"
		joined, _ = filepath.join({root, clean_href[1:]}, context.temp_allocator)
	} else {
		joined, _ = filepath.join({filepath.dir(from_file), clean_href}, context.temp_allocator)
	}
	res, _ := filepath.clean(joined, allocator)
	return res
}

has_svg_ext :: proc(path: string) -> bool {
	return strings.equal_fold(filepath.ext(path), ".svg")
}

is_html_ext :: proc(path: string) -> bool {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	return ext == ".html" || ext == ".htm" || ext == ".xht" || ext == ".xhtml"
}

is_non_test_dir_name :: proc(name: string) -> bool {
	if name == "" || strings.has_prefix(name, ".") || strings.has_prefix(name, "_") {
		return true
	}
	switch name {
	case "support", "resources", "reference", "references", "tools", "python-handlers", "crashtests":
		return true
	}
	return false
}

path_has_dir_segment :: proc(path, seg: string) -> bool {
	norm := path
	for part in strings.split_iterator(&norm, "/") {
		if part == seg {
			return true
		}
	}
	return false
}

// Evaluates WPT file-names.md + reftests.md + print-reftests.md + crashtest.md rules.
classify_path :: proc(path: string) -> File_Kind {
	base := filepath.base(path)
	if base == "" || strings.has_prefix(base, ".") || strings.has_prefix(base, "_") {
		return .Non_Reftest_Excluded
	}
	if base == "META.yml" || base == "OWNERS" || strings.has_prefix(base, "README") {
		return .Non_Reftest_Excluded
	}
	// Strip final extension and known WPT feature flags (.https, .sub, .tentative, etc.).
	ext := strings.to_lower(filepath.ext(base), context.temp_allocator)
	is_svg := ext == ".svg"
	is_html := ext == ".html" || ext == ".htm" || ext == ".xht" || ext == ".xhtml"
	is_js_test := strings.has_suffix(base, ".window.js") || strings.has_suffix(base, ".worker.js") || strings.has_suffix(base, ".any.js")
	if !is_svg && !is_html && !is_js_test {
		return .Ignore
	}
	stem := base[:len(base) - len(ext)]
	for {
		stripped := false
		for flag in FEATURE_FLAGS {
			if strings.has_suffix(stem, flag) {
				stem = stem[:len(stem) - len(flag)]
				stripped = true
				break
			}
		}
		if !stripped {
			break
		}
	}

	// Reference files and non-automated test types.
	if strings.has_prefix(base, "ref-") || strings.has_prefix(base, "notref-") ||
	   strings.has_suffix(stem, "-ref") || strings.has_suffix(stem, "-notref") {
		return .Non_Reftest_Excluded
	}
	if strings.has_suffix(stem, "-manual") || strings.has_suffix(stem, "-visual") ||
	   strings.has_suffix(stem, "-crash") || path_has_dir_segment(path, "crashtests") {
		return .Non_Reftest_Excluded
	}
	if strings.has_suffix(stem, "-print") || path_has_dir_segment(path, "print") {
		return .Print_Paged
	}
	if is_js_test {
		return .Testharness
	}
	if is_html {
		// Detect testharness.js quickly on HTML/XHT candidate files for skip reporting.
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil {
			if strings.contains(string(data), "testharness.js") {
				return .Testharness
			}
		}
		return .Html_Xht_Test
	}
	return .Svg_Candidate
}

// Tokenizes whitespace-separated ASCII tokens (for `rel` and `class` attributes).
has_word_token :: proc(s, target: string, case_insensitive := false) -> bool {
	rest := s
	for tok in strings.fields_iterator(&rest) {
		if case_insensitive {
			if strings.equal_fold(tok, target) {
				return true
			}
		} else if tok == target {
			return true
		}
	}
	return false
}

contains_ci :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(haystack) < len(needle) {
		return false
	}
	low := strings.to_lower(haystack, context.temp_allocator)
	nlow := strings.to_lower(needle, context.temp_allocator)
	return strings.contains(low, nlow)
}

has_xml_stylesheet_pi :: proc(raw: []u8) -> bool {
	s := string(raw)
	i := 0
	for i < len(s) {
		if strings.has_prefix(s[i:], "<!--") {
			end := strings.index(s[i + 4:], "-->")
			if end < 0 {
				return false
			}
			i += 4 + end + 3
			continue
		}
		if strings.has_prefix(s[i:], "<?xml-stylesheet") {
			next_idx := i + len("<?xml-stylesheet")
			if next_idx >= len(s) || s[next_idx] == ' ' || s[next_idx] == '\t' || s[next_idx] == '\r' || s[next_idx] == '\n' {
				return true
			}
		}
		i += 1
	}
	return false
}

Ns_Binding :: struct {
	prefix: string, // empty for default `xmlns="..."`
	uri:    string,
}

elem_local_name :: proc(ident: string) -> string {
	if idx := strings.index_byte(ident, ':'); idx >= 0 {
		return ident[idx + 1:]
	}
	return ident
}

elem_prefix :: proc(ident: string) -> string {
	if idx := strings.index_byte(ident, ':'); idx >= 0 {
		return ident[:idx]
	}
	return ""
}

resolve_ns :: proc(bindings: []Ns_Binding, prefix: string) -> string {
	for i := len(bindings) - 1; i >= 0; i -= 1 {
		if bindings[i].prefix == prefix {
			return bindings[i].uri
		}
	}
	return ""
}

elem_attr :: proc(e: ^xml.Element, name: string) -> (string, bool) {
	for a in e.attribs {
		if a.key == name {
			return a.val, true
		}
	}
	return "", false
}

parse_range :: proc(s: string) -> (r: Fuzzy_Range, ok: bool) {
	t := strings.trim_space(s)
	if t == "" {
		return {}, false
	}
	if dash := strings.index_byte(t, '-'); dash >= 0 {
		lo, ok_lo := strconv.parse_int(strings.trim_space(t[:dash]))
		hi, ok_hi := strconv.parse_int(strings.trim_space(t[dash + 1:]))
		if !ok_lo || !ok_hi || lo < 0 || hi < lo {
			return {}, false
		}
		return {lo, hi}, true
	}
	v, ok_v := strconv.parse_int(t)
	if !ok_v || v < 0 {
		return {}, false
	}
	return {v, v}, true
}

// Parses `<meta name="fuzzy" content="...">` per docs/writing-tests/reftests.md.
parse_fuzzy_content :: proc(wpt_root, file_path, content: string) -> (rule: Fuzzy_Rule, ok: bool) {
	s := strings.trim_space(content)
	if s == "" {
		return {}, false
	}
	semi := strings.index_byte(s, ';')
	if semi < 0 {
		return {}, false
	}
	first_part := strings.trim_space(s[:semi])
	second_part := strings.trim_space(s[semi + 1:])
	// Optional `<ref_href>:` prefix (only when no '=' precedes ':' in first_part).
	if colon := strings.index_byte(first_part, ':'); colon >= 0 {
		eq := strings.index_byte(first_part, '=')
		if eq < 0 || colon < eq {
			prefix := strings.trim_space(first_part[:colon])
			first_part = strings.trim_space(first_part[colon + 1:])
			if prefix != "" {
				rule.has_target = true
				rule.target = resolve_ref_path(wpt_root, file_path, prefix)
			}
		}
	}
	if first_part == "" || second_part == "" {
		if rule.target != "" {
			delete(rule.target)
		}
		return {}, false
	}

	// Named (`maxDifference=...; totalPixels=...` in either order) vs shorthand.
	has_eq1 := strings.index_byte(first_part, '=') >= 0
	has_eq2 := strings.index_byte(second_part, '=') >= 0
	if has_eq1 && has_eq2 {
		got_diff, got_px := false, false
		for p in ([2]string{first_part, second_part}) {
			eq := strings.index_byte(p, '=')
			k := strings.trim_space(p[:eq])
			v := strings.trim_space(p[eq + 1:])
			rng, rok := parse_range(v)
			if !rok {
				if rule.target != "" {
					delete(rule.target)
				}
				return {}, false
			}
			if k == "maxDifference" {
				rule.diff = rng
				got_diff = true
			} else if k == "totalPixels" {
				rule.pixels = rng
				got_px = true
			} else {
				if rule.target != "" {
					delete(rule.target)
				}
				return {}, false
			}
		}
		if !got_diff || !got_px {
			if rule.target != "" {
				delete(rule.target)
			}
			return {}, false
		}
		return rule, true
	}
	if has_eq1 || has_eq2 {
		if rule.target != "" {
			delete(rule.target)
		}
		return {}, false
	}
	d_rng, dok := parse_range(first_part)
	p_rng, pok := parse_range(second_part)
	if !dok || !pok {
		if rule.target != "" {
			delete(rule.target)
		}
		return {}, false
	}
	rule.diff = d_rng
	rule.pixels = p_rng
	return rule, true
}

destroy_svg_meta :: proc(m: ^Svg_Meta) {
	for l in m.links {
		delete(l.target)
		delete(l.raw)
	}
	delete(m.links)
	for f in m.fuzzy {
		delete(f.target)
	}
	delete(m.fuzzy)
	m^ = {}
}

scan_svg_metadata :: proc(raw: []u8, file_path, wpt_root: string) -> (meta: Svg_Meta) {
	if has_xml_stylesheet_pi(raw) {
		meta.unsupported_css = true
	}
	tmp_buf := slice.clone(raw, context.temp_allocator)
	silent :: proc(pos: xml.Pos, msg: string, args: ..any) {}
	doc, xerr := xml.parse_bytes(tmp_buf, {flags = {.Ignore_Unsupported, .Decode_SGML_Entities, .Input_May_Be_Modified}}, "", silent, context.temp_allocator)
	if xerr != .None || doc == nil || doc.element_count == 0 {
		meta.parse_err = true
		return
	}

	bindings := make([dynamic]Ns_Binding, context.temp_allocator)
	walk :: proc(doc: ^xml.Document, el_id: xml.Element_ID, bindings: ^[dynamic]Ns_Binding, meta: ^Svg_Meta, file_path, wpt_root: string) {
		e := &doc.elements[el_id]
		if e.kind != .Element {
			return
		}
		save := len(bindings^)
		defer resize(bindings, save)

		for a in e.attribs {
			if a.key == "xmlns" {
				append(bindings, Ns_Binding{prefix = "", uri = a.val})
			} else if strings.has_prefix(a.key, "xmlns:") {
				append(bindings, Ns_Binding{prefix = a.key[6:], uri = a.val})
			}
		}

		ns := resolve_ns(bindings[:], elem_prefix(e.ident))
		lname := elem_local_name(e.ident)

		if cls, ok := elem_attr(e, "class"); ok && has_word_token(cls, "reftest-wait") {
			meta.has_wait_class = true
		}
		if lname == "script" {
			meta.has_script = true
			if src_attr, ok := elem_attr(e, "src"); ok && strings.contains(src_attr, "testharness.js") {
				meta.has_testharness = true
			}
			if href_attr, ok := elem_attr(e, "href"); ok && strings.contains(href_attr, "testharness.js") {
				meta.has_testharness = true
			}
			if xhref_attr, ok := elem_attr(e, "xlink:href"); ok && strings.contains(xhref_attr, "testharness.js") {
				meta.has_testharness = true
			}
		}
		if lname == "style" {
			for v in e.value {
				if txt, is_str := v.(string); is_str {
					if contains_ci(txt, "@font-face") {
						meta.unsupported_css = true
					}
				}
			}
		}
		if ns == XHTML_NS || (ns == "" && elem_prefix(e.ident) == "html") {
			switch lname {
			case "link":
				rel, has_rel := elem_attr(e, "rel")
				href, has_href := elem_attr(e, "href")
				if has_rel && has_href {
					if has_word_token(rel, "stylesheet", true) {
						meta.unsupported_css = true
					}
					if has_word_token(rel, "match", true) {
						tgt := resolve_ref_path(wpt_root, file_path, href)
						if tgt != "" {
							append(&meta.links, Reftest_Link{kind = .Match, target = tgt, raw = strings.clone(href)})
						}
					}
					if has_word_token(rel, "mismatch", true) {
						tgt := resolve_ref_path(wpt_root, file_path, href)
						if tgt != "" {
							append(&meta.links, Reftest_Link{kind = .Mismatch, target = tgt, raw = strings.clone(href)})
						}
					}
				}
			case "meta":
				name, has_name := elem_attr(e, "name")
				content, has_content := elem_attr(e, "content")
				if has_name && has_content && strings.equal_fold(strings.trim_space(name), "fuzzy") {
					if rule, ok := parse_fuzzy_content(wpt_root, file_path, content); ok {
						append(&meta.fuzzy, rule)
					}
				}
			}
		}

		for v in e.value {
			if child_id, is_el := v.(xml.Element_ID); is_el {
				walk(doc, child_id, bindings, meta, file_path, wpt_root)
			}
		}
	}

	walk(doc, 0, &bindings, &meta, file_path, wpt_root)
	return
}

compare_rgba_images :: proc(test_px, ref_px: []u8) -> (pd: Pixel_Diff) {
	n := min(len(test_px), len(ref_px)) / 4
	for i in 0 ..< n {
		p := i * 4
		w := 0
		// Check RGB channels per WPT reftests.md maxDifference formula (alpha is opaque white).
		for c in 0 ..< 4 {
			d := abs(int(test_px[p + c]) - int(ref_px[p + c]))
			w = max(w, d)
		}
		if w > 0 {
			pd.diff_pixels += 1
			pd.max_diff = max(pd.max_diff, w)
		}
	}
	return
}

is_blank_white_rgba :: proc(px: []u8) -> bool {
	n := len(px) / 4
	for i in 0 ..< n {
		p := i * 4
		if px[p] != 255 || px[p + 1] != 255 || px[p + 2] != 255 || px[p + 3] != 255 {
			return false
		}
	}
	return true
}

effective_fuzzy_rule :: proc(metas: ^map[string]Svg_Meta, owner_path, ref_path: string) -> (rule: Fuzzy_Rule, has: bool) {
	if m, ok := &metas[owner_path]; ok {
		for f in m.fuzzy {
			if f.has_target && f.target == ref_path {
				return f, true
			}
		}
		for f in m.fuzzy {
			if !f.has_target {
				return f, true
			}
		}
	}
	// Reference file itself may also declare fuzzy rules for pages using it.
	if m, ok := &metas[ref_path]; ok {
		for f in m.fuzzy {
			if !f.has_target {
				return f, true
			}
		}
	}
	return {}, false
}

pixel_diff_matches :: proc(pd: Pixel_Diff, rule: Fuzzy_Rule, has_rule: bool) -> bool {
	if !has_rule {
		return pd.diff_pixels == 0
	}
	return pd.max_diff >= rule.diff.min_v && pd.max_diff <= rule.diff.max_v &&
	       pd.diff_pixels >= rule.pixels.min_v && pd.diff_pixels <= rule.pixels.max_v
}

Render_Cache_Entry :: struct {
	pixels: []u8, // nil until rendered
	uses:   int,
}

Renderer_Ctx :: struct {
	vr:    ^vg.Renderer,
	c:     ^vg.Canvas,
	sw:    ^vg.Software_Backend,
	r:     ^svg.Renderer,
	fonts: ^vg.Font_Collection,
	root:  string,
	cache: map[string]Render_Cache_Entry,
}

cache_get_pixels :: proc(rc: ^Renderer_Ctx, path: string) -> ([]u8, bool) {
	entry, ok := &rc.cache[path]
	if ok && entry.pixels != nil {
		return entry.pixels, true
	}
	data, rerr := os.read_entire_file(path, context.allocator)
	if rerr != nil {
		return nil, false
	}
	defer delete(data)

	loader := Loader{wpt_root = rc.root, cur_dir = filepath.dir(path)}
	doc, perr := svg.parse(data, {load_file = load_file, user = &loader, fonts = rc.fonts, viewport = {WPT_WIDTH, WPT_HEIGHT}})
	defer svg.destroy(&doc)
	text: svg.Layout
	svg.layout(&doc, rc.fonts, &text)
	defer svg.layout_destroy(&text)
	svg.renderer_bind(rc.r, rc.vr, &doc)

	vg.set_size(rc.c, WPT_WIDTH, WPT_HEIGHT)
	vg.reset(rc.c)
	vg.clear_rect(rc.c, 0, 0, WPT_WIDTH, WPT_HEIGHT, vg.WHITE)
	if perr == .None && doc.width > 0 && doc.height > 0 {
		svg.draw(rc.c, rc.r, &doc, &text, vg.TRANSFORM_IDENTITY)
	}
	flush_lanes(rc.vr, rc.c)
	svg.renderer_unbind(rc.r, rc.vr)

	expected := WPT_PIXEL_COUNT * 4
	copied := make([]u8, expected)
	copy(copied, rc.sw.pixels[:expected])
	if ok {
		entry.pixels = copied
	} else {
		rc.cache[strings.clone(path)] = Render_Cache_Entry{pixels = copied, uses = 1}
	}
	return copied, true
}

cache_release_pixel :: proc(rc: ^Renderer_Ctx, path: string) {
	entry, ok := &rc.cache[path]
	if !ok {
		return
	}
	entry.uses -= 1
	if entry.uses <= 0 && entry.pixels != nil {
		delete(entry.pixels)
		entry.pixels = nil
	}
}

Graph_Check :: struct {
	any_script_or_wait: bool,
	any_non_svg_ref:    bool,
	any_unsup_css:      bool,
}

// Inspects the reachable reference graph for skip/unsupported flags without rendering.
inspect_graph :: proc(path: string, metas: ^map[string]Svg_Meta, visited: ^map[string]bool, out: ^Graph_Check) {
	if path in visited {
		return
	}
	visited[path] = true
	if !has_svg_ext(path) {
		out.any_non_svg_ref = true
		return
	}
	m, ok := &metas[path]
	if !ok {
		// Unparsed / missing SVG reference cannot be rendered cleanly either.
		return
	}
	if m.has_script || m.has_wait_class || m.has_testharness {
		out.any_script_or_wait = true
	}
	if m.unsupported_css {
		out.any_unsup_css = true
	}
	for l in m.links {
		inspect_graph(l.target, metas, visited, out)
	}
}

count_reachable_nodes :: proc(path: string, metas: ^map[string]Svg_Meta, visited: ^map[string]bool, rc: ^Renderer_Ctx) {
	if path in visited {
		return
	}
	visited[path] = true
	if entry, ok := &rc.cache[path]; ok {
		entry.uses += 1
	} else {
		rc.cache[strings.clone(path)] = Render_Cache_Entry{uses = 1}
	}
	if m, ok := &metas[path]; ok {
		for l in m.links {
			count_reachable_nodes(l.target, metas, visited, rc)
		}
	}
}

release_reachable_nodes :: proc(path: string, metas: ^map[string]Svg_Meta, visited: ^map[string]bool, rc: ^Renderer_Ctx) {
	if path in visited {
		return
	}
	visited[path] = true
	cache_release_pixel(rc, path)
	if m, ok := &metas[path]; ok {
		for l in m.links {
			release_reachable_nodes(l.target, metas, visited, rc)
		}
	}
}

// Evaluates a reftest node against pixel comparison provider `get_px`.
// Extracted cleanly so both real suite runs and unit tests use identical logic.
Pixel_Provider :: proc(user: rawptr, path: string) -> ([]u8, bool)

Eval_Detail :: struct {
	passed:       bool,
	has_mismatch: bool,
	max_diff:     int,
	diff_pixels:  int,
	best_ref:     string,
	fail_note:    string,
}

eval_reftest_node :: proc(
	node_path: string,
	metas: ^map[string]Svg_Meta,
	get_px: Pixel_Provider,
	provider_user: rawptr,
	visiting: ^map[string]bool,
) -> Eval_Detail {
	if node_path in visiting {
		return {passed = true}
	}
	visiting[node_path] = true
	defer delete_key(visiting, node_path)

	m, ok := &metas[node_path]
	if !ok || len(m.links) == 0 {
		return {passed = true}
	}

	test_px, tok := get_px(provider_user, node_path)
	if !tok {
		return {passed = false, fail_note = "failed to render test"}
	}

	has_match_links := false
	any_match_passed := false
	best_match_diff := max(int)
	best_match_max := 0
	best_match_ref := ""

	all_mismatch_passed := true
	worst_mismatch_ref := ""
	has_mismatch := false

	for l in m.links {
		ref_px, rok := get_px(provider_user, l.target)
		if !rok {
			if l.kind == .Match {
				has_match_links = true
				if best_match_ref == "" {
					best_match_ref = l.target
				}
			} else {
				has_mismatch = true
				all_mismatch_passed = false
				worst_mismatch_ref = l.target
			}
			continue
		}
		pd := compare_rgba_images(test_px, ref_px)
		rule, has_rule := effective_fuzzy_rule(metas, node_path, l.target)
		matched := pixel_diff_matches(pd, rule, has_rule)

		chain_ok := true
		if rm, rm_ok := &metas[l.target]; rm_ok && len(rm.links) > 0 {
			sub := eval_reftest_node(l.target, metas, get_px, provider_user, visiting)
			chain_ok = sub.passed
		}

		if l.kind == .Match {
			has_match_links = true
			if matched && chain_ok {
				any_match_passed = true
				best_match_max = pd.max_diff
				best_match_diff = pd.diff_pixels
				best_match_ref = l.target
			} else if !any_match_passed && (pd.diff_pixels < best_match_diff || (pd.diff_pixels == best_match_diff && best_match_ref == "")) {
				best_match_diff = pd.diff_pixels
				best_match_max = pd.max_diff
				best_match_ref = l.target
			}
		} else {
			has_mismatch = true
			if matched || !chain_ok {
				all_mismatch_passed = false
				if worst_mismatch_ref == "" {
					worst_mismatch_ref = l.target
				}
			}
		}
	}

	match_ok := !has_match_links || any_match_passed
	passed := match_ok && all_mismatch_passed
	if passed {
		ref := best_match_ref if has_match_links else ""
		dpx := best_match_diff if has_match_links else 0
		mdiff := best_match_max if has_match_links else 0
		return {passed = true, has_mismatch = has_mismatch, max_diff = mdiff, diff_pixels = dpx, best_ref = ref}
	}
	if !match_ok {
		dpx := 0 if best_match_diff == max(int) else best_match_diff
		return {passed = false, has_mismatch = has_mismatch, max_diff = best_match_max, diff_pixels = dpx, best_ref = best_match_ref}
	}
	return {passed = false, has_mismatch = true, max_diff = 0, diff_pixels = 0, best_ref = worst_mismatch_ref, fail_note = "mismatch rendered identical"}
}

render_provider :: proc(user: rawptr, path: string) -> ([]u8, bool) {
	rc := (^Renderer_Ctx)(user)
	return cache_get_pixels(rc, path)
}

collect_entries :: proc(path: string, files: ^[dynamic]string) {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {
		return
	}
	if info.type != .Directory {
		abs_p, _ := filepath.abs(path)
		append(files, abs_p)
		return
	}
	infos, derr := os.read_all_directory_by_path(path, context.allocator)
	if derr != nil {
		return
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for fi in infos {
		if fi.type == .Directory {
			if !is_non_test_dir_name(fi.name) {
				collect_entries(fi.fullpath, files)
			}
		} else {
			abs_p, _ := filepath.abs(fi.fullpath)
			append(files, abs_p)
		}
	}
}

load_fonts_recursive :: proc(dir: string, fonts: ^vg.Font_Collection, files_owned: ^[dynamic][]u8) {
	infos, err := os.read_all_directory_by_path(dir, context.allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(infos, context.allocator)
	slice.sort_by(infos, proc(a, b: os.File_Info) -> bool {return a.name < b.name})
	for fi in infos {
		if fi.type == .Directory {
			load_fonts_recursive(fi.fullpath, fonts, files_owned)
		} else {
			ext := strings.to_lower(filepath.ext(fi.name), context.temp_allocator)
			if ext == ".ttf" || ext == ".otf" {
				if data, rerr := os.read_entire_file(fi.fullpath, context.allocator); rerr == nil {
					if vg.font_collection_add(fonts, data) > 0 {
						append(files_owned, data)
					} else {
						delete(data)
					}
				}
			}
		}
	}
}

rel_to :: proc(root, path: string, allocator := context.temp_allocator) -> string {
	if root == "" {
		return strings.clone(path, allocator)
	}
	croot, _ := filepath.clean(root, context.temp_allocator)
	cpath, _ := filepath.clean(path, context.temp_allocator)
	r, err := filepath.rel(croot, cpath, allocator)
	if err == nil {
		return r
	}
	prefix := strings.concatenate({strings.trim_right(croot, "/"), "/"}, context.temp_allocator)
	if strings.has_prefix(cpath, prefix) {
		return strings.clone(cpath[len(prefix):], allocator)
	}
	return strings.clone(path, allocator)
}

flat_slug :: proc(root, path: string) -> string {
	rel := rel_to(root, path, context.temp_allocator)
	ext := filepath.ext(rel)
	if ext != "" && len(rel) > len(ext) {
		rel = rel[:len(rel) - len(ext)]
	}
	out, _ := strings.replace_all(rel, "/", "_", context.temp_allocator)
	return out
}

write_failure_dump :: proc(dump_dir, root, test_path, ref_path: string, rc: ^Renderer_Ctx) {
	os.make_directory(dump_dir)
	slug := flat_slug(root, test_path)
	test_px, tok := cache_get_pixels(rc, test_path)
	if tok {
		tname := strings.concatenate({dump_dir, "/", slug, "_test.png"}, context.temp_allocator)
		image.write_png(tname, test_px, WPT_WIDTH, WPT_HEIGHT)
	}
	if ref_path != "" {
		if ref_px, rok := cache_get_pixels(rc, ref_path); rok {
			rname := strings.concatenate({dump_dir, "/", slug, "_ref.png"}, context.temp_allocator)
			image.write_png(rname, ref_px, WPT_WIDTH, WPT_HEIGHT)
			if tok {
				diff_px := make([]u8, WPT_PIXEL_COUNT * 4, context.temp_allocator)
				for i in 0 ..< WPT_PIXEL_COUNT {
					p := i * 4
					dr := abs(int(test_px[p]) - int(ref_px[p]))
					dg := abs(int(test_px[p + 1]) - int(ref_px[p + 1]))
					db := abs(int(test_px[p + 2]) - int(ref_px[p + 2]))
					da := abs(int(test_px[p + 3]) - int(ref_px[p + 3]))
					d := max(max(dr, dg), max(db, da))
					if d > 0 {
						diff_px[p] = u8(min(max(d * 8, 64), 255))
						diff_px[p + 1] = u8(min(dg * 8, 255))
						diff_px[p + 2] = u8(min(db * 8, 255))
						diff_px[p + 3] = 255
					} else {
						diff_px[p + 3] = 255
					}
				}
				dname := strings.concatenate({dump_dir, "/", slug, "_diff.png"}, context.temp_allocator)
				image.write_png(dname, diff_px, WPT_WIDTH, WPT_HEIGHT)
			}
		}
	}
}

run_suite :: proc(inputs: []string, opts: Options, fonts: ^vg.Font_Collection) -> (rep: Suite_Report) {
	t0 := time.tick_now()
	root_owned := strings.clone(opts.root) if opts.root != "" else ""
	defer if root_owned != "" {
		delete(root_owned)
	}

	files := make([dynamic]string)
	defer {
		for f in files {
			delete(f)
		}
		delete(files)
	}
	for inp in inputs {
		collect_entries(inp, &files)
	}
	slice.sort(files[:])

	// Step 1: Parse metadata for all SVG candidates and non-excluded SVGs so reference
	// chains and intermediate targets are completely known before selecting tests.
	kinds := make([]File_Kind, len(files))
	defer delete(kinds)
	metas := make(map[string]Svg_Meta)
	defer {
		for _, &m in metas {
			destroy_svg_meta(&m)
		}
		delete(metas)
	}
	referenced := make(map[string]bool)
	defer delete(referenced)

	for f, idx in files {
		k := classify_path(f)
		kinds[idx] = k
		if has_svg_ext(f) && (k == .Svg_Candidate || k == .Non_Reftest_Excluded || k == .Print_Paged) {
			if raw, rerr := os.read_entire_file(f, context.allocator); rerr == nil {
				m := scan_svg_metadata(raw, f, root_owned)
				delete(raw)
				for l in m.links {
					referenced[l.target] = true
				}
				metas[f] = m
			}
		}
		free_all(context.temp_allocator)
	}

	// Select runnable SVG tests and accumulate skip counts.
	runnable := make([dynamic]int)
	defer delete(runnable)
	runnable_unsup := make([dynamic]bool)
	defer delete(runnable_unsup)

	sw: vg.Software_Backend
	vg.software_backend_init(&sw)
	defer vg.software_backend_destroy(&sw)
	vr: vg.Renderer
	vg.renderer_init(&vr, vg.software_backend(&sw))
	defer vg.renderer_destroy(&vr)
	c: vg.Canvas
	vg.canvas_init(&c, vg.renderer_target(&vr))
	defer vg.canvas_destroy(&c)
	sr: svg.Renderer
	defer svg.renderer_destroy(&sr, &vr)

	rc := Renderer_Ctx {
		vr = &vr,
		c = &c,
		sw = &sw,
		r = &sr,
		fonts = fonts,
		root = root_owned,
	}
	defer {
		for k, &e in rc.cache {
			if e.pixels != nil {
				delete(e.pixels)
			}
			delete(k)
		}
		delete(rc.cache)
	}

	for f, idx in files {
		k := kinds[idx]
		// Any file referenced by another file (including intermediate chain links) is
		// never counted as a standalone test or skip.
		if f in referenced {
			rep.excluded_count += 1
			continue
		}
		switch k {
		case .Ignore:
		case .Non_Reftest_Excluded:
			rep.excluded_count += 1
		case .Print_Paged:
			rep.skips.counts[.Print_Paged] += 1
		case .Testharness:
			rep.skips.counts[.Testharness] += 1
		case .Html_Xht_Test:
			rep.skips.counts[.Html_Xht_Test] += 1
		case .Svg_Candidate:
			m, has_m := &metas[f]
			if !has_m || len(m.links) == 0 {
				if has_m && m.has_testharness {
					rep.skips.counts[.Testharness] += 1
				} else {
					rep.skips.counts[.No_Reftest_Link] += 1
				}
				continue
			}
			gc: Graph_Check
			vis := make(map[string]bool, 8, context.temp_allocator)
			inspect_graph(f, &metas, &vis, &gc)
			if gc.any_script_or_wait {
				rep.skips.counts[.Script_Or_Wait] += 1
				continue
			}
			if gc.any_non_svg_ref {
				rep.skips.counts[.Html_Xht_Ref] += 1
				continue
			}
			append(&runnable, idx)
			append(&runnable_unsup, gc.any_unsup_css)
			cnt_vis := make(map[string]bool, 8, context.temp_allocator)
			count_reachable_nodes(f, &metas, &cnt_vis, &rc)
		}
		free_all(context.temp_allocator)
	}

	for ridx in 0 ..< len(runnable) {
		f := files[runnable[ridx]]
		unsup := runnable_unsup[ridx]
		visiting := make(map[string]bool, 8, context.temp_allocator)
		detail := eval_reftest_node(f, &metas, render_provider, &rc, &visiting)

		test_px, tok := cache_get_pixels(&rc, f)
		blank := detail.passed && tok && is_blank_white_rgba(test_px)

		rel := rel_to(root_owned, f, context.allocator)
		ref_rel := rel_to(root_owned, detail.best_ref, context.allocator) if detail.best_ref != "" else strings.clone("")
		dir := strings.clone(filepath.dir(rel), context.allocator)
		res := Test_Result {
			rel             = rel,
			dir             = dir,
			passed          = detail.passed,
			blank_pass      = blank,
			unsupported_css = unsup,
			has_mismatch    = detail.has_mismatch,
			max_diff        = detail.max_diff,
			diff_pixels     = detail.diff_pixels,
			ref_rel         = ref_rel,
			fail_note       = strings.clone(detail.fail_note),
		}
		append(&rep.results, res)

		if opts.verbose || !res.passed {
			tag := ""
			if res.unsupported_css && res.blank_pass {
				tag = " [unsupported_css, blank]"
			} else if res.unsupported_css {
				tag = " [unsupported_css]"
			} else if res.blank_pass {
				tag = " [blank]"
			}
			status := "ok  " if res.passed else "FAIL"
			if res.fail_note != "" {
				fmt.printfln("%s %s (max=%d/255, px=%d, ref=%s, %s)%s", status, res.rel, res.max_diff, res.diff_pixels, res.ref_rel, res.fail_note, tag)
			} else if res.ref_rel != "" {
				fmt.printfln("%s %s (max=%d/255, px=%d, ref=%s)%s", status, res.rel, res.max_diff, res.diff_pixels, res.ref_rel, tag)
			} else {
				fmt.printfln("%s %s (max=%d/255, px=%d)%s", status, res.rel, res.max_diff, res.diff_pixels, tag)
			}
		}

		if !res.passed && opts.dump_dir != "" {
			write_failure_dump(opts.dump_dir, root_owned, f, detail.best_ref, &rc)
		}

		rel_vis := make(map[string]bool, 8, context.temp_allocator)
		release_reachable_nodes(f, &metas, &rel_vis, &rc)
		free_all(context.temp_allocator)
	}

	rep.elapsed_ms = time.duration_milliseconds(time.tick_since(t0))
	return
}

destroy_report :: proc(rep: ^Suite_Report) {
	for r in rep.results {
		delete(r.rel)
		delete(r.dir)
		delete(r.ref_rel)
		delete(r.fail_note)
	}
	delete(rep.results)
	rep^ = {}
}

top_dir :: proc(rel: string) -> string {
	if strings.has_prefix(rel, "css/") {
		rest := rel[4:]
		if slash := strings.index_byte(rest, '/'); slash >= 0 {
			return rel[:4 + slash]
		}
		return rel
	}
	if slash := strings.index_byte(rel, '/'); slash >= 0 {
		return rel[:slash]
	}
	return "."
}

print_report :: proc(rep: ^Suite_Report) {
	Dir_Tally :: struct {
		pass, run:               int,
		unsup_pass, unsup_run:   int,
		blank_pass:              int,
	}
	dirs := make(map[string]Dir_Tally)
	defer delete(dirs)
	tops := make(map[string]Dir_Tally)
	defer delete(tops)

	for r in rep.results {
		dt := dirs[r.dir]
		if r.unsupported_css {
			dt.unsup_run += 1
			dt.unsup_pass += int(r.passed)
		} else {
			dt.run += 1
			dt.pass += int(r.passed)
		}
		if r.blank_pass {
			dt.blank_pass += 1
		}
		dirs[r.dir] = dt

		td := top_dir(r.rel)
		tt := tops[td]
		if r.unsupported_css {
			tt.unsup_run += 1
			tt.unsup_pass += int(r.passed)
		} else {
			tt.run += 1
			tt.pass += int(r.passed)
		}
		if r.blank_pass {
			tt.blank_pass += 1
		}
		tops[td] = tt
	}

	dkeys := make([dynamic]string, 0, len(dirs))
	defer delete(dkeys)
	for k in dirs {
		append(&dkeys, k)
	}
	slice.sort(dkeys[:])
	fmt.println("\n=== Per-Directory Results (clean SVG reftests; unsupported CSS / blank reported separately) ===")
	for k in dkeys {
		t := dirs[k]
		pct := 100.0 * f64(t.pass) / f64(max(t.run, 1))
		fmt.printfln("  %-48s %4d/%4d (%5.1f%%)  unsup=%d/%d  blank=%d", k, t.pass, t.run, pct, t.unsup_pass, t.unsup_run, t.blank_pass)
	}

	tkeys := make([dynamic]string, 0, len(tops))
	defer delete(tkeys)
	for k in tops {
		append(&tkeys, k)
	}
	slice.sort(tkeys[:])
	all: Dir_Tally
	fmt.println("\n=== Top-Level Summary ===")
	for k in tkeys {
		t := tops[k]
		all.pass += t.pass
		all.run += t.run
		all.unsup_pass += t.unsup_pass
		all.unsup_run += t.unsup_run
		all.blank_pass += t.blank_pass
		pct := 100.0 * f64(t.pass) / f64(max(t.run, 1))
		fmt.printfln("  %-48s %4d/%4d (%5.1f%%)  unsup=%d/%d  blank=%d", k, t.pass, t.run, pct, t.unsup_pass, t.unsup_run, t.blank_pass)
	}
	all_pct := 100.0 * f64(all.pass) / f64(max(all.run, 1))
	fmt.printfln("  %-48s %4d/%4d (%5.1f%%)  total_run=%d  unsup=%d/%d  blank_passes=%d",
		"total (supported)", all.pass, all.run, all_pct, all.run + all.unsup_run, all.unsup_pass, all.unsup_run, all.blank_pass)

	fmt.println("\n=== Skips by Reason (counted neither pass nor fail) ===")
	fmt.printfln("  html/xht tests:            %d", rep.skips.counts[.Html_Xht_Test])
	fmt.printfln("  html/xht references:       %d", rep.skips.counts[.Html_Xht_Ref])
	fmt.printfln("  script or reftest-wait:    %d", rep.skips.counts[.Script_Or_Wait])
	fmt.printfln("  testharness tests:         %d", rep.skips.counts[.Testharness])
	fmt.printfln("  print/paged tests:         %d", rep.skips.counts[.Print_Paged])
	fmt.printfln("  svg without reftest link:  %d", rep.skips.counts[.No_Reftest_Link])
	fmt.printfln("  excluded non-tests (ref/manual/visual/crash/chain): %d", rep.excluded_count)

	if all.unsup_run > 0 {
		fmt.printfln("\n=== Unsupported CSS (@font-face / link stylesheet / xml-stylesheet): %d/%d passed (suspect) ===", all.unsup_pass, all.unsup_run)
		for r in rep.results {
			if r.unsupported_css {
				fmt.printfln("  %-4s %s (max=%d/255, px=%d)", "pass" if r.passed else "FAIL", r.rel, r.max_diff, r.diff_pixels)
			}
		}
	}

	if all.blank_pass > 0 {
		fmt.printfln("\n=== Blank Passes (rendered plain white): %d ===", all.blank_pass)
		for r in rep.results {
			if r.blank_pass {
				kind_str := "mismatch" if r.has_mismatch else "match"
				sup_str := " [unsupported_css]" if r.unsupported_css else ""
				fmt.printfln("  [%s] %s%s", kind_str, r.rel, sup_str)
			}
		}
	}

	fmt.printfln("\nelapsed %.2f s", rep.elapsed_ms / 1000.0)
}

detect_wpt_root :: proc(inputs: []string, explicit_root: string) -> string {
	if explicit_root != "" {
		r, _ := filepath.abs(explicit_root)
		return r
	}
	if len(inputs) == 1 {
		abs_in, _ := filepath.abs(inputs[0])
		// Direct checkout root (has docs/writing-tests or images+fonts).
		doc_probe, _ := filepath.join({abs_in, "docs", "writing-tests"}, context.temp_allocator)
		if os.exists(doc_probe) {
			return abs_in
		}
		// Subdirectory inside a checkout root: walk up to find images/ + fonts/.
		cur := abs_in
		for _ in 0 ..< 8 {
			img_p, _ := filepath.join({cur, "images"}, context.temp_allocator)
			fnt_p, _ := filepath.join({cur, "fonts"}, context.temp_allocator)
			if os.exists(img_p) && os.exists(fnt_p) {
				res := strings.clone(cur)
				delete(abs_in)
				return res
			}
			parent := filepath.dir(cur)
			if parent == cur || parent == "" {
				break
			}
			cur = parent
		}
		return abs_in
	}
	return ""
}

main :: proc() {
	opts := Options{}
	raw_inputs := make([dynamic]string)
	defer delete(raw_inputs)
	for a in os.args[1:] {
		switch {
		case strings.has_prefix(a, "-fonts:"):
			opts.fonts_dir = a[7:]
		case strings.has_prefix(a, "-dump:"):
			opts.dump_dir = a[6:]
		case strings.has_prefix(a, "-root:"):
			opts.root = a[6:]
		case a == "-v":
			opts.verbose = true
		case:
			append(&raw_inputs, a)
		}
	}
	if len(raw_inputs) == 0 {
		fmt.eprintln("usage: wpt_suite [-fonts:dir] [-dump:dir] [-root:dir] [-v] path...")
		os.exit(1)
	}

	opts.root = detect_wpt_root(raw_inputs[:], opts.root)
	defer if opts.root != "" {
		delete(opts.root)
	}

	inputs := make([dynamic]string)
	defer {
		for s in inputs {
			delete(s)
		}
		delete(inputs)
	}
	for ri in raw_inputs {
		abs_ri, _ := filepath.abs(ri)
		svg_probe, _ := filepath.join({abs_ri, "svg"}, context.temp_allocator)
		docs_probe, _ := filepath.join({abs_ri, "docs", "writing-tests"}, context.temp_allocator)
		if os.exists(svg_probe) && os.exists(docs_probe) {
			for sub in DEFAULT_SUBDIRS {
				p, _ := filepath.join({abs_ri, sub}, context.temp_allocator)
				if os.exists(p) {
					append(&inputs, strings.clone(p))
				}
			}
			delete(abs_ri)
		} else {
			append(&inputs, abs_ri)
		}
	}

	if opts.fonts_dir == "" && opts.root != "" {
		fp, _ := filepath.join({opts.root, "fonts"}, context.temp_allocator)
		if os.exists(fp) {
			opts.fonts_dir = fp
		}
	}

	fonts: vg.Font_Collection
	vg.font_collection_init(&fonts, vg.DEFAULT_FONT_DATA)
	fonts.default_family = fonts.fallback.family
	defer vg.font_collection_destroy(&fonts)
	font_bufs := make([dynamic][]u8)
	defer {
		for b in font_bufs {
			delete(b)
		}
		delete(font_bufs)
	}
	if opts.fonts_dir != "" {
		load_fonts_recursive(opts.fonts_dir, &fonts, &font_bufs)
	}
	fmt.printfln("wpt commit: %s | viewport: %dx%d | fallback font: %s | loaded font files: %d",
		WPT_PINNED_COMMIT, WPT_WIDTH, WPT_HEIGHT, FALLBACK_FONT_NAME, len(font_bufs))

	rep := run_suite(inputs[:], opts, &fonts)
	defer destroy_report(&rep)
	print_report(&rep)
}

// renderer_flush on as many lanes as work.default_threads, started for the
// call: the software backend's bands and glyph fills run across them.
flush_lanes :: proc(vr: ^vg.Renderer, c: ^vg.Canvas) {
	Job :: struct {
		vr: ^vg.Renderer,
		c:  ^vg.Canvas,
	}
	job := Job{vr, c}
	work.run_lanes(work.default_threads(), proc(data: rawptr) {
		job := (^Job)(data)
		vg.renderer_flush(job.vr, job.c)
	}, &job)
}
