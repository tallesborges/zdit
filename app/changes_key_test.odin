package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Cmd-0 is Ctrl-Shift-G: through handle_key it shows the Git changes sidebar and gives
// it the keyboard, and again hides it. From the terminal it moves the keyboard to the
// navigator first, as Ctrl-Shift-G does. Cmd-Shift-0, Cmd-Option-0, Cmd-Ctrl-0, Cmd-O,
// and a bare 0 are not it. Cmd-/ and Cmd-P show one row with both keys. Headless.
@(test)
test_cmd_0_changes :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-cmd0-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), "one\ntwo\nthree four\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal

	ZERO :: 29 // the 0 key, US position
	G :: 5
	// The names the table sees.
	buf: [48]u8
	testing.expect_value(t, global_spec(true, false, false, false, ZERO, "0", buf[:]), "Cmd-0")
	testing.expect_value(t, nav.global_action("Cmd-0"), nav.Key_Action.Changes_Open)
	testing.expect_value(t, nav.global_action("Ctrl-Shift-G"), nav.Key_Action.Changes_Open)
	for spec in ([]string{"Cmd-Shift-0", "Cmd-Option-0", "Cmd-Ctrl-0", "Ctrl-Shift-0", "0"}) {
		testing.expectf(t, nav.global_action(spec) == .None, "%s is bound", spec)
	}
	testing.expect(t, nav.global_action("Cmd-O") != .Changes_Open)
	testing.expect_value(t, terminal_route(nav.global_action("Cmd-0")), Terminal_Route.Navigator)

	// Cmd-0: shown with the keyboard; again: hidden, the keyboard back to the code.
	handle_key(st, key_event("0", "0", ZERO, {.Command}))
	testing.expect(t, app.changes.shown && app.mode == .Changes)
	handle_key(st, key_event("0", "0", ZERO, {.Command}))
	testing.expect(t, !app.changes.shown && app.mode == .Normal)
	// Ctrl-Shift-G does the same, and the two mix.
	handle_key(st, key_event("\x07", "G", G, {.Control, .Shift}))
	testing.expect(t, app.changes.shown && app.mode == .Changes)
	handle_key(st, key_event("0", "0", ZERO, {.Command}))
	testing.expect(t, !app.changes.shown && app.mode == .Normal)
	// A count or a prefix does not carry over it.
	nav.handle_event(app, '3')
	handle_key(st, key_event("0", "0", ZERO, {.Command}))
	testing.expect(t, app.mode == .Changes && app.count == 0)
	handle_key(st, key_event("0", "0", ZERO, {.Command}))

	// The variants do nothing.
	handle_key(st, key_event(")", ")", ZERO, {.Command, .Shift}))
	handle_key(st, key_event("º", "0", ZERO, {.Command, .Option}))
	handle_key(st, key_event("0", "0", ZERO, {.Command, .Control}))
	testing.expect(t, !app.changes.shown && app.mode == .Normal)
	// A bare 0 is the start of the line, not the sidebar.
	app.view.cursor = nav.line_start(app.doc, 2) + 5
	handle_key(st, key_event("0", "0", ZERO, {}))
	testing.expect(t, !app.changes.shown && app.mode == .Normal)
	testing.expect_value(t, app.view.cursor, nav.line_start(app.doc, 2))

	// From the terminal: the navigator takes the keyboard and opens the sidebar.
	st.term.shown, st.term.keys = true, true
	handle_key(st, key_event("0", "0", ZERO, {.Command}))
	testing.expect(t, !st.term.keys)
	testing.expect(t, app.changes.shown && app.mode == .Changes)
	st.term.shown = false
	handle_key(st, key_event("0", "0", ZERO, {.Command}))
	testing.expect(t, !app.changes.shown)

	// Cmd-/ and Cmd-P: one row, both keys.
	for run in ([]bool{false, true}) {
		nav.handle_event(app, nav.Key.Palette if run else nav.Key.Keys)
		testing.expect(t, app.keys.open && app.keys.run == run)
		for r in "git changes sidebar" {
			nav.handle_event(app, r)
		}
		n := 0
		for row in app.keys.rows {
			if row.binding >= 0 && nav.BINDINGS[row.binding].act == .Changes_Open {
				n += 1
				keys := nav.palette_keys(app, row) if run else nav.binding_keys(&nav.BINDINGS[row.binding])
				testing.expect_value(t, keys, "Cmd-0, Ctrl-Shift-G")
			}
		}
		testing.expectf(t, n == 1, "%s: %d rows", "Cmd-P" if run else "Cmd-/", n)
		if run {
			nav.handle_event(app, nav.Key.Enter) // runs it
			testing.expect(t, app.changes.shown && app.mode == .Changes)
		} else {
			nav.handle_event(app, nav.Key.Escape)
		}
	}
	// The Space overview (in the sidebar) shows it once too.
	nav.handle_event(app, ' ')
	rows := make([dynamic]int, context.temp_allocator)
	nav.key_hint_rows(app, &rows)
	n := 0
	for i in rows {
		if nav.BINDINGS[i].act == .Changes_Open {
			n += 1
			testing.expect(t, strings.contains(nav.binding_keys(&nav.BINDINGS[i]), "Cmd-0"))
		}
	}
	testing.expect_value(t, n, 1)
}
