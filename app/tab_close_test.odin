package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

import nav "../navcore"

// Headless: the middle button on a tab closes that tab only when it goes down and up on
// the same tab; other buttons, other places, and open panels do nothing; the left
// button still shows a tab.
@(test)
test_middle_click_tab :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-middle-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for i in 0 ..< 4 {
		_ = os.write_entire_file(fmt.tprintf("%s/t%d.txt", dir, i), "alpha beta\n")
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
	for i in 0 ..< 4 {
		testing.expect(t, nav.open_path(app, fmt.tprintf("t%d.txt", i)))
	}
	app.mode = .Normal
	relayout :: proc(st: ^State) {
		st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	relayout(st)
	center :: proc(st: ^State, i: int) -> (x, y: int) {
		s := tab_strip(&st.app, &st.r.gc, st.layout)
		return s.x[i] + s.w[i] / 2, st.r.gc.line_h / 2
	}
	middle :: proc(st: ^State, x0, y0, x1, y1: int, button := 2) {
		mouse_other(st, x0, y0, button, true, true)
		mouse_other(st, x1, y1, button, false, true)
		relayout(st)
	}
	testing.expect_value(t, app.doc.path, "t3.txt")
	view, jumps := app.view, len(app.jumps)

	// A background tab: closed; the reader and the history stay.
	x, y := center(st, 1)
	middle(st, x, y, x, y)
	testing.expect_value(t, len(app.tabs), 3)
	testing.expect(t, nav.tab_index(app, app.docs["t1.txt"]) < 0)
	testing.expect_value(t, app.doc.path, "t3.txt")
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, len(app.jumps), jumps)

	// Down on one tab, up on another: nothing.
	x0, y0 := center(st, 0)
	x1, y1 := center(st, 1)
	middle(st, x0, y0, x1, y1)
	testing.expect_value(t, len(app.tabs), 3)
	// Other buttons: nothing (3 and 4 are the side buttons).
	middle(st, x0, y0, x0, y0, 3)
	middle(st, x0, y0, x0, y0, 0) // not sent as OtherMouse, but never a close
	testing.expect_value(t, len(app.tabs), 3)
	// Outside a tab: the code, the strip past the last tab, the tree.
	s := tab_strip(app, gc, st.layout)
	past := s.x[s.end - 1] + s.w[s.end - 1] + 2
	middle(st, past, y0, past, y0)
	middle(st, st.layout.gutter_w + 40, st.layout.text_y + 3 * gc.line_h, st.layout.gutter_w + 40, st.layout.text_y + 3 * gc.line_h)
	middle(st, 10, gc.line_h / 2, 10, gc.line_h / 2)
	testing.expect_value(t, len(app.tabs), 3)
	// A panel open: nothing, and the panel stays.
	nav.handle_event(app, nav.Key.Ctrl_P)
	relayout(st)
	middle(st, x0, y0, x0, y0)
	testing.expect_value(t, len(app.tabs), 3)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	nav.handle_event(app, nav.Key.Escape)
	relayout(st)

	// The left button still shows a tab.
	mouse_down(st, x0, y0, 1, false)
	testing.expect_value(t, app.doc.path, "t0.txt")
	relayout(st)
	// The active tab: closed as Cmd-W, another tab is shown.
	x0, y0 = center(st, 0)
	middle(st, x0, y0, x0, y0)
	testing.expect_value(t, len(app.tabs), 2)
	testing.expect(t, app.doc != nil && app.doc.path != "t0.txt")
	testing.expect_value(t, app.mode, nav.Mode.Normal)
}
