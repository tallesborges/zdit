package syntax

import "core:os"
import "core:strings"
import "core:testing"

// Bash came in through syntax/languages.manifest only; these tests check that the
// generated tables wire it like the hand-written languages before it.

@(test)
test_bash_highlight :: proc(t: ^testing.T) {
	ctx: Context
	defer context_destroy(&ctx)
	text, err := os.read_entire_file(#directory + "/testdata/sample.sh", context.allocator)
	testing.expect(t, err == nil)
	defer delete(text)
	testing.expect_value(t, language_for_path("syntax/testdata/sample.sh"), Language.Bash)
	spans := highlight(&ctx, text, .Bash)
	defer delete(spans)
	testing.expectf(t, len(spans) > 0, "no spans (%s)", ctx.error)
	s := string(text)
	kind_of :: proc(spans: []Span, s, needle: string, nth := 0) -> Kind {
		off := -1
		from := 0
		for _ in 0 ..= nth {
			i := strings.index(s[from:], needle)
			if i < 0 {
				return .Plain
			}
			off = from + i
			from = off + 1
		}
		for sp in spans {
			if int(sp.start) <= off && off < int(sp.end) {
				// The whole needle must have this kind.
				if int(sp.end) < off + len(needle) {
					return .Plain
				}
				return sp.kind
			}
		}
		return .Plain
	}
	want := []struct {
		needle: string,
		nth:    int,
		kind:   Kind,
	} {
		{"#!/usr/bin/env bash", 0, .Comment},
		{"# Größe: a comment with UTF-8 before code", 0, .Comment},
		{"set", 0, .Function}, // command name
		{"-euo", 0, .Constant}, // a flag
		{"export", 0, .Keyword},
		{"NAME", 0, .Property},
		{"\"héllo ", 0, .String},
		{"count", 0, .Property},
		{"greet", 0, .Function}, // function definition
		{"local", 0, .Plain},
		{"echo", 0, .Function},
		{"2", 0, .Number}, // file descriptor in 2>&1
		{"if", 0, .Keyword},
		{"then", 0, .Keyword},
		{"fi", 0, .Keyword},
		{"ls", 0, .Function},
		{"-la", 0, .Constant},
		{"|", 0, .Operator},
		{"function", 0, .Keyword},
		{"cleanup", 0, .Function},
		{"done", 0, .Keyword},
	}
	for w in want {
		got := kind_of(spans, s, w.needle, w.nth)
		testing.expectf(t, got == w.kind, "%q: got %v, want %v", w.needle, got, w.kind)
	}
	testing.expect_value(t, kind_of(spans, s, "for", 1), Kind.Keyword) // the first "for" is inside "before" (a comment)
	prev := u32(0)
	for sp in spans {
		testing.expect(t, sp.start >= prev && sp.start < sp.end && int(sp.end) <= len(text))
		testing.expect(t, text[sp.start] & 0xC0 != 0x80, "span inside a UTF-8 sequence")
		prev = sp.end
	}
}

@(test)
test_language_detection :: proc(t: ^testing.T) {
	// Names.
	testing.expect_value(t, language_for_path("scripts/build.sh"), Language.Bash)
	testing.expect_value(t, language_for_path("a.BASH"), Language.Bash)
	testing.expect_value(t, language_for_path("home/.bashrc"), Language.Bash)
	testing.expect_value(t, language_for_path(".profile"), Language.Bash)
	testing.expect_value(t, language_for_path("x.zsh"), Language.None)
	testing.expect_value(t, language_for_path(".zshrc"), Language.None)
	testing.expect_value(t, language_for_path("src/main.rs"), Language.Rust) // old languages unchanged
	testing.expect_value(t, language_for_path("notes.MD"), Language.Markdown)

	// Shebangs, only for files without an extension.
	sh :: proc(path, first_line: string) -> Language {
		return language_for_file(path, transmute([]u8)first_line)
	}
	testing.expect_value(t, sh("bin/deploy", "#!/bin/bash\necho"), Language.Bash)
	testing.expect_value(t, sh("deploy", "#!/usr/bin/env bash\n"), Language.Bash)
	testing.expect_value(t, sh("deploy", "#! /usr/local/bin/bash -e\n"), Language.Bash)
	testing.expect_value(t, sh("deploy", "#!/usr/bin/env -S bash -eu\n"), Language.Bash)
	testing.expect_value(t, sh("deploy", "#!/usr/bin/env LANG=C bash\n"), Language.Bash)
	testing.expect_value(t, sh("deploy", "#!/opt/homebrew/bin/bash\r\n"), Language.Bash)
	testing.expect_value(t, sh("configure", "#!/bin/sh\n"), Language.Bash) // POSIX sh: same grammar
	testing.expect_value(t, sh("tool", "#!/bin/zsh\n"), Language.None)
	testing.expect_value(t, sh("tool", "#!/usr/bin/perl\n"), Language.None)
	testing.expect_value(t, sh("tool", "#!/usr/bin/env\n"), Language.None)
	testing.expect_value(t, sh("tool", "echo no shebang\n"), Language.None)
	testing.expect_value(t, sh("tool", ""), Language.None)
	testing.expect_value(t, sh("notes.txt", "#!/bin/bash\n"), Language.None) // has an extension
	testing.expect_value(t, sh("Makefile", "all:\n"), Language.Make) // by name, not by a #! line

	// Markdown fences.
	testing.expect_value(t, language_for_fence("bash"), Language.Bash)
	testing.expect_value(t, language_for_fence("Shell"), Language.Bash)
	testing.expect_value(t, language_for_fence("sh"), Language.Bash)
	testing.expect_value(t, language_for_fence("zsh"), Language.None)
	testing.expect_value(t, language_for_fence("console"), Language.None)
	testing.expect_value(t, language_for_fence("rs"), Language.Rust)
}

// A Bash fence in Markdown gets Bash colors; a zsh fence gets the plain code color.
@(test)
test_markdown_bash_fence :: proc(t: ^testing.T) {
	ctx: Context
	defer context_destroy(&ctx)
	md := "# Run\n\n```sh\nexport A=1\nls -la\n```\n\n```zsh\nls -la\n```\n"
	spans := highlight(&ctx, transmute([]u8)md, .Markdown)
	defer delete(spans)
	at :: proc(spans: []Span, off: int) -> Kind {
		for sp in spans {
			if int(sp.start) <= off && off < int(sp.end) {
				return sp.kind
			}
		}
		return .Plain
	}
	testing.expect_value(t, at(spans, strings.index(md, "export")), Kind.Keyword)
	testing.expect_value(t, at(spans, strings.index(md, "ls")), Kind.Function)
	testing.expect_value(t, at(spans, strings.index(md, "-la")), Kind.Constant)
	zsh := strings.index(md, "```zsh") + len("```zsh\n")
	testing.expect_value(t, at(spans, zsh), Kind.Code)
}

@(test)
test_bash_symbols :: proc(t: ^testing.T) {
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	src := "greet() {\n  echo hi\n}\nfunction cleanup {\n  rm -f x\n}\nfunction both() { :; }\nX=1\n# fake() {}\necho 'nope() {}'\n"
	testing.expect(t, symbols_supported(.Bash))
	list, ok := symbols(&ctx, transmute([]u8)src, .Bash, context.temp_allocator)
	testing.expect(t, ok)
	names: [dynamic]string
	names.allocator = context.temp_allocator
	for s in list {
		testing.expect_value(t, s.kind, Symbol_Kind.Function)
		append(&names, src[s.name_start:s.name_end])
	}
	testing.expect_value(t, strings.join(names[:], " ", context.temp_allocator), "greet cleanup both")
}

// Every language in the manifest: its grammar loads with a supported ABI, its
// highlights query compiles, and so do its symbol and textobjects queries when it has
// them.
@(test)
test_registry :: proc(t: ^testing.T) {
	ctx: Context
	defer context_destroy(&ctx)
	sctx: Symbol_Context
	defer symbol_context_destroy(&sctx)
	for lang in Language {
		if lang == .None {
			continue
		}
		testing.expectf(t, lang_state(&ctx, lang) != nil || len(LANGS[lang].query) == 0, "%v: highlights do not load (%s)", lang, ctx.error)
		if symbols_supported(lang) {
			testing.expectf(t, symbol_lang(&sctx, lang) != nil, "%v: symbol query does not compile", lang)
		}
		if len(LANGS[lang].textobjects) > 0 {
			testing.expectf(t, shared_query(.Textobjects, lang, LANGS[lang].textobjects) != nil, "%v: textobjects query does not compile", lang)
		}
	}
	for e in EXTENSIONS {
		testing.expect_value(t, language_for_path(strings.concatenate({"x.", e.name}, context.temp_allocator)), e.lang)
	}
	for e in FENCES {
		testing.expect(t, LANGS[e.lang].language != nil)
	}
}
