// Syntax ranges for selecting code: the nodes around a place (the S picker) and the
// function around a selection (vif, vaf). One parse, kept by the caller; the code below
// only walks its tree, so it is cheap enough for the UI thread.
//
// The S picker needs only the grammar. Functions come from the language's optional
// `textobjects` query (syntax/languages.manifest, syntax/queries/<lang>-textobjects.scm),
// with the capture names of nvim-treesitter-textobjects: @function.outer is a function
// or a method with its signature, closures and lambdas too, and @function.inner its
// body. The rest is here, for every language: the walk out from the selection, one
// query run per node on the way with its start depth held at that node (never the
// whole tree), the body's inside (the text between its braces, or after `=` in Kotlin
// `fun f() = x`, without the blanks at its ends; a body without braces is the whole
// node), and a wrapper with the same body (decorators, `export`) standing for both.
// Other captures are left for other text objects.
package syntax

Syntax_Range :: struct {
	start, end: int, // bytes [start, end), without blanks at either end
	kind:       string, // the node type (static, from the grammar)
}

// Whether `lang` has a grammar to parse (the S picker works there).
select_supported :: proc(lang: Language) -> bool {
	return lang != .None && lang != .Markdown_Inline && LANGS[lang].language != nil
}

// Whether vif and vaf know the functions of `lang` (it has a textobjects query).
functions_supported :: proc(lang: Language) -> bool {
	return select_supported(lang) && len(LANGS[lang].textobjects) > 0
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

Function_Result :: enum u8 {
	Found,
	Empty_Body, // the function's body has nothing in it (`fn f() {}`)
	None, // no function around the selection
	Unsupported, // no textobjects query for this language, or it does not compile
}

// vif (`inner`) and vaf: the body's inside, or the whole function, of the innermost
// function around the bytes [lo, hi) that the selection does not already hold, so the
// same keys again select the next function out. Nested functions (closures in a method)
// count as functions; a function wrapped by its decorators or `export` (Python, C++
// templates, JavaScript) is the wrapper.
function_range :: proc(tree: ^TS_Tree, lang: Language, text: []u8, lo, hi: int, inner: bool) -> (r: Syntax_Range, res: Function_Result) {
	q, outer_id, inner_id, ok := textobjects_query(lang)
	if !ok {
		return {}, .Unsupported
	}
	if tree == nil || len(text) == 0 {
		return {}, .None
	}
	a := u32(clamp(lo, 0, len(text)))
	b := u32(clamp(max(hi, lo + 1), 0, len(text)))
	Candidate :: struct {
		outer, body: Syntax_Range,
		has_body:    bool,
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
			c := Candidate{outer = {int(start), int(end), string(ts_node_type(outer_node))}}
			if body, has := capture_node(&m, inner_id); has {
				s, e := body_inside(text, body)
				c.body = {s, e, c.outer.kind}
				c.has_body = s < e
			}
			k := len(found)
			if k > 0 && found[k - 1].outer.start == c.outer.start && found[k - 1].outer.end == c.outer.end {
				// Two patterns for one function: the one with a body.
				if c.has_body && !found[k - 1].has_body {
					found[k - 1] = c
				}
				continue
			}
			// The same body as the function inside it: the wrapper (decorators, export, an
			// Odin procedure's declaration) stands for both.
			if k > 0 && c.has_body && found[k - 1].has_body && found[k - 1].body.start == c.body.start && found[k - 1].body.end == c.body.end {
				found[k - 1] = c
				continue
			}
			append(&found, c)
		}
	}
	for c in found {
		t := c.body if inner else c.outer
		if inner && !c.has_body {
			return {c.outer.start, c.outer.end, c.outer.kind}, .Empty_Body
		}
		if t.start >= lo && t.end <= hi {
			continue // already selected: the next one out
		}
		return t, .Found
	}
	return {}, .None
}

// The compiled textobjects query of `lang` and its @function.outer and @function.inner
// capture ids (inner: max(u32) when the query has none). ok is false without a query,
// or when it does not compile or has no @function.outer.
@(private = "file")
textobjects_query :: proc(lang: Language) -> (q: ^TS_Query, outer, inner: u32, ok: bool) {
	if !functions_supported(lang) {
		return
	}
	q = shared_query(.Textobjects, lang, LANGS[lang].textobjects)
	if q == nil {
		return
	}
	outer, inner = max(u32), max(u32)
	for id in 0 ..< ts_query_capture_count(q) {
		switch capture_name(q, id) {
		case "function.outer":
			outer = id
		case "function.inner":
			inner = id
		}
	}
	return q, outer, inner, outer != max(u32)
}

// The inside of a body node: between its `{` and its last `}`, or after a leading `=`;
// else the node. Without blanks at either end; empty when there is nothing.
@(private = "file")
body_inside :: proc(text: []u8, body: TS_Node) -> (int, int) {
	s, e := int(ts_node_start_byte(body)), int(ts_node_end_byte(body))
	count := ts_node_child_count(body)
	open := -1
	for i in 0 ..< count {
		c := ts_node_child(body, i)
		if ts_node_is_named(c) {
			continue
		}
		t := string(ts_node_type(c))
		if t == "{" {
			open = int(i)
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
			if !ts_node_is_named(c) && string(ts_node_type(c)) == "}" {
				e = int(ts_node_start_byte(c))
				break
			}
		}
	}
	return trim_blanks(text, s, e)
}

@(private = "file")
trim_blanks :: proc(text: []u8, start, end: int) -> (int, int) {
	s, e := start, min(end, len(text))
	is_blank :: proc(c: u8) -> bool {
		return c == ' ' || c == '\t' || c == '\n' || c == '\r'
	}
	for s < e && is_blank(text[s]) {
		s += 1
	}
	for e > s && is_blank(text[e - 1]) {
		e -= 1
	}
	return s, e
}
