// Syntax ranges for selecting code: the nodes around a place (the S picker) and the
// function around a selection (vif, vaf). One parse, kept by the caller; the queries
// below only walk its tree, so they are cheap enough for the UI thread.
//
// Functions are named per language (function_rules): the node types that are a function
// or a method with a body, closures and lambdas too, and the path to the body. A body's
// inside is the text between its braces (or after `=` in Kotlin `fun f() = x`), without
// the blanks at its ends; a body without braces (Python, a closure's expression) is the
// body node. Signatures without a body (a trait's `fn f();`) are not functions here.
package syntax

import "core:strings"

Syntax_Range :: struct {
	start, end: int, // bytes [start, end), without blanks at either end
	kind:       string, // the node type (static, from the grammar)
}

// Whether `lang` has a grammar to parse (the S picker works there).
select_supported :: proc(lang: Language) -> bool {
	return lang != .None && lang != .Markdown_Inline && LANGS[lang].language != nil
}

// Whether vif and vaf know the functions of `lang`.
functions_supported :: proc(lang: Language) -> bool {
	return len(function_rules(lang)) > 0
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
	Unsupported, // no function rules for this language
}

// vif (`inner`) and vaf: the body's inside, or the whole function, of the innermost
// function around the bytes [lo, hi) that the selection does not already hold, so the
// same keys again select the next function out. Nested functions (closures in a method)
// count as functions; a function wrapped by its decorators or `export` (Python, C++
// templates, JavaScript) is the wrapper.
function_range :: proc(tree: ^TS_Tree, lang: Language, text: []u8, lo, hi: int, inner: bool) -> (r: Syntax_Range, res: Function_Result) {
	rules := function_rules(lang)
	if len(rules) == 0 {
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
	root := ts_tree_root_node(tree)
	for n := ts_node_named_descendant_for_byte_range(root, a, b); !ts_node_is_null(n); n = ts_node_parent(n) {
		kind := string(ts_node_type(n))
		rule, is_fn := rule_for(rules, n, kind)
		if !is_fn {
			continue
		}
		c := Candidate{outer = {int(ts_node_start_byte(n)), int(ts_node_end_byte(n)), kind}}
		if body, ok := body_node(n, rule.body); ok {
			s, e := body_inside(text, body)
			c.body = {s, e, kind}
			c.has_body = s < e
		}
		// The same body as the function inside it: the wrapper (decorators, export, an
		// Odin procedure's declaration) stands for both.
		if k := len(found); k > 0 && c.has_body && found[k - 1].has_body && found[k - 1].body.start == c.body.start && found[k - 1].body.end == c.body.end {
			found[k - 1] = c
			continue
		}
		append(&found, c)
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

// A function node type, and the path from it to its body: "@name" is a field, another
// name the first named child of that type; an empty path is the node itself (its braces
// are its own children). `need`: a child of that type must be there (a decorated
// definition is a function's only when it wraps one).
@(private)
Function_Rule :: struct {
	node: string,
	need: string,
	body: []string,
}

@(private = "file")
BODY := []string{"@body"}
@(private = "file")
SELF := []string{}

@(private = "file")
ODIN_RULES := []Function_Rule {
	{node = "procedure_declaration", body = {"procedure", "block"}},
	{node = "procedure", body = {"block"}},
}
@(private = "file")
RUST_RULES := []Function_Rule{{node = "function_item", body = BODY}, {node = "closure_expression", body = BODY}}
@(private = "file")
GO_RULES := []Function_Rule{{node = "function_declaration", body = BODY}, {node = "method_declaration", body = BODY}, {node = "func_literal", body = BODY}}
@(private = "file")
BASH_RULES := []Function_Rule{{node = "function_definition", body = BODY}}
@(private = "file")
PYTHON_RULES := []Function_Rule {
	{node = "function_definition", body = BODY},
	{node = "lambda", body = BODY},
	{node = "decorated_definition", need = "function_definition", body = {"function_definition", "@body"}},
}
@(private = "file")
JS_RULES := []Function_Rule {
	{node = "function_declaration", body = BODY},
	{node = "generator_function_declaration", body = BODY},
	{node = "function_expression", body = BODY},
	{node = "generator_function", body = BODY},
	{node = "arrow_function", body = BODY},
	{node = "method_definition", body = BODY},
	{node = "export_statement", need = "function_declaration", body = {"function_declaration", "@body"}},
	{node = "export_statement", need = "generator_function_declaration", body = {"generator_function_declaration", "@body"}},
}
@(private = "file")
CPP_RULES := []Function_Rule {
	{node = "function_definition", body = BODY},
	{node = "lambda_expression", body = BODY},
	{node = "template_declaration", need = "function_definition", body = {"function_definition", "@body"}},
}
@(private = "file")
OBJC_RULES := []Function_Rule {
	{node = "function_definition", body = BODY},
	{node = "method_definition", body = {"compound_statement"}},
	{node = "block_literal", body = {"compound_statement"}},
}
@(private = "file")
SWIFT_RULES := []Function_Rule {
	{node = "function_declaration", body = BODY},
	{node = "init_declaration", body = BODY},
	{node = "deinit_declaration", body = BODY},
	{node = "lambda_literal", body = {"statements"}},
}
@(private = "file")
KOTLIN_RULES := []Function_Rule {
	{node = "function_declaration", body = {"function_body"}},
	{node = "anonymous_function", body = {"function_body"}},
	{node = "secondary_constructor", body = SELF},
	{node = "lambda_literal", body = {"statements"}},
}
@(private = "file")
JAVA_RULES := []Function_Rule {
	{node = "method_declaration", body = BODY},
	{node = "constructor_declaration", body = BODY},
	{node = "compact_constructor_declaration", body = BODY},
	{node = "lambda_expression", body = BODY},
}

@(private)
function_rules :: proc(lang: Language) -> []Function_Rule {
	#partial switch lang {
	case .Odin:
		return ODIN_RULES
	case .Rust:
		return RUST_RULES
	case .Go:
		return GO_RULES
	case .Bash:
		return BASH_RULES
	case .Python:
		return PYTHON_RULES
	case .Javascript, .Typescript, .Tsx:
		return JS_RULES
	case .Cpp:
		return CPP_RULES
	case .Objc:
		return OBJC_RULES
	case .Swift:
		return SWIFT_RULES
	case .Kotlin:
		return KOTLIN_RULES
	case .Java:
		return JAVA_RULES
	}
	return nil
}

// The first rule for node `n` (of type `kind`) whose `need` is there: two rules may name
// one node type (JavaScript export).
@(private = "file")
rule_for :: proc(rules: []Function_Rule, n: TS_Node, kind: string) -> (Function_Rule, bool) {
	for r in rules {
		if r.node == kind && (len(r.need) == 0 || !ts_node_is_null(child_of_type(n, r.need))) {
			return r, true
		}
	}
	return {}, false
}

@(private = "file")
child_of_type :: proc(n: TS_Node, kind: string) -> TS_Node {
	count := ts_node_named_child_count(n)
	for i in 0 ..< count {
		c := ts_node_named_child(n, i)
		if string(ts_node_type(c)) == kind {
			return c
		}
	}
	return {}
}

@(private = "file")
body_node :: proc(n: TS_Node, path: []string) -> (TS_Node, bool) {
	cur := n
	for step in path {
		if strings.has_prefix(step, "@") {
			name := step[1:]
			cur = ts_node_child_by_field_name(cur, raw_data(name), u32(len(name)))
		} else {
			cur = child_of_type(cur, step)
		}
		if ts_node_is_null(cur) {
			return {}, false
		}
	}
	return cur, true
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
