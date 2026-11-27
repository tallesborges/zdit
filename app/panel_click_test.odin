package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

import nav "../navcore"

// Headless: no window. A click on a panel at the pixel rows the panels draw selects and
// opens that row; the query line, empty rows, and the second click of a double click do
// nothing; a click outside closes the panel. Retina-sized cells (odd line height, so
// the line_h / 8 offset rounds).
@(test)
test_panel_click_geometry :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-click-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for i in 0 ..< 40 {
		_ = os.write_entire_file(fmt.tprintf("%s/f%02d.txt", dir, i), "alpha beta\n")
	}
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
	testing.expect(t, app.files_done)
	gc := &st.r.gc
	gc.scale = 2
	gc.cell_w = 18
	gc.line_h = 37
	st.scale = 2
	st.px_w, st.px_h = 2400, 1600
	testing.expect(t, nav.open_path(app, "f00.txt"))
	app.mode = .Normal
	relayout :: proc(st: ^State) {
		st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	relayout(st)
	before := app.view

	nav.handle_event(app, nav.Key.Ctrl_P)
	relayout(st)
	p := &app.picker
	lh := gc.line_h
	px, py, pw := st.layout.panel[0], st.layout.panel[1], st.layout.panel[2]
	rows := app.picker_rows
	testing.expect(t, rows > 3 && len(p.matches) > rows)
	// Each drawn row, top and bottom pixel; the pixel above row 0 is the query line.
	for i in 0 ..< rows {
		ry := py + (i + 1) * lh + lh / 8
		testing.expect_value(t, panel_row_at(st, px + 1, ry), i)
		testing.expect_value(t, panel_row_at(st, px + pw - 1, ry + lh - 1), i)
	}
	testing.expect_value(t, panel_row_at(st, px + 10, py + lh + lh / 8 - 1), -1)
	testing.expect_value(t, panel_row_at(st, px + 10, py + 2), -1)
	testing.expect_value(t, panel_row_at(st, px - 1, py + 2 * lh), -1)

	// The query line: nothing.
	mouse_down(st, px + 10, py + lh / 2, 1, false)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	// Scrolled by the wheel, then a click on row 2, then the double click's second
	// click on the same pixel (now over the code): ignored, no word selected.
	nav.panel_scroll(app, 3)
	want := app.snap.paths[p.matches[3 + 2].index]
	x, y := px + pw / 2, py + 3 * lh + lh / 8 + lh / 2
	mouse_down(st, x, y, 1, false)
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.doc.path, want)
	relayout(st)
	mouse_down(st, x, y, 2, false)
	testing.expect_value(t, app.visual.kind, nav.Visual_Kind.None)
	testing.expect_value(t, app.doc.path, want)
	nav.handle_event(app, nav.Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "f00.txt")
	testing.expect_value(t, app.view, before)
	// After that, a new double click in the code selects a word again.
	relayout(st)
	cx, cy := st.layout.gutter_w + st.r.gc.cell_w / 2, st.layout.text_y + lh / 2
	mouse_down(st, cx, cy, 1, false)
	mouse_down(st, cx, cy, 2, false)
	testing.expect_value(t, app.visual.kind, nav.Visual_Kind.Char)
	nav.visual_cancel(app)

	// Filtered to one file: the second row is empty.
	nav.handle_event(app, nav.Key.Ctrl_P)
	for r in "f39" {
		nav.handle_event(app, r)
	}
	relayout(st)
	testing.expect_value(t, len(p.matches), 1)
	mouse_down(st, px + 10, py + 2 * lh + lh / 8 + 2, 1, false)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	// Outside the panel: closes it, as Esc.
	mouse_down(st, px - 4, py + 2 * lh, 1, false)
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.doc.path, "f00.txt")
}

// Headless: the Cmd-P palette. A click on a command row runs it (Cmd-B: the tree hides),
// a click on a heading does nothing, a click outside closes it as Esc. A command the app
// runs (Cmd-W: close the tab) runs after the palette closes (palette_after); Cmd-Q quits.
@(test)
test_palette_click :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-palette-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for i in 0 ..< 3 {
		_ = os.write_entire_file(fmt.tprintf("%s/f%02d.txt", dir, i), "alpha beta\n")
	}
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
	testing.expect(t, nav.open_path(app, "f00.txt"))
	app.mode = .Normal
	app.tree_shown = true
	relayout :: proc(st: ^State) {
		st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	ks := &app.keys
	lh := gc.line_h
	row_y :: proc(st: ^State, i: int) -> int {
		lh := st.r.gc.line_h
		return st.layout.panel[1] + (i - st.app.keys.scroll + 1) * lh + lh / 8 + lh / 2
	}

	nav.handle_event(app, nav.Key.Palette)
	relayout(st)
	keys :: proc(app: ^nav.App, s: string) {
		for r in s {
			nav.handle_event(app, r)
		}
	}
	keys(app, "folder tree")
	sel := ks.sel
	testing.expect(t, ks.rows[sel].binding >= 0 && nav.BINDINGS[ks.rows[sel].binding].act == .Tree_Toggle)
	x := st.layout.panel[0] + st.layout.panel[2] / 2
	palette_click(st, x, row_y(st, 0)) // a heading
	testing.expect(t, ks.open && app.tree_shown)
	palette_click(st, x, row_y(st, sel))
	testing.expect(t, !ks.open && !app.tree_shown)
	palette_after(st)
	testing.expect(t, !st.quit)

	// Outside: Esc.
	nav.handle_event(app, nav.Key.Palette)
	relayout(st)
	palette_click(st, 2, st.px_h - lh / 2)
	testing.expect(t, !ks.open && app.mode == .Normal && app.doc != nil)
	palette_after(st)

	// Cmd-W from the palette closes the tab, after the palette is closed; Cmd-Q quits.
	testing.expect(t, nav.open_path(app, "f01.txt"))
	app.mode = .Normal
	tabs := len(app.tabs)
	nav.handle_event(app, nav.Key.Palette)
	keys(app, "close the panel")
	nav.handle_event(app, nav.Key.Enter)
	testing.expect_value(t, len(app.tabs), tabs) // not yet: the app runs it
	palette_after(st)
	testing.expect_value(t, len(app.tabs), tabs - 1)
	testing.expect(t, !st.quit)
	nav.handle_event(app, nav.Key.Palette)
	keys(app, "quit")
	nav.handle_event(app, nav.Key.Enter)
	palette_after(st)
	testing.expect(t, st.quit)
}
