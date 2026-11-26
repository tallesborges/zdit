package syntax

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Python (tree-sitter-python, from syntax/languages.manifest): highlighting, detection,
// Markdown fences, symbols, and signatures.

Py_Want :: struct {
	needle: string, // the n-th occurrence of this text...
	nth:    int,
	kind:   Kind, // ...is fully covered by this kind
}

@(private = "file")
py_check :: proc(t: ^testing.T, spans: []Span, s: string, want: []Py_Want, loc := #caller_location) {
	for w in want {
		off, from := -1, 0
		for _ in 0 ..= w.nth {
			i := strings.index(s[from:], w.needle)
			if i < 0 {
				off = -1
				break
			}
			off = from + i
			from = off + 1
		}
		if !testing.expectf(t, off >= 0, "%q (#%d) not found", w.needle, w.nth, loc = loc) {
			continue
		}
		for b in off ..< off + len(w.needle) {
			got := Kind.Plain
			for sp in spans {
				if int(sp.start) <= b && b < int(sp.end) {
					got = sp.kind
					break
				}
			}
			if got != w.kind {
				testing.expectf(t, false, "%q (#%d) byte %d: got %v, want %v", w.needle, w.nth, b - off, got, w.kind, loc = loc)
				break
			}
		}
	}
}

@(test)
test_python_highlight :: proc(t: ^testing.T) {
	ctx: Context
	defer context_destroy(&ctx)
	text, err := os.read_entire_file(#directory + "/testdata/sample.py", context.allocator)
	testing.expect(t, err == nil)
	defer delete(text)
	testing.expect_value(t, language_for_path("syntax/testdata/sample.py"), Language.Python)
	spans := highlight(&ctx, text, .Python)
	defer delete(spans)
	testing.expectf(t, len(spans) > 0, "no spans (%s)", ctx.error)
	py_check(t, spans, string(text), {
		{"#!/usr/bin/env python3", 0, .Comment},
		{"# Größe: a comment with UTF-8 before code", 0, .Comment},
		{`"""Module docstring."""`, 0, .String},
		{"from", 0, .Keyword},
		{"dataclasses", 0, .Plain},
		{"import", 0, .Keyword},
		{"MAX_ITEMS", 0, .Constant},
		{"16", 0, .Number},
		// Decorators: the @ and the name, not the arguments.
		{"@dataclass", 0, .Attribute},
		{"frozen", 0, .Plain},
		{"True", 0, .Constant},
		{"@property", 0, .Attribute},
		{"@classmethod", 0, .Attribute},
		{"@", 3, .Attribute}, // @app.route
		{"app", 0, .Plain},
		{"route", 0, .Attribute},
		{"class", 3, .Keyword}, // dataclasses, @dataclass, then class Point
		{"Point", 0, .Type},
		{"_Store", 0, .Type}, // class names are types whatever their case
		{"float", 0, .Type},
		{"0.0", 0, .Number},
		{"def", 0, .Keyword},
		{"length", 0, .Function},
		{"self", 0, .Constant},
		{"cls", 0, .Constant},
		{"->", 0, .Operator},
		{"**", 0, .Operator},
		{"x", 1, .Property}, // self.x
		{"async", 1, .Keyword}, // the first is in "asyncio"
		{"fetch", 0, .Function},
		{"str", 1, .Type}, // key: str
		{"None", 0, .Constant},
		{"inner", 0, .Function},
		{"# a nested function, not a method", 0, .Comment},
		{"//", 0, .Operator},
		{"await", 0, .Keyword},
		{"sleep", 0, .Function}, // a method call, not a property
		{`"/items"`, 0, .String},
		// f-strings: the text is a string, the braces markup, the expressions code.
		{`f"héllo `, 0, .String},
		{"{", 0, .Markup},
		{"name", 1, .Plain}, // {name!r}
		{"!r", 0, .String},
		{"}", 0, .Markup},
		{":>4", 0, .String},
		{`\n`, 0, .Escape},
		{"if", 0, .Keyword},
		{"not", 1, .Operator}, // the first is in a comment
		{"is", 0, .Operator},
		{"print", 0, .Function},
		{"len", 0, .Function},
		{"elif", 0, .Keyword},
		{"pass", 0, .Keyword},
		{"return", 0, .Keyword},
		{"length", 1, .Property},
	})
	prev := u32(0)
	for sp in spans {
		testing.expect(t, sp.start >= prev && sp.start < sp.end && int(sp.end) <= len(text))
		testing.expect(t, text[sp.start] & 0xC0 != 0x80, "span inside a UTF-8 sequence")
		testing.expect(t, int(sp.end) == len(text) || text[sp.end] & 0xC0 != 0x80, "span ends inside a UTF-8 sequence")
		prev = sp.end
	}
}

// Indentation decides the blocks: a dedented line ends the function, so `after` is
// code at module level and the second def is a sibling, not a nested function.
@(test)
test_python_indentation :: proc(t: ^testing.T) {
	src := "def outer():\n\tif True:\n\t\treturn 1\n\treturn 2\nafter = outer()\n\ndef second():\n    pass\n"
	ctx: Context
	defer context_destroy(&ctx)
	spans := highlight(&ctx, transmute([]u8)src, .Python)
	defer delete(spans)
	py_check(t, spans, src, {{"return", 1, .Keyword}, {"outer", 1, .Function}, {"second", 0, .Function}})
	sctx: Symbol_Context
	defer symbol_context_destroy(&sctx)
	list, ok := symbols(&sctx, transmute([]u8)src, .Python, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(list), 2)
	if len(list) == 2 {
		testing.expect_value(t, src[list[1].name_start:list[1].name_end], "second")
		testing.expect_value(t, list[1].parent, -1)
		testing.expect_value(t, list[0].end, u32(strings.index(src, "\nafter")))
	}
}

@(test)
test_python_detection :: proc(t: ^testing.T) {
	testing.expect_value(t, language_for_path("pkg/mod.py"), Language.Python)
	testing.expect_value(t, language_for_path("stubs/mod.pyi"), Language.Python)
	testing.expect_value(t, language_for_path("Mod.PY"), Language.Python)
	testing.expect_value(t, language_for_path("mod.pyc"), Language.None)
	sh :: proc(path, first_line: string) -> Language {
		return language_for_file(path, transmute([]u8)first_line)
	}
	testing.expect_value(t, sh("bin/tool", "#!/usr/bin/env python3\n"), Language.Python)
	testing.expect_value(t, sh("tool", "#!/usr/bin/python\n"), Language.Python)
	testing.expect_value(t, sh("tool", "#!/usr/bin/env -S python3 -u\n"), Language.Python)
	testing.expect_value(t, sh("tool", "#!/usr/bin/python2\n"), Language.None)
	testing.expect_value(t, sh("tool.txt", "#!/usr/bin/env python3\n"), Language.None) // has an extension
	testing.expect_value(t, language_for_fence("python"), Language.Python)
	testing.expect_value(t, language_for_fence("py"), Language.Python)
	testing.expect_value(t, language_for_fence("Python3"), Language.Python)
	testing.expect_value(t, language_for_fence("pycon"), Language.None)
}

// A Python fence in Markdown gets Python colors.
@(test)
test_markdown_python_fence :: proc(t: ^testing.T) {
	ctx: Context
	defer context_destroy(&ctx)
	md := "# Run\n\n```python\n@cache\ndef f(x):\n    return f\"{x}\"\n```\n"
	spans := highlight(&ctx, transmute([]u8)md, .Markdown)
	defer delete(spans)
	py_check(t, spans, md, {{"@cache", 0, .Attribute}, {"def", 0, .Keyword}, {"f", 1, .Function}, {"return", 0, .Keyword}, {`f"`, 0, .String}, {"{", 0, .Markup}})
}

@(test)
test_python_symbols :: proc(t: ^testing.T) {
	text, err := os.read_entire_file(#directory + "/testdata/sample.py", context.allocator)
	testing.expect(t, err == nil)
	defer delete(text)
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	testing.expect(t, symbols_supported(.Python))
	list, ok := symbols(&ctx, text, .Python, context.temp_allocator)
	testing.expect(t, ok)
	b := strings.builder_make(context.temp_allocator)
	for s in list {
		parent := "-"
		if s.parent >= 0 {
			p := list[s.parent]
			parent = string(text[p.name_start:p.name_end])
		}
		fmt.sbprintf(&b, "%v %s<%s %s\n", s.kind, text[s.name_start:s.name_end], parent, signature(text, s, .Python, context.temp_allocator))
	}
	testing.expect_value(t, strings.to_string(b), `Class Point<- 
Method length<Point (self) -> float
Method origin<Point (cls) -> "Point"
Class _Store<- 
Method fetch<_Store (self, key: str, *, retries: int = 3) -> bytes | None
Function inner<fetch (n)
Function show<- (name, count=MAX_ITEMS)
`)
}

// Signatures: # comments are dropped, // is floor division, quotes of both kinds are
// kept as written, and Python 3.12 type parameters come first.
@(test)
test_python_signatures :: proc(t: ^testing.T) {
	src := `def first[T](
    items: list[T],  # the input
    sep: str = '#',
    half=10 // 2,
    note="a # b",
) -> T | None:
    pass
`
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	list, ok := symbols(&ctx, transmute([]u8)src, .Python, context.temp_allocator)
	testing.expect(t, ok && len(list) == 1)
	if len(list) == 1 {
		testing.expect_value(t, signature(transmute([]u8)src, list[0], .Python, context.temp_allocator), `[T](items: list[T], sep: str = '#', half=10 // 2, note="a # b") -> T | None`)
	}
}
