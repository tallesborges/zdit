// Declarations in one file, for the symbol list (gs): a Tree-sitter query per
// language captures each declaration node (@definition.<kind>) and its name (@name).
// Go methods also capture their receiver type (@scope). Functions and methods capture
// the parts of their declared signature (@signature; see signature.odin). No text
// search, no index.
package syntax

import "core:slice"
import "core:strings"
import "core:time"

Symbol_Kind :: enum u8 {
	Function,
	Method,
	Struct,
	Enum,
	Union,
	Interface,
	Trait,
	Type,
	Impl,
	Module,
	Macro,
	Constant,
	Variable,
	Heading,
	Class,
}

Symbol :: struct {
	name_start, name_end:   u32, // the name, in the text
	start, end:             u32, // the whole declaration
	scope_start, scope_end: u32, // Rust impl: the trait; Go method: the receiver type
	sig_start, sig_end:     u32, // functions and methods: type parameters to result, or 0, 0
	kind:                   Symbol_Kind,
	level:                  u8, // Markdown heading level, 1-6
	parent:                 i32, // index of the enclosing symbol, or -1
}

// The symbol queries are optional per language: `symbols` in syntax/languages.manifest
// points to a file in syntax/queries/, written for the pinned grammar version.

@(private)
Capture_Role :: enum u8 {
	None,
	Name,
	Scope,
	Signature,
	Definition,
}

@(private)
Symbol_Lang :: struct {
	loaded: bool,
	parser: ^TS_Parser,
	query:  ^TS_Query,
	roles:  []Capture_Role, // by capture id
	kinds:  []Symbol_Kind, // by capture id, for Definition captures
	levels: []u8, // by capture id, for Markdown headings
	setext: []bool, // by capture id: an underlined heading (no closing #s)
	preds:  [][]Nav_Pred, // by pattern: #match? and #not-match? (navigation.odin)
}

// Parsers and compiled symbol queries. Not thread safe: use one per thread.
Symbol_Context :: struct {
	langs:     [Language]Symbol_Lang,
	nav:       [Language]Nav_Lang, // gd / gr queries (navigation.odin)
	cursor:    ^TS_Query_Cursor,
	// When set, `symbols` stops the query after this long and sets timed_out (the
	// project index, so one pathological file cannot hold a worker for minutes).
	budget:    time.Duration,
	timed_out: bool,
	deadline:  time.Tick,
}

symbol_context_destroy :: proc(ctx: ^Symbol_Context) {
	for &sl in ctx.langs {
		if sl.parser != nil {
			ts_parser_delete(sl.parser)
		}
		delete(sl.roles)
		delete(sl.kinds)
		delete(sl.levels)
		delete(sl.setext)
		match_preds_destroy(sl.preds)
	}
	for &nl in ctx.nav {
		delete(nl.roles)
		delete(nl.ns)
		match_preds_destroy(nl.preds)
	}
	if ctx.cursor != nil {
		ts_query_cursor_delete(ctx.cursor)
	}
	ctx^ = {}
}

// Whether the symbol list supports `lang`.
symbols_supported :: proc(lang: Language) -> bool {
	return len(LANGS[lang].symbols) > 0
}

@(private)
symbol_lang :: proc(ctx: ^Symbol_Context, lang: Language) -> ^Symbol_Lang {
	sl := &ctx.langs[lang]
	if sl.loaded {
		return sl if sl.query != nil else nil
	}
	sl.loaded = true
	src := LANGS[lang].symbols
	if len(src) == 0 || LANGS[lang].language == nil {
		return nil
	}
	language := LANGS[lang].language()
	abi := ts_language_abi_version(language)
	if abi < TS_MIN_COMPATIBLE_LANGUAGE_VERSION || abi > TS_LANGUAGE_VERSION {
		return nil
	}
	parser := ts_parser_new()
	if !ts_parser_set_language(parser, language) {
		ts_parser_delete(parser)
		return nil
	}
	query := shared_query(.Symbols, lang, src)
	if query == nil {
		ts_parser_delete(parser)
		return nil
	}
	sl.parser = parser
	sl.query = query
	if ctx.cursor == nil {
		ctx.cursor = ts_query_cursor_new()
	}
	n := ts_query_capture_count(query)
	sl.roles = make([]Capture_Role, n)
	sl.kinds = make([]Symbol_Kind, n)
	sl.levels = make([]u8, n)
	sl.setext = make([]bool, n)
	sl.preds = match_preds(query)
	for id in 0 ..< n {
		name := capture_name(query, id)
		switch {
		case name == "name":
			sl.roles[id] = .Name
		case name == "scope":
			sl.roles[id] = .Scope
		case name == "signature":
			sl.roles[id] = .Signature
		case strings.has_prefix(name, "definition."):
			sl.roles[id] = .Definition
			k := name[len("definition."):]
			switch k {
			case "function":
				sl.kinds[id] = .Function
			case "method":
				sl.kinds[id] = .Method
			case "struct":
				sl.kinds[id] = .Struct
			case "class":
				sl.kinds[id] = .Class
			case "enum":
				sl.kinds[id] = .Enum
			case "union":
				sl.kinds[id] = .Union
			case "interface":
				sl.kinds[id] = .Interface
			case "trait":
				sl.kinds[id] = .Trait
			case "type":
				sl.kinds[id] = .Type
			case "impl":
				sl.kinds[id] = .Impl
			case "module":
				sl.kinds[id] = .Module
			case "macro":
				sl.kinds[id] = .Macro
			case "constant":
				sl.kinds[id] = .Constant
			case "variable":
				sl.kinds[id] = .Variable
			case "h1", "h2", "h3", "h4", "h5", "h6":
				sl.kinds[id] = .Heading
				sl.levels[id] = k[1] - '0'
			case "setext1", "setext2":
				sl.kinds[id] = .Heading
				sl.levels[id] = k[6] - '0'
				sl.setext[id] = true
			case:
				sl.roles[id] = .None
			}
		}
	}
	return sl
}

@(private)
capture_name :: proc(q: ^TS_Query, id: u32) -> string {
	n: u32
	return string(ts_query_capture_name_for_id(q, id, &n)[:n])
}

// The declarations in `text`, sorted by position, each with the index of the symbol
// that encloses it (Markdown: the previous heading of a lower level). ok is false for
// unsupported languages, inputs over MAX_BYTES, and parser setup failures.
symbols :: proc(ctx: ^Symbol_Context, text: []u8, lang: Language, allocator := context.allocator) -> (out: []Symbol, ok: bool) {
	if len(text) > MAX_BYTES {
		return nil, false
	}
	sl := symbol_lang(ctx, lang)
	if sl == nil {
		return nil, false
	}
	if len(text) == 0 {
		return make([]Symbol, 0, allocator), true
	}
	ctx.timed_out = false
	if ctx.budget > 0 {
		ctx.deadline = time.tick_add(time.tick_now(), ctx.budget)
	}
	tree := symbol_parse(sl, text)
	if tree == nil {
		return nil, false
	}
	defer ts_tree_delete(tree)
	list := collect_symbols(ctx, sl, tree, text, lang, allocator)
	if ctx.timed_out {
		delete(list, allocator)
		return nil, false
	}
	return list, true
}

@(private)
symbol_parse :: proc(sl: ^Symbol_Lang, text: []u8) -> ^TS_Tree {
	if !ts_parser_set_included_ranges(sl.parser, nil, 0) {
		return nil
	}
	return ts_parser_parse_string(sl.parser, nil, raw_data(text), u32(len(text)))
}

// Runs the symbol query over a parsed tree (see `symbols`).
@(private)
collect_symbols :: proc(ctx: ^Symbol_Context, sl: ^Symbol_Lang, tree: ^TS_Tree, text: []u8, lang: Language, allocator := context.allocator) -> []Symbol {
	list := make([dynamic]Symbol, allocator)
	ts_query_cursor_set_byte_range(ctx.cursor, 0, u32(len(text)))
	opts := TS_Query_Cursor_Options{payload = ctx, progress_callback = symbols_progress}
	if ctx.budget > 0 {
		ts_query_cursor_exec_with_options(ctx.cursor, sl.query, ts_tree_root_node(tree), &opts)
	} else {
		ts_query_cursor_exec(ctx.cursor, sl.query, ts_tree_root_node(tree))
	}
	m: TS_Query_Match
	for ts_query_cursor_next_match(ctx.cursor, &m) {
		if len(sl.preds[m.pattern_index]) > 0 && !match_preds_pass(sl.preds, &m, text) {
			continue
		}
		s := Symbol{parent = -1}
		has_name, has_def, has_sig, setext := false, false, false, false
		for i in 0 ..< int(m.capture_count) {
			c := m.captures[i]
			a, b := ts_node_start_byte(c.node), ts_node_end_byte(c.node)
			switch sl.roles[c.index] {
			case .None:
			case .Name:
				s.name_start, s.name_end, has_name = a, b, true
			case .Scope:
				s.scope_start, s.scope_end = a, b
			case .Signature:
				// Several captures (parameters, result): from the first to the last.
				if !has_sig || a < s.sig_start {
					s.sig_start = a
				}
				if !has_sig || b > s.sig_end {
					s.sig_end = b
				}
				has_sig = true
			case .Definition:
				s.start, s.end, has_def = a, b, true
				s.kind = sl.kinds[c.index]
				s.level = sl.levels[c.index]
				setext = sl.setext[c.index]
			}
		}
		if !has_name || !has_def {
			continue
		}
		if s.kind == .Heading {
			s.name_start, s.name_end = heading_name(text, s.name_start, s.name_end, !setext)
		}
		if s.name_end > s.name_start {
			append(&list, s)
		}
	}
	slice.stable_sort_by(list[:], proc(a, b: Symbol) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		if a.end != b.end {
			return a.end > b.end // the enclosing declaration first
		}
		return a.name_start < b.name_start
	})
	// The same declaration and name from two patterns: keep the first, but a variable
	// that is also a function (TypeScript `const f = () => ...`) is a function: match
	// order across patterns of different shapes is not pattern order.
	n := 0
	for s, i in list {
		if i > 0 && s.start == list[n - 1].start && s.end == list[n - 1].end && s.name_start == list[n - 1].name_start {
			if list[n - 1].kind == .Variable && s.kind == .Function {
				list[n - 1] = s
			}
			continue
		}
		list[n] = s
		n += 1
	}
	resize(&list, n)
	link_parents(list[:], lang == .Markdown)
	// Python, Swift, and Kotlin: a function directly in a type is a method. (Rust keeps
	// fn for functions in impl blocks.)
	if lang == .Python || lang == .Swift || lang == .Kotlin {
		for &s in list {
			if s.kind != .Function || s.parent < 0 {
				continue
			}
			#partial switch list[s.parent].kind {
			case .Class, .Struct, .Enum, .Interface, .Impl:
				s.kind = .Method
			}
		}
	}
	return list[:]
}

@(private)
symbols_progress :: proc "c" (state: ^TS_Query_Cursor_State) -> bool {
	ctx := (^Symbol_Context)(state.payload)
	if time.tick_diff(ctx.deadline, time.tick_now()) > 0 {
		ctx.timed_out = true
		return true
	}
	return false
}

// Sets `parent`: the innermost earlier declaration whose range holds the symbol, or
// for headings the previous heading of a lower level.
@(private)
link_parents :: proc(list: []Symbol, headings: bool) {
	stack := make([dynamic]i32, context.temp_allocator)
	for &s, i in list {
		for len(stack) > 0 {
			top := list[stack[len(stack) - 1]]
			same := s.start == top.start && s.end == top.end // "var a, b int": siblings
			inside := top.level < s.level if headings else s.start >= top.start && s.end <= top.end && !same
			if inside {
				break
			}
			pop(&stack)
		}
		if len(stack) > 0 {
			s.parent = stack[len(stack) - 1]
		}
		append(&stack, i32(i))
	}
}

// The heading text without surrounding spaces and, for ATX headings, the closing
// sequence ("## A ##").
@(private)
heading_name :: proc(text: []u8, a, b: u32, atx: bool) -> (u32, u32) {
	is_space :: proc(c: u8) -> bool {
		return c == ' ' || c == '\t' || c == '\n' || c == '\r'
	}
	s, e := a, b
	for s < e && is_space(text[s]) {
		s += 1
	}
	for e > s && is_space(text[e - 1]) {
		e -= 1
	}
	if !atx {
		return s, e
	}
	h := e
	for h > s && text[h - 1] == '#' {
		h -= 1
	}
	if h < e && (h == s || text[h - 1] == ' ' || text[h - 1] == '\t') {
		e = h
		for e > s && is_space(text[e - 1]) {
			e -= 1
		}
	}
	return s, e
}
