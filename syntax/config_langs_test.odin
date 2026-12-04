package syntax

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// JSON, go.mod, TOML, and Just: added through syntax/languages.manifest only.

@(private = "file")
Want :: struct {
	needle: string,
	nth:    int, // which occurrence of `needle`
	kind:   Kind, // every byte of it has this kind
}

@(private = "file")
check_file :: proc(t: ^testing.T, file: string, lang: Language, want: []Want, loc := #caller_location) {
	text, err := os.read_entire_file(fmt.tprintf("%s/testdata/%s", #directory, file), context.allocator)
	testing.expect(t, err == nil, loc = loc)
	defer delete(text)
	check_text(t, string(text), lang, want, loc)
}

@(private = "file")
check_text :: proc(t: ^testing.T, s: string, lang: Language, want: []Want, loc := #caller_location) {
	ctx: Context
	defer context_destroy(&ctx)
	text := transmute([]u8)s
	spans := highlight(&ctx, text, lang)
	defer delete(spans)
	testing.expectf(t, len(spans) > 0, "%v: no spans (%s)", lang, ctx.error, loc = loc)
	prev := u32(0)
	for sp in spans {
		testing.expect(t, sp.start >= prev && sp.start < sp.end && int(sp.end) <= len(text), "bad span order", loc = loc)
		testing.expect(t, text[sp.start] & 0xC0 != 0x80, "span starts inside a UTF-8 sequence", loc = loc)
		prev = sp.end
	}
	kind_at :: proc(spans: []Span, off: int) -> Kind {
		for sp in spans {
			if int(sp.start) <= off && off < int(sp.end) {
				return sp.kind
			}
		}
		return .Plain
	}
	for w in want {
		off := -1
		from := 0
		for _ in 0 ..= w.nth {
			i := strings.index(s[from:], w.needle)
			if i < 0 {
				off = -1
				break
			}
			off = from + i
			from = off + 1
		}
		if !testing.expectf(t, off >= 0, "%q #%d not found", w.needle, w.nth, loc = loc) {
			continue
		}
		for b in off ..< off + len(w.needle) {
			if got := kind_at(spans, b); got != w.kind {
				testing.expectf(t, false, "%v %q #%d byte %d: got %v, want %v", lang, w.needle, w.nth, b - off, got, w.kind, loc = loc)
				break
			}
		}
	}
}

@(test)
test_json :: proc(t: ^testing.T) {
	check_file(t, "sample.json", .Json, {
		{`"name"`, 0, .Property}, // keys are properties...
		{`"demo-tool"`, 0, .String}, // ...values are strings
		{`"key"`, 0, .Property},
		{`"key"`, 1, .String}, // the same text as a value
		{"2", 0, .Number},
		{"-1.5e3", 0, .Number},
		{"true", 0, .Constant},
		{"false", 0, .Constant},
		{"null", 0, .Constant},
		{`\\`, 0, .Escape},
		{`\u`, 0, .Escape}, // upstream: the escape token is "\u"; its 4 hex digits are string text
		{`"local"`, 0, .Property}, // nested object key
		{`"--port"`, 0, .String}, // array item
		{"1", 1, .Number},
	})
}

@(test)
test_go_mod :: proc(t: ^testing.T) {
	check_file(t, "go.mod", .Go_Mod, {
		{"// A generic module file for tests.", 0, .Comment},
		{"module", 1, .Keyword}, // #0 is in the comment
		{"go", 0, .Keyword}, // the directive (#1 is in "go1.22.4")
		{"1.22", 0, .String},
		{"toolchain", 0, .Keyword},
		{"require", 0, .Keyword},
		{"v1.2.3", 0, .String},
		{"// indirect", 0, .Comment},
		{"replace", 0, .Keyword},
		{"=>", 0, .Operator},
		{"exclude", 0, .Keyword},
		{"retract", 0, .Keyword},
		{"example.com/demo", 0, .Plain}, // module paths stay plain upstream
	})
}

@(test)
test_toml :: proc(t: ^testing.T) {
	check_file(t, "sample.toml", .Toml, {
		{"# Größe: a comment with UTF-8", 0, .Comment},
		{"title", 0, .Property},
		{`"demo"`, 0, .String},
		{"3", 0, .Number},
		{"0.5", 0, .Number},
		{"true", 0, .Constant},
		{"1979-05-27T07:32:00Z", 0, .Escape}, // dates: @string.special
		{"package", 0, .Type}, // table header
		{"name", 0, .Property},
		{`"quoted key"`, 0, .Property},
		{"'literal'", 0, .String},
		{"dotted", 0, .Property},
		{"key", 1, .Property}, // dotted.key (#0 is in "quoted key")
		{"dependencies", 0, .Type}, // [dependencies.serde]
		{"serde", 0, .Type},
		{`"derive"`, 0, .String},
		{"bin", 0, .Type}, // [[bin]]
		{"[[", 0, .Punctuation},
		{"a", 2, .Property}, // inline table key (#0, #1 in "title", "package")
		{"=", 0, .Operator},
	})
}

@(test)
test_just :: proc(t: ^testing.T) {
	check_file(t, "sample.just", .Just, {
		{"# Größe: build helpers", 0, .Comment},
		{"set", 0, .Keyword},
		{"shell", 0, .Keyword},
		{`"bash"`, 0, .String},
		{"version", 0, .Constant}, // variable definition
		{":=", 0, .Operator},
		{`"1.2.3"`, 0, .String},
		{"env_var_or_default", 0, .Function},
		{"alias", 0, .Keyword},
		{"group", 0, .Attribute},
		{"build", 1, .Function}, // the recipe an alias points to (#0 is in the comment)
		{"build", 2, .Function}, // the recipe name
		{"mode", 0, .Plain}, // parameter
		{"check", 0, .Function}, // dependency
		{"{{", 0, .Markup}, // interpolation
		{"mode", 1, .Constant}, // a variable inside {{ }}
		{"}}", 0, .Markup},
		{"version", 1, .Constant},
		{"cargo build --profile ", 0, .Plain}, // recipe bodies (shell) are not highlighted
	})
}

@(test)
test_config_detection :: proc(t: ^testing.T) {
	testing.expect_value(t, language_for_path("x/.tool.json"), Language.Json) // dot-prefixed
	testing.expect_value(t, language_for_path(".settings.local.json"), Language.Json)
	testing.expect_value(t, language_for_path("data/A.JSON"), Language.Json)
	testing.expect_value(t, language_for_path(".json"), Language.None)
	testing.expect_value(t, language_for_path("go.mod"), Language.Go_Mod)
	testing.expect_value(t, language_for_path("apps/go.mod"), Language.Go_Mod)
	testing.expect_value(t, language_for_path("kernel.mod"), Language.None) // not every .mod
	testing.expect_value(t, language_for_path("go.mod.bak"), Language.None)
	testing.expect_value(t, language_for_path("go.sum"), Language.None)
	testing.expect_value(t, language_for_path("Cargo.toml"), Language.Toml)
	testing.expect_value(t, language_for_path(".cargo/config.toml"), Language.Toml)
	testing.expect_value(t, language_for_path("Cargo.lock"), Language.Toml)
	testing.expect_value(t, language_for_path("yarn.lock"), Language.None) // not every .lock
	testing.expect_value(t, language_for_path("uv.lock"), Language.Toml) // TOML too (see test_lockfiles)
	testing.expect_value(t, language_for_path("justfile"), Language.Just)
	testing.expect_value(t, language_for_path("tools/Justfile"), Language.Just)
	testing.expect_value(t, language_for_path(".justfile"), Language.Just)
	testing.expect_value(t, language_for_path("ci.just"), Language.Just)
	testing.expect_value(t, language_for_path("justfile.txt"), Language.None)
	// A justfile has no extension, but its #! line (if any) must not win over its name.
	testing.expect_value(t, language_for_file("justfile", transmute([]u8)string("#!/usr/bin/env just --justfile\n")), Language.Just)
	for l in ([]struct {
		fence: string,
		lang:  Language,
	}{{"json", .Json}, {"toml", .Toml}, {"just", .Just}, {"justfile", .Just}, {"gomod", .Go_Mod}, {"go.mod", .Go_Mod}, {"jsonc", .Json}}) {
		testing.expectf(t, language_for_fence(l.fence) == l.lang, "fence %q: got %v", l.fence, language_for_fence(l.fence))
	}
}

// Fenced JSON, TOML, and Just in Markdown use their own colors.
@(test)
test_config_fences :: proc(t: ^testing.T) {
	md := "# Config\n\n```json\n{\"port\": 8080}\n```\n\n```toml\n[server]\nport = 8080\n```\n\n```just\nrun:\n    echo {{port}}\n```\n\n```go.mod\nmodule example.com/x\n```\n"
	check_text(t, md, .Markdown, {
		{`"port"`, 0, .Property},
		{"8080", 0, .Number},
		{"server", 0, .Type},
		{"port", 1, .Property}, // the TOML key (#0 is the JSON key, #2 the Just variable)
		{"port", 2, .Constant},
		{"run", 0, .Function},
		{"{{", 0, .Markup},
		{"module", 0, .Keyword},
	})
}

// gs in a justfile lists its recipes (JSON, go.mod, and TOML have no symbol list).
@(test)
test_just_symbols :: proc(t: ^testing.T) {
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	text, err := os.read_entire_file(#directory + "/testdata/sample.just", context.allocator)
	testing.expect(t, err == nil)
	defer delete(text)
	list, ok := symbols(&ctx, text, .Just, context.temp_allocator)
	testing.expect(t, ok)
	names: [dynamic]string
	names.allocator = context.temp_allocator
	for s in list {
		append(&names, string(text[s.name_start:s.name_end]))
	}
	testing.expect_value(t, strings.join(names[:], " ", context.temp_allocator), "build check test")
	testing.expect(t, !symbols_supported(.Json) && !symbols_supported(.Toml) && !symbols_supported(.Go_Mod))
}

// YAML: keys, strings, numbers, booleans, null, comments, anchors, tags; .yaml, .yml,
// Podfile.lock, and the fences.
@(test)
test_yaml :: proc(t: ^testing.T) {
	src := `# deploy settings
name: "web app"
replicas: 3
ratio: 0.5
enabled: true
backup: null
defaults: &base
  region: eu-west
service:
  <<: *base
  tags: [api, 'v2']
  script: |
    make test
when: !!str 2024
`
	check_text(t, src, .Yaml, {
		{"# deploy settings", 0, .Comment},
		{"name", 0, .Property},
		{`"web app"`, 0, .String},
		{"3", 0, .Number},
		{"0.5", 0, .Number},
		{"true", 0, .Constant},
		{"null", 0, .Constant},
		{"base", 0, .Attribute}, // the anchor
		{"region", 0, .Property},
		{"eu-west", 0, .String},
		{"base", 1, .Attribute}, // the alias
		{"api", 0, .String},
		{"'v2'", 0, .String},
		{"make test", 0, .String},
		{"!!str", 0, .Type},
	})
	for name in ([]string{"a.yaml", "b.yml", "ci/Deploy.YML", "Podfile.lock", "ios/Podfile.lock", "pnpm-lock.yaml"}) {
		testing.expectf(t, language_for_path(name) == .Yaml, "%s", name)
	}
	testing.expect(t, language_for_fence("yaml") == .Yaml && language_for_fence("yml") == .Yaml)
	testing.expect(t, language_for_path("yarn.lock") == .None)
}

// Make: targets as functions (not .PHONY), variables, functions and conditionals,
// comments; Makefile, makefile, GNUmakefile, .mk, and the fences.
@(test)
test_make :: proc(t: ^testing.T) {
	src := "# build the app\nCC ?= cc\nSRCS := $(wildcard src/*.c)\n.PHONY: all clean\n\nall: app\n\napp: $(SRCS)\n\t$(CC) -o $@ $^\n\nifeq ($(DEBUG),1)\nCFLAGS += -g\nendif\n\nclean:\n\trm -f app\n"
	check_text(t, src, .Make, {
		{"# build the app", 0, .Comment},
		{"CC", 0, .Constant},
		{"?=", 0, .Operator},
		{"wildcard", 0, .Keyword},
		{".PHONY", 0, .Constant}, // a special target keeps the upstream color
		{"all", 1, .Function}, // the rule `all:` (the first `all` is a .PHONY prerequisite)
		{"app", 2, .Function}, // #0 is in the comment, #1 a prerequisite
		{"ifeq", 0, .Keyword},
		{"endif", 0, .Keyword},
		{"clean", 1, .Function},
	})
	for name in ([]string{"Makefile", "makefile", "GNUmakefile", "sub/Makefile", "rules.mk", "x/defs.MK"}) {
		testing.expectf(t, language_for_path(name) == .Make, "%s", name)
	}
	testing.expect(t, language_for_fence("make") == .Make && language_for_fence("makefile") == .Make && language_for_fence("mk") == .Make)
	testing.expect(t, language_for_path("Makefile.am") == .None && language_for_path("CMakeLists.txt") == .None)
}

// g s and folds: YAML keys (sections and values, nested under their parents) and Make
// targets, variables, and define blocks, without the special targets.
@(test)
test_yaml_make_symbols :: proc(t: ^testing.T) {
	ctx: Symbol_Context
	defer symbol_context_destroy(&ctx)
	list :: proc(ctx: ^Symbol_Context, src: string, lang: Language) -> string {
		syms, ok := symbols(ctx, transmute([]u8)src, lang, context.temp_allocator)
		if !ok {
			return "failed"
		}
		b := strings.builder_make(context.temp_allocator)
		for s, i in syms {
			if i > 0 {
				strings.write_string(&b, " ")
			}
			parent := "-" if s.parent < 0 else src[syms[s.parent].name_start:syms[s.parent].name_end]
			fmt.sbprintf(&b, "%s:%v<%s", src[s.name_start:s.name_end], s.kind, parent)
		}
		return strings.to_string(b)
	}
	yaml := "name: CI\non:\n  push:\n    branches: [main]\njobs:\n  build:\n    steps:\n      - run: make\n\"quoted\": 1\nempty:\n"
	testing.expect_value(t, list(&ctx, yaml, .Yaml), "name:Variable<- on:Module<- push:Module<on branches:Variable<push jobs:Module<- build:Module<jobs steps:Module<build run:Variable<steps \"quoted\":Variable<- empty:Variable<-")
	// A key whose block mapping has an anchor or a tag matches the section and the value
	// pattern: one symbol, the first match (the TypeScript variable-to-function rule in
	// collect_symbols does not apply).
	testing.expect_value(t, list(&ctx, "base: &b\n  x: 1\nbox: !t\n  y: 2\n", .Yaml), "base:Module<- x:Variable<base box:Module<- y:Variable<box")
	make := "CC ?= cc\n.PHONY: all\nall build: app\n\t$(CC) main.c\n\ndefine greet\n\techo hi\nendef\n%.o: %.c\n\tcc -c $<\n"
	testing.expect_value(t, list(&ctx, make, .Make), "CC:Variable<- all:Function<- build:Function<- greet:Macro<- %.o:Function<-")
}

// Selection: vif / vaf on a Make rule (its recipe), vic / vac on a YAML key with a block
// value (its value), the S picker's nodes, and via / vaa on a YAML flow list item.
@(test)
test_yaml_make_select :: proc(t: ^testing.T) {
	pick :: proc(src: string, lang: Language, obj: Text_Object, inner: bool) -> string {
		at := strings.index(src, "‸")
		s, _ := strings.replace(src, "‸", "", 1, context.temp_allocator)
		text := transmute([]u8)s
		tree := select_parse(text, lang)
		defer ts_tree_delete(tree)
		r, res := object_range(tree, lang, text, at, at + 1, obj, inner)
		return strings.clone(s[r.start:r.end], context.temp_allocator) if res == .Found else fmt.tprintf("<%v>", res)
	}
	mk := "all: app\n\napp: main.c\n\tcc -o ap‸p main.c\n\tstrip app\n\nclean:\n\trm -f app\n"
	testing.expect_value(t, pick(mk, .Make, .Function, true), "cc -o app main.c\n\tstrip app")
	testing.expect_value(t, pick(mk, .Make, .Function, false), "app: main.c\n\tcc -o app main.c\n\tstrip app")
	testing.expect_value(t, pick("all: ap‸p\n", .Make, .Function, false), "all: app")
	yml := "jobs:\n  build:\n    runs-on: ubu‸ntu\n    tags: [a, b]\n"
	testing.expect_value(t, pick(yml, .Yaml, .Class, true), "runs-on: ubuntu\n    tags: [a, b]")
	testing.expect_value(t, pick(yml, .Yaml, .Class, false), "build:\n    runs-on: ubuntu\n    tags: [a, b]")
	testing.expect_value(t, pick("tags: [a, b‸b, c]\n", .Yaml, .Argument, false), "bb, ")
	testing.expect(t, object_supported(.Yaml, .Class) && !object_supported(.Yaml, .Function))
	testing.expect(t, object_supported(.Make, .Function) && !object_supported(.Make, .Class))
	text := transmute([]u8)string("x:\n  y: [1, 2]\n")
	tree := select_parse(text, .Yaml)
	defer ts_tree_delete(tree)
	nodes := make([dynamic]Syntax_Range, context.temp_allocator)
	at := strings.index(string(text), "1")
	enclosing_ranges(tree, text, at, at + 1, &nodes)
	testing.expect(t, len(nodes) >= 3 && string(text[nodes[0].start:nodes[0].end]) == "1")
}
