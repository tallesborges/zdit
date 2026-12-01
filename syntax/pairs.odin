// Quotes and brackets for vi" / va", vi' / va', vi` / va`, vi( / va(, vi[ / va[, and
// vi{ / va{ (syntax/select.odin's object_range), as Vim has them, with the syntax when
// there is a parse:
//   - brackets: the innermost pair that is the node's own `(` and `)` children (so a
//     bracket in a string or a comment never pairs with code), with the cursor on a
//     bracket meaning that pair. Inside a string, a comment, or prose (a Markdown
//     paragraph), the pairs in its text come first. The same keys again: the next
//     pair out. No parse (a file type without a grammar): the text, nested.
//   - quotes: the string node around the cursor whose delimiters are that quote (a
//     prefix such as r or f before them, and triple quotes, are left out), else the
//     first such string after the cursor on its line. In a comment or prose, and with
//     no parse: the line's quotes, in pairs from the line's start, backslash escapes
//     skipped.
// Inner: between the delimiters (a pair whose `{` ends its line and whose `}` starts its
// own: the whole lines between). Around: with them; a quote's also takes the blanks
// after it on its line (none: those before it), as Vim's a" does. <> are not pairs:
// in code they are as often a comparison as a bracket.
package syntax

// The delimiters of a quote or bracket object.
@(private = "file")
pair_chars :: proc(obj: Text_Object) -> (open, close: u8, quote: bool) {
	#partial switch obj {
	case .Double_Quote:
		return '"', '"', true
	case .Single_Quote:
		return '\'', '\'', true
	case .Backtick:
		return '`', '`', true
	case .Paren:
		return '(', ')', false
	case .Square:
		return '[', ']', false
	case .Brace:
		return '{', '}', false
	}
	return 0, 0, false
}

@(private)
pair_range :: proc(tree: ^TS_Tree, text: []u8, sel_lo, sel_hi: int, obj: Text_Object, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	if len(text) == 0 {
		return {}, .None
	}
	lo := clamp(sel_lo, 0, len(text) - 1)
	hi := clamp(max(sel_hi, lo + 1), lo + 1, len(text))
	open, close, quote := pair_chars(obj)
	if quote {
		return quote_range(tree, text, lo, hi, open, inner)
	}
	return bracket_range(tree, text, lo, hi, open, close, inner)
}

// ---------------------------------------------------------------- brackets

@(private = "file")
bracket_range :: proc(tree: ^TS_Tree, text: []u8, lo, hi: int, open, close: u8, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	if tree == nil {
		return text_bracket(text, 0, len(text), lo, hi, open, close, inner, "text")
	}
	root := ts_tree_root_node(tree)
	start := ts_node_named_descendant_for_byte_range(root, u32(lo), u32(hi))
	if region := text_region(root, lo, hi); !ts_node_is_null(region) {
		rs, re := int(ts_node_start_byte(region)), int(ts_node_end_byte(region))
		r, res = text_bracket(text, rs, re, lo, hi, open, close, inner, string(ts_node_type(region)))
		if res != .None {
			return
		}
		start = ts_node_parent(region)
	}
	for n := start; !ts_node_is_null(n); n = ts_node_parent(n) {
		os, oe, cs, ce, ok := own_brackets(n, open, close)
		if !ok || lo < os || hi > ce {
			continue
		}
		kind := string(ts_node_type(n))
		if inner && oe == cs {
			return {os, ce, kind}, .Empty_Body
		}
		t := bracket_span(text, os, oe, cs, ce, inner, kind)
		if t.start >= t.end {
			return {os, ce, kind}, .Empty_Body // `{` and `}` on lines of their own, none between
		}
		if holds(text, lo, hi, t) {
			continue // already selected: the next pair out
		}
		return t, .Found
	}
	return {}, .None
}

// The node's own bracket children: its first `open` and its last `close` after it.
@(private = "file")
own_brackets :: proc(n: TS_Node, open, close: u8) -> (os, oe, cs, ce: int, ok: bool) {
	count := ts_node_child_count(n)
	o := -1
	for i in 0 ..< count {
		c := ts_node_child(n, i)
		if ts_node_is_named(c) {
			continue
		}
		t := string(ts_node_type(c))
		if o < 0 && len(t) == 1 && t[0] == open {
			o = int(i)
			os, oe = int(ts_node_start_byte(c)), int(ts_node_end_byte(c))
		} else if o >= 0 && len(t) == 1 && t[0] == close {
			cs, ce, ok = int(ts_node_start_byte(c)), int(ts_node_end_byte(c)), true
		}
	}
	return
}

// The pair [os, oe) ... [cs, ce) as selected: inside or with the brackets. Inside a pair
// whose open bracket ends its line and whose close bracket starts its own (a block):
// the whole lines between them.
@(private = "file")
bracket_span :: proc(text: []u8, os, oe, cs, ce: int, inner: bool, kind: string) -> Syntax_Range {
	if !inner {
		return {os, ce, kind}
	}
	s, e := oe, cs
	after := oe
	for after < cs && (text[after] == ' ' || text[after] == '\t' || text[after] == '\r') {
		after += 1
	}
	before := cs
	for before > oe && (text[before - 1] == ' ' || text[before - 1] == '\t') {
		before -= 1
	}
	if after < cs && text[after] == '\n' && before > after && text[before - 1] == '\n' {
		s, e = after + 1, before
	}
	return {s, e, kind}
}

// Brackets by the text in [rs, re): the innermost pair around [lo, hi), nested, with a
// one-character selection on a bracket meaning that pair; the same keys again: the next
// pair out.
@(private = "file")
text_bracket :: proc(text: []u8, rs, re, lo, hi: int, open, close: u8, inner: bool, kind: string) -> (r: Syntax_Range, res: Object_Result) {
	a, b := lo, hi
	for {
		o, c, ok := text_pair(text, rs, re, a, b, open, close)
		if !ok {
			return {}, .None
		}
		if inner && c == o + 1 {
			return {o, c + 1, kind}, .Empty_Body
		}
		t := bracket_span(text, o, o + 1, c, c + 1, inner, kind)
		if t.start >= t.end {
			return {o, c + 1, kind}, .Empty_Body
		}
		if !holds(text, lo, hi, t) {
			return t, .Found
		}
		a, b = o, c + 1 // already selected: the pair around it
	}
}

// The open and close bracket of the innermost pair in [rs, re) around [lo, hi).
@(private = "file")
text_pair :: proc(text: []u8, rs, re, lo, hi: int, open, close: u8) -> (o, c: int, ok: bool) {
	match :: proc(text: []u8, o, re: int, open, close: u8) -> int {
		depth := 0
		for q := o + 1; q < re; q += 1 {
			switch text[q] {
			case open:
				depth += 1
			case close:
				if depth == 0 {
					return q
				}
				depth -= 1
			}
		}
		return -1
	}
	point := hi - lo == 1
	if point && text[lo] == close {
		// On a close bracket: its open one.
		depth := 0
		for q := lo - 1; q >= rs; q -= 1 {
			switch text[q] {
			case close:
				depth += 1
			case open:
				if depth == 0 {
					return q, lo, true
				}
				depth -= 1
			}
		}
		return -1, -1, false
	}
	from := lo if point && text[lo] == open else lo - 1
	depth := 0
	for q := from; q >= rs; q -= 1 {
		switch text[q] {
		case close:
			if q != from {
				depth += 1
			}
		case open:
			if depth > 0 {
				depth -= 1
				continue
			}
			if m := match(text, q, re, open, close); m >= 0 && m + 1 >= hi {
				return q, m, true
			}
		}
	}
	return -1, -1, false
}

// ---------------------------------------------------------------- quotes

@(private = "file")
quote_range :: proc(tree: ^TS_Tree, text: []u8, lo, hi: int, q: u8, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	ls, le := lo, lo
	for ls > 0 && text[ls - 1] != '\n' {
		ls -= 1
	}
	for le < len(text) && text[le] != '\n' {
		le += 1
	}
	if tree == nil {
		return line_quotes(text, ls, le, lo, q, inner)
	}
	root := ts_tree_root_node(tree)
	// The string around the cursor.
	for n := ts_node_descendant_for_byte_range(root, u32(lo), u32(lo + 1)); !ts_node_is_null(n) && !ts_node_is_null(ts_node_parent(n)); n = ts_node_parent(n) {
		if s, e, ok := string_delims(text, n, q); ok {
			return quote_span(text, s, e, inner, string(ts_node_type(n)))
		}
	}
	// In a comment, prose, or a string with other quotes: the line's quotes there.
	if region := text_region(root, lo, lo + 1); !ts_node_is_null(region) {
		rs, re := max(ls, int(ts_node_start_byte(region))), min(le, int(ts_node_end_byte(region)))
		return line_quotes(text, rs, re, lo, q, inner)
	}
	// The first string after the cursor on its line.
	for p := lo; p < le; p += 1 {
		if text[p] != q {
			continue
		}
		for n := ts_node_descendant_for_byte_range(root, u32(p), u32(p + 1)); !ts_node_is_null(n) && !ts_node_is_null(ts_node_parent(n)); n = ts_node_parent(n) {
			if s, e, ok := string_delims(text, n, q); ok && s == p {
				return quote_span(text, s, e, inner, string(ts_node_type(n)))
			}
			if int(ts_node_start_byte(n)) < p - 3 {
				break // the strings that start here are near the quote
			}
		}
	}
	return {}, .None
}

// A string node delimited by `q`: [s, e) from its first quote to past its last one
// (a prefix such as r, b, f, or @ left out).
@(private = "file")
string_delims :: proc(text: []u8, n: TS_Node, q: u8) -> (s, e: int, ok: bool) {
	if !is_string_type(string(ts_node_type(n))) {
		return
	}
	s, e = int(ts_node_start_byte(n)), int(ts_node_end_byte(n))
	for s < e && s - int(ts_node_start_byte(n)) < 3 && text[s] != q && (text[s] >= 'a' && text[s] <= 'z' || text[s] >= 'A' && text[s] <= 'Z' || text[s] == '@' || text[s] == '$') {
		s += 1
	}
	return s, e, e - s >= 2 && text[s] == q && text[e - 1] == q
}

// The string [s, e) as selected: inside its quotes (three when it starts and ends with
// three), or with them and the blanks after it on its line (none: those before it).
@(private = "file")
quote_span :: proc(text: []u8, s, e: int, inner: bool, kind: string) -> (Syntax_Range, Object_Result) {
	q := text[s]
	k := 1
	if e - s >= 6 && text[s + 1] == q && text[s + 2] == q && text[e - 2] == q && text[e - 3] == q {
		k = 3
	}
	if inner {
		if e - s == 2 * k {
			return {s, e, kind}, .Empty_Body
		}
		return {s + k, e - k, kind}, .Found
	}
	a, b := s, e
	for b < len(text) && (text[b] == ' ' || text[b] == '\t') {
		b += 1
	}
	if b == e {
		for a > 0 && (text[a - 1] == ' ' || text[a - 1] == '\t') {
			a -= 1
		}
		if a > 0 && text[a - 1] == '\n' || a == 0 {
			a = s // not the line's indentation
		}
	}
	return {a, b, kind}, .Found
}

// Vim's quotes on a line [ls, le): its unescaped quotes in pairs from the start; the
// pair around `pos` (on a quote: the pair it is part of), else the first after it.
@(private = "file")
line_quotes :: proc(text: []u8, ls, le, pos: int, q: u8, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	first := -1
	for p := ls; p < le; p += 1 {
		if text[p] != q {
			continue
		}
		bs := 0
		for b := p - 1; b >= ls && text[b] == '\\'; b -= 1 {
			bs += 1
		}
		if bs % 2 == 1 {
			continue // escaped
		}
		if first < 0 {
			first = p
			continue
		}
		if pos <= p {
			return quote_span(text, first, p + 1, inner, "text") // around pos, or the first after it
		}
		first = -1
	}
	return {}, .None
}

// ---------------------------------------------------------------- strings, comments, prose

// Whether a node type is a string: a word of it (split at _) is string, char, character,
// rune, or template (string_literal, raw_string_literal, char_literal, template_string).
@(private)
is_string_type :: proc(t: string) -> bool {
	return has_word(t, {"string", "char", "character", "rune", "template"})
}

// The innermost string, comment, or prose node around [lo, hi): its brackets and quotes
// are text, not code. A null node when there is none.
@(private)
text_region :: proc(root: TS_Node, lo, hi: int) -> TS_Node {
	for n := ts_node_descendant_for_byte_range(root, u32(lo), u32(hi)); !ts_node_is_null(n) && !ts_node_is_null(ts_node_parent(n)); n = ts_node_parent(n) {
		t := string(ts_node_type(n))
		if is_string_type(t) || has_word(t, {"comment", "inline", "text", "content", "heredoc", "paragraph"}) {
			return n
		}
	}
	return {}
}

@(private = "file")
has_word :: proc(t: string, words: []string) -> bool {
	start := 0
	for i in 0 ..= len(t) {
		if i < len(t) && t[i] != '_' {
			continue
		}
		part := t[start:i]
		for w in words {
			if part == w {
				return true
			}
		}
		start = i + 1
	}
	return false
}
