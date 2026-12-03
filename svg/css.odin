package svg

import "core:encoding/xml"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"

import vg ".."

// Value syntax for the SVG importer (svg.odin): presentation properties,
// CSS colors, lengths, number lists and a small CSS stylesheet subset
// (type, class and id selectors, compound, comma lists).

// The presentation properties the importer understands, as attributes, in
// `style` attributes or in `<style>` rules.
@(private)
Prop :: enum u8 {
	Fill,
	Fill_Opacity,
	Fill_Rule,
	Stroke,
	Stroke_Opacity,
	Stroke_Width,
	Stroke_Linecap,
	Stroke_Linejoin,
	Stroke_Miterlimit,
	Stroke_Dasharray,
	Stroke_Dashoffset,
	Opacity,
	Visibility,
	Display,
	Color,
	Font_Family,
	Font_Size,
	Font_Weight,
	Font_Style,
	Text_Anchor,
	Dominant_Baseline,
	Alignment_Baseline,
	Letter_Spacing,
	Line_Height,
	White_Space,
	Text_Align,
	Shape_Inside,
	Shape_Padding,
	Inline_Size,
	Clip_Path,
	Clip_Rule,
	Mask,
	Mask_Type,
	Filter,
	Mix_Blend_Mode,
	Isolation,
	Stop_Color,
	Stop_Opacity,
	Flood_Color,
	Flood_Opacity,
	Lighting_Color,
	Shape_Rendering,
	Overflow,
	Color_Interpolation_Filters,
	Transform,
	Transform_Origin,
	Marker,
	Marker_Start,
	Marker_Mid,
	Marker_End,
	Text_Decoration,
	Paint_Order,
}

@(private)
Decls :: [Prop]string

// The property named `name`.
@(private)
prop_from_name :: proc(name: string) -> (Prop, bool) {
	for info, prop in props {
		if info.name == name {
			return prop, true
		}
	}
	return {}, false
}

// Records a CSS declaration into `d`, expanding the `marker` shorthand
// into its three longhands so declaration order and `!important` match.
@(private)
set_decl :: proc(d: ^Decls, important_prop: ^[Prop]bool, prop: Prop, value: string, important: bool) {
	if prop == .Marker {
		for p in ([3]Prop{.Marker_Start, .Marker_Mid, .Marker_End}) {
			if important || !important_prop[p] {
				d[p] = value
				if important {
					important_prop[p] = true
				}
			}
		}
		return
	}
	if important || !important_prop[prop] {
		d[prop] = value
		if important {
			important_prop[prop] = true
		}
	}
}

@(private)
strip_css_comments :: proc(s: string, scratch: mem.Allocator) -> string {
	if !strings.contains(s, "/*") {
		return s
	}
	b := make([]u8, len(s), scratch)
	n := 0
	for i := 0; i < len(s); {
		if strings.has_prefix(s[i:], "/*") {
			end := strings.index(s[i + 2:], "*/")
			i = len(s) if end < 0 else i + 2 + end + 2
			continue
		}
		b[n] = s[i]
		n += 1
		i += 1
	}
	return string(b[:n])
}

// Applies `prop: value; ...` declarations (a style attribute) to `d`; a
// copy without its comments, which the values point into, comes from
// `scratch` (the parse's).
@(private)
apply_style_attr :: proc(d: ^Decls, important_prop: ^[Prop]bool, style: string, scratch: mem.Allocator) {
	rest := strip_css_comments(style, scratch)
	for decl in strings.split_iterator(&rest, ";") {
		colon := strings.index_byte(decl, ':')
		if colon < 0 {
			continue
		}
		name := strings.trim_space(decl[:colon])
		value := strings.trim_space(decl[colon + 1:])
		important := false
		if strings.has_suffix(value, "!important") {
			value = strings.trim_space(value[:len(value) - len("!important")])
			important = true
		}
		if p, ok := prop_from_name(name); ok {
			set_decl(d, important_prop, p, value, important)
		}
	}
}

// ---- numbers and lengths ---------------------------------------------------------

@(private)
parse_number :: proc "contextless" (s: string) -> (f32, bool) {
	sc := vg.Css_Scanner{s = s}
	v, ok := vg.css_scan_number(&sc)
	if !ok {
		return 0, false
	}
	vg.css_skip_ws(&sc)
	return v, sc.pos == len(s)
}

@(private)
Unit :: enum u8 {
	None,
	Px,
	Percent,
	Em,
	Ex,
	In,
	Cm,
	Mm,
	Pt,
	Pc,
}

@(private)
Length :: struct {
	v:    f32,
	unit: Unit,
}

@(private)
scan_length :: proc "contextless" (sc: ^vg.Css_Scanner) -> (l: Length, ok: bool) {
	l.v = vg.css_scan_number(sc) or_return
	s := sc.s
	if sc.pos < len(s) && s[sc.pos] == '%' {
		sc.pos += 1
		l.unit = .Percent
		return l, true
	}
	if sc.pos + 1 < len(s) {
		u := s[sc.pos:sc.pos + 2]
		units := [?]struct {
			name: string,
			unit: Unit,
		}{{"px", .Px}, {"em", .Em}, {"ex", .Ex}, {"in", .In}, {"cm", .Cm}, {"mm", .Mm}, {"pt", .Pt}, {"pc", .Pc}}
		for un in units {
			if u == un.name {
				l.unit = un.unit
				sc.pos += 2
				break
			}
		}
	}
	return l, true
}

@(private)
parse_length :: proc "contextless" (s: string) -> (Length, bool) {
	sc := vg.Css_Scanner{s = s}
	l, ok := scan_length(&sc)
	if !ok {
		return {}, false
	}
	vg.css_skip_ws(&sc)
	return l, sc.pos == len(s)
}

// A length in user units; `percent_of` is what 100% is, `font_size` what
// 1em is.
@(private)
length_px :: proc "contextless" (l: Length, percent_of, font_size: f32) -> f32 {
	switch l.unit {
	case .None, .Px:
		return l.v
	case .Percent:
		return l.v * percent_of / 100
	case .Em:
		return l.v * font_size
	case .Ex:
		return l.v * font_size * 0.5
	case .In:
		return l.v * 96
	case .Cm:
		return l.v * 96 / 2.54
	case .Mm:
		return l.v * 96 / 25.4
	case .Pt:
		return l.v * 4.0 / 3.0
	case .Pc:
		return l.v * 16
	}
	return l.v
}

// Parsed CSS Transforms 1 `transform-origin` (2D x, y). Zero value is
// SVG's initial `0 0`.
@(private)
Transform_Origin :: struct {
	x, y: Length,
}

// Parses CSS Transforms 1 `transform-origin`:
//   1 value: keyword or <length-percentage> (the other axis defaults to 50%)
//   2 values: [left|center|right|<length-percentage>] [top|center|bottom|<length-percentage>]
//             or swapped keywords [[center|left|right] && [center|top|bottom]]
//   optional 3rd <length> (Z offset, validated and ignored in 2D; percentages rejected).
@(private)
parse_transform_origin :: proc(v: string) -> (origin: Transform_Origin, ok: bool) {
	Kind :: enum u8 {
		Invalid,
		Length,
		Left,
		Right,
		Top,
		Bottom,
		Center,
	}
	classify :: proc(tok: string) -> (Kind, Length) {
		if strings.equal_fold(tok, "left") {return .Left, {0, .Percent}}
		if strings.equal_fold(tok, "right") {return .Right, {100, .Percent}}
		if strings.equal_fold(tok, "top") {return .Top, {0, .Percent}}
		if strings.equal_fold(tok, "bottom") {return .Bottom, {100, .Percent}}
		if strings.equal_fold(tok, "center") {return .Center, {50, .Percent}}
		if !strings.contains(tok, ",") {
			if l, lok := parse_length(tok); lok {
				return .Length, l
			}
		}
		return .Invalid, {}
	}
	kinds: [4]Kind
	lens: [4]Length
	n := 0
	rest := v
	for tok in strings.fields_iterator(&rest) {
		if n >= 3 {
			return {}, false
		}
		kinds[n], lens[n] = classify(tok)
		if kinds[n] == .Invalid {
			return {}, false
		}
		n += 1
	}
	if n == 0 {
		return {}, false
	}
	if n == 3 && (kinds[2] != .Length || lens[2].unit == .Percent) {
		return {}, false
	}
	if n == 1 {
		switch kinds[0] {
		case .Top, .Bottom:
			return {{50, .Percent}, lens[0]}, true
		case .Left, .Right, .Center, .Length:
			return {lens[0], {50, .Percent}}, true
		case .Invalid:
			return {}, false
		}
	}
	is_horiz :: proc(k: Kind) -> bool {return k == .Left || k == .Right || k == .Center}
	is_vert :: proc(k: Kind) -> bool {return k == .Top || k == .Bottom || k == .Center}
	k0, k1 := kinds[0], kinds[1]
	if (is_horiz(k0) || k0 == .Length) && (is_vert(k1) || k1 == .Length) {
		return {lens[0], lens[1]}, true
	}
	if is_vert(k0) && is_horiz(k1) {
		return {lens[1], lens[0]}, true
	}
	return {}, false
}

// ---- stylesheets -----------------------------------------------------------------

// A compound selector: optional type, id, classes, one attribute test and
// :first-child (all must match).
@(private)
Css_Compound :: struct {
	tag:         string,
	id:          string,
	classes:     [4]string,
	n_classes:   u8,
	// 0 none, 1 [attr], 2 [attr=v], 3 [attr~=v], 4 [attr^=v], 5 [attr$=v], 6 [attr*=v]
	attr_op:     u8,
	first_child: bool,
	attr:        string,
	attr_value:  string,
}

// Compounds joined by descendant (' ') or child ('>') combinators.
@(private)
Css_Selector :: struct {
	parts:       [6]Css_Compound,
	// combinators[i] joins parts[i - 1] and parts[i].
	combinators: [6]u8,
	n:           u8,
}

@(private)
Css_Decl :: struct {
	prop:      Prop,
	important: bool,
	value:     string,
}

@(private)
Css_Rule :: struct {
	selector:    Css_Selector,
	// ids << 16 | classes << 8 | types
	specificity: u32,
	order:       u32,
	decls:       vg.Range,
}

@(private)
Css_Sheet :: struct {
	rules: [dynamic]Css_Rule,
	decls: [dynamic]Css_Decl,
	// Selectors this subset can't match (combinators, pseudo-classes, ...).
	skipped: int,
}

// Adds the rules of a `<style>` element's text. Strings point into `text`
// (or `scratch` when comments are stripped).
@(private)
css_parse_sheet :: proc(sheet: ^Css_Sheet, text: string, scratch: mem.Allocator) {
	s := strip_css_comments(text, scratch)
	i := 0
	for i < len(s) {
		// Skip whitespace, comments and CDATA / HTML comment markers.
		skip: for i < len(s) {
			switch {
			case s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r':
				i += 1
			case strings.has_prefix(s[i:], "/*"):
				end := strings.index(s[i + 2:], "*/")
				i = len(s) if end < 0 else i + 2 + end + 2
			case strings.has_prefix(s[i:], "<![CDATA["):
				i += 9
			case strings.has_prefix(s[i:], "]]>"), strings.has_prefix(s[i:], "-->"):
				i += 3
			case strings.has_prefix(s[i:], "<!--"):
				i += 4
			case:
				break skip
			}
		}
		if i >= len(s) {
			break
		}
		open := strings.index_byte(s[i:], '{')
		if open < 0 {
			break
		}
		prelude := strings.trim_space(s[i:i + open])
		body_start := i + open + 1
		// Find the matching brace (at-rules nest).
		depth := 1
		j := body_start
		for j < len(s) && depth > 0 {
			switch s[j] {
			case '{':
				depth += 1
			case '}':
				depth -= 1
			}
			j += 1
		}
		body := s[body_start:max(j - 1, body_start)]
		i = j
		if strings.has_prefix(prelude, "@") {
			// @media, @font-face, ...: not supported.
			sheet.skipped += 1
			continue
		}
		decl_start := len(sheet.decls)
		rest := body
		for decl in strings.split_iterator(&rest, ";") {
			colon := strings.index_byte(decl, ':')
			if colon < 0 {
				continue
			}
			name := strings.trim_space(decl[:colon])
			value := strings.trim_space(decl[colon + 1:])
			important := false
			if strings.has_suffix(value, "!important") {
				value = strings.trim_space(value[:len(value) - len("!important")])
				important = true
			}
			if p, ok := prop_from_name(name); ok {
				append(&sheet.decls, Css_Decl{p, important, value})
			}
		}
		decls := vg.Range{u32(decl_start), u32(len(sheet.decls) - decl_start)}
		sel_rest := prelude
		for sel_str in strings.split_iterator(&sel_rest, ",") {
			sel, spec, ok := css_parse_selector(strings.trim_space(sel_str))
			if !ok {
				sheet.skipped += 1
				continue
			}
			append(&sheet.rules, Css_Rule{sel, spec, u32(len(sheet.rules)), decls})
		}
	}
}

// Sorts the rules by specificity, then order: applied in sequence, later
// rules win.
@(private)
css_sort_rules :: proc(sheet: ^Css_Sheet) {
	slice.sort_by(sheet.rules[:], proc(a, b: Css_Rule) -> bool {
		if a.specificity != b.specificity {
			return a.specificity < b.specificity
		}
		return a.order < b.order
	})
}

@(private)
css_parse_selector :: proc(s: string) -> (sel: Css_Selector, spec: u32, ok: bool) {
	i := 0
	ident :: proc(s: string, i: ^int) -> string {
		start := i^
		for i^ < len(s) {
			c := s[i^]
			if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c >= 0x80 {
				i^ += 1
			} else {
				break
			}
		}
		return s[start:i^]
	}
	comb: u8 = 0
	for {
		for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '\n' || s[i] == '\r') {
			i += 1
			if comb == 0 && sel.n > 0 {
				comb = ' '
			}
		}
		if i >= len(s) {
			break
		}
		if s[i] == '>' {
			comb = '>'
			i += 1
			continue
		}
		if s[i] == '+' || s[i] == '~' {
			// Sibling combinators.
			return
		}
		if int(sel.n) == len(sel.parts) {
			return
		}
		c := &sel.parts[sel.n]
		sel.combinators[sel.n] = comb if sel.n > 0 else 0
		comb = 0
		start := i
		if s[i] == '*' {
			i += 1
		} else if s[i] != '.' && s[i] != '#' && s[i] != '[' && s[i] != ':' {
			c.tag = ident(s, &i)
			if c.tag == "" {
				return
			}
			spec += 1
		}
		compound: for i < len(s) {
			switch s[i] {
			case '.':
				i += 1
				name := ident(s, &i)
				if name == "" || c.n_classes == len(c.classes) {
					return
				}
				c.classes[c.n_classes] = name
				c.n_classes += 1
				spec += 1 << 8
			case '#':
				i += 1
				name := ident(s, &i)
				if name == "" {
					return
				}
				c.id = name
				spec += 1 << 16
			case '[':
				end := strings.index_byte(s[i:], ']')
				if end < 0 || c.attr_op != 0 {
					return
				}
				body := s[i + 1:i + end]
				i += end + 1
				spec += 1 << 8
				c.attr_op = 1
				if eq := strings.index_byte(body, '='); eq >= 0 {
					name := body[:eq]
					c.attr_op = 2
					if len(name) > 0 {
						switch name[len(name) - 1] {
						case '~':
							c.attr_op = 3
						case '^':
							c.attr_op = 4
						case '$':
							c.attr_op = 5
						case '*':
							c.attr_op = 6
						}
						if c.attr_op > 2 {
							name = name[:len(name) - 1]
						}
					}
					c.attr = strings.trim_space(name)
					c.attr_value = strings.trim(strings.trim_space(body[eq + 1:]), "'\"")
				} else {
					c.attr = strings.trim_space(body)
				}
			case ':':
				if !strings.has_prefix(s[i:], ":first-child") {
					return
				}
				i += len(":first-child")
				c.first_child = true
				spec += 1 << 8
			case:
				break compound
			}
		}
		if i == start {
			return
		}
		sel.n += 1
	}
	return sel, spec, sel.n > 0
}

@(private)
css_compound_matches :: proc(c: ^Css_Compound, x: ^xml.Document, el: u32, root: u32 = 0) -> bool {
	e := &x.elements[el]
	if e.kind != .Element {
		return false
	}
	if c.tag != "" && c.tag != local_name(e.ident) {
		return false
	}
	id, class, attr_val := "", "", ""
	has_attr := false
	for a in e.attribs {
		switch a.key {
		case "id":
			id = a.val
		case "class":
			class = a.val
		}
		if c.attr_op != 0 && a.key == c.attr {
			attr_val = a.val
			has_attr = true
		}
	}
	if c.id != "" && c.id != id {
		return false
	}
	for k in 0 ..< int(c.n_classes) {
		found := false
		rest := class
		for cl in strings.fields_iterator(&rest) {
			if cl == c.classes[k] {
				found = true
				break
			}
		}
		if !found {
			return false
		}
	}
	switch c.attr_op {
	case 1:
		if !has_attr {return false}
	case 2:
		if !has_attr || attr_val != c.attr_value {return false}
	case 3:
		if !has_attr {return false}
		found := false
		rest := attr_val
		for w in strings.fields_iterator(&rest) {
			if w == c.attr_value {
				found = true
			}
		}
		if !found {return false}
	case 4:
		if !has_attr || !strings.has_prefix(attr_val, c.attr_value) {return false}
	case 5:
		if !has_attr || !strings.has_suffix(attr_val, c.attr_value) {return false}
	case 6:
		if !has_attr || !strings.contains(attr_val, c.attr_value) {return false}
	}
	if c.first_child {
		if el == root {
			return false
		}
		for v in x.elements[e.parent].value {
			if ch, ok := v.(xml.Element_ID); ok && x.elements[ch].kind == .Element {
				if ch != el {
					return false
				}
				break
			}
		}
	}
	return true
}

// Whether the selector matches element `el`, right to left. Each step
// counts against the budget's Css_Steps (descendant combinators backtrack):
// past it, nothing matches.
@(private)
css_matches :: proc(sel: ^Css_Selector, x: ^xml.Document, el: u32, budget: ^vg.Budget, root: u32 = 0) -> bool {
	return css_match_from(sel, x, int(sel.n) - 1, el, budget, root)
}

@(private)
css_match_from :: proc(sel: ^Css_Selector, x: ^xml.Document, k: int, el: u32, budget: ^vg.Budget, root: u32 = 0) -> bool {
	if !vg.budget_take(budget, .Css_Steps) || !css_compound_matches(&sel.parts[k], x, el, root) {
		return false
	}
	if k == 0 {
		return true
	}
	if el == root {
		return false
	}
	parent := x.elements[el].parent
	if sel.combinators[k] == '>' {
		return css_match_from(sel, x, k - 1, parent, budget, root)
	}
	for a := parent;; a = x.elements[a].parent {
		if css_match_from(sel, x, k - 1, a, budget, root) {
			return true
		}
		if a == root || .Css_Steps in budget.hit {
			return false
		}
	}
}

// ---- CSS filter value list -------------------------------------------------------

@(private)
Css_Filter_Kind :: enum u8 {
	Url,
	Blur,
	Brightness,
	Contrast,
	Drop_Shadow,
	Grayscale,
	Hue_Rotate,
	Invert,
	Opacity,
	Saturate,
	Sepia,
}

@(private)
Css_Filter_Item :: struct {
	kind:      Css_Filter_Kind,
	url:       string,
	value:     f32,
	blur:      Length,
	dx, dy:    Length,
	color:     vg.Color,
	has_color: bool,
}

@(private = "file")
is_css_ws :: #force_inline proc "contextless" (c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f'
}

@(private = "file")
parse_css_length_no_percent :: proc(s: string) -> (Length, bool) {
	t := strings.trim_space(s)
	sc := vg.Css_Scanner{s = t}
	l, lok := scan_length(&sc)
	if !lok {
		return {}, false
	}
	if l.unit == .None && sc.pos + 1 < len(t) {
		u := t[sc.pos:sc.pos + 2]
		units := [?]struct {
			name: string,
			unit: Unit,
		}{{"px", .Px}, {"em", .Em}, {"ex", .Ex}, {"in", .In}, {"cm", .Cm}, {"mm", .Mm}, {"pt", .Pt}, {"pc", .Pc}}
		for un in units {
			if strings.equal_fold(u, un.name) {
				l.unit = un.unit
				sc.pos += 2
				break
			}
		}
	}
	if l.unit == .Percent {
		return {}, false
	}
	vg.css_skip_ws(&sc)
	return l, sc.pos == len(t)
}

@(private = "file")
parse_number_or_percent :: proc(s: string) -> (f32, bool) {
	t := strings.trim_space(s)
	if t == "" {
		return 0, false
	}
	sc := vg.Css_Scanner{s = t}
	v, ok := vg.css_scan_number(&sc)
	if !ok {
		return 0, false
	}
	pct := false
	if sc.pos < len(t) && t[sc.pos] == '%' {
		pct = true
		sc.pos += 1
	}
	vg.css_skip_ws(&sc)
	if sc.pos != len(t) || v < 0 {
		return 0, false
	}
	return v / 100 if pct else v, true
}

@(private = "file")
parse_css_angle :: proc(s: string) -> (f32, bool) {
	t := strings.trim_space(s)
	if t == "" {
		return 0, false
	}
	sc := vg.Css_Scanner{s = t}
	v, ok := vg.css_scan_number(&sc)
	if !ok {
		return 0, false
	}
	rest := strings.trim_space(t[sc.pos:])
	switch {
	case rest == "":
		return 0, v == 0
	case strings.equal_fold(rest, "deg"):
		return v, true
	case strings.equal_fold(rest, "grad"):
		return v * 0.9, true
	case strings.equal_fold(rest, "rad"):
		return v * 180 / math.PI, true
	case strings.equal_fold(rest, "turn"):
		return v * 360, true
	}
	return 0, false
}

// Parses a CSS Filter Effects 1 `filter` value list into `out`; returns false
// if empty or any item is syntactically invalid (so the caller ignores the
// entire filter list per Filter Effects 1 §5).
@(private)
parse_filter_list :: proc(v: string, out: ^[dynamic]Css_Filter_Item) -> bool {
	clear(out)
	s := v
	i := 0
	for {
		for i < len(s) && is_css_ws(s[i]) {
			i += 1
		}
		if i >= len(s) {
			break
		}
		name_start := i
		for i < len(s) && s[i] != '(' && !is_css_ws(s[i]) && s[i] != ',' {
			i += 1
		}
		if i == name_start || i >= len(s) || s[i] != '(' {
			return false
		}
		name := s[name_start:i]
		i += 1 // skip '('
		arg_start := i
		depth := 1
		quote: u8 = 0
		scan_args: for i < len(s) {
			ch := s[i]
			if quote != 0 {
				if ch == '\\' && i + 1 < len(s) {
					i += 2
					continue
				}
				if ch == quote {
					quote = 0
				}
			} else {
				switch ch {
				case '"', '\'':
					quote = ch
				case '(':
					depth += 1
				case ')':
					depth -= 1
					if depth == 0 {
						break scan_args
					}
				}
			}
			i += 1
		}
		if depth != 0 {
			return false
		}
		inner := s[arg_start:i]
		i += 1 // skip ')'

		item: Css_Filter_Item
		switch {
		case strings.equal_fold(name, "url"):
			u := strings.trim_space(inner)
			if len(u) >= 2 && ((u[0] == '"' && u[len(u) - 1] == '"') || (u[0] == '\'' && u[len(u) - 1] == '\'')) {
				u = strings.trim_space(u[1:len(u) - 1])
			} else {
				for k in 0 ..< len(u) {
					if is_css_ws(u[k]) || u[k] == '"' || u[k] == '\'' || u[k] == '(' {
						return false
					}
				}
			}
			if u == "" {
				return false
			}
			item = {kind = .Url, url = u}
		case strings.equal_fold(name, "blur"):
			t := strings.trim_space(inner)
			if t == "" {
				item = {kind = .Blur, blur = {0, .Px}}
			} else {
				l, lok := parse_css_length_no_percent(t)
				if !lok || l.v < 0 {
					return false
				}
				item = {kind = .Blur, blur = l}
			}
		case strings.equal_fold(name, "brightness"),
			strings.equal_fold(name, "contrast"),
			strings.equal_fold(name, "grayscale"),
			strings.equal_fold(name, "invert"),
			strings.equal_fold(name, "opacity"),
			strings.equal_fold(name, "saturate"),
			strings.equal_fold(name, "sepia"):
			t := strings.trim_space(inner)
			amt := f32(1)
			if t != "" {
				var_ok: bool
				amt, var_ok = parse_number_or_percent(t)
				if !var_ok {
					return false
				}
			}
			switch {
			case strings.equal_fold(name, "brightness"):
				item.kind = .Brightness
			case strings.equal_fold(name, "contrast"):
				item.kind = .Contrast
			case strings.equal_fold(name, "grayscale"):
				item.kind = .Grayscale
			case strings.equal_fold(name, "invert"):
				item.kind = .Invert
			case strings.equal_fold(name, "opacity"):
				item.kind = .Opacity
			case strings.equal_fold(name, "saturate"):
				item.kind = .Saturate
			case strings.equal_fold(name, "sepia"):
				item.kind = .Sepia
			}
			item.value = amt
		case strings.equal_fold(name, "hue-rotate"):
			t := strings.trim_space(inner)
			deg := f32(0)
			if t != "" {
				dok: bool
				deg, dok = parse_css_angle(t)
				if !dok {
					return false
				}
			}
			item = {kind = .Hue_Rotate, value = deg}
		case strings.equal_fold(name, "drop-shadow"):
			toks: [4]string
			ntoks := 0
			ti := 0
			pdepth := 0
			for ti < len(inner) {
				for ti < len(inner) && is_css_ws(inner[ti]) {
					ti += 1
				}
				if ti >= len(inner) {
					break
				}
				tstart := ti
				for ti < len(inner) {
					ch := inner[ti]
					if pdepth == 0 {
						if is_css_ws(ch) {
							break
						}
						if ch == ',' {
							return false
						}
					}
					if ch == '(' {
						pdepth += 1
					} else if ch == ')' {
						pdepth -= 1
						if pdepth < 0 {
							return false
						}
					}
					ti += 1
				}
				if ntoks >= len(toks) {
					return false
				}
				toks[ntoks] = inner[tstart:ti]
				ntoks += 1
			}
			if pdepth != 0 || ntoks < 2 {
				return false
			}
			try_color :: proc(tok: string) -> (col: vg.Color, has_col: bool, is_col: bool) {
				if strings.equal_fold(tok, "currentColor") {
					return {}, false, true
				}
				if c, ok := vg.css_color_parse(tok); ok {
					return c, true, true
				}
				return {}, false, false
			}
			lens := toks[:ntoks]
			if col, has_col, is_col := try_color(toks[0]); is_col {
				item.color, item.has_color = col, has_col
				lens = toks[1:ntoks]
			} else if ntoks >= 3 {
				if col_end, has_col_end, is_col_end := try_color(toks[ntoks - 1]); is_col_end {
					item.color, item.has_color = col_end, has_col_end
					lens = toks[:ntoks - 1]
				}
			}
			if len(lens) != 2 && len(lens) != 3 {
				return false
			}
			dx, dx_ok := parse_css_length_no_percent(lens[0])
			dy, dy_ok := parse_css_length_no_percent(lens[1])
			if !dx_ok || !dy_ok {
				return false
			}
			blur := Length{0, .Px}
			if len(lens) == 3 {
				bok: bool
				blur, bok = parse_css_length_no_percent(lens[2])
				if !bok || blur.v < 0 {
					return false
				}
			}
			item.kind = .Drop_Shadow
			item.dx, item.dy, item.blur = dx, dy, blur
		case:
			return false
		}
		append(out, item)
	}
	return len(out) > 0
}
