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
setup :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-preview-*", context.allocator)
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
	set_viewport(&e.app, 20, 100, 10)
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
at :: proc(app: ^App, prefix: string) -> bool {
	return app.doc != nil && strings.has_prefix(string(app.doc.text[app.view.cursor:]), prefix)
}

@(private = "file")
on_screen :: proc(app: ^App) -> bool {
	line := line_of(app.doc, app.view.cursor)
	return line >= app.view.top && line < app.view.top + app.rows
}

// What a preview must leave alone.
@(private = "file")
Trace :: struct {
	tabs, jumps, jump_pos, docs: int,
	mru:                         string,
}

@(private = "file")
trace :: proc(app: ^App) -> Trace {
	return {len(app.tabs), len(app.jumps), app.jump_pos, len(app.docs), strings.join(app.mru[:], ",", context.temp_allocator)}
}

@(private = "file")
filler :: proc(tag: string, n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		fmt.sbprintf(&b, "// %s %d\n", tag, i)
	}
	return strings.to_string(b)
}

@(private = "file", thread_local)
want_text: string

@(private = "file")
clear_query :: proc(app: ^App) {
	for len(app.psym.query) > 0 {
		handle_event(app, Key.Backspace)
	}
}

// Cmd-R / gs: moving the selection or filtering shows the symbol with context; Esc
// restores the exact cursor and scroll; Enter makes one jump from the origin.
@(test)
test_preview_current_file :: proc(t: ^testing.T) {
	src := strings.concatenate({"fn alpha_one() {}\n", filler("a", 80), "fn beta_two() {}\n", filler("b", 80), "fn gamma_three() {}\n", filler("c", 40)}, context.temp_allocator)
	e: Env
	setup(t, &e, {"src/main.rs", src})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	for _ in 0 ..< 40 {
		handle_event(app, 'j')
	}
	handle_event(app, 'w')
	origin := app.view
	before := trace(app)
	testing.expect(t, origin.top > 0)

	type(app, "gs")
	testing.expect_value(t, app.mode, Mode.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	testing.expect_value(t, app.view, origin) // opening does not move
	// Keys that change nothing do not start a preview: Backspace on an empty query, Up
	// on the first row (the symbol at the cursor, alpha_one).
	handle_event(app, Key.Backspace)
	handle_event(app, Key.Up)
	testing.expect_value(t, app.view, origin)
	handle_event(app, Key.Down)
	testing.expect(t, at(app, "beta_two"))
	testing.expect(t, on_screen(app))
	testing.expect_value(t, app.mode, Mode.Symbols)

	// Filtering previews the best match; no match shows the origin again.
	type(app, "gamma")
	testing.expect(t, at(app, "gamma_three"))
	testing.expect(t, on_screen(app))
	type(app, "zzz")
	testing.expect_value(t, len(app.symbols.matches), 0)
	testing.expect_value(t, app.view, origin)
	for _ in 0 ..< 3 {
		handle_event(app, Key.Backspace)
	}
	testing.expect(t, at(app, "gamma_three"))
	testing.expect_value(t, trace(app), before)

	// Esc: the exact place, no jump.
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, trace(app), before)

	// Enter after a preview: one jump, from the origin.
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	type(app, "beta")
	preview := app.view
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, at(app, "beta_two"))
	testing.expect_value(t, app.view, preview) // the committed view is the previewed one
	testing.expect_value(t, len(app.jumps), before.jumps + 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view.cursor, origin.cursor)
	testing.expect_value(t, app.view.top, origin.top)

	// The file changes while a preview is shown: Esc restores the origin on the same
	// text, three lines lower.
	app.view = origin
	origin_line := line_of(app.doc, origin.cursor)
	origin_text := string(app.doc.text[origin.cursor:line_end(app.doc, origin_line)])
	type(app, "gs")
	testing.expect(t, until(&e, symbols_ready))
	type(app, "alpha")
	testing.expect(t, at(app, "alpha_one"))
	want_text = strings.concatenate({"// x\n// y\n// z\n", src}, context.temp_allocator)
	put(&e, "src/main.rs", want_text)
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return string(app.doc.text) == want_text && symbols_ready(app)}))
	testing.expect(t, at(app, "alpha_one")) // the preview follows the new text
	handle_event(app, Key.Escape)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), origin_line + 3)
	testing.expect(t, at(app, origin_text))
	testing.expect_value(t, app.view.top, origin.top + 3)
}

// Cmd-Shift-R / gS: the preview shows the declaration in its file without opening a
// tab, touching recent files, or pushing a jump; a file read for the preview is
// dropped again. Esc restores; Enter opens the file once, from the origin.
@(test)
test_preview_project_symbols :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"src/a.rs", strings.concatenate({"fn origin_fn() {}\n", filler("a", 60)}, context.temp_allocator),
		"src/b.go", strings.concatenate({"package b\n\n", filler("b", 50), "func TargetOne() {}\n"}, context.temp_allocator),
		"src/c.odin", strings.concatenate({"package c\n\n", filler("c", 70), "target_two :: proc() {}\n"}, context.temp_allocator),
		"src/d.rs", "fn target_three() {}\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/d.rs")) // a tab that is not current
	testing.expect(t, open_path(app, "src/a.rs"))
	app.mode = .Normal
	for _ in 0 ..< 30 {
		handle_event(app, 'j')
	}
	origin := app.view
	origin_doc := app.doc
	d_doc := app.docs["src/d.rs"]
	d_last := d_doc.last
	before := trace(app)

	type(app, "gS")
	testing.expect(t, until(&e, psym_idle))
	type(app, "target")
	testing.expect_value(t, psym_match_count(app), 3)
	testing.expect(t, app.doc != origin_doc)
	first := app.doc.path
	testing.expect(t, at(app, "TargetOne") || at(app, "target_two") || at(app, "target_three"))
	testing.expect(t, on_screen(app))
	testing.expect_value(t, tab_index(app, app.doc) >= 0, app.doc == d_doc)

	// Through all three rows and back: no tab, no recent file, no jump; each file read
	// for the preview is dropped when the preview moves on.
	for _ in 0 ..< 2 {
		handle_event(app, Key.Down)
		testing.expect(t, on_screen(app))
	}
	handle_event(app, Key.Up)
	handle_event(app, Key.Up)
	testing.expect_value(t, app.doc.path, first)
	tr := trace(app)
	testing.expect_value(t, tr.tabs, before.tabs)
	testing.expect_value(t, tr.jumps, before.jumps)
	testing.expect_value(t, tr.jump_pos, before.jump_pos)
	testing.expect_value(t, tr.mru, before.mru)
	testing.expect(t, tr.docs <= before.docs + 1)

	// A file that is a tab can be previewed too; its own last view is not changed.
	clear_query(app)
	type(app, "target_three")
	testing.expect_value(t, app.doc, d_doc)
	testing.expect_value(t, d_doc.last, d_last)

	// Esc: the origin file and view, nothing left behind.
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc, origin_doc)
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, trace(app), before)
	testing.expect(t, "src/b.go" not_in app.docs && "src/c.odin" not_in app.docs)

	// Another panel from the list: the origin first, then the panel.
	handle_event(app, Key.Project_Symbols)
	clear_query(app)
	type(app, "targettwo")
	testing.expect_value(t, app.doc.path, "src/c.odin")
	handle_event(app, Key.Files)
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, app.doc, origin_doc)
	testing.expect_value(t, app.view, origin)
	handle_event(app, Key.Escape)
	testing.expect_value(t, trace(app), before)

	// Enter: one jump from the origin into the previewed file, with the previewed view.
	handle_event(app, Key.Project_Symbols)
	clear_query(app)
	type(app, "targettwo")
	preview := app.view
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/c.odin")
	testing.expect(t, at(app, "target_two"))
	testing.expect_value(t, app.view, preview)
	testing.expect_value(t, len(app.tabs), before.tabs + 1)
	testing.expect_value(t, len(app.jumps), before.jumps + 1)
	testing.expect_value(t, app.mru[0], "src/c.odin")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc, origin_doc)
	testing.expect_value(t, app.view.cursor, origin.cursor)
	testing.expect_value(t, app.view.top, origin.top)
}

// From the tree with no file open, a file removed before the index sees it, and a
// rapid run over many rows.
@(test)
test_preview_edge_cases :: proc(t: ^testing.T) {
	files := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 40 {
		append(&files, fmt.tprintf("m/f%02d.rs", i), fmt.tprintf("%sfn probe_%02d() {{}}\n", filler("x", i), i))
	}
	e: Env
	setup(t, &e, files[:])
	defer teardown(&e)
	app := &e.app
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect(t, app.doc == nil)

	handle_event(app, Key.Project_Symbols)
	testing.expect(t, until(&e, psym_idle))
	type(app, "probe")
	testing.expect_value(t, psym_match_count(app), 40)
	testing.expect(t, app.doc != nil)
	start := time.tick_now()
	for _ in 0 ..< 39 {
		handle_event(app, Key.Down)
	}
	took := time.duration_milliseconds(time.tick_since(start))
	testing.expectf(t, took < 500, "39 preview moves took %.0f ms", took)
	testing.expect(t, at(app, "probe_"))
	testing.expect(t, len(app.docs) <= 1)
	testing.expect_value(t, len(app.tabs), 0)

	// The next row's file is gone, and no tick ran since: the origin (no file) shows.
	handle_event(app, Key.Page_Up)
	path, _ := psym_row(app, app.psym.sel + 1)
	_ = os.remove(fmt.tprintf("%s/%s", e.dir, path))
	handle_event(app, Key.Down)
	testing.expect(t, app.doc == nil)
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	handle_event(app, Key.Up)
	testing.expect(t, app.doc != nil)

	// Esc: back to the tree with no file.
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect(t, app.doc == nil)
	testing.expect_value(t, len(app.docs), 0)
	testing.expect_value(t, len(app.jumps), 0)
}

// Enter and a click on a row both make exactly one jump from where the list was
// opened, also after a preview, and also when that place was reached from another
// file: Ctrl-O goes back there, then to the other file. Esc, an empty row, and the
// wheel make none.
@(test)
test_preview_jumps_and_clicks :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"notes.md", "# Notes\n\nplain\n",
		"src/lib.rs", strings.concatenate({"fn alpha() {}\n", filler("a", 40), "fn beta() {}\n", filler("b", 40), "fn gamma() {}\n"}, context.temp_allocator),
		"src/other.go", strings.concatenate({"package other\n\n", filler("o", 50), "func Delta() {}\n"}, context.temp_allocator),
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	notes := app.view
	testing.expect(t, open_path(app, "src/lib.rs")) // a jump from notes.md
	lib := app.doc
	origin := app.view
	// One new jump, recording the origin, after the notes.md -> lib.rs one: Ctrl-O
	// history ends there (a jump after Ctrl-O drops the places ahead).
	one_jump :: proc(t: ^testing.T, app: ^App, lib: ^Document, origin: View_State, loc := #caller_location) {
		n := len(app.jumps)
		testing.expect_value(t, app.jump_pos, n, loc = loc)
		if !testing.expect(t, n >= 2, loc = loc) {
			return
		}
		testing.expect_value(t, app.jumps[n - 1].doc, lib, loc = loc)
		testing.expect_value(t, app.jumps[n - 1].view.cursor, origin.cursor, loc = loc)
		testing.expect_value(t, app.jumps[n - 1].view.top, origin.top, loc = loc)
		testing.expect_value(t, app.jumps[n - 2].doc.path, "notes.md", loc = loc)
	}
	back_twice :: proc(t: ^testing.T, app: ^App, lib: ^Document, origin, notes: View_State, loc := #caller_location) {
		handle_event(app, Key.Ctrl_O)
		testing.expect_value(t, app.doc, lib, loc = loc)
		testing.expect_value(t, app.view.cursor, origin.cursor, loc = loc)
		testing.expect_value(t, app.view.top, origin.top, loc = loc)
		handle_event(app, Key.Ctrl_O)
		testing.expect_value(t, app.doc.path, "notes.md", loc = loc)
		testing.expect_value(t, app.view.cursor, notes.cursor, loc = loc)
		// Forward again, to the origin, for the next case.
		handle_event(app, Key.Ctrl_I)
		testing.expect_value(t, app.doc, lib, loc = loc)
		testing.expect_value(t, app.view.cursor, origin.cursor, loc = loc)
		app.view = origin
	}

	// Cmd-R, Down (preview), Enter: one jump; Ctrl-O to the origin, then notes.md.
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	handle_event(app, Key.Down)
	testing.expect(t, at(app, "beta"))
	handle_event(app, Key.Enter)
	testing.expect(t, at(app, "beta"))
	one_jump(t, app, lib, origin)
	back_twice(t, app, lib, origin, notes)

	// Cmd-R, Down (preview), a click on another row: one jump to the clicked row.
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	handle_event(app, Key.Down)
	testing.expect(t, at(app, "beta"))
	panel_scroll(app, 1) // the wheel: no selection change, no preview change
	testing.expect(t, at(app, "beta"))
	panel_scroll(app, -1)
	testing.expect(t, !panel_click(app, 5)) // an empty row
	testing.expect_value(t, app.mode, Mode.Symbols)
	testing.expect(t, at(app, "beta"))
	testing.expect(t, panel_click(app, 2))
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, at(app, "gamma"))
	one_jump(t, app, lib, origin)
	back_twice(t, app, lib, origin, notes)

	// A click without a preview first: the same single jump.
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	testing.expect(t, panel_click(app, 1))
	testing.expect(t, at(app, "beta"))
	one_jump(t, app, lib, origin)
	back_twice(t, app, lib, origin, notes)

	// Esc after a preview: no jump.
	jumps, pos := len(app.jumps), app.jump_pos
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	handle_event(app, Key.Down)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect_value(t, app.jump_pos, pos)

	// Cmd-Shift-R: preview in another file, then a click: one jump, and the way back
	// goes through the origin in lib.rs.
	handle_event(app, Key.Project_Symbols)
	testing.expect(t, until(&e, psym_idle))
	type(app, "delta")
	testing.expect_value(t, app.doc.path, "src/other.go")
	testing.expect(t, panel_click(app, 0))
	testing.expect_value(t, app.doc.path, "src/other.go")
	testing.expect(t, at(app, "Delta"))
	one_jump(t, app, lib, origin)
	back_twice(t, app, lib, origin, notes)

	// Cmd-Shift-R, preview in another file, Enter on a row in the origin file.
	tabs := len(app.tabs)
	handle_event(app, Key.Project_Symbols)
	clear_query(app)
	type(app, "delta")
	testing.expect_value(t, app.doc.path, "src/other.go")
	clear_query(app)
	type(app, "gamma")
	testing.expect_value(t, app.doc, lib)
	handle_event(app, Key.Enter)
	testing.expect(t, at(app, "gamma"))
	one_jump(t, app, lib, origin)
	testing.expect_value(t, len(app.tabs), tabs)
	back_twice(t, app, lib, origin, notes)
}
