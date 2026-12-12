package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Dragging the Git sidebar's left edge: the width is the same on both tabs and stays
// after hiding and showing it; it is clamped to leave code room, and in a narrow window
// the sidebar still covers the code. The edge takes presses next to it, not on the
// code's scroll bar, the tab strip, a sidebar row's text, or an open list. Headless:
// fixed cell metrics, no window; ZDIT_PREVIEW_DIR saves an offscreen frame as PNG.

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32

@(test)
test_changes_pane_resize :: proc(t: ^testing.T) {
	// The width rules.
	testing.expect_value(t, nav.changes_drag_cols(200, 30, 10), nav.CHANGES_PANE_MIN)
	testing.expect_value(t, nav.changes_drag_cols(200, 30, 70), 70)
	testing.expect_value(t, nav.changes_drag_cols(200, 30, 150), 200 - 30 - nav.CHANGES_CODE_MIN)
	testing.expect_value(t, nav.changes_drag_cols(40, 0, 30), 30) // narrow: may cover the code
	testing.expect_value(t, nav.changes_drag_cols(40, 0, 60), 36)
	cols, overlay := nav.changes_pane_cols(200, 30, 70)
	testing.expect(t, cols == 70 && !overlay)
	cols, overlay = nav.changes_pane_cols(200, 30)
	testing.expect(t, cols == 48 && !overlay) // automatic
	cols, overlay = nav.changes_pane_cols(120, 30, 70) // a smaller window: what is left
	testing.expect(t, cols == 120 - 30 - nav.CHANGES_CODE_MIN && !overlay)
	cols, overlay = nav.changes_pane_cols(50, 20, 70) // too narrow: over the code
	testing.expect(t, cols == 46 && overlay)

	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-pane-resize-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	script := `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
i=1; while [ $i -le 300 ]; do echo "line $i"; i=$((i+1)); done > long.txt
printf 'one\n' > a.txt
git add -A && git commit -q -m base
i=1; while [ $i -le 200 ]; do echo "two $i"; i=$((i+1)); done >> a.txt # a long diff: shown with the sidebar, it has a scroll bar too
`
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup: %s%s", string(out), string(errout)) {
		return
	}
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "long.txt")) // long: the code has a scroll bar
	app.mode = .Normal
	W, H :: 3200, 1400
	st.px_w, st.px_h = W, H
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	nav.handle_event(app, nav.Key.Changes)
	start = time.tick_now()
	for (app.changes.result == nil || app.changes.job != nil || len(app.diff.jobs) > 0) && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	relayout(st)
	l := st.layout
	auto_w := l.pane[2]
	testing.expect_value(t, auto_w, nav.CHANGES_PANE_MAX * CW + CW / 2) // automatic until dragged
	testing.expect_value(t, l.code_r, l.pane[0])
	testing.expect(t, l.vbar[2] > 0 && l.vbar[0] + l.vbar[2] == l.pane[0])
	slop := divider_slop(gc)
	edge := l.pane[0]
	mid := H / 2

	// Hover: on the edge the resize cursor and the edge's color; not on the scroll bar
	// left of it, the tab strip, or a row's text.
	mouse = {}
	mouse_hover(st, edge + slop / 2, mid, true)
	testing.expect(t, mouse.on_pane_divider && mouse.cursor == 2)
	mouse_hover(st, l.vbar[0] + 1, mid, true)
	testing.expect(t, !mouse.on_pane_divider)
	mouse_hover(st, edge - 1, LH / 2, true) // left of it, in the tab strip
	testing.expect(t, !mouse.on_pane_divider)
	mouse_hover(st, edge + 4 * CW, mid, true)
	testing.expect(t, !mouse.on_pane_divider)
	mouse_hover(st, -1, -1, false)

	// A press on the scroll bar next to the edge is the scroll bar's (and, as any press
	// outside the sidebar, takes the keyboard from it).
	top := app.view.top
	mouse_down(st, l.vbar[0] + 1, l.vbar[1] + l.vbar[3] - 4, 1, false)
	testing.expect(t, mouse.drag == .Bar && app.view.top > top)
	mouse.drag = .None
	nav.focus_changes(app)
	relayout(st)

	// Drag the edge left: wider, and the code narrower. The sidebar keeps the keyboard.
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	mouse_down(st, edge + 2, mid, 1, false)
	testing.expect_value(t, mouse.drag, Drag.Pane_Divider)
	mouse_dragged(st, edge - 20 * CW, mid) // the edge stays under the pointer
	mouse.drag = .None
	testing.expect_value(t, app.changes.cols, nav.CHANGES_PANE_MAX + 20)
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	relayout(st)
	wide := st.layout.pane[2]
	testing.expect_value(t, wide, (nav.CHANGES_PANE_MAX + 20) * CW + CW / 2)
	testing.expect_value(t, st.layout.code_r, st.layout.pane[0])

	// The same width on the History tab, and after hiding and showing the sidebar.
	nav.handle_event(app, nav.Key.Tab)
	testing.expect_value(t, app.changes.tab, nav.Sidebar_Tab.History)
	relayout(st)
	testing.expect_value(t, st.layout.pane[2], wide)
	nav.handle_event(app, nav.Key.History) // hides it
	relayout(st)
	testing.expect_value(t, st.layout.pane[2], 0)
	nav.handle_event(app, nav.Key.Changes)
	relayout(st)
	testing.expect_value(t, st.layout.pane[2], wide)

	// Drag right, past the right edge: the least width. Far left: the code keeps room.
	edge = st.layout.pane[0]
	mouse_down(st, edge, mid, 1, false)
	mouse_dragged(st, W + 100, mid)
	testing.expect_value(t, app.changes.cols, nav.CHANGES_PANE_MIN)
	mouse_dragged(st, 0, mid)
	mouse.drag = .None
	relayout(st)
	tree_cols := st.layout.side_cols
	testing.expect_value(t, app.changes.cols, W / CW - tree_cols - nav.CHANGES_CODE_MIN)
	testing.expect(t, st.layout.pane[0] - st.layout.code_x >= (nav.CHANGES_CODE_MIN - 1) * CW)
	testing.expect_value(t, st.layout.code_r, st.layout.pane[0])
	// A smaller window: the width shrinks to what is left; back to the large one: it
	// comes back.
	remembered := app.changes.cols
	st.px_w = 1600
	relayout(st)
	testing.expect_value(t, st.layout.pane[2], (1600 / CW - st.layout.side_cols - nav.CHANGES_CODE_MIN) * CW + CW / 2)
	testing.expect_value(t, app.changes.cols, remembered)
	// Too narrow: the sidebar covers the code, its edge still drags.
	st.px_w = 700
	relayout(st)
	testing.expect(t, st.layout.code_r == st.px_w && st.layout.pane[0] + st.layout.pane[2] == st.px_w)
	mouse_down(st, st.layout.pane[0] + 1, mid, 1, false)
	testing.expect_value(t, mouse.drag, Drag.Pane_Divider)
	mouse_dragged(st, st.px_w - (20 * CW + CW / 2), mid)
	mouse.drag = .None
	testing.expect_value(t, app.changes.cols, 20)
	relayout(st)
	testing.expect_value(t, st.layout.pane[2], 20 * CW + CW / 2)
	st.px_w = W
	app.changes.cols = nav.CHANGES_PANE_MAX + 20
	relayout(st)

	// Rows still take presses right of the edge zone (here the open/close mark); the
	// name opens the file; the tabs still switch.
	nav.sidebar_show_tab(app, .Changes)
	relayout(st)
	edge = st.layout.pane[0]
	row := 0
	for r, i in app.changes.rows {
		if r.kind == .File {
			row = i
		}
	}
	ry := LH + (row - app.changes.scroll) * LH + LH / 2
	open0 := app.changes.rows[row].open
	mouse_down(st, edge + slop + 1, ry, 1, false)
	testing.expect(t, mouse.drag != .Pane_Divider)
	testing.expect(t, app.changes.rows[row].open != open0) // the mark: opened or closed
	relayout(st)
	mouse_down(st, edge + st.layout.pane[2] / 2, ry, 1, false)
	testing.expect_value(t, app.doc.path, "a.txt")
	mouse.drag = .None
	relayout(st)
	pt := pane_title(app, gc, st.layout)
	mouse_down(st, pt.tab_x[.History] + pt.tab_w[.History] / 2, LH / 2, 1, false)
	testing.expect_value(t, app.changes.tab, nav.Sidebar_Tab.History)
	nav.sidebar_show_tab(app, .Changes)
	relayout(st)

	// A list over the edge: the press is the list's (it closes), not a drag.
	nav.handle_event(app, nav.Key.Escape)
	app.mode = .Normal
	app.preview_on = {}
	nav.handle_event(app, nav.Key.Files)
	relayout(st)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	mouse_down(st, st.layout.pane[0] + 1, mid, 1, false)
	testing.expect(t, mouse.drag != .Pane_Divider)
	mouse.drag = .None
	nav.handle_event(app, nav.Key.Escape)
	// The tree's edge still resizes the tree.
	relayout(st)
	mouse_down(st, st.layout.side_w, mid, 1, false)
	testing.expect_value(t, mouse.drag, Drag.Divider)
	mouse.drag = .None
	mouse = {}

	dir_png, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if !preview {
		return
	}
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2, DEFAULT_FONT_SET)
	defer delete(st.r.insts)
	pane_mouse = {}
	app.changes.cols = 70
	st.layout = layout(app, &st.r.gc, 2400, 1400)
	mouse.on_pane_divider = true // as when the pointer is on the edge
	offscreen_png(t, st, 2400, 1400, fmt.tprintf("%s/changes-pane-resized.png", dir_png))
	mouse = {}
}
