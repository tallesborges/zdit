package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The chat pane's width, headless with the real mouse and key handlers: a third of the
// window until set (at most 72 cells, leaving 30 cells of code); dragging its left edge
// or Ctrl-B H / L sets any width from 30 cells up to one that leaves a sliver of code
// (nav.CHAT_CODE_SLIVER cells next to the tree), more than 160 in a wide window. A drag
// and the same number of key steps give the same width, from the chat both ways (H
// wider, L narrower) and from the code; held, the keys stop where a drag stops. A narrower window keeps the code's sliver and gives the width back when it
// grows again; a window too narrow for the pane and 30 cells floats it over the code.
// The message's height does not change.

@(test)
test_chat_width :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	mouse = {} // the runner reuses this thread for other tests
	defer mouse = {}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcw-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), "notes\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	gc := &st.r.gc
	CW :: 16
	gc.cell_w, gc.line_h, gc.scale = CW, 32, 2
	WIDE :: 300 // cells
	st.px_w, st.px_h = WIDE * CW, 1400
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	testing.expect(t, nav.open_path(app, "notes.md"))
	app.mode = .Normal
	app.tree_shown = true
	c := &app.chat
	c.shown, c.started, c.root = true, true, app.root
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	nav.chat_input_insert(c, "a message\nof two lines")
	relayout(st)
	cols :: proc(st: ^State) -> int {return st.layout.chat[2] / st.r.gc.cell_w}
	input_rows := chat_geom(app, gc, st.layout).input_rows
	tree := st.layout.side_cols
	testing.expect_value(t, tree, 40)

	// Automatic: a third of the window, at most 72.
	testing.expect_value(t, cols(st), nav.CHAT_PANE_MAX)

	// A drag of the left edge: more than 160 cells.
	drag :: proc(st: ^State, to_cols: int) {
		l := st.layout
		y := l.text_h / 2
		mouse_down(st, l.chat[0], y, 1, false)
		mouse_dragged(st, st.px_w - to_cols * st.r.gc.cell_w - st.r.gc.cell_w / 4, y)
		mouse = {}
		relayout(st)
	}
	testing.expect(t, on_chat_divider(st, st.layout.chat[0], st.layout.text_h / 2))
	drag(st, 220)
	testing.expect_value(t, c.cols, 220)
	testing.expect_value(t, cols(st), 220)
	// As far as it goes: the code keeps its sliver next to the tree; both edges stay apart.
	most := WIDE - tree - nav.CHAT_CODE_SLIVER
	drag(st, WIDE)
	testing.expect_value(t, c.cols, most)
	testing.expect_value(t, cols(st), most)
	l := st.layout
	// The sliver: the line numbers and a column (half a cell goes to each pane's edge).
	testing.expect(t, l.chat[0] - l.code_x >= (nav.CHAT_CODE_SLIVER - 1) * CW, fmt.tprint(l.chat[0] - l.code_x))
	testing.expect(t, l.code_r > l.gutter_w && app.cols >= 1, fmt.tprint(l.code_r, l.gutter_w, app.cols))
	testing.expect(t, l.chat[0] - l.side_w > 2 * divider_slop(gc)) // the tree's edge and the chat's are apart
	testing.expect(t, on_chat_divider(st, l.chat[0], l.text_h / 2))
	testing.expect_value(t, chat_geom(app, gc, st.layout).input_rows, input_rows)
	// Back: down to its minimum.
	drag(st, 1)
	testing.expect_value(t, c.cols, nav.CHAT_PANE_MIN)
	testing.expect_value(t, cols(st), nav.CHAT_PANE_MIN)

	// The keys and the drag agree: four H steps from a dragged width are the width four
	// steps wider dragged; held, H stops where the drag stops.
	drag(st, 100)
	c.keys = true
	pane_focus(st, {kind = .Chat})
	for _ in 0 ..< 4 {
		testing.expect(t, pane_resize(st, .Left))
		relayout(st)
	}
	by_keys := cols(st)
	drag(st, 100 + 4 * RESIZE_CELLS)
	testing.expect_value(t, cols(st), by_keys)
	for _ in 0 ..< 200 {
		pane_resize(st, .Left)
		relayout(st)
	}
	testing.expect_value(t, c.cols, most)
	testing.expect_value(t, cols(st), most)
	// From the chat, L moves its edge right: four steps from 100 are a drag to 84; held,
	// it stops at 30, where a drag stops. From the code, L moves the same edge alike.
	drag(st, 100)
	for _ in 0 ..< 4 {
		testing.expect(t, pane_resize(st, .Right))
		relayout(st)
	}
	by_keys = cols(st)
	drag(st, 100 - 4 * RESIZE_CELLS)
	testing.expect_value(t, cols(st), by_keys)
	for _ in 0 ..< 200 {
		pane_resize(st, .Right)
		relayout(st)
	}
	testing.expect_value(t, cols(st), nav.CHAT_PANE_MIN)
	drag(st, 100)
	pane_focus(st, {kind = .Code})
	testing.expect(t, pane_resize(st, .Right))
	relayout(st)
	testing.expect_value(t, cols(st), by_keys + 3 * RESIZE_CELLS)
	testing.expect_value(t, chat_geom(app, gc, st.layout).input_rows, input_rows)

	// A narrower window keeps the code's sliver; wider again, the set width comes back.
	drag(st, 200)
	st.px_w = 150 * CW
	relayout(st)
	tree = st.layout.side_cols
	testing.expect_value(t, cols(st), 150 - tree - nav.CHAT_CODE_SLIVER)
	testing.expect_value(t, st.layout.code_r, st.layout.chat[0]) // beside the code
	st.px_w = WIDE * CW
	relayout(st)
	testing.expect_value(t, cols(st), 200)
	// Too narrow for the pane and the sliver: it floats over the code.
	app.tree_shown = false
	st.px_w = 36 * CW
	relayout(st)
	w, overlay := nav.chat_pane_cols(36, 0, c.cols)
	testing.expect(t, overlay && w == 32, fmt.tprint(w, overlay))
	testing.expect_value(t, st.layout.code_r, st.px_w)
	// Unset: the automatic width again.
	c.cols = 0
	st.px_w = WIDE * CW
	relayout(st)
	testing.expect_value(t, cols(st), nav.CHAT_PANE_MAX)
}
