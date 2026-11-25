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
setup :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tabs-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		rel := files[i]
		if k := strings.last_index_byte(rel, '/'); k >= 0 {
			_ = os.make_directory_all(fmt.tprintf("%s/%s", dir, rel[:k]))
		}
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, rel), files[i + 1])
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 10, 80, 10)
	start := time.tick_now()
	for !(e.app.files_done && e.app.watch_started) && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&e.app)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
press :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
tab_paths :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for d, i in app.tabs {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, d.path)
	}
	return strings.to_string(b)
}

@(private = "file")
lines :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= n {
		fmt.sbprintf(&b, "line %d\n", i)
	}
	return strings.to_string(b)
}

@(private = "file")
cur_line :: proc(app: ^App) -> int {
	return line_of(app.doc, app.view.cursor)
}

@(test)
test_tabs_open_and_cycle :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", lines(80), "b.txt", lines(80), "c.txt", lines(80), "d.txt", lines(80)})
	defer teardown(&e)
	app := &e.app
	testing.expect_value(t, len(app.tabs), 0)
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect(t, open_path(app, "b.txt"))
	testing.expect(t, open_path(app, "c.txt"))
	testing.expect_value(t, tab_paths(app), "a.txt b.txt c.txt")
	// Opening a file that has a tab shows that tab; a new file opens right of the active tab.
	testing.expect(t, open_path(app, "b.txt"))
	testing.expect_value(t, tab_paths(app), "a.txt b.txt c.txt")
	testing.expect(t, open_path(app, "d.txt"))
	testing.expect_value(t, tab_paths(app), "a.txt b.txt d.txt c.txt")

	// Each tab keeps its own cursor and scroll.
	app.mode = .Normal
	press(app, "jjjjjjjjjjjjjjjjjjjj") // d.txt line 21, scrolled
	vd := app.view
	testing.expect(t, vd.top > 0)
	handle_event(app, Key.Next_Tab) // c.txt
	testing.expect_value(t, app.doc.path, "c.txt")
	press(app, "jjj")
	vc := app.view
	jumps := len(app.jumps)
	handle_event(app, Key.Next_Tab) // wraps to a.txt
	testing.expect_value(t, app.doc.path, "a.txt")
	handle_event(app, Key.Prev_Tab) // back to c.txt
	testing.expect_value(t, app.view, vc)
	handle_event(app, Key.Prev_Tab)
	testing.expect_value(t, app.doc.path, "d.txt")
	testing.expect_value(t, app.view, vd)
	// Tab switches are not jumps.
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect_value(t, app.mode, Mode.Normal)

	// From the tree, switching tabs keeps the tree focused; from a panel it closes it.
	app.mode = .Tree
	handle_event(app, Key.Next_Tab)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect_value(t, app.doc.path, "c.txt")
	handle_event(app, Key.Ctrl_P)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Prev_Tab)
	testing.expect_value(t, app.doc.path, "d.txt")
	testing.expect(t, app.mode == .Normal || app.mode == .Tree)

	// A visual selection ends on a tab switch.
	app.mode = .Normal
	press(app, "vj")
	handle_event(app, Key.Next_Tab)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)

	// The tree opens an open file in its tab.
	testing.expect(t, tree_reveal(&app.tree, "a.txt", 20))
	app.mode = .Tree
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, len(app.tabs), 4)
}

@(test)
test_tabs_close :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", lines(10), "b.txt", lines(10), "c.txt", lines(10)})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect(t, open_path(app, "b.txt"))
	testing.expect(t, open_path(app, "c.txt"))
	handle_event(app, Key.Prev_Tab) // b
	handle_event(app, Key.Prev_Tab) // a
	app.mode = .Normal
	press(app, "jj")
	va := app.view
	handle_event(app, Key.Next_Tab) // b
	handle_event(app, Key.Next_Tab) // c: used order now c, b, a

	// Closing shows the tab used before (history), not the neighbour.
	testing.expect(t, tab_close(app))
	testing.expect_value(t, tab_paths(app), "a.txt b.txt")
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, app.message, "closed c.txt")
	testing.expect(t, tab_close(app))
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, app.view, va)

	// The last tab: the window stays, the tree has focus, nothing is open.
	app.tree_shown = false
	testing.expect(t, tab_close(app))
	testing.expect_value(t, len(app.tabs), 0)
	testing.expect(t, app.doc == nil)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect(t, app.tree_shown)
	// With no tabs, Cmd-W does nothing (Cmd-Q quits).
	testing.expect(t, tab_close(app))
	testing.expect_value(t, app.message, "no tab to close: Cmd-Q quits")
	handle_event(app, Key.Next_Tab)
	testing.expect_value(t, app.message, "no open tabs")

	// Ctrl-O can return to a closed file: it opens a tab again, at the same place.
	handle_event(app, Key.Ctrl_O)
	testing.expect(t, app.doc != nil)
	testing.expect_value(t, len(app.tabs), 1)
	// Reopening a closed file restores its view.
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect_value(t, app.view, va)
}

// Ctrl-O / Ctrl-I follow the jump history, not the tab order, and a tab switch after
// Ctrl-O does not rewrite the history.
@(test)
test_tabs_and_jumps :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", lines(50), "b.txt", lines(50), "c.txt", lines(50)})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	press(app, "G") // jump inside a: history a@0
	testing.expect(t, open_path(app, "b.txt")) // history a@49
	testing.expect(t, open_path(app, "c.txt")) // history b@0
	handle_event(app, Key.Ctrl_O) // to b
	testing.expect_value(t, app.doc.path, "b.txt")
	handle_event(app, Key.Prev_Tab) // to a (tab order), not a jump
	testing.expect_value(t, app.doc.path, "a.txt")
	handle_event(app, Key.Ctrl_I) // history forward from b: c
	testing.expect_value(t, app.doc.path, "c.txt")
	handle_event(app, Key.Ctrl_O) // back to b, as it was: the a tab switch was not stored
	testing.expect_value(t, app.doc.path, "b.txt")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, cur_line(app), 49)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, cur_line(app), 0)
	testing.expect_value(t, len(app.tabs), 3)
}

// External changes: the active tab and background tabs follow their new documents, and
// a deleted file keeps its tab.
@(test)
test_tabs_refresh :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", "one\ntwo\nthree\n", "b.txt", "bee\n", "c.txt", "sea\n"})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	press(app, "jj") // on "three"
	testing.expect(t, open_path(app, "b.txt"))
	testing.expect(t, open_path(app, "c.txt"))
	old_a := app.tabs[0]

	// A background tab changes on disk: shown again, it is re-read at the same text.
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", e.dir), "zero\none\ntwo\nthree\n")
	start := time.tick_now()
	for !app.docs["a.txt"].stale && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	handle_event(app, Key.Next_Tab) // wraps to a.txt
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect(t, app.doc != old_a && app.tabs[0] == app.doc && app.docs["a.txt"] == app.doc)
	testing.expect_value(t, string(app.doc.text[app.view.cursor:][:5]), "three")

	// The active tab changes on disk.
	handle_event(app, Key.Next_Tab) // b
	old_b := app.doc
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", e.dir), "bee 2\n")
	start = time.tick_now()
	for app.doc == old_b && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, string(app.doc.text), "bee 2\n")
	testing.expect(t, app.tabs[1] == app.doc)
	for d in app.tabs {
		testing.expect(t, app.docs[d.path] == d, "a tab points to a replaced document")
	}

	// Deleted: the tab stays, marked missing.
	_ = os.remove(fmt.tprintf("%s/c.txt", e.dir))
	handle_event(app, Key.Next_Tab) // c
	start = time.tick_now()
	for !app.doc.missing && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, app.doc.missing)
	testing.expect_value(t, len(app.tabs), 3)
	testing.expect(t, tab_close(app))
	testing.expect_value(t, tab_paths(app), "a.txt b.txt")
}

@(test)
test_tab_labels :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"src/main.rs", "a\n", "tests/main.rs", "b\n", "main.rs", "c\n", "lib.rs", "d\n"})
	defer teardown(&e)
	app := &e.app
	for p in ([]string{"src/main.rs", "tests/main.rs", "main.rs", "lib.rs"}) {
		testing.expect(t, open_path(app, p))
	}
	testing.expect_value(t, tab_label(app, app.tabs[0]), "src/main.rs")
	testing.expect_value(t, tab_label(app, app.tabs[1]), "tests/main.rs")
	testing.expect_value(t, tab_label(app, app.tabs[2]), "main.rs")
	testing.expect_value(t, tab_label(app, app.tabs[3]), "lib.rs")
}

// Single-file mode has no folder: tab_close reports false, so Cmd-W closes the window.
@(test)
test_tabs_viewer :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, ".")
	defer app_destroy(&app)
	testing.expect(t, !tab_close(&app))
}
