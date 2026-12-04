package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../syntax"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
put :: proc(e: ^Env, rel, data: string) {
	if i := strings.last_index_byte(rel, '/'); i >= 0 {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", e.dir, rel[:i]))
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", e.dir, rel), data)
}

@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-guses-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		put(e, files[i], files[i + 1])
	}
	state, out, errout, _ := process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.allocator)
	delete(out)
	delete(errout)
	_ = state
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 20, 100, 30)
	until(e, proc(app: ^App) -> bool {return app.files_done && app.watch_started})
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

// Ticks until `pred` holds, for at most 20 s (a bound for a hang, not a delay).
@(private = "file")
until :: proc(e: ^Env, pred: proc(app: ^App) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 20 {
		app_tick(&e.app)
		if pred(&e.app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	fmt.eprintfln("%v: condition not reached in 20 s", loc)
	return false
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
index_of :: proc{index_of_app, index_of_doc}

@(private = "file")
index_of_app :: proc(app: ^App, word: string) -> int {
	return strings.index(string(app.doc.text), word)
}

@(private = "file")
index_of_doc :: proc(d: ^Document, word: string) -> int {
	return strings.index(string(d.text), word)
}

@(private = "file")
cursor_on :: proc(app: ^App, word: string) {
	i := strings.index(string(app.doc.text), word)
	assert(i >= 0, word)
	app.view.cursor = i
	app.view.want_col = visual_col(app.doc, i)
}

// gR at `word` in the open file, then wait until the search is complete.
@(private = "file")
g_R :: proc(e: ^Env, word: string, loc := #caller_location) -> bool {
	cursor_on(&e.app, word)
	type(&e.app, "gR")
	return until(e, proc(app: ^App) -> bool {return app.mode == .Project_Uses && puses_idle(app)}, loc)
}

// "tag path:line: label" per row.
@(private = "file")
rows :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< puses_match_count(app) {
		path, r := puses_row(app, i)
		fmt.sbprintf(&b, "%s %s:%d: %s\n", "member" if r.member else "use", path, r.line + 1, r.label)
	}
	return strings.to_string(b)
}

@(private = "file", thread_local)
want_row: string

@(private = "file")
has_row :: proc(app: ^App) -> bool {
	return puses_idle(app) && strings.contains(rows(app), want_row)
}

@(private = "file")
lacks_row :: proc(app: ^App) -> bool {
	return puses_idle(app) && !strings.contains(rows(app), want_row)
}

@(private = "file")
at :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return fmt.tprintf("%s:%d: %s", d.path, l + 1, string(d.text[app.view.cursor:line_end(d, l)]))
}

ORIGIN_GO :: `package app

func Run() int { return 1 }

func Main() {
	Run()
	n := Run() + RunAll()
	_ = n
}

func Shadow() {
	Run := 2
	_ = Run
}
`

OTHER_GO :: `package other

import "app"

// Run is mentioned in a comment.
func Use() {
	app.Run()
	s := "Run in a string"
	_ = s
	RunAll()
}

type T struct{}

func (t T) Run() {}
`

// gR lists the uses of a name in every listed file of the same language, with no
// declarations, comments, strings, longer names, or shadowed locals; ignored, other
// language, binary, and too large files are out. Enter and a click jump and push one
// jump; Ctrl-O returns; Esc closes without moving.
@(test)
test_project_uses :: proc(t: ^testing.T) {
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, "package big\n\nfunc F() { Run() }\n")
	for strings.builder_len(big) <= syntax.MAX_BYTES {
		strings.write_string(&big, "// padding padding padding padding padding padding padding\n")
	}
	e: Env
	setup(t, &e, {
		".gitignore", "build/\n",
		"app/app.go", ORIGIN_GO,
		"other/other.go", OTHER_GO,
		"third/third.go", "package third\n\nfunc G() {\n\tfor i := 0; i < 2; i++ {\n\t\tRun()\n\t}\n}\n",
		"build/gen.go", "package gen\n\nfunc H() { Run() }\n",
		"lib/x.rs", "fn x() { Run(); }\n",
		"bin.go", "package b\nfunc B() { Run() }\x00\n",
		"big.go", strings.to_string(big),
		"notes.md", "Run\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "app/app.go"))
	app.mode = .Normal
	jumps := len(app.jumps)

	testing.expect(t, g_R(&e, "Run() int"))
	testing.expect_value(t, rows(app), `use app/app.go:6: Run()
use app/app.go:7: n := Run() + RunAll()
member other/other.go:7: app.Run()
use third/third.go:5: Run()
`)
	scope, read, skipped := puses_coverage(app)
	testing.expect_value(t, scope, 5) // app, other, third, bin, big (build/ is ignored)
	testing.expect_value(t, read, 3)
	testing.expect_value(t, skipped, 2) // binary, over 8 MiB
	testing.expect(t, strings.contains(puses_title(app), "4 candidate uses of Run in 3 files"))
	testing.expect_value(t, len(app.jumps), jumps)

	// Enter on a row in another file: one jump; Ctrl-O comes back.
	handle_event(app, Key.Down)
	handle_event(app, Key.Down)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, at(app), "other/other.go:7: Run()")
	testing.expect_value(t, len(app.jumps), jumps + 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "app/app.go")
	testing.expect_value(t, app.view.cursor, index_of(app, "Run() int"))

	// A click on a row: the same.
	testing.expect(t, g_R(&e, "Run() int"))
	testing.expect(t, panel_click(app, 3))
	testing.expect_value(t, at(app), "third/third.go:5: Run()")
	// One new jump (after Ctrl-O, the places ahead were dropped): from where gR ran.
	testing.expect_value(t, app.jump_pos, len(app.jumps))
	testing.expect_value(t, app.jumps[len(app.jumps) - 1].doc.path, "app/app.go")
	testing.expect_value(t, app.jumps[len(app.jumps) - 1].view.cursor, index_of(app.jumps[len(app.jumps) - 1].doc, "Run() int"))
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "app/app.go")

	// Esc: no move, no jump.
	jumps = len(app.jumps)
	testing.expect(t, g_R(&e, "Run() int"))
	here := app.view
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "app/app.go")
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect_value(t, app.view, here)

	// From a use: the same list. From a member use (app.Run in other.go): member uses
	// only.
	testing.expect(t, g_R(&e, "Run()\n"))
	testing.expect_value(t, puses_match_count(app), 4)
	handle_event(app, Key.Escape)
	testing.expect(t, open_path(app, "other/other.go"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "Run()\n\ts :="))
	testing.expect_value(t, rows(app), "member other/other.go:7: app.Run()\n")
	handle_event(app, Key.Escape)

	// A local: no project search; gr still lists the uses in this file.
	testing.expect(t, open_path(app, "app/app.go"))
	app.mode = .Normal
	cursor_on(app, "Run := 2")
	type(app, "gR")
	until(&e, proc(app: ^App) -> bool {return !app.nav.pending})
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, strings.has_prefix(app.message, "gR: Run is local here"))
	cursor_on(app, "Run() int")
	type(app, "gr")
	until(&e, proc(app: ^App) -> bool {return !app.nav.pending})
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, len(app.nav.locs), 2)
}

// While the list is open: an edit adds and moves uses, a new file is searched, a
// removed one dropped, a new ignore rule applied. A jump to a row whose file changed
// after it was read lands on the name, not on the old offset.
@(test)
test_project_uses_updates :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"a.go", "package a\n\nfunc Load() {}\n",
		"b.go", "package a\n\nfunc B() { Load() }\n",
		"c.go", "package a\n\nfunc C() { Load() }\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.go"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "Load"))
	testing.expect_value(t, puses_match_count(app), 2)

	// An agent edit: two more uses, three lines lower.
	put(&e, "b.go", "package a\n\n// moved\n\n\nfunc B() {\n\tLoad()\n\tLoad()\n}\n")
	want_row = "use b.go:8: Load()"
	testing.expect(t, until(&e, has_row))
	want_row = "use b.go:3:"
	testing.expect(t, until(&e, lacks_row))

	// A new file, a removed file, an ignored file.
	put(&e, "d.go", "package a\n\nfunc D() { Load() }\n")
	want_row = "use d.go:3:"
	testing.expect(t, until(&e, has_row))
	_ = os.remove(fmt.tprintf("%s/c.go", e.dir))
	want_row = "c.go"
	testing.expect(t, until(&e, lacks_row))
	put(&e, ".gitignore", "d.go\n")
	want_row = "d.go"
	testing.expect(t, until(&e, lacks_row))
	testing.expect_value(t, puses_match_count(app), 2)

	// The file changes after the rows were made, and no tick ran since: Enter reads the
	// new text and goes to the name nearest the row's line.
	put(&e, "b.go", "package a\n\n// one\n// two\n\n\n\nfunc B() {\n\tLoad()\n\tLoad()\n}\n")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, at(app), "b.go:9: Load()")
}

// Results are used only for the open search and the newest request of a path: an old
// search, an older version, a file no longer queued, and results after Esc are dropped.
@(test)
test_project_uses_stale_results :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, ".")
	defer app_destroy(&app)
	pu := &app.puses
	pu.search = 7
	pu.name = strings.clone("Name")
	pu.origin = strings.clone("a.go")
	file :: proc(path: string, line: int) -> ^Uses_File {
		context.allocator = runtime.heap_allocator() // as on a worker thread
		f := new(Uses_File)
		f.path = strings.clone(path)
		f.rows = make([]Use_Row, 1)
		f.rows[0] = {line = line, label = "Name()"}
		return f
	}
	result :: proc(path: string, gen, search: u64, f: ^Uses_File) -> Uses_Result {
		return {path = strings.clone(path, runtime.heap_allocator()), gen = gen, search = search, read = .Read, file = f}
	}
	old := puses_request(pu, "b.go")
	newer := puses_request(pu, "b.go")
	defer delete(old.path, runtime.heap_allocator())
	defer delete(newer.path, runtime.heap_allocator())

	puses_merge(&app, {result("b.go", newer.gen, 7, file("b.go", 2))})
	puses_merge(&app, {result("b.go", old.gen, 7, file("b.go", 1))})
	testing.expect_value(t, puses_match_count(&app), 1)
	_, r := puses_row(&app, 0)
	testing.expect_value(t, r.line, 2)

	// Another search, and a path that is not queued.
	again := puses_request(pu, "b.go")
	defer delete(again.path, runtime.heap_allocator())
	puses_merge(&app, {result("b.go", again.gen, 6, file("b.go", 3))})
	puses_merge(&app, {result("c.go", 99, 7, file("c.go", 4))})
	testing.expect_value(t, puses_match_count(&app), 1)
	_, r = puses_row(&app, 0)
	testing.expect_value(t, r.line, 2)

	// After the list closed, nothing comes back.
	puses_end(&app)
	puses_merge(&app, {result("b.go", again.gen, 7, file("b.go", 5))})
	testing.expect_value(t, puses_match_count(&app), 0)
	testing.expect_value(t, len(pu.files), 0)
}

@(test)
test_word_offsets :: proc(t: ^testing.T) {
	text := transmute([]u8)string("Run RunAll xRun Run_ Run() é_Run $Run")
	got := word_offsets(text, "Run", context.temp_allocator)
	testing.expect_value(t, len(got), 3)
	if len(got) == 3 {
		testing.expect_value(t, got[0], 0)
		testing.expect_value(t, got[1], 21)
		testing.expect_value(t, got[2], 35)
	}
}

// gR for Swift and Kotlin: a property is used as p.label and, in extensions in other
// files, as a plain name; a parameter of that name shadows it. Only files of the same
// language are searched.
@(test)
test_project_uses_swift_kotlin :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"ios/Point.swift", "struct Point {\n    var label: String\n    func describe() -> String { label }\n}\n",
		"ios/Point+Debug.swift", "extension Point {\n    func debug() -> String { \"[\\(label)]\" }\n}\nfunc show(p: Point) -> String { p.label + p.describe() }\nfunc other(label: String) -> String { label }\n",
		"android/Point.kt", "class Point(val label: String) {\n    fun describe() = label\n}\n",
		"android/Ext.kt", "fun Point.debug() = \"[$label]\"\nfun show(p: Point) = p.label + p.describe()\nfun other(label: String) = label\n",
	})
	defer teardown(&e)
	app := &e.app

	testing.expect(t, open_path(app, "ios/Point.swift"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "label: String"))
	// The open file first; the parameter label in other() is not listed.
	testing.expect_value(t, rows(app), `use ios/Point.swift:3: func describe() -> String { label }
use ios/Point+Debug.swift:2: func debug() -> String { "[\(label)]" }
member ios/Point+Debug.swift:4: func show(p: Point) -> String { p.label + p.describe() }
`)
	handle_event(app, Key.Escape)
	testing.expect(t, g_R(&e, "describe"))
	testing.expect_value(t, rows(app), "member ios/Point+Debug.swift:4: func show(p: Point) -> String { p.label + p.describe() }\n")
	handle_event(app, Key.Escape)

	testing.expect(t, open_path(app, "android/Point.kt"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "label: String"))
	testing.expect_value(t, rows(app), `use android/Point.kt:2: fun describe() = label
use android/Ext.kt:1: fun Point.debug() = "[$label]"
member android/Ext.kt:2: fun show(p: Point) = p.label + p.describe()
`)
	handle_event(app, Key.Escape)
}

// gR for TypeScript searches .ts and .tsx files together, not .js files. A named import
// is a use, also where gR starts, and so is the source name of a renamed one; a parameter of the same name shadows the function. A
// constructor parameter property is a local that other files use as a field.
@(test)
test_project_uses_typescript :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"web/point.ts", "export interface Point {\n  label: string;\n}\nexport function area(p: Point): number {\n  return p.label.length;\n}\nexport class Box {\n  constructor(private side: number) { console.log(side); }\n}\n",
		"web/view.tsx", "import { area, type Point } from \"./point\";\nexport const View = ({ p }: { p: Point }) => <b>{area(p)} {p.label}</b>;\nfunction other(area: number, b: { side: number }) { return area + b.side; }\n",
		"web/legacy.js", "area(1);\n",
		"web/alias.ts", "import { area as calc } from \"./point\";\ncalc(1);\n",
		"web/globals.ts", "export {};\ndeclare global {\n  interface Entity {}\n}\n",
		"web/use.ts", "let e: Entity;\n",
	})
	defer teardown(&e)
	app := &e.app

	testing.expect(t, open_path(app, "web/point.ts"))
	app.mode = .Normal
	view_rows := `use web/alias.ts:1: import { area as calc } from "./point";
use web/view.tsx:1: import { area, type Point } from "./point";
use web/view.tsx:2: export const View = ({ p }: { p: Point }) => <b>{area(p)} {p.label}</b>;
`
	testing.expect(t, g_R(&e, "area(p: Point)"))
	testing.expect_value(t, rows(app), view_rows)
	handle_event(app, Key.Escape)
	testing.expect(t, g_R(&e, "label: string"))
	testing.expect_value(t, rows(app), `member web/point.ts:5: return p.label.length;
member web/view.tsx:2: export const View = ({ p }: { p: Point }) => <b>{area(p)} {p.label}</b>;
`)
	handle_event(app, Key.Escape)
	testing.expect(t, g_R(&e, "side: number)"))
	testing.expect_value(t, rows(app), "member web/view.tsx:3: function other(area: number, b: { side: number }) { return area + b.side; }\n")
	handle_event(app, Key.Escape)

	testing.expect(t, open_path(app, "web/view.tsx"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "area, type"))
	// The open file's rows come first.
	testing.expect_value(t, rows(app), `use web/view.tsx:1: import { area, type Point } from "./point";
use web/view.tsx:2: export const View = ({ p }: { p: Point }) => <b>{area(p)} {p.label}</b>;
use web/alias.ts:1: import { area as calc } from "./point";
`)
	handle_event(app, Key.Escape)

	// A `declare global` interface is file-level, so gR searches for it.
	testing.expect(t, open_path(app, "web/globals.ts"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "Entity"))
	testing.expect_value(t, rows(app), "use web/use.ts:1: let e: Entity;\n")
	handle_event(app, Key.Escape)

	// From the source name of a renamed import: the same rows.
	testing.expect(t, open_path(app, "web/alias.ts"))
	app.mode = .Normal
	testing.expect(t, g_R(&e, "area as"))
	testing.expect_value(t, rows(app), view_rows)
	handle_event(app, Key.Escape)
}
