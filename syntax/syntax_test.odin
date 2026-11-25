package syntax

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

DUMP :: #config(DUMP, false)

@(private = "file")
load :: proc(name: string) -> []u8 {
	data, err := os.read_entire_file(fmt.tprintf("%s/testdata/%s", #directory, name), context.allocator)
	if err != nil {
		panic(fmt.tprintf("cannot read %s", name))
	}
	return data
}

@(private = "file")
kind_at :: proc(spans: []Span, off: int) -> Kind {
	for s in spans {
		if int(s.start) <= off && off < int(s.end) {
			return s.kind
		}
	}
	return .Plain
}

// Checks the invariants every caller relies on.
@(private = "file")
check_spans :: proc(t: ^testing.T, text: []u8, spans: []Span, loc := #caller_location) {
	prev := u32(0)
	for s in spans {
		testing.expect(t, s.start < s.end, "empty span", loc = loc)
		testing.expect(t, s.start >= prev, "spans overlap or are not sorted", loc = loc)
		testing.expect(t, int(s.end) <= len(text), "span past the end", loc = loc)
		testing.expect(t, s.kind != .Plain, "plain span", loc = loc)
		// Boundaries never split a UTF-8 sequence.
		if int(s.start) < len(text) {
			testing.expect(t, text[s.start] & 0xC0 != 0x80, "span starts inside a UTF-8 sequence", loc = loc)
		}
		if int(s.end) < len(text) {
			testing.expect(t, text[s.end] & 0xC0 != 0x80, "span ends inside a UTF-8 sequence", loc = loc)
		}
		prev = s.end
	}
}

Expect :: struct {
	needle: string, // the n-th occurrence of this text...
	nth:    int,
	kind:   Kind, // ...is fully covered by this kind
}

@(private = "file")
check_expect :: proc(t: ^testing.T, text: []u8, spans: []Span, exp: []Expect, loc := #caller_location) {
	s := string(text)
	for e in exp {
		off := -1
		from := 0
		for _ in 0 ..= e.nth {
			i := strings.index(s[from:], e.needle)
			if i < 0 {
				off = -1
				break
			}
			off = from + i
			from = off + 1
		}
		if !testing.expectf(t, off >= 0, "%q not found", e.needle, loc = loc) {
			continue
		}
		for b in off ..< off + len(e.needle) {
			got := kind_at(spans, b)
			if got != e.kind {
				testing.expectf(t, false, "%q (#%d) byte %d: got %v, want %v", e.needle, e.nth, b - off, got, e.kind, loc = loc)
				break
			}
		}
	}
}

@(private = "file")
dump :: proc(text: []u8, spans: []Span) {
	when DUMP {
		for s in spans {
			fmt.printfln("%5d %5d %-11v %q", s.start, s.end, s.kind, string(text[s.start:s.end]))
		}
	}
}

@(private = "file")
run :: proc(t: ^testing.T, file: string, lang: Language, exp: []Expect, loc := #caller_location) {
	ctx: Context
	defer context_destroy(&ctx)
	text := load(file)
	defer delete(text)
	testing.expect_value(t, language_for_path(file), lang, loc = loc)
	spans := highlight(&ctx, text, lang)
	defer delete(spans)
	testing.expectf(t, len(spans) > 0, "no spans (%s)", ctx.error, loc = loc)
	dump(text, spans)
	check_spans(t, text, spans, loc)
	check_expect(t, text, spans, exp, loc)
}

@(test)
test_odin :: proc(t: ^testing.T) {
	run(t, "sample.odin", .Odin, {
		{"package", 0, .Keyword},
		{"import", 0, .Keyword},
		{`"core:fmt"`, 0, .String},
		{"// Größe: a comment with UTF-8 before code", 0, .Comment},
		{"MAX_ITEMS", 0, .Constant},
		{"16", 0, .Number},
		{"Point", 0, .Type},
		{"struct", 0, .Keyword},
		{"f32", 0, .Type},
		{"proc", 0, .Keyword},
		{`"héllo`, 0, .String},
		{`\n`, 0, .Escape},
		{"if", 0, .Keyword},
		{"1.5", 0, .Number},
		{"return", 0, .Keyword},
		{"true", 0, .Constant},
		{"println", 0, .Function},
		{"name", 0, .Plain},
	})
}

@(test)
test_rust :: proc(t: ^testing.T) {
	run(t, "sample.rs", .Rust, {
		{"// Größe: a comment with UTF-8 before code", 0, .Comment},
		{"use", 0, .Keyword},
		{"HashMap", 0, .Type},
		{"/// Documentation comment.", 0, .Comment},
		{"derive", 0, .Attribute},
		{"pub", 0, .Keyword},
		{"struct", 0, .Keyword},
		{"Point", 0, .Type},
		{"x", 0, .Property},
		{"f32", 0, .Type},
		{"const", 0, .Keyword},
		// The Rust query captures number literals as @constant.builtin.
		{"16", 0, .Constant},
		{"fn", 0, .Keyword},
		{"main", 0, .Function},
		{"let", 0, .Keyword},
		{`"héllo`, 0, .String},
		{`\n`, 0, .Escape},
		{"new", 0, .Function},
		{"is_empty", 0, .Function},
		{"println!", 0, .Function},
		{"1.5", 0, .Constant},
		{"Some", 0, .Function},
		{"true", 0, .Constant},
	})
}

@(test)
test_go :: proc(t: ^testing.T) {
	run(t, "sample.go", .Go, {
		{"// Größe: a comment with UTF-8 before code", 0, .Comment},
		{"package", 0, .Keyword},
		{`"fmt"`, 0, .String},
		{"const", 0, .Keyword},
		{"16", 0, .Number},
		{"type", 0, .Keyword},
		{"Point", 0, .Type},
		{"X", 0, .Property},
		{"float32", 0, .Type},
		{"func", 0, .Keyword},
		{"Length", 0, .Function},
		{`"héllo`, 0, .String},
		{`\n`, 0, .Escape},
		{"Println", 0, .Function},
		{"len", 0, .Function},
		{"true", 0, .Constant},
		{"return", 0, .Keyword},
	})
}

@(test)
test_markdown :: proc(t: ^testing.T) {
	run(t, "sample.md", .Markdown, {
		{"#", 0, .Markup},
		{"Título com acento", 0, .Heading},
		{"emphasis", 0, .Emphasis},
		{"strong", 0, .Strong},
		{"inline code", 0, .Code},
		{"link", 0, .Link_Text},
		{"https://example.com", 0, .Link},
		{"-", 0, .Markup},
		{"code", 1, .Code}, // inline code inside a block quote
		{"```", 0, .Punctuation},
		// Fenced code in a supported language uses that language's colors.
		{"fn", 0, .Keyword},
		{"main", 0, .Function},
		{"1", 0, .Constant}, // Rust colors numbers as constants
		// Other fences use the Code color.
		{"plain fence", 0, .Code},
	})
}

@(test)
test_language_for_path :: proc(t: ^testing.T) {
	testing.expect_value(t, language_for_path("src/a.odin"), Language.Odin)
	testing.expect_value(t, language_for_path("lib.RS"), Language.Rust)
	testing.expect_value(t, language_for_path("cmd/main.go"), Language.Go)
	testing.expect_value(t, language_for_path("README.markdown"), Language.Markdown)
	testing.expect_value(t, language_for_path("Makefile"), Language.None)
	testing.expect_value(t, language_for_path(".odin"), Language.None)
	testing.expect_value(t, language_for_path("dir.go/file"), Language.None)
	testing.expect_value(t, language_for_path("notes.txt"), Language.None)
}

// Highlighting must not depend on state left by an earlier call on the same Context.
@(test)
test_context_reuse :: proc(t: ^testing.T) {
	ctx: Context
	defer context_destroy(&ctx)
	md := load("sample.md")
	defer delete(md)
	rs := load("sample.rs")
	defer delete(rs)
	a := highlight(&ctx, rs, .Rust)
	defer delete(a)
	b := highlight(&ctx, md, .Markdown)
	defer delete(b)
	c := highlight(&ctx, rs, .Rust)
	defer delete(c)
	testing.expect_value(t, len(a), len(c))
	for i in 0 ..< min(len(a), len(c)) {
		testing.expect_value(t, a[i], c[i])
	}
	testing.expect(t, highlight(&ctx, rs, .None) == nil)
	testing.expect(t, highlight(&ctx, {}, .Rust) == nil)
}
