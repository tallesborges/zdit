// Syntax highlighting with Tree-sitter: one pipeline for every language.
// highlight() parses a text, runs the language's highlights.scm query, and returns
// sorted, non-overlapping byte spans tagged with a Kind. Markdown also parses its
// inline text and table cells with the inline grammar and highlights fenced code in
// known languages.
package syntax

import "core:slice"
import "core:strings"
import "core:sync"
import "core:text/regex"

// Language, the grammar table (LANGS), and the file-name tables are generated from
// syntax/languages.manifest into languages_gen.odin (see that manifest to add one).

// What a span means. The UI maps each kind to a color.
Kind :: enum u8 {
	Plain,
	Keyword,
	Type,
	Function,
	String,
	Escape,
	Number,
	Constant,
	Comment,
	Attribute,
	Namespace,
	Property,
	Operator,
	Punctuation,
	Heading,
	Code,
	Link,
	Link_Text,
	Emphasis,
	Strong,
	Markup,
}

Span :: struct {
	start, end: u32, // byte offsets into the text, end exclusive
	kind:       Kind,
}

// Files larger than this are shown as plain text.
MAX_BYTES :: 8 << 20

// How a query resolves two patterns that capture the same node. Upstream queries do
// not agree on this, so each language uses the order its query is written for:
// Go puts its catch-all `(identifier) @variable` after the specific patterns, while
// the Rust, Odin, and Markdown queries put general patterns first.
Precedence :: enum {
	First_Wins,
	Last_Wins, // also honors #set! "priority" (Neovim convention)
}

@(private)
Lang_Info :: struct {
	language:   proc "c" () -> ^TS_Language,
	query:      string, // highlights.scm
	precedence: Precedence,
	symbols:    string, // optional symbol query for gs (symbols.odin)
	navigation: string, // optional query for gd / gr (navigation.odin)
	textobjects: string, // optional query for vif / vaf (select.odin)
}

@(private)
Name_Language :: struct {
	name: string,
	lang: Language,
}

@(private)
lookup :: proc(table: []Name_Language, name: string) -> Language {
	buf: [32]u8
	if len(name) == 0 || len(name) > len(buf) {
		return .None
	}
	for i in 0 ..< len(name) {
		c := name[i]
		buf[i] = c + 32 if c >= 'A' && c <= 'Z' else c
	}
	lower := string(buf[:len(name)])
	for e in table {
		if e.name == lower {
			return e.lang
		}
	}
	return .None
}

// Language from the file name alone: its extension, or an exact name such as .bashrc.
language_for_path :: proc(path: string) -> Language {
	base := path[strings.last_index_byte(path, '/') + 1:]
	if l := lookup(FILE_NAMES, base); l != .None {
		return l
	}
	dot := strings.last_index_byte(base, '.')
	if dot <= 0 {
		return .None
	}
	return lookup(EXTENSIONS, base[dot + 1:])
}

// Language from the file name; for a file without an extension, from its #! line; for
// a .h file, Objective-C when the text has Objective-C declarations (see objc_header).
language_for_file :: proc(path: string, text: []u8) -> Language {
	if l := language_for_path(path); l != .None {
		return l
	}
	base := path[strings.last_index_byte(path, '/') + 1:]
	if dot := strings.last_index_byte(base, '.'); dot > 0 {
		if strings.equal_fold(base[dot + 1:], "h") && objc_header(text) {
			return .Objc
		}
		return .None // an extension that no language claims
	}
	return lookup(SHEBANGS, shebang_interpreter(text))
}

// Whether language_for_file can select a language for `path` from its text when the
// name alone does not: files without an extension (#! line) and .h files.
language_from_text :: proc(path: string) -> bool {
	base := path[strings.last_index_byte(path, '/') + 1:]
	dot := strings.last_index_byte(base, '.')
	return dot <= 0 || strings.equal_fold(base[dot + 1:], "h")
}

// A .h file is Objective-C when a line in its first 256 KB starts with @interface,
// @protocol, @implementation, @class, or @import. #import alone is not enough (an
// umbrella header stays plain). C and C++ headers have none of these, so they stay
// plain: .h is not mapped to C or C++.
@(private)
objc_header :: proc(text: []u8) -> bool {
	s := string(text[:min(len(text), 256 << 10)])
	for line in strings.split_lines_iterator(&s) {
		t := strings.trim_left(line, " \t")
		if len(t) < 2 || t[0] != '@' {
			continue
		}
		for kw in ([]string{"interface", "protocol", "implementation", "class", "import"}) {
			if strings.has_prefix(t[1:], kw) {
				rest := t[1 + len(kw):]
				if len(rest) == 0 || rest[0] == ' ' || rest[0] == '\t' || rest[0] == ';' {
					return true
				}
			}
		}
	}
	return false
}

// The interpreter's name in a first line such as "#!/bin/bash", "#!/usr/bin/env bash",
// or "#!/usr/bin/env -S bash -e"; "" when there is none.
shebang_interpreter :: proc(text: []u8) -> string {
	if len(text) < 3 || text[0] != '#' || text[1] != '!' {
		return ""
	}
	line := string(text[2:min(len(text), 256)])
	if i := strings.index_byte(line, '\n'); i >= 0 {
		line = line[:i]
	}
	rest := strings.trim_left(line, " \t")
	word :: proc(s: ^string) -> string {
		t := strings.trim_left(s^, " \t")
		end := 0
		for end < len(t) && t[end] != ' ' && t[end] != '\t' && t[end] != '\r' {
			end += 1
		}
		s^ = t[end:]
		return t[:end]
	}
	prog := word(&rest)
	name := prog[strings.last_index_byte(prog, '/') + 1:]
	if name != "env" {
		return name
	}
	for {
		w := word(&rest)
		switch {
		case len(w) == 0:
			return ""
		case w[0] == '-', strings.contains_rune(w, '='):
			continue // env options (-S, -i) and VAR=value
		}
		return w[strings.last_index_byte(w, '/') + 1:]
	}
}

// Language for a Markdown code fence info string ("rust", "sh", ...).
language_for_fence :: proc(name: string) -> Language {
	return lookup(FENCES, name)
}

// Maps a capture name from a highlights.scm query to a Kind. ok is false for captures
// that do not color anything (@spell, @error, ...); @none and @variable claim the
// node as Plain so that lower-precedence patterns do not color it.
kind_for_capture :: proc(name: string) -> (kind: Kind, ok: bool) {
	first := name
	if i := strings.index_byte(name, '.'); i >= 0 {
		first = name[:i]
	}
	switch name {
	case "none", "variable", "variable.parameter", "parameter":
		return .Plain, true
	case "variable.builtin", "boolean", "constant.builtin":
		return .Constant, true
	case "variable.member", "field", "property", "string.special.key":
		return .Property, true
	case "string.escape", "escape", "string.special", "string.regex":
		return .Escape, true
	case "punctuation.special":
		return .Markup, true
	case "label", "preproc":
		return .Attribute, true
	case "text.title":
		return .Heading, true
	case "text.literal":
		return .Code, true
	case "text.uri", "markup.link.url":
		return .Link, true
	case "text.reference", "markup.link.label", "markup.link.text":
		return .Link_Text, true
	case "text.emphasis", "markup.italic":
		return .Emphasis, true
	case "text.strong", "markup.bold":
		return .Strong, true
	}
	switch first {
	case "keyword", "conditional", "repeat", "include", "storageclass", "exception",
	     "media", "keyframes", "supports", "import", "charset": // CSS at-rules
		return .Keyword, true
	case "type", "constructor":
		return .Type, true
	case "function", "method":
		return .Function, true
	case "string", "character":
		return .String, true
	case "number", "float":
		return .Number, true
	case "constant":
		return .Constant, true
	case "comment":
		return .Comment, true
	case "attribute":
		return .Attribute, true
	case "namespace", "module", "tag": // HTML and JSX tags share the red of namespaces
		return .Namespace, true
	case "operator":
		return .Operator, true
	case "punctuation":
		return .Punctuation, true
	case "variable":
		return .Plain, true
	}
	if strings.has_prefix(name, "markup.heading") {
		return .Heading, true
	}
	if strings.has_prefix(name, "markup.raw") {
		return .Code, true
	}
	return .Plain, false
}

// ---------------------------------------------------------------- query state

// Which query of a language: highlights.scm, the gs symbols, or gd / gr names.
@(private)
Query_Kind :: enum u8 {
	Highlights,
	Symbols,
	Navigation,
	Textobjects,
}

@(private)
Shared_Query :: struct {
	mutex: sync.Mutex,
	done:  bool,
	query: ^TS_Query, // nil when it does not compile
}

// Compiled queries, one per language and kind for the whole process, shared by every
// Context and Symbol_Context on every thread: a TSQuery is immutable and safe to share
// (cursors are per context). Compiling takes long for large grammars (Swift: about
// 0.5 s per query, more under load), and each search worker has its own context.
// Never freed.
@(private)
shared_queries: [Query_Kind][Language]Shared_Query

// The compiled query `src` of `lang`, compiled on first use; nil when it does not
// compile. A thread that asks while another compiles it waits.
@(private)
shared_query :: proc(kind: Query_Kind, lang: Language, src: string) -> ^TS_Query {
	sq := &shared_queries[kind][lang]
	sync.mutex_lock(&sq.mutex)
	defer sync.mutex_unlock(&sq.mutex)
	if !sq.done {
		sq.done = true
		if len(src) > 0 && LANGS[lang].language != nil {
			err_off: u32
			err_type: TS_Query_Error
			sq.query = ts_query_new(LANGS[lang].language(), raw_data(src), u32(len(src)), &err_off, &err_type)
		}
	}
	return sq.query
}

@(private)
Pred_Op :: enum {
	Eq,
	Not_Eq,
	Any_Of,
	Not_Any_Of,
	Match,
	Not_Match,
	Has_Parent,
	Not_Has_Parent,
	Has_Ancestor,
	Not_Has_Ancestor,
}

@(private)
Pred_Arg :: struct {
	capture: i32, // -1 for a string
	str:     string,
}

@(private)
Predicate :: struct {
	op:      Pred_Op,
	capture: u32,
	args:    []Pred_Arg,
	re:      regex.Regular_Expression,
}

@(private)
Lang_State :: struct {
	loaded:   bool,
	ok:       bool,
	parser:   ^TS_Parser,
	query:    ^TS_Query,
	kinds:    []i16, // by capture id; -1 for captures that color nothing
	preds:    [][]Predicate, // by pattern
	priority: []i32, // by pattern, from #set! "priority" (default 100)
}

// Parsers and compiled queries. Not thread safe: use one Context per thread.
Context :: struct {
	langs:  [Language]Lang_State,
	cursor: ^TS_Query_Cursor,
	items:  [dynamic]Item,
	error:  string, // last setup error, for diagnostics
}

@(private)
Item :: struct {
	start, end: u32,
	order:      i32,
	kind:       Kind,
}

context_destroy :: proc(ctx: ^Context) {
	for &ls in ctx.langs {
		if ls.parser != nil {
			ts_parser_delete(ls.parser)
		}
		for ps in ls.preds {
			for p in ps {
				if p.op == .Match || p.op == .Not_Match {
					regex.destroy(p.re)
				}
				delete(p.args)
			}
			delete(ps)
		}
		delete(ls.preds)
		delete(ls.kinds)
		delete(ls.priority)
	}
	if ctx.cursor != nil {
		ts_query_cursor_delete(ctx.cursor)
	}
	delete(ctx.items)
	delete(ctx.error)
	ctx^ = {}
}

@(private)
set_error :: proc(ctx: ^Context, s: string) {
	delete(ctx.error)
	ctx.error = strings.clone(s)
}

@(private)
lang_state :: proc(ctx: ^Context, lang: Language) -> ^Lang_State {
	ls := &ctx.langs[lang]
	if ls.loaded {
		return ls if ls.ok else nil
	}
	ls.loaded = true
	info := LANGS[lang]
	if info.language == nil {
		return nil
	}
	language := info.language()
	abi := ts_language_abi_version(language)
	if abi < TS_MIN_COMPATIBLE_LANGUAGE_VERSION || abi > TS_LANGUAGE_VERSION {
		set_error(ctx, "grammar ABI version is not supported by the runtime")
		return nil
	}
	ls.parser = ts_parser_new()
	if !ts_parser_set_language(ls.parser, language) {
		set_error(ctx, "ts_parser_set_language failed")
		return nil
	}
	ls.query = shared_query(.Highlights, lang, info.query)
	if ls.query == nil {
		set_error(ctx, "highlights.scm does not compile for this grammar")
		return nil
	}
	if ctx.cursor == nil {
		ctx.cursor = ts_query_cursor_new()
	}

	n_captures := ts_query_capture_count(ls.query)
	ls.kinds = make([]i16, n_captures)
	for id in 0 ..< n_captures {
		n: u32
		name := string(ts_query_capture_name_for_id(ls.query, id, &n)[:n])
		k, ok := kind_for_capture(name)
		ls.kinds[id] = i16(k) if ok else -1
	}

	n_patterns := ts_query_pattern_count(ls.query)
	ls.preds = make([][]Predicate, n_patterns)
	ls.priority = make([]i32, n_patterns)
	for pi in 0 ..< n_patterns {
		ls.priority[pi] = 100
		count: u32
		steps := ts_query_predicates_for_pattern(ls.query, pi, &count)
		list: [dynamic]Predicate
		start := u32(0)
		for i in 0 ..< count {
			if steps[i].type != .Done {
				continue
			}
			if p, ok := parse_predicate(ls, steps[start:i], &ls.priority[pi]); ok {
				append(&list, p)
			}
			start = i + 1
		}
		ls.preds[pi] = list[:]
	}
	ls.ok = true
	return ls
}

@(private)
query_string :: proc(q: ^TS_Query, id: u32) -> string {
	n: u32
	return string(ts_query_string_value_for_id(q, id, &n)[:n])
}

// Lua patterns used by the bundled queries are also valid regular expressions,
// except for %-classes, which are rewritten here.
@(private)
lua_to_regex :: proc(p: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for i := 0; i < len(p); i += 1 {
		if p[i] != '%' || i + 1 >= len(p) {
			strings.write_byte(&b, p[i])
			continue
		}
		i += 1
		switch p[i] {
		case 'a':
			strings.write_string(&b, "[A-Za-z]")
		case 'd':
			strings.write_string(&b, "[0-9]")
		case 'w':
			strings.write_string(&b, "[A-Za-z0-9]")
		case 's':
			strings.write_string(&b, `\s`)
		case 'l':
			strings.write_string(&b, "[a-z]")
		case 'u':
			strings.write_string(&b, "[A-Z]")
		case:
			strings.write_byte(&b, '\\')
			strings.write_byte(&b, p[i])
		}
	}
	return strings.to_string(b)
}

// Parses one predicate. Unknown predicates are ignored (they always pass).
@(private)
parse_predicate :: proc(ls: ^Lang_State, steps: []TS_Query_Predicate_Step, priority: ^i32) -> (p: Predicate, ok: bool) {
	if len(steps) < 2 || steps[0].type != .String {
		return
	}
	name := query_string(ls.query, steps[0].value_id)
	if name == "set!" {
		if len(steps) >= 3 && steps[1].type == .String && steps[2].type == .String && query_string(ls.query, steps[1].value_id) == "priority" {
			v := 0
			for ch in query_string(ls.query, steps[2].value_id) {
				if ch < '0' || ch > '9' {
					return
				}
				v = v * 10 + int(ch - '0')
			}
			priority^ = i32(v)
		}
		return
	}
	switch name {
	case "eq?":
		p.op = .Eq
	case "not-eq?":
		p.op = .Not_Eq
	case "any-of?":
		p.op = .Any_Of
	case "not-any-of?":
		p.op = .Not_Any_Of
	case "match?", "lua-match?":
		p.op = .Match
	case "not-match?", "not-lua-match?":
		p.op = .Not_Match
	case "has-parent?":
		p.op = .Has_Parent
	case "not-has-parent?":
		p.op = .Not_Has_Parent
	case "has-ancestor?":
		p.op = .Has_Ancestor
	case "not-has-ancestor?":
		p.op = .Not_Has_Ancestor
	case:
		return
	}
	if steps[1].type != .Capture {
		return
	}
	p.capture = steps[1].value_id
	args := make([dynamic]Pred_Arg, 0, len(steps) - 2)
	for s in steps[2:] {
		if s.type == .Capture {
			append(&args, Pred_Arg{capture = i32(s.value_id)})
		} else {
			append(&args, Pred_Arg{capture = -1, str = query_string(ls.query, s.value_id)})
		}
	}
	p.args = args[:]
	if p.op == .Match || p.op == .Not_Match {
		if len(p.args) != 1 || p.args[0].capture >= 0 {
			delete(p.args)
			return {}, false
		}
		pat := p.args[0].str
		if name == "lua-match?" || name == "not-lua-match?" {
			pat = lua_to_regex(pat)
		}
		re, err := regex.create(pat)
		if err != nil {
			delete(p.args)
			return {}, false
		}
		p.re = re
	}
	return p, true
}

@(private)
capture_node :: proc(m: ^TS_Query_Match, id: u32) -> (TS_Node, bool) {
	for i in 0 ..< int(m.capture_count) {
		if m.captures[i].index == id {
			return m.captures[i].node, true
		}
	}
	return {}, false
}

@(private)
node_text :: proc(text: []u8, n: TS_Node) -> string {
	s := min(int(ts_node_start_byte(n)), len(text))
	e := clamp(int(ts_node_end_byte(n)), s, len(text))
	return string(text[s:e])
}

@(private)
predicates_pass :: proc(ls: ^Lang_State, m: ^TS_Query_Match, text: []u8) -> bool {
	for &p in ls.preds[m.pattern_index] {
		node, found := capture_node(m, p.capture)
		if !found {
			continue
		}
		t := node_text(text, node)
		pass := true
		switch p.op {
		case .Eq, .Not_Eq:
			if len(p.args) != 1 {
				continue
			}
			other := p.args[0].str
			if p.args[0].capture >= 0 {
				on, ok := capture_node(m, u32(p.args[0].capture))
				if !ok {
					continue
				}
				other = node_text(text, on)
			}
			pass = (t == other) == (p.op == .Eq)
		case .Any_Of, .Not_Any_Of:
			hit := false
			for a in p.args {
				if a.capture < 0 && a.str == t {
					hit = true
					break
				}
			}
			pass = hit == (p.op == .Any_Of)
		case .Match, .Not_Match:
			_, ok := regex.match(p.re, t, context.temp_allocator, context.temp_allocator)
			pass = ok == (p.op == .Match)
		case .Has_Parent, .Not_Has_Parent:
			parent := ts_node_parent(node)
			hit := false
			if !ts_node_is_null(parent) {
				pt := string(ts_node_type(parent))
				for a in p.args {
					if a.capture < 0 && a.str == pt {
						hit = true
						break
					}
				}
			}
			pass = hit == (p.op == .Has_Parent)
		case .Has_Ancestor, .Not_Has_Ancestor:
			hit := false
			for a := ts_node_parent(node); !hit && !ts_node_is_null(a); a = ts_node_parent(a) {
				at := string(ts_node_type(a))
				for arg in p.args {
					if arg.capture < 0 && arg.str == at {
						hit = true
						break
					}
				}
			}
			pass = hit == (p.op == .Has_Ancestor)
		}
		if !pass {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------- highlighting

// Highlights `text` as `lang`. Returns nil for unsupported languages, binary-size
// inputs, and setup failures (ctx.error says why). Spans are sorted, do not overlap,
// and never include Plain. The caller owns the result.
highlight :: proc(ctx: ^Context, text: []u8, lang: Language, allocator := context.allocator) -> []Span {
	if lang == .None || lang == .Markdown_Inline || len(text) == 0 || len(text) > MAX_BYTES {
		return nil
	}
	if lang_state(ctx, lang) == nil {
		return nil
	}
	kinds := make([]Kind, len(text), context.temp_allocator)
	run_layer(ctx, text, lang, nil, kinds, 0)

	spans := make([dynamic]Span, allocator)
	i := 0
	for i < len(kinds) {
		k := kinds[i]
		j := i + 1
		for j < len(kinds) && kinds[j] == k {
			j += 1
		}
		if k != .Plain {
			append(&spans, Span{u32(i), u32(j), k})
		}
		i = j
	}
	return spans[:]
}

MAX_INJECTION_DEPTH :: 2

// Parses the text in `ranges` (all of it when nil) as `lang` and paints `kinds`.
@(private)
run_layer :: proc(ctx: ^Context, text: []u8, lang: Language, ranges: []TS_Range, kinds: []Kind, depth: int) {
	ls := lang_state(ctx, lang)
	if ls == nil {
		return
	}
	if !ts_parser_set_included_ranges(ls.parser, raw_data(ranges), u32(len(ranges))) {
		return
	}
	tree := ts_parser_parse_string(ls.parser, nil, raw_data(text), u32(len(text)))
	if tree == nil {
		return
	}
	defer ts_tree_delete(tree)
	root := ts_tree_root_node(tree)
	lo, hi := u32(0), u32(len(text))
	if len(ranges) > 0 {
		lo = ranges[0].start_byte
		hi = ranges[len(ranges) - 1].end_byte
	}
	paint_query(ctx, ls, LANGS[lang].precedence, root, text, lo, hi, kinds)
	if lang == .Markdown {
		markdown_layers(ctx, text, root, kinds, depth)
	} else if lang == .Html && depth < MAX_INJECTION_DEPTH {
		html_layers(ctx, text, root, kinds, depth)
	}
}

// The text of HTML <script> and <style> elements, as JavaScript and CSS (what upstream
// tree-sitter-html queries/injections.scm sets). Every <script> is read as JavaScript,
// whatever its type attribute; attribute values (style="...", onclick="...") stay
// strings.
@(private)
html_layers :: proc(ctx: ^Context, text: []u8, root: TS_Node, kinds: []Kind, depth: int) {
	stack := make([dynamic]TS_Node, context.temp_allocator)
	append(&stack, root)
	for len(stack) > 0 {
		n := pop(&stack)
		lang := Language.None
		switch string(ts_node_type(n)) {
		case "script_element":
			lang = .Javascript
		case "style_element":
			lang = .Css
		}
		if lang != .None {
			for i in 0 ..< ts_node_named_child_count(n) {
				ch := ts_node_named_child(n, i)
				if string(ts_node_type(ch)) != "raw_text" {
					continue
				}
				s, e := ts_node_start_byte(ch), ts_node_end_byte(ch)
				if s < e {
					r := []TS_Range{{ts_node_start_point(ch), ts_node_end_point(ch), s, e}}
					run_layer(ctx, text, lang, r, kinds, depth + 1)
				}
			}
			continue
		}
		count := ts_node_named_child_count(n)
		for i := count; i > 0; i -= 1 {
			append(&stack, ts_node_named_child(n, i - 1))
		}
	}
}

@(private)
paint_query :: proc(ctx: ^Context, ls: ^Lang_State, prec: Precedence, root: TS_Node, text: []u8, lo, hi: u32, kinds: []Kind) {
	clear(&ctx.items)
	ts_query_cursor_set_byte_range(ctx.cursor, lo, hi)
	ts_query_cursor_exec(ctx.cursor, ls.query, root)
	m: TS_Query_Match
	for ts_query_cursor_next_match(ctx.cursor, &m) {
		if len(ls.preds[m.pattern_index]) > 0 && !predicates_pass(ls, &m, text) {
			continue
		}
		order: i32
		switch prec {
		case .First_Wins:
			order = -i32(m.pattern_index)
		case .Last_Wins:
			order = ls.priority[m.pattern_index] * 65536 + i32(m.pattern_index)
		}
		for i in 0 ..< int(m.capture_count) {
			c := m.captures[i]
			k := ls.kinds[c.index]
			if k < 0 {
				continue
			}
			s := max(ts_node_start_byte(c.node), lo)
			e := min(ts_node_end_byte(c.node), hi)
			if s < e {
				append(&ctx.items, Item{s, e, order, Kind(k)})
			}
		}
	}
	// Outer nodes first, so inner nodes paint over them; for the same node, the
	// winning pattern last.
	slice.sort_by(ctx.items[:], proc(a, b: Item) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		if a.end != b.end {
			return a.end > b.end
		}
		return a.order < b.order
	})
	for it in ctx.items {
		slice.fill(kinds[it.start:it.end], it.kind)
	}
}

// Ranges of `n` minus its named children (for example Markdown block_continuation
// markers inside quotes and lists), clipped to `n`.
@(private)
ranges_without_children :: proc(n: TS_Node, out: ^[dynamic]TS_Range) {
	cur_byte := ts_node_start_byte(n)
	cur_point := ts_node_start_point(n)
	count := ts_node_named_child_count(n)
	for i in 0 ..< count {
		ch := ts_node_named_child(n, i)
		cs := ts_node_start_byte(ch)
		if cs > cur_byte {
			append(out, TS_Range{cur_point, ts_node_start_point(ch), cur_byte, cs})
		}
		cur_byte = max(cur_byte, ts_node_end_byte(ch))
		cur_point = ts_node_end_point(ch)
	}
	end := ts_node_end_byte(n)
	if end > cur_byte {
		append(out, TS_Range{cur_point, ts_node_end_point(n), cur_byte, end})
	}
}

// Second pass over a Markdown block tree: inline text and pipe table cells with the
// inline grammar, and fenced code with the fence's language (or the Code color when it
// is not supported). Each cell is parsed alone, so a backtick in one cell cannot start
// a code span that ends in the next.
@(private)
markdown_layers :: proc(ctx: ^Context, text: []u8, root: TS_Node, kinds: []Kind, depth: int) {
	stack := make([dynamic]TS_Node, context.temp_allocator)
	ranges := make([dynamic]TS_Range, context.temp_allocator)
	append(&stack, root)
	for len(stack) > 0 {
		n := pop(&stack)
		switch string(ts_node_type(n)) {
		case "inline", "pipe_table_cell":
			clear(&ranges)
			ranges_without_children(n, &ranges)
			if len(ranges) > 0 {
				run_layer(ctx, text, .Markdown_Inline, ranges[:], kinds, depth + 1)
			}
			continue
		case "fenced_code_block":
			fence_layer(ctx, text, n, kinds, depth, &ranges)
			continue
		}
		count := ts_node_named_child_count(n)
		for i := count; i > 0; i -= 1 {
			append(&stack, ts_node_named_child(n, i - 1))
		}
	}
}

@(private)
fence_layer :: proc(ctx: ^Context, text: []u8, n: TS_Node, kinds: []Kind, depth: int, ranges: ^[dynamic]TS_Range) {
	lang := Language.None
	content: TS_Node
	has_content := false
	for i in 0 ..< ts_node_named_child_count(n) {
		ch := ts_node_named_child(n, i)
		switch string(ts_node_type(ch)) {
		case "info_string":
			for j in 0 ..< ts_node_named_child_count(ch) {
				l := ts_node_named_child(ch, j)
				if string(ts_node_type(l)) == "language" {
					lang = language_for_fence(node_text(text, l))
				}
			}
		case "code_fence_content":
			content = ch
			has_content = true
		}
	}
	if !has_content {
		return
	}
	clear(ranges)
	ranges_without_children(content, ranges)
	if len(ranges) == 0 {
		return
	}
	if lang != .None && depth < MAX_INJECTION_DEPTH && lang_state(ctx, lang) != nil {
		for r in ranges {
			slice.fill(kinds[r.start_byte:r.end_byte], Kind.Plain)
		}
		run_layer(ctx, text, lang, ranges[:], kinds, depth + 1)
	} else {
		for r in ranges {
			slice.fill(kinds[r.start_byte:r.end_byte], Kind.Code)
		}
	}
}
