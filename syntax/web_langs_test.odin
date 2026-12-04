package syntax

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// JavaScript, TypeScript, TSX, HTML, CSS, and lock files: added through
// syntax/languages.manifest only.

@(private = "file")
Want :: struct {
	needle: string,
	nth:    int, // which occurrence of `needle`
	kind:   Kind, // every byte of it has this kind
}

@(private = "file")
file_text :: proc(name: string) -> string {
	data, err := os.read_entire_file(fmt.tprintf("%s/testdata/%s", #directory, name), context.temp_allocator)
	if err != nil {
		panic(fmt.tprintf("cannot read %s", name))
	}
	return string(data)
}

@(private = "file")
check :: proc(t: ^testing.T, s: string, lang: Language, want: []Want, loc := #caller_location) {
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
test_javascript :: proc(t: ^testing.T) {
	check(t, file_text("sample.js"), .Javascript, {
		{"// Größe: a comment with UTF-8", 0, .Comment},
		{"import", 0, .Keyword},
		{`"node:fs"`, 0, .String},
		{"MAX_ITEMS", 0, .Constant},
		{"16", 0, .Number},
		{"class", 0, .Keyword},
		{"Store", 0, .Type},
		{"Base", 0, .Type},
		{"constructor", 0, .Function}, // method definition
		{"this", 0, .Constant},
		{"name", 1, .Property}, // this.name (#0 is the parameter)
		{"load", 0, .Function},
		{"await", 0, .Keyword},
		{"readFile", 1, .Function}, // a call
		{"parse", 0, .Function},
		{"null", 0, .Constant},
		{"greet", 0, .Function},
		{"console", 0, .Constant}, // builtin
		{"log", 0, .Function},
		{"`hi ", 0, .String},
		{"${", 0, .Markup},
		{"a+b", 0, .Escape}, // regex
		{"3.5", 0, .Number},
		{"true", 0, .Constant},
		{"Panel", 0, .Type}, // JSX component (capitalized)
		{"title", 0, .Attribute}, // JSX attribute
	})
}

@(test)
test_typescript :: proc(t: ^testing.T) {
	check(t, file_text("sample.ts"), .Typescript, {
		{"// Größe: a comment with UTF-8", 0, .Comment},
		{"type", 0, .Keyword},
		{"Config", 0, .Type},
		{"interface", 0, .Keyword},
		{"Point", 0, .Type},
		{"readonly", 0, .Keyword},
		{"label", 0, .Property},
		{"number", 0, .Type}, // predefined type
		{"Id", 0, .Type},
		{"enum", 0, .Keyword},
		{"area", 0, .Function}, // JavaScript patterns still apply
		{"T", 1, .Type}, // <T extends ...> (#0 is in "UTF-8")
		{"extends", 0, .Keyword},
		{"2", 0, .Number},
		{`"héllo"`, 0, .String},
		{"return", 0, .Keyword},
		{"abstract", 0, .Keyword},
		{"implements", 0, .Keyword},
		{"private", 0, .Keyword},
		{"Map", 0, .Type},
		{"boolean", 0, .Type},
		{"new", 0, .Keyword},
	})
}

@(test)
test_tsx :: proc(t: ^testing.T) {
	check(t, file_text("sample.tsx"), .Tsx, {
		{"type", 0, .Keyword},
		{"Props", 0, .Type},
		{"string", 0, .Type},
		{"useState", 1, .Function},
		{"boolean", 0, .Type},
		{"false", 0, .Constant},
		{"div", 0, .Namespace}, // JSX tag (tags are colored like namespaces)
		{"className", 0, .Attribute},
		{`"panel"`, 0, .String},
		{"onClick", 0, .Attribute},
		{"setOpen", 1, .Function},
	})
}

@(test)
test_html :: proc(t: ^testing.T) {
	check(t, file_text("sample.html"), .Html, {
		{"<!DOCTYPE html", 0, .Constant},
		{"<!-- Größe: a comment with UTF-8 -->", 0, .Comment},
		{"html", 1, .Namespace}, // the <html> tag
		{"lang", 0, .Attribute},
		{"en", 1, .String}, // lang="en" (#0 is in "comment")
		{"meta", 0, .Namespace},
		{"href", 0, .Attribute},
		{"/docs", 0, .String},
		{"data-id", 0, .Attribute},
		{"<", 2, .Punctuation},
		// <style>: CSS colors.
		{"card", 0, .Type},
		{"color", 0, .Property},
		{"ff0000", 0, .Escape},
		{"margin", 0, .Property},
		// <script>: JavaScript colors.
		{"const", 0, .Keyword},
		{"function", 0, .Keyword},
		{"go", 1, .Function}, // function go() (#0 is in onclick="go()")
		{"console", 0, .Constant},
		{`"go"`, 0, .String},
		// Attribute values are strings: onclick and style="..." are not parsed inside.
		{"go()", 0, .String},
		{"color: red", 0, .String},
		{"Docs", 0, .Plain}, // element text
	})
}

@(test)
test_css :: proc(t: ^testing.T) {
	check(t, file_text("sample.css"), .Css, {
		{"/* Größe: a comment with UTF-8 */", 0, .Comment},
		{"@import", 0, .Keyword},
		{"url", 0, .Function},
		{`"base.css"`, 0, .String},
		{"@media", 0, .Keyword},
		{"max-width", 0, .Property},
		{"600", 0, .Number},
		{"px", 0, .Type}, // unit
		{"card", 0, .Type}, // .card: a selector, not a property
		{"h1", 0, .Namespace}, // tag selector
		{"main", 0, .Type}, // #main
		{"hover", 0, .Attribute}, // pseudo-class
		{"before", 0, .Attribute}, // pseudo-element
		{"color", 0, .Property},
		{"ff0000", 0, .Escape},
		{"!important", 0, .Keyword},
		{`"Inter"`, 0, .String},
		{"--gap", 0, .Constant}, // custom property
		{"var", 0, .Function},
		{"--gap", 1, .Constant},
		{"calc", 0, .Function},
		{"@keyframes", 0, .Keyword},
		{"from", 0, .Keyword},
		{"type", 0, .Attribute}, // input[type="text"]
		{`"text"`, 0, .String},
		{"rgb", 0, .Function},
	})
}

// Lock files are a role, not a format: each name maps to the format it is written in,
// or stays plain.
@(test)
test_lockfiles :: proc(t: ^testing.T) {
	cases := []struct {
		path: string,
		lang: Language,
	} {
		{"Cargo.lock", .Toml},
		{"uv.lock", .Toml},
		{"sub/poetry.lock", .Toml},
		{"package-lock.json", .Json},
		{"npm-shrinkwrap.json", .Json},
		{"composer.lock", .Json},
		{"flake.lock", .Json},
		{"Pipfile.lock", .Json},
		{"deno.lock", .Json},
		{"Package.resolved", .Json},
		{"bun.lock", .Json}, // JSONC
		{"bun.lockb", .None}, // binary
		{"yarn.lock", .None},
		{"pnpm-lock.yaml", .Yaml},
		{"Gemfile.lock", .None},
		{"Podfile.lock", .Yaml},
		{"mix.lock", .None},
		{"other.lock", .None},
		{"x.jsonc", .Json},
	}
	for c in cases {
		testing.expectf(t, language_for_path(c.path) == c.lang, "%s: got %v, want %v", c.path, language_for_path(c.path), c.lang)
	}

	// bun.lock style JSONC: trailing commas do not cost key and value colors.
	jsonc := `{
  // comment
  "lockfileVersion": 1,
  "workspaces": {
    "": {
      "name": "demo",
      "dependencies": {
        "left-pad": "^1.3.0",
      },
    },
  },
  "packages": {
    "left-pad": ["left-pad@1.3.0", "", {}, "sha512-abc"],
  },
}
`
	check(t, jsonc, .Json, {
		{"// comment", 0, .Comment},
		{`"lockfileVersion"`, 0, .Property},
		{"1", 0, .Number},
		{`"name"`, 0, .Property},
		{`"demo"`, 0, .String},
		{`"left-pad"`, 0, .Property},
		{`"^1.3.0"`, 0, .String},
		{`"packages"`, 0, .Property}, // after a trailing comma
		{`"left-pad"`, 1, .Property},
		{`"sha512-abc"`, 0, .String},
	})

	// uv.lock / poetry.lock style TOML.
	toml := `version = 1
requires-python = ">=3.12"

[[package]]
name = "demo"
version = "0.1.0"
source = { editable = "." }
dependencies = [
    { name = "httpx" },
]
`
	check(t, toml, .Toml, {
		{"version", 0, .Property},
		{"1", 0, .Number},
		{`">=3.12"`, 0, .String},
		{"package", 0, .Type},
		{"editable", 0, .Property},
		{`"httpx"`, 0, .String},
	})
}

@(test)
test_web_detection :: proc(t: ^testing.T) {
	paths := []struct {
		path: string,
		lang: Language,
	} {
		{"app.js", .Javascript},
		{"esm.mjs", .Javascript},
		{"cfg.cjs", .Javascript},
		{"View.jsx", .Javascript},
		{"main.ts", .Typescript},
		{"types.d.ts", .Typescript},
		{"x.mts", .Typescript},
		{"x.cts", .Typescript},
		{"App.tsx", .Tsx},
		{"index.html", .Html},
		{"old.HTM", .Html},
		{"site.css", .Css},
		{"style.scss", .None}, // SCSS is not CSS
		{"x.vue", .None},
	}
	for p in paths {
		testing.expectf(t, language_for_path(p.path) == p.lang, "%s: got %v", p.path, language_for_path(p.path))
	}
	fences := []struct {
		name: string,
		lang: Language,
	} {
		{"javascript", .Javascript},
		{"js", .Javascript},
		{"jsx", .Javascript},
		{"typescript", .Typescript},
		{"ts", .Typescript},
		{"tsx", .Tsx},
		{"html", .Html},
		{"css", .Css},
		{"jsonc", .Json},
		{"scss", .None},
	}
	for f in fences {
		testing.expectf(t, language_for_fence(f.name) == f.lang, "fence %s: got %v", f.name, language_for_fence(f.name))
	}
	md := "```ts\nconst n: number = 1;\n```\n\n```html\n<b class=\"x\">hi</b>\n```\n\n```css\n.a { color: red; }\n```\n"
	check(t, md, .Markdown, {
		{"const", 0, .Keyword},
		{"number", 0, .Type},
		{"b", 1, .Namespace}, // <b> (#0 is in "number")
		{"class", 0, .Attribute},
		{"a", 1, .Type}, // .a (#0 is in "class")
		{"color", 0, .Property},
	})
}

// TypeScript and TSX symbols: one query for both grammars. Interface and abstract
// methods are methods; a file-level variable holding a function is a function; locals
// and fields are not listed.
@(test)
test_typescript_symbols :: proc(t: ^testing.T) {
	testing.expect(t, symbols_supported(.Typescript) && symbols_supported(.Tsx) && !symbols_supported(.Javascript))
	testing.expect_value(t, sym_file("sample.ts", .Typescript), `Interface Point<- 
Type Id<- 
Enum Mode<- 
Function area<- <T extends Point>(p: T, scale: number = 2): number
Class Shape<- 
`)
	testing.expect_value(t, sym_file("sample.tsx", .Tsx), `Type Props<- 
Function Panel<- ({title}: Props)
`)
	src := `export const LIMIT = 3, other = 4;
let [a, b] = pair();
export const scale = (n: number): number => n * LIMIT;
const twice = x => x * 2;
declare const env: string;
export declare const VERSION: string;
interface Store { get(key: string): number; size: number }
abstract class Base<T> {
  abstract load(): T;
  constructor(private readonly r: number) {}
  get radius() { return this.r; }
}
namespace Geo { export function dist() {} }
function over(a: string): void;
function over(a: any) { const inner = () => 1; }
`
	testing.expect_value(t, sym_dump(src, .Typescript), `Variable LIMIT<- 
Variable other<- 
Function scale<- (n: number): number
Function twice<- x
Variable env<- 
Variable VERSION<- 
Interface Store<- 
Method get<Store (key: string): number
Class Base<- 
Method load<Base (): T
Method constructor<Base (private readonly r: number)
Method radius<Base ()
Module Geo<- 
Function dist<Geo ()
Function over<- (a: string): void
Function over<- (a: any)
`)
}
