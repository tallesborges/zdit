package navcore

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
until :: proc(e: ^Env, pred: proc(app: ^App) -> bool, seconds := 20.0, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		if pred(&e.app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	fmt.eprintfln("%v: condition not reached in %.0f s", loc, seconds)
	return false
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// "line:text from the cursor to the end of the line" in the open file.
@(private = "file")
at :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return fmt.tprintf("%s %d:%s", d.path, l + 1, string(d.text[app.view.cursor:line_end(d, l)]))
}

@(private = "file")
cursor_on :: proc(app: ^App, word: string) {
	i := strings.index(string(app.doc.text), word)
	assert(i >= 0, word)
	app.view.cursor = i
	app.view.want_col = visual_col(app.doc, i)
	ensure_visible(app, false)
}

@(private = "file")
SRC :: `fn alpha() {}

fn beta() {}

fn gamma() {}

mod a { pub fn run() {} }
mod b { pub fn run() {} }
fn call() { run(); }
`

// A click on a result row of each panel does what Enter does on that row: the same
// place, the same Ctrl-O history. Rows that hold no result, the query line, and the
// Git changes panel do nothing. Scrolling moves the list, not the selection.
@(test)
test_panel_click :: proc(t: ^testing.T) {
	e: Env
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-click-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	defer {
		app_destroy(&e.app)
		_ = os.remove_all(e.dir)
		delete(e.dir)
	}
	put(&e, "src/lib.rs", SRC)
	put(&e, "notes.md", "# Notes\nneedle one\n")
	for i in 0 ..< 30 {
		put(&e, fmt.tprintf("many/f%02d.txt", i), "needle\n" if i == 7 else "x\n")
	}
	state, out, errout, gerr := os.process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.temp_allocator)
	_, _ = out, errout
	testing.expect(t, gerr == nil && state.exit_code == 0)
	app := &e.app
	app_init(app, dir)
	app.tree_rows = 20
	set_viewport(app, 20, 100, 10) // 10 panel rows
	testing.expect(t, until(&e, proc(a: ^App) -> bool {return a.files_done && a.watch_started}))
	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	start := app.view

	// No panel: nothing to click.
	testing.expect(t, !panel_click(app, 0))

	// Ctrl-P: 32 files, 10 rows. Past the rows, and the row count, nothing happens.
	handle_event(app, Key.Ctrl_P)
	p := &app.picker
	testing.expect_value(t, len(p.matches), 32)
	testing.expect(t, !panel_click(app, -1))
	testing.expect(t, !panel_click(app, 10))
	testing.expect_value(t, app.mode, Mode.Picker)
	// The wheel scrolls the list; the selection stays.
	panel_scroll(app, 5)
	testing.expect_value(t, p.scroll, 5)
	testing.expect_value(t, p.sel, 0)
	panel_scroll(app, 1000)
	testing.expect_value(t, p.scroll, 32 - 10)
	panel_scroll(app, -1000)
	testing.expect_value(t, p.scroll, 0)
	panel_scroll(app, 4)
	want := app.snap.paths[p.matches[4 + 2].index]
	testing.expect(t, panel_click(app, 2))
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, want)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "notes.md")
	testing.expect_value(t, app.view, start)
	// A filtered list with fewer rows than the panel: the empty rows do nothing.
	handle_event(app, Key.Ctrl_P)
	type(app, "librs")
	testing.expect_value(t, len(p.matches), 1)
	testing.expect(t, !panel_click(app, 1))
	testing.expect(t, panel_click(app, 0))
	testing.expect_value(t, app.doc.path, "src/lib.rs")

	// Cmd-R: a click and Down + Enter on the same row land on the same place, with
	// the same way back.
	cursor_on(app, "fn alpha")
	before := app.view
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, proc(a: ^App) -> bool {return symbols_ready(a)}))
	testing.expect_value(t, app.symbols.sel, 0)
	handle_event(app, Key.Down)
	handle_event(app, Key.Enter)
	by_key := at(app)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "src/lib.rs")
	testing.expect_value(t, app.view, before)
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, proc(a: ^App) -> bool {return symbols_ready(a)}))
	testing.expect(t, panel_click(app, 1))
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, at(app), by_key)
	testing.expect_value(t, by_key, "src/lib.rs 3:beta() {}")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "src/lib.rs")
	testing.expect_value(t, app.view, before)

	// gd with two declarations: the location list; a click on the second one.
	cursor_on(app, "run();")
	before = app.view
	type(app, "gd")
	testing.expect(t, until(&e, proc(a: ^App) -> bool {return !a.nav.pending && a.nav.job == nil}))
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, len(app.nav.locs), 2)
	testing.expect(t, !panel_click(app, 2))
	testing.expect(t, panel_click(app, 1))
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, at(app), "src/lib.rs 8:run() {} }")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "src/lib.rs")
	testing.expect_value(t, app.view, before)

	// Cmd-Shift-R: a symbol in the project.
	handle_event(app, Key.Project_Symbols)
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	testing.expect(t, until(&e, proc(a: ^App) -> bool {return psym_idle(a)}))
	type(app, "gamma")
	testing.expect(t, until(&e, proc(a: ^App) -> bool {return psym_match_count(a) == 1}))
	testing.expect(t, !panel_click(app, 1))
	testing.expect(t, panel_click(app, 0))
	testing.expect_value(t, at(app), "src/lib.rs 5:gamma() {}")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "src/lib.rs")
	testing.expect_value(t, app.view, before)

	// Project search (needs rg).
	if len(find_rg(context.temp_allocator)) > 0 {
		handle_event(app, Key.Grep)
		type(app, "needle")
		testing.expect(t, until(&e, proc(a: ^App) -> bool {return a.grep.done}, 5))
		testing.expect_value(t, len(app.grep.hits), 2)
		hit := app.grep.hits[1]
		testing.expect(t, panel_click(app, 1))
		testing.expect_value(t, app.mode, Mode.Normal)
		testing.expect_value(t, app.doc.path, hit.path)
		testing.expect_value(t, line_of(app.doc, app.view.cursor) + 1, hit.line)
		handle_event(app, Key.Ctrl_O)
		testing.expect_value(t, app.doc.path, "src/lib.rs")
		testing.expect_value(t, app.view, before)
	} else {
		fmt.eprintln("test_panel_click: rg not found, project search not checked")
	}

	// The Git changes panel is not handled here.
	handle_event(app, Key.Changes)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect(t, !panel_click(app, 0))
	handle_event(app, Key.Escape)
}
