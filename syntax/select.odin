// Syntax ranges for selecting code: the nodes around a place (the S picker) and the text
// objects around a selection (vif / vaf, vic / vac, via / vaa). One parse, kept by the
// caller; the code below only walks its tree, so it is cheap enough for the UI thread.
//
// The S picker and arguments need only the grammar. Functions and classes come from the
// language's optional `textobjects` query (syntax/languages.manifest,
// syntax/queries/<lang>-textobjects.scm), with the capture names of
// nvim-treesitter-textobjects: @function.outer is a function or a method with its
// signature, closures and lambdas too, @class.outer a class, struct, enum, interface,
// trait, or impl with its header, and @function.inner / @class.inner their body (one
// node, or several taken from the first to the last). The rest is here, for every
// language: the walk out from the selection, one query run per node on the way with its
// start depth held at that node (never the whole tree), the body's inside (the text
// between its braces or parentheses, or after `=` in Kotlin `fun f() = x`, without the
// blanks at its ends; a body without them is the whole node), and a wrapper with the
// same body (decorators, `export`) standing for both.
//
// Arguments are found as Zed finds them, the same way in every grammar: the items between
// a node's own brackets ( ), [ ], < >, | |, and { } (braces only with a comma: else they
// hold statements), split at its commas.
package syntax

import "core:strings"

Syntax_Range :: struct {
	start, end: int, // bytes [start, end), without blanks at either end
	kind:       string, // the node type (static, from the grammar)
}

// What i / a select after v.
Text_Object :: enum u8 {
	Function, // f
	Class, // c
	Argument, // a
	Word, // w: navcore finds it (the reader's word classes), never object_range
	Double_Quote, // "
	Single_Quote, // '
	Backtick, // `
	Paren, // ( ) b
	Square, // [ ]
	Brace, // { } B
}

TEXT_OBJECT_CAPTURES := [Text_Object]string {
	.Function     = "function",
	.Class        = "class",
	.Argument     = "",
	.Word         = "",
	.Double_Quote = "",
	.Single_Quote = "",
	.Backtick     = "",
	.Paren        = "",
	.Square       = "",
	.Brace        = "",
}

// Whether `lang` has a grammar to parse (the S picker and arguments work there).
select_supported :: proc(lang: Language) -> bool {
	return lang != .None && lang != .Markdown_Inline && LANGS[lang].language != nil
}

// Whether `obj` works in `lang`: arguments with any grammar, functions and classes when
// its textobjects query captures them.
object_supported :: proc(lang: Language, obj: Text_Object) -> bool {
	if obj >= .Word {
		return true // words, quotes, and brackets: with the syntax, else by the text
	}
	if !select_supported(lang) {
		return false
	}
	if obj == .Argument {
		return true
	}
	buf: [32]u8
	return strings.contains(LANGS[lang].textobjects, concat(buf[:], "@", TEXT_OBJECT_CAPTURES[obj], ".outer"))
}

@(private = "file")
concat :: proc(buf: []u8, parts: ..string) -> string {
	n := 0
	for p in parts {
		n += copy(buf[n:], p)
	}
	return string(buf[:n])
}

// Parses `text` with a parser of its own (any thread). nil for unsupported languages,
// inputs over MAX_BYTES, and setup failures. Free with ts_tree_delete.
select_parse :: proc(text: []u8, lang: Language) -> ^TS_Tree {
	if !select_supported(lang) || len(text) > MAX_BYTES {
		return nil
	}
	language := LANGS[lang].language()
	abi := ts_language_abi_version(language)
	if abi < TS_MIN_COMPATIBLE_LANGUAGE_VERSION || abi > TS_LANGUAGE_VERSION {
		return nil
	}
	parser := ts_parser_new()
	defer ts_parser_delete(parser)
	if !ts_parser_set_language(parser, language) {
		return nil
	}
	return ts_parser_parse_string(parser, nil, raw_data(text), u32(len(text)))
}

// The named nodes around the bytes [lo, hi), innermost first: each range once (after
// the blanks at its ends are left out), without the whole file's node and parse errors.
// Appended to `out`.
enclosing_ranges :: proc(tree: ^TS_Tree, text: []u8, lo, hi: int, out: ^[dynamic]Syntax_Range) {
	if tree == nil || len(text) == 0 {
		return
	}
	a := u32(clamp(lo, 0, len(text)))
	b := u32(clamp(max(hi, lo + 1), 0, len(text)))
	root := ts_tree_root_node(tree)
	first := len(out)
	for n := ts_node_named_descendant_for_byte_range(root, a, b); !ts_node_is_null(n); n = ts_node_parent(n) {
		if ts_node_is_null(ts_node_parent(n)) {
			break // the whole file
		}
		if ts_node_is_error(n) {
			continue
		}
		s, e := trim_blanks(text, int(ts_node_start_byte(n)), int(ts_node_end_byte(n)))
		if s >= e {
			continue
		}
		if k := len(out); k > first && out[k - 1].start == s && out[k - 1].end == e {
			continue
		}
		append(out, Syntax_Range{s, e, string(ts_node_type(n))})
	}
}

Object_Result :: enum u8 {
	Found,
	Empty_Body, // the object's body has nothing in it (`fn f() {}`)
	None, // no such object around the selection
	Unsupported, // the language does not have it (no query, or it does not compile)
}

// The text object `obj` around the bytes [lo, hi): the innermost one that the selection
// does not already hold, so the same keys again select the next one out. `inner`: its
// body's inside (an argument: without its comma); else all of it (an argument: with one
// comma and the blanks after it, or before it for the last item).
object_range :: proc(tree: ^TS_Tree, lang: Language, text: []u8, lo, hi: int, obj: Text_Object, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	if !object_supported(lang, obj) {
		return {}, .Unsupported
	}
	#partial switch obj {
	case .Argument:
		return argument_range(tree, text, lo, hi, inner)
	case .Word:
		return {}, .Unsupported
	case .Double_Quote, .Single_Quote, .Backtick, .Paren, .Square, .Brace:
		return pair_range(tree, text, lo, hi, obj, inner)
	}
	return query_object_range(tree, lang, text, lo, hi, obj, inner)
}

// Functions and classes, from the textobjects query. Nested ones count (closures in a
// method, a class in a class); one wrapped by its decorators or `export` (Python, C++
// templates, JavaScript) is the wrapper. An object whose match has no inner capture is
// skipped by the inner one (an Objective-C @interface, a Go `type X int`).
@(private = "file")
query_object_range :: proc(tree: ^TS_Tree, lang: Language, text: []u8, lo, hi: int, obj: Text_Object, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	q, outer_id, inner_id, ok := textobjects_query(lang, obj)
	if !ok {
		return {}, .Unsupported
	}
	if tree == nil || len(text) == 0 {
		return {}, .None
	}
	a := u32(clamp(lo, 0, len(text)))
	b := u32(clamp(max(hi, lo + 1), 0, len(text)))
	Candidate :: struct {
		outer, body:         Syntax_Range,
		has_inner, has_body: bool, // the match captured a body; it is not empty
	}
	found := make([dynamic]Candidate, context.temp_allocator)
	cursor := ts_query_cursor_new()
	defer ts_query_cursor_delete(cursor)
	ts_query_cursor_set_max_start_depth(cursor, 0) // patterns that start at the node only
	root := ts_tree_root_node(tree)
	for n := ts_node_named_descendant_for_byte_range(root, a, b); !ts_node_is_null(n); n = ts_node_parent(n) {
		ts_query_cursor_exec(cursor, q, n)
		m: TS_Query_Match
		for ts_query_cursor_next_match(cursor, &m) {
			outer_node, has_outer := capture_node(&m, outer_id)
			if !has_outer {
				continue
			}
			start, end := ts_node_start_byte(outer_node), ts_node_end_byte(outer_node)
			if start > a || end < b {
				continue // not around the selection
			}
			os, oe := trim_blanks(text, int(start), int(end)) // a Markdown section ends with blank lines
			c := Candidate{outer = {os, oe, string(ts_node_type(outer_node))}}
			if s, e, has := inner_span(text, &m, inner_id); has {
				c.body = {s, e, c.outer.kind}
				c.has_inner, c.has_body = true, s < e
			}
			k := len(found)
			if k > 0 && found[k - 1].outer.start == c.outer.start && found[k - 1].outer.end == c.outer.end {
				// Two patterns for one object: the one with a body.
				if c.has_inner && !found[k - 1].has_inner || c.has_body && !found[k - 1].has_body {
					found[k - 1] = c
				}
				continue
			}
			// The same body as the object inside it: the wrapper (decorators, export, an
			// Odin procedure's declaration) stands for both.
			if k > 0 && c.has_body && found[k - 1].has_body && found[k - 1].body.start == c.body.start && found[k - 1].body.end == c.body.end {
				found[k - 1] = c
				continue
			}
			append(&found, c)
		}
	}
	for c in found {
		if inner && !c.has_inner {
			continue
		}
		if inner && !c.has_body {
			return {c.outer.start, c.outer.end, c.outer.kind}, .Empty_Body
		}
		t := c.body if inner else c.outer
		if holds(text, lo, hi, t) {
			continue // already selected: the next one out
		}
		return t, .Found
	}
	return {}, .None
}

// The body a match captured: one node's inside (body_inside), or several nodes from the
// first to the last, without blanks at the ends.
@(private = "file")
inner_span :: proc(text: []u8, m: ^TS_Query_Match, id: u32) -> (s, e: int, ok: bool) {
	count := 0
	only: TS_Node
	for i in 0 ..< int(m.capture_count) {
		c := m.captures[i]
		if c.index != id {
			continue
		}
		ns, ne := int(ts_node_start_byte(c.node)), int(ts_node_end_byte(c.node))
		if count == 0 {
			s, e, only = ns, ne, c.node
		} else {
			s, e = min(s, ns), max(e, ne)
		}
		count += 1
	}
	switch count {
	case 0:
		return 0, 0, false
	case 1:
		s, e = body_inside(text, only)
	case:
		s, e = trim_blanks(text, s, e)
	}
	return s, e, true
}

// The compiled textobjects query of `lang` and the capture ids of `obj`'s outer and
// inner captures (inner: max(u32) when the query has none). ok is false without a query,
// or when it does not compile or has no outer capture.
@(private = "file")
textobjects_query :: proc(lang: Language, obj: Text_Object) -> (q: ^TS_Query, outer, inner: u32, ok: bool) {
	if len(LANGS[lang].textobjects) == 0 || !select_supported(lang) {
		return
	}
	q = shared_query(.Textobjects, lang, LANGS[lang].textobjects)
	if q == nil {
		return
	}
	name := TEXT_OBJECT_CAPTURES[obj]
	outer, inner = max(u32), max(u32)
	for id in 0 ..< ts_query_capture_count(q) {
		c := capture_name(q, id)
		if len(c) <= len(name) || c[:len(name)] != name {
			continue
		}
		switch c[len(name):] {
		case ".outer":
			outer = id
		case ".inner":
			inner = id
		}
	}
	return q, outer, inner, outer != max(u32)
}

// ---------------------------------------------------------------- arguments

// via / vaa: the item of the innermost list around [lo, hi). A list is a node with an
// opening bracket child and a later matching closing one; its items are the children
// between them, split at its commas. The selection must be inside the brackets (on a
// bracket: the list around that one). Where the selection starts (blanks skipped) picks
// the item: on a comma, the item before it; after the last item, the last one.
@(private = "file")
argument_range :: proc(tree: ^TS_Tree, text: []u8, lo, hi: int, inner: bool) -> (r: Syntax_Range, res: Object_Result) {
	if tree == nil || len(text) == 0 {
		return {}, .None
	}
	a := u32(clamp(lo, 0, len(text)))
	b := u32(clamp(max(hi, lo + 1), 0, len(text)))
	root := ts_tree_root_node(tree)
	for n := ts_node_named_descendant_for_byte_range(root, a, b); !ts_node_is_null(n); n = ts_node_parent(n) {
		t, found := list_item(n, text, lo, max(hi, lo + 1), inner)
		if !found || holds(text, lo, hi, t) {
			continue // not a list, or its item is already selected: the next one out
		}
		return t, .Found
	}
	return {}, .None
}

// Whether the selection [lo, hi) already holds `t`. A selection of one character is the
// cursor (v alone): it holds nothing, so via on `f(a)` selects the `a`.
@(private)
holds :: proc(text: []u8, lo, hi: int, t: Syntax_Range) -> bool {
	one := lo < len(text) && hi <= lo + utf8_len(text[lo])
	return !one && t.start >= lo && t.end <= hi
}

@(private = "file")
utf8_len :: proc(b: u8) -> int {
	switch {
	case b >= 0xF0:
		return 4
	case b >= 0xE0:
		return 3
	case b >= 0xC0:
		return 2
	}
	return 1
}

@(private = "file")
Item :: struct {
	start, end:  int, // the item's first to last child
	comma_after: int, // the end of the comma after it, or -1
}

@(private = "file")
list_item :: proc(n: TS_Node, text: []u8, lo, hi: int, inner: bool) -> (r: Syntax_Range, ok: bool) {
	count := ts_node_child_count(n)
	if count < 2 {
		return
	}
	// The node's own brackets.
	open, close := -1, -1
	closer := ""
	for i in 0 ..< count {
		c := ts_node_child(n, i)
		if ts_node_is_named(c) {
			continue
		}
		switch string(ts_node_type(c)) {
		case "(":
			closer = ")"
		case "[":
			closer = "]"
		case "{":
			closer = "}"
		case "<", "|":
			if i > 0 {
				continue // an operator: a < b, a | b
			}
			closer = ">" if string(ts_node_type(c)) == "<" else "|"
		case:
			continue
		}
		open = int(i)
		break
	}
	if open < 0 {
		return
	}
	for i := int(count) - 1; i > open; i -= 1 {
		c := ts_node_child(n, u32(i))
		if !ts_node_is_named(c) && string(ts_node_type(c)) == closer {
			close = i
			break
		}
	}
	if close < 0 {
		return
	}
	open_end := int(ts_node_end_byte(ts_node_child(n, u32(open))))
	close_start := int(ts_node_start_byte(ts_node_child(n, u32(close))))
	if lo < open_end || hi > close_start {
		return // on a bracket or outside: the list around this one
	}
	// The items, split at the commas.
	items := make([dynamic]Item, context.temp_allocator)
	cur := Item{start = -1, comma_after = -1}
	commas, named := 0, 0
	for i in open + 1 ..< close {
		c := ts_node_child(n, u32(i))
		cs, ce := int(ts_node_start_byte(c)), int(ts_node_end_byte(c))
		if !ts_node_is_named(c) && string(ts_node_type(c)) == "," {
			commas += 1
			if cur.start >= 0 {
				cur.comma_after = ce
				append(&items, cur)
			}
			cur = Item{start = -1, comma_after = -1}
			continue
		}
		named += int(ts_node_is_named(c))
		if cur.start < 0 {
			cur.start = cs
		}
		cur.end = ce
	}
	if cur.start >= 0 {
		append(&items, cur)
	}
	if len(items) == 0 || (commas == 0 && (closer == "}" || named > 1)) {
		return // braces without commas hold statements; items without commas are not a list
	}
	// The item where the selection starts.
	p := lo
	point := hi - lo <= 1 // the cursor's character, not a selection
	for p < close_start && (point || p < hi - 1) && is_blank(text[p]) {
		p += 1
	}
	k := len(items) - 1
	for it, i in items {
		if p < it.end || (it.comma_after >= 0 && p < it.comma_after) {
			k = i
			break
		}
		if i + 1 < len(items) && p < items[i + 1].start {
			k = i + 1 // between a comma and the next item
			break
		}
	}
	it := items[k]
	r = {it.start, it.end, string(ts_node_type(n))}
	if inner {
		return r, true
	}
	switch {
	case it.comma_after >= 0 && k + 1 < len(items):
		r.end = items[k + 1].start // the comma and the blanks up to the next item
	case it.comma_after >= 0:
		r.end = it.comma_after // a trailing comma
	case k > 0:
		r.start = items[k - 1].end // the last item: the comma before it
	}
	return r, true
}

// ---------------------------------------------------------------- bodies

// The inside of a body node: between its `{` (or a first `(`) and its last `}` (`)`), or
// after a leading `=`; else the node. Without blanks at either end; empty when there is
// nothing.
@(private = "file")
body_inside :: proc(text: []u8, body: TS_Node) -> (int, int) {
	s, e := int(ts_node_start_byte(body)), int(ts_node_end_byte(body))
	count := ts_node_child_count(body)
	open := -1
	closer := "}"
	for i in 0 ..< count {
		c := ts_node_child(body, i)
		if ts_node_is_named(c) {
			continue
		}
		t := string(ts_node_type(c))
		if t == "{" || (t == "(" && i == 0) {
			open = int(i)
			closer = "}" if t == "{" else ")"
			s = int(ts_node_end_byte(c))
			break
		}
		if t == "=" && i == 0 {
			s = int(ts_node_end_byte(c))
			break
		}
	}
	if open >= 0 {
		for i := int(count) - 1; i > open; i -= 1 {
			c := ts_node_child(body, u32(i))
			if !ts_node_is_named(c) && string(ts_node_type(c)) == closer {
				e = int(ts_node_start_byte(c))
				break
			}
		}
	}
	return trim_blanks(text, s, e)
}

@(private)
is_blank :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r'
}

@(private)
trim_blanks :: proc(text: []u8, start, end: int) -> (int, int) {
	s, e := start, min(end, len(text))
	for s < e && is_blank(text[s]) {
		s += 1
	}
	for e > s && is_blank(text[e - 1]) {
		e -= 1
	}
	return s, e
}
