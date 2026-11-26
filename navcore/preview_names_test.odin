package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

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
	dir, err := os.make_directory_temp(tmp, "zdit-prevnames-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		put(e, files[i], files[i + 1])
	}
	state, out, errout, _ := os.process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.allocator)
	delete(out)
	delete(errout)
	_ = state
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 12, 100, 10)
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
cursor_on :: proc(app: ^App, word: string) {
	i := strings.index(string(app.doc.text), word)
	assert(i >= 0, word)
	app.view.cursor = i
	app.view.want_col = visual_col(app.doc, i)
	ensure_visible(app, false)
}

// "path:line: text from the cursor" in the reader.
@(private = "file")
at :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return fmt.tprintf("%s:%d: %s", d.path, l + 1, string(d.text[app.view.cursor:line_end(d, l)]))
}

// The marked text, or "-".
@(private = "file")
marked :: proc(app: ^App) -> string {
	lo, hi, ok := preview_mark(app)
	if !ok {
		return "-"
	}
	return fmt.tprintf("%s@%d", string(app.doc.text[lo:hi]), lo)
}

@(private = "file")
on_screen :: proc(app: ^App) -> bool {
	line := line_of(app.doc, app.view.cursor)
	return line >= app.view.top && line < app.view.top + app.rows
}

@(private = "file")
filler :: proc(tag: string, n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		fmt.sbprintf(&b, "// %s %d\n", tag, i)
	}
	return strings.to_string(b)
}

@(private = "file")
Trace :: struct {
	tabs, jumps, jump_pos: int,
	mru:                   string,
}

@(private = "file")
trace :: proc(app: ^App) -> Trace {
	return {len(app.tabs), len(app.jumps), app.jump_pos, strings.join(app.mru[:], ",", context.temp_allocator)}
}

// gr in this file: opening does not move; moving previews the use with only that name
// marked; the wheel does nothing; Esc restores; Enter and a click make one jump from
// the origin. One use still jumps at once. An edit closes the list and keeps the origin
// on its text.
@(test)
test_preview_gr :: proc(t: ^testing.T) {
	src := strings.concatenate({
		"fn load() {}\n\nfn main() {\n    load();\n", filler("a", 30),
		"    load(); load();\n", filler("b", 30),
		"    let loaded = 1;\n    load();\n}\n\nfn once() {}\nfn calls_once() { once(); }\n",
	}, context.temp_allocator)
	e: Env
	setup(t, &e, {"notes.md", "# Notes\n", "src/main.rs", src})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "notes.md"))
	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	cursor_on(app, "load() {}")
	origin := app.view
	before := trace(app)

	type(app, "gr")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Locations}))
	testing.expect_value(t, len(app.nav.locs), 4)
	testing.expect_value(t, app.view, origin) // opening alone does not move
	testing.expect_value(t, marked(app), "-")
	panel_scroll(app, 1) // the wheel neither
	testing.expect_value(t, app.view, origin)

	// Down: the second use, on a line with two; only that one is marked.
	handle_event(app, Key.Down)
	second := strings.index(src, "load(); load();")
	testing.expect_value(t, app.view.cursor, second)
	testing.expect_value(t, marked(app), fmt.tprintf("load@%d", second))
	testing.expect(t, on_screen(app))
	handle_event(app, 'j')
	testing.expect_value(t, marked(app), fmt.tprintf("load@%d", second + len("load(); ")))
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, trace(app), before)

	// Esc: the exact origin, nothing marked, no jump.
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, marked(app), "-")
	testing.expect_value(t, trace(app), before)

	// Enter after a preview: one jump from the origin; Ctrl-O there, then notes.md.
	type(app, "gr")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Locations}))
	handle_event(app, Key.Down)
	handle_event(app, Key.Down)
	preview := app.view
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view.cursor, preview.cursor)
	testing.expect_value(t, len(app.jumps), before.jumps + 1)
	testing.expect_value(t, app.jumps[len(app.jumps) - 1].view.cursor, origin.cursor)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view.cursor, origin.cursor)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "notes.md")
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.doc.path, "src/main.rs")

	// A click after a preview: the clicked row, one jump from the origin.
	app.view = origin
	type(app, "gr")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Locations}))
	handle_event(app, Key.Down)
	testing.expect(t, panel_click(app, 3))
	testing.expect_value(t, at(app), "src/main.rs:67: load();")
	testing.expect_value(t, app.jumps[len(app.jumps) - 1].view.cursor, origin.cursor)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view.cursor, origin.cursor)

	// One use: gr still jumps at once, no list.
	cursor_on(app, "once() {}")
	type(app, "gr")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return !app.nav.pending}))
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, strings.has_prefix(at(app), "src/main.rs:71: once(); }"))
	handle_event(app, Key.Ctrl_O)

	// An edit while a preview is shown: the list closes, the origin is restored on its
	// text (three lines lower), and nothing stays marked.
	app.view = origin
	type(app, "gr")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Locations}))
	handle_event(app, Key.Down)
	put(&e, "src/main.rs", strings.concatenate({"// x\n// y\n// z\n", src}, context.temp_allocator))
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Normal}))
	testing.expect_value(t, at(app), "src/main.rs:4: load() {}")
	testing.expect_value(t, marked(app), "-")
}

// gR: a use in another file is shown with its name marked, without a tab, a recent
// file, or a jump; the file is dropped again. Rows that arrive later do not move the
// preview. An edit of the shown file moves the preview to the new place of the name;
// a deleted file is never shown with its old text. Enter makes one jump from the
// origin.
@(test)
test_preview_gR :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"a.go", strings.concatenate({"package a\n\nfunc Load() {}\n", filler("a", 40), "func A() { Load() }\n"}, context.temp_allocator),
		"m/b.go", strings.concatenate({"package a\n\n", filler("b", 50), "func B() { x := 1; Load(); _ = x }\n"}, context.temp_allocator),
		"m/c.go", "package a\n\nfunc C() { Load() }\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.go"))
	app.mode = .Normal
	cursor_on(app, "Load() {}")
	origin := app.view
	origin_doc := app.doc
	before := trace(app)
	docs := len(app.docs)

	type(app, "gR")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Project_Uses && puses_idle(app)}))
	testing.expect_value(t, puses_match_count(app), 3) // a.go, m/b.go, m/c.go
	testing.expect_value(t, app.view, origin)

	handle_event(app, Key.Down)
	testing.expect_value(t, at(app), "m/b.go:53: Load(); _ = x }")
	testing.expect(t, strings.has_prefix(marked(app), "Load@"))
	testing.expect(t, on_screen(app))
	testing.expect_value(t, trace(app), before)
	testing.expect_value(t, tab_index(app, app.doc), -1)

	// A new file whose rows sort above: the selection and the preview stay.
	put(&e, "m/a2.go", "package a\n\nfunc A2() { Load() }\n")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return puses_idle(app) && puses_match_count(app) == 4}))
	testing.expect_value(t, at(app), "m/b.go:53: Load(); _ = x }")

	// The shown file changes: the preview follows the name to its new line.
	put(&e, "m/b.go", "package a\n\nfunc B() {\n\tLoad()\n}\n")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.doc != nil && app.doc.path == "m/b.go" && line_of(app.doc, app.view.cursor) == 3}))
	testing.expect_value(t, at(app), "m/b.go:4: Load()")
	testing.expect(t, strings.has_prefix(marked(app), "Load@"))

	// The shown file is deleted: its old text does not stay on screen.
	_ = os.remove(fmt.tprintf("%s/m/b.go", e.dir))
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return puses_idle(app) && puses_match_count(app) == 3 && app.doc != nil && app.doc.path != "m/b.go"}))
	testing.expect(t, !app.doc.missing)

	// Esc: the origin, no tab, no recent file, the previewed files dropped.
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.doc, origin_doc)
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, marked(app), "-")
	testing.expect_value(t, trace(app), before)
	testing.expect_value(t, len(app.docs), docs)

	// Enter on a row in another file after a preview: one jump from the origin.
	type(app, "gR")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.mode == .Project_Uses && puses_idle(app)}))
	handle_event(app, Key.Down)
	handle_event(app, Key.Down)
	shown := at(app)
	handle_event(app, Key.Enter)
	testing.expect_value(t, at(app), shown)
	testing.expect_value(t, len(app.jumps), before.jumps + 1)
	testing.expect_value(t, len(app.tabs), before.tabs + 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc, origin_doc)
	testing.expect_value(t, app.view.cursor, origin.cursor)
	testing.expect_value(t, app.view.top, origin.top)
}

// Rows that arrive after the user moved do not move the selection or the preview, even
// on the first row: here the origin file's rows come in last and sort first.
@(test)
test_preview_gR_late_rows :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, ".")
	defer app_destroy(&app)
	for p in ([]string{"a.go", "b.go"}) {
		text := strings.clone(fmt.tprintf("package x\n\nfunc F() {{ Name() }}\n// %s\n", p))
		d := doc_from_bytes(strings.clone(p), transmute([]u8)text)
		app.docs[d.path] = d // keyed by the document's own path, as open_path does
	}
	app.doc = app.docs["a.go"]
	app.mode = .Project_Uses
	pu := &app.puses
	pu.search = 1
	pu.name = strings.clone("Name")
	pu.origin = strings.clone("a.go")
	preview_begin(&app)
	file :: proc(path: string, offset: int) -> ^Uses_File {
		context.allocator = runtime.heap_allocator()
		f := new(Uses_File)
		f.path = strings.clone(path)
		f.rows = make([]Use_Row, 1)
		f.rows[0] = {offset = offset, line = 2, label = "func F() { Name() }"}
		return f
	}
	off := strings.index(string(app.doc.text), "Name")
	rb := puses_request(pu, "b.go")
	ra := puses_request(pu, "a.go")
	defer delete(rb.path, runtime.heap_allocator())
	defer delete(ra.path, runtime.heap_allocator())
	puses_merge(&app, {{path = strings.clone("b.go", runtime.heap_allocator()), gen = rb.gen, search = 1, file = file("b.go", off)}})
	handle_event(&app, Key.Down) // one row: no move, no preview
	testing.expect(t, !app.preview.shown)
	handle_event(&app, Key.Up)
	puses_preview(&app) // as a move would
	testing.expect_value(t, app.doc.path, "b.go")
	puses_merge(&app, {{path = strings.clone("a.go", runtime.heap_allocator()), gen = ra.gen, search = 1, file = file("a.go", off)}})
	testing.expect_value(t, puses_match_count(&app), 2)
	path, _ := puses_row(&app, app.puses.sel)
	testing.expect_value(t, path, "b.go")
	testing.expect_value(t, app.doc.path, "b.go")
	testing.expect_value(t, marked(&app), fmt.tprintf("Name@%d", off))
	preview_end(&app, true)
	puses_end(&app)
}
