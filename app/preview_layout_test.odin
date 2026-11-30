package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Headless: no window. With Preview on, a result list is docked under the code, across
// the code area only, sized to its results, with the Preview bar over it, and the code
// gets the rows above the bar; off, it floats with the button above its top right
// corner. The button toggles like Cmd-Option-P; the bar is part of the list (a click on
// it does not close the list); a row click still opens the row.
@(test)
test_preview_dock_layout :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-dock-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 40 {
		fmt.sbprintf(&b, "fn f%02d() {{}}\n\n", i)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), strings.to_string(b))
	_ = os.write_entire_file(fmt.tprintf("%s/few.rs", dir), "fn one() {}\nfn two() {}\n")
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
	gc := &st.r.gc
	gc.scale = 2
	gc.cell_w = 18
	gc.line_h = 37
	st.scale = 2
	st.px_w, st.px_h = 2400, 1600
	lh := gc.line_h
	relayout :: proc(st: ^State) {
		st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	testing.expect(t, nav.open_path(app, "main.rs"))
	app.mode = .Normal
	relayout(st)
	l := st.layout
	full_rows := app.rows
	testing.expect_value(t, l.pbutton[2], 0) // no list: no button

	// gs: on by default, docked.
	nav.handle_event(app, nav.Key.Symbols)
	for !nav.symbols_ready(app) && time.duration_seconds(time.tick_since(start)) < 20 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	relayout(st)
	l = st.layout
	text_rows := (l.text_h - l.text_y) / lh
	most := clamp(text_rows * 2 / 5, 3, 12)
	testing.expect_value(t, app.picker_rows, most) // 40 symbols: the cap
	testing.expect_value(t, l.panel[0], l.code_x)
	testing.expect(t, l.code_x >= l.side_w) // the tree stays visible
	testing.expect_value(t, l.panel[0] + l.panel[2], l.code_r)
	testing.expect_value(t, l.panel[1] + l.panel[3], l.text_h) // on the status bar
	testing.expect_value(t, l.strip[1] + l.strip[3], l.panel[1])
	testing.expect_value(t, l.pbutton[1], l.strip[1])
	testing.expect_value(t, l.pbutton[0] + l.pbutton[2], l.strip[0] + l.strip[2])
	testing.expect_value(t, app.rows, (l.strip[1] - l.text_y) / lh)
	testing.expect(t, app.rows > 0 && app.rows < full_rows)
	testing.expect(t, app.rows >= text_rows - most - 3) // the code keeps the rest
	// A row click works in the dock as in the floating list.
	py := l.panel[1]
	testing.expect_value(t, panel_row_at(st, l.panel[0] + 4, py + lh + lh / 8 + 2), 0)

	// A click on the bar (not the button): the list stays.
	mouse_down(st, l.strip[0] + 4, l.strip[1] + lh / 2, 1, false)
	testing.expect_value(t, app.mode, nav.Mode.Symbols)

	// The button: off, floating, the button over the list's top right corner.
	mouse_down(st, l.pbutton[0] + 4, l.pbutton[1] + lh / 2, 1, false)
	testing.expect(t, !app.preview_on[.Symbols])
	testing.expect_value(t, app.mode, nav.Mode.Symbols)
	relayout(st)
	l = st.layout
	testing.expect_value(t, l.panel[1], 2 * lh)
	testing.expect_value(t, app.rows, full_rows)
	testing.expect_value(t, l.pbutton[1] + l.pbutton[3], l.panel[1])
	testing.expect_value(t, l.pbutton[0] + l.pbutton[2], l.panel[0] + l.panel[2])
	mouse_down(st, l.pbutton[0] + 4, l.pbutton[1] + lh / 2, 1, false)
	testing.expect(t, app.preview_on[.Symbols])
	nav.handle_event(app, nav.Key.Escape)

	// Few results: a small dock (3 rows), more code.
	testing.expect(t, nav.open_path(app, "few.rs"))
	app.mode = .Normal
	nav.handle_event(app, nav.Key.Symbols)
	for !nav.symbols_ready(app) && time.duration_seconds(time.tick_since(start)) < 20 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	relayout(st)
	testing.expect_value(t, app.picker_rows, 3)
	nav.handle_event(app, nav.Key.Escape)

	// The file list (Space f): off by default, floating; after closing, the code has all its rows.
	nav.handle_event(app, nav.Key.Files)
	relayout(st)
	l = st.layout
	testing.expect_value(t, l.panel[1], 2 * lh)
	testing.expect(t, l.pbutton[2] > 0)
	nav.handle_event(app, nav.Key.Escape)
	relayout(st)
	testing.expect_value(t, app.rows, full_rows)
	testing.expect_value(t, st.layout.pbutton[2], 0)
}

// A key event object handed to handle_key directly (not posted anywhere).
key_event :: proc(chars, ign: string, code: u16, flags: NS.EventModifierFlags) -> ^NS.Event {
	c := NS.String.alloc()->initWithOdinString(chars)
	ci := NS.String.alloc()->initWithOdinString(ign)
	defer c->release()
	defer ci->release()
	return msgSend(^NS.Event, NS.Event, "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
		NS.EventType.KeyDown, NS.Point{}, flags, NS.TimeInterval(0), NS.Integer(0), NS.id(nil), c, ci, NS.BOOL(false), code)
}

// Cmd-Option-P reaches the Preview switch of the open list only: it is not Cmd-P (no
// command palette opens), it types nothing into the query, and outside a list it does
// nothing. Cmd-Shift-Option-P is unchanged; Cmd-P opens the palette, also over a list.
@(test)
test_preview_shortcut_route :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-key-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), "fn alpha() {}\nfn beta() {}\n")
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
	testing.expect(t, nav.open_path(app, "main.rs"))
	app.mode = .Normal
	cmd_opt_p := key_event("π", "p", 35, {.Command, .Option})
	cmd_p := key_event("p", "p", 35, {.Command})
	cmd_opt_shift_p := key_event("∏", "P", 35, {.Command, .Option, .Shift})

	handle_key(st, cmd_opt_p) // in the code: nothing
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.preview_on, nav.PREVIEW_DEFAULTS)

	handle_key(st, cmd_p) // the command palette
	testing.expect(t, app.keys.open && app.keys.run && app.mode == .Normal)
	nav.handle_event(app, nav.Key.Escape)
	handle_key(st, key_event(" ", " ", 49, {})) // Space f: the file picker
	handle_key(st, key_event("f", "f", 3, {}))
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	nav.handle_event(app, 'm')
	handle_key(st, cmd_opt_p)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	testing.expect(t, !app.keys.open)
	testing.expect(t, app.preview_on[.Files])
	testing.expect_value(t, string(app.picker.query[:]), "m") // nothing typed
	handle_key(st, cmd_opt_shift_p)
	testing.expect(t, app.preview_on[.Files])
	handle_key(st, cmd_opt_p)
	testing.expect(t, !app.preview_on[.Files])
	handle_key(st, cmd_p) // the palette over the list; Esc: the list as it was
	testing.expect(t, app.keys.open && app.keys.ctx == .Files)
	nav.handle_event(app, nav.Key.Escape)
	testing.expect(t, app.mode == .Picker && string(app.picker.query[:]) == "m")
	nav.handle_event(app, nav.Key.Escape)

	nav.handle_event(app, 'g') // g s: this file's symbols
	nav.handle_event(app, 's')
	testing.expect_value(t, app.mode, nav.Mode.Symbols)
	handle_key(st, cmd_opt_p)
	testing.expect(t, !app.preview_on[.Symbols])
	testing.expect(t, app.preview_on[.Files] == false && app.preview_on[.Names])
	testing.expect_value(t, len(app.symbols.query), 0)
}
