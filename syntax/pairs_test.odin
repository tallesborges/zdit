package syntax

import "core:strings"
import "core:testing"

// What the quote or bracket object selects with the cursor at ‸ (`times` presses, each
// from the selection before), with the syntax of `lang` (.None: by the text).
@(private = "file")
pick_pair :: proc(src: string, lang: Language, obj: Text_Object, inner: bool, times := 1) -> (string, Object_Result) {
	at := strings.index(src, "‸")
	s, _ := strings.replace(src, "‸", "", 1, context.temp_allocator)
	text := transmute([]u8)s
	tree := select_parse(text, lang) if lang != .None else nil
	defer if tree != nil {
		ts_tree_delete(tree)
	}
	lo, hi := at, at + 1
	for _ in 0 ..< max(times - 1, 0) {
		r, res := object_range(tree, lang, text, lo, hi, obj, inner)
		if res != .Found {
			return "", res
		}
		lo, hi = r.start, r.end
	}
	r, res := object_range(tree, lang, text, lo, hi, obj, inner)
	if res != .Found {
		return "", res
	}
	return strings.clone(string(text[r.start:r.end]), context.temp_allocator), res
}

@(private = "file")
expect_pair :: proc(t: ^testing.T, src: string, lang: Language, obj: Text_Object, inner: bool, want: string, times := 1, loc := #caller_location) {
	got, res := pick_pair(src, lang, obj, inner, times)
	testing.expectf(t, res == .Found && got == want, "%v %v %s x%d: got %v %q, want %q", lang, obj, "inner" if inner else "outer", times, res, got, want, loc = loc)
}

@(private = "file")
expect_none :: proc(t: ^testing.T, src: string, lang: Language, obj: Text_Object, inner: bool, want: Object_Result, loc := #caller_location) {
	_, res := pick_pair(src, lang, obj, inner)
	testing.expectf(t, res == want, "%v %v: got %v, want %v", lang, obj, res, want, loc = loc)
}

// Brackets: the innermost pair, the next one out again, on a bracket that pair, a
// block's whole lines, brackets in strings and comments not taken for code, prose and
// files without a grammar by the text, empty, missing, and unbalanced pairs.
@(test)
test_bracket_objects :: proc(t: ^testing.T) {
	P, S, B :: Text_Object.Paren, Text_Object.Square, Text_Object.Brace
	expect_pair(t, "fn f() { g(a, h(b‸, c)); }\n", .Rust, P, true, "b, c")
	expect_pair(t, "fn f() { g(a, h(b‸, c)); }\n", .Rust, P, true, "a, h(b, c)", times = 2)
	expect_pair(t, "fn f() { g(a, h(b‸, c)); }\n", .Rust, P, false, "(b, c)")
	expect_pair(t, "fn f() { g(a, h‸(b)); }\n", .Rust, P, true, "b") // on the open bracket
	expect_pair(t, "fn f() { g(a, h(b)‸); }\n", .Rust, P, true, "a, h(b)") // on the close one
	expect_pair(t, "fn f() { g(\")\", x‸); }\n", .Rust, P, true, "\")\", x") // not the string's )
	expect_pair(t, "fn f() {\n    a(); // (see‸ this)\n}\n", .Rust, P, true, "see this") // in a comment
	expect_pair(t, "fn f() {\n    a();\n    b‸();\n}\n", .Rust, B, true, "    a();\n    b();\n") // whole lines
	expect_pair(t, "fn f() {\n    a();\n    b‸();\n}\n", .Rust, B, false, "{\n    a();\n    b();\n}")
	expect_pair(t, "x = [1, [2‸, 3]]\n", .Python, S, true, "2, 3")
	expect_pair(t, "x = [1, [2‸, 3]]\n", .Python, S, true, "1, [2, 3]", times = 2)
	expect_pair(t, "f(\"çà\", (é‸))\n", .Python, P, true, "é")
	expect_pair(t, "Some (text‸ here) and more.\n", .Markdown, P, true, "text here") // prose
	expect_pair(t, "say (a [b‸) c] d\n", .None, P, true, "a [b") // no grammar: the text
	expect_pair(t, "f(g(xy‸), z)", .None, P, true, "g(xy), z", times = 2)
	expect_none(t, "fn f() { g(‸); }\n", .Rust, P, true, .Empty_Body)
	expect_none(t, "fn f() {\n‸}\n", .Rust, B, true, .Empty_Body)
	expect_none(t, "fn f() { let x‸ = 1; }\n", .Rust, P, true, .None)
	expect_none(t, "say ( b‸ c\n", .None, P, true, .None) // unbalanced
	expect_none(t, "say b‸ ) c\n", .None, P, true, .None)
}

// Quotes: the string at the cursor (on a quote too), else the next one on the line;
// escapes, prefixes, and triple quotes; around takes the blanks after it (none: before
// it); quotes in comments are not strings in code; prose and files without a grammar by
// the line; empty strings and none.
@(test)
test_quote_objects :: proc(t: ^testing.T) {
	D, Q, K :: Text_Object.Double_Quote, Text_Object.Single_Quote, Text_Object.Backtick
	expect_pair(t, "fn f() { let s = \"a \\\"q\\\" b‸\"; }\n", .Rust, D, true, "a \\\"q\\\" b")
	expect_pair(t, "fn f() { let s = ‸x(\"ab\"); }\n", .Rust, D, true, "ab") // the next on the line
	expect_pair(t, "fn f() { let s = ‸\"ab\"; }\n", .Rust, D, true, "ab") // on the open quote
	expect_pair(t, "fn f() { let s = \"ab‸\"; }\n", .Rust, D, true, "ab") // on the close quote
	expect_pair(t, "fn f() { let c = 'a‸'; }\n", .Rust, Q, true, "a")
	expect_pair(t, "s = \"\"\"ab‸c\"\"\"\n", .Python, D, true, "abc")
	expect_pair(t, "s = f\"a‸b\"\n", .Python, D, true, "ab")
	expect_pair(t, "s = f\"a‸b\"\n", .Python, D, false, "\"ab\"") // leading blank is after =: none before
	expect_pair(t, "x = \"a‸b\" + y\n", .Python, D, false, "\"ab\" ")
	expect_pair(t, "x = 'say \"h‸i\" now'\n", .Python, D, true, "hi") // " in a ' string
	expect_pair(t, "const s = `a${b‸}c`;\n", .Javascript, K, true, "a${b}c")
	expect_pair(t, "package x\n\nvar r = `ra‸w`\n", .Go, K, true, "raw")
	expect_pair(t, "Use `zdit‸ --help` now.\n", .Markdown, K, true, "zdit --help")
	expect_pair(t, "say \"hi‸\" and 'x'\n", .None, D, true, "hi")
	expect_pair(t, "say \"a \\\"b‸\\\" c\"\n", .None, D, true, "a \\\"b\\\" c")
	expect_pair(t, "x = \"çà ‸🙂\"\n", .Python, D, true, "çà 🙂")
	expect_none(t, "y‸ = f() # \"not this\"\n", .Python, D, true, .None) // a comment's quotes
	expect_none(t, "x = 1  # it's‸ fine\n", .Python, Q, true, .None) // one ' in a comment
	expect_none(t, "x = ‸\"\"\n", .Python, D, true, .Empty_Body)
	expect_none(t, "x = 1‸\n", .Python, D, true, .None)
	expect_none(t, "say \"open‸ only\n", .None, D, true, .None)
}
