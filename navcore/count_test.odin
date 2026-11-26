package navcore

import "core:fmt"
import "core:strings"
import "core:testing"

// 100 lines "  wNN alpha beta" (N from 1): the first non-blank is at column 2.
@(private = "file")
count_reader :: proc(app: ^App) -> ^Document {
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 100 {
		fmt.sbprintf(&b, "  w%d alpha beta\n", i)
	}
	d := doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone(strings.to_string(b)))
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	app.mode = .Normal
	set_viewport(app, 20, 80, 10)
	return d
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
cur_line :: proc(app: ^App) -> int {
	return line_of(app.doc, app.view.cursor)
}

@(private = "file")
cur_col :: proc(app: ^App) -> int {
	return visual_col(app.doc, app.view.cursor)
}

// Counts repeat h, j, k, l, w, b, $, and the arrows; they clamp at the edges and extend
// a selection. A bare 0 is the line start; after a digit it is part of the count.
@(test)
test_count_motions :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	d := count_reader(&app)

	type(&app, "12j")
	testing.expect_value(t, cur_line(&app), 12)
	type(&app, "10j") // 0 continues the count
	testing.expect_value(t, cur_line(&app), 22)
	type(&app, "3k")
	testing.expect_value(t, cur_line(&app), 19)
	type(&app, "0")
	testing.expect_value(t, cur_col(&app), 0)
	type(&app, "5l")
	testing.expect_value(t, cur_col(&app), 5)
	type(&app, "2h")
	testing.expect_value(t, cur_col(&app), 3)
	type(&app, "0") // bare 0 after a motion: the line start again
	testing.expect_value(t, cur_col(&app), 0)
	type(&app, "2w") // w20 alpha beta: "w20", then "alpha"
	testing.expect_value(t, cur_col(&app), 6)
	type(&app, "b")
	testing.expect_value(t, cur_col(&app), 2)
	type(&app, "2$") // the end of the next line
	testing.expect_value(t, cur_line(&app), 20)
	testing.expect_value(t, app.view.cursor, last_char(d, 20))

	type(&app, "4")
	handle_event(&app, Key.Down)
	testing.expect_value(t, cur_line(&app), 24)
	type(&app, "2")
	handle_event(&app, Key.Left)
	testing.expect_value(t, app.view.cursor, last_char(d, 24) - 2)

	// Clamped, and large counts stop at once.
	type(&app, "99999999999k")
	testing.expect_value(t, cur_line(&app), 0)
	testing.expect(t, app.count == 0)
	type(&app, "999l")
	testing.expect_value(t, app.view.cursor, last_char(d, 0))
	type(&app, "999h")
	testing.expect_value(t, cur_col(&app), 0)
	type(&app, "9999w")
	testing.expect_value(t, cur_line(&app), 99)
	type(&app, "500j")
	testing.expect_value(t, cur_line(&app), 99)
	testing.expect_value(t, len(app.jumps), 0) // counted motions are not jumps

	// In a selection the count extends it.
	type(&app, "gg")
	type(&app, "V3j")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	lo, hi, ok := visual_range(&app)
	testing.expect(t, ok)
	testing.expect_value(t, lo, 0)
	testing.expect_value(t, hi, line_start(d, 4))
}

// NG, Ngg, and :N go to line N (from 1, clamped) as one jump that Ctrl-O undoes;
// G and gg without a count keep their meaning.
@(test)
test_count_line_jumps :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	count_reader(&app)

	type(&app, "j5l")
	start := app.view
	type(&app, "50G")
	testing.expect_value(t, cur_line(&app), 49)
	testing.expect_value(t, cur_col(&app), 2) // first non-blank
	testing.expect_value(t, len(app.jumps), 1)
	testing.expect(t, app.view.top <= 49 && 49 < app.view.top + app.rows)
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, app.view, start)
	handle_event(&app, Key.Ctrl_I)
	testing.expect_value(t, cur_line(&app), 49)

	type(&app, "7gg")
	testing.expect_value(t, cur_line(&app), 6)
	type(&app, "G")
	testing.expect_value(t, cur_line(&app), 99)
	type(&app, "gg")
	testing.expect_value(t, cur_line(&app), 0)
	type(&app, "99999G")
	testing.expect_value(t, cur_line(&app), 99)
	type(&app, "1G")
	testing.expect_value(t, cur_line(&app), 0)

	// :N
	type(&app, ":25")
	testing.expect_value(t, app.mode, Mode.Search)
	testing.expect(t, app.search_line)
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, cur_line(&app), 24)
	jumps := len(app.jumps)
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, cur_line(&app), 0)
	handle_event(&app, Key.Ctrl_I)
	type(&app, ": 0 ") // spaces trimmed; 0 is the first line
	handle_event(&app, Key.Enter)
	testing.expect_value(t, cur_line(&app), 0)
	type(&app, ":1000000000000")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, cur_line(&app), 99)
	jumps = len(app.jumps)
	type(&app, ":1x")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, cur_line(&app), 99)
	testing.expect_value(t, app.message, ":1x: not a line number")
	type(&app, ":")
	handle_event(&app, Key.Enter) // empty: nothing
	type(&app, ":5")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	type(&app, ":5")
	handle_event(&app, Key.Backspace)
	handle_event(&app, Key.Backspace) // past the empty input: closes
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, cur_line(&app), 99)
	testing.expect_value(t, len(app.jumps), jumps)

	// / is still a search.
	type(&app, "/w30 ")
	testing.expect(t, !app.search_line)
	handle_event(&app, Key.Enter)
	testing.expect_value(t, cur_line(&app), 29)

	// No file: : does nothing.
	app.doc = nil
	type(&app, ":")
	testing.expect_value(t, app.mode, Mode.Normal)
}

// Esc, other keys, global shortcuts, and clicks cancel a count; g, z, and [ keep working.
@(test)
test_count_cancel :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	count_reader(&app)

	type(&app, "5")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.count, 0)
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 1)

	// Esc with a count and a selection: only the count goes.
	type(&app, "v3")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 2)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)

	type(&app, "4n") // another key drops the count
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 3)
	type(&app, "3]x")
	testing.expect_value(t, app.message, "]x: not a motion")
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 4)

	type(&app, "7")
	handle_event(&app, Key.Toggle_Tree) // a global shortcut
	handle_event(&app, Key.Toggle_Tree)
	app.mode = .Normal
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 5)

	type(&app, "8")
	code_click(&app, line_start(app.doc, 10), 1)
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 11)

	type(&app, "8")
	prefix_clear(&app) // Cmd shortcuts, focus changes
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 12)

	// z then another key: a message, nothing moves; z Esc: nothing.
	view := app.view
	type(&app, "zx")
	testing.expect_value(t, app.message, "zx: not a command")
	type(&app, "z")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.view, view)
	testing.expect(t, !app.pending_z)
	type(&app, "j")
	testing.expect_value(t, cur_line(&app), 13)
	type(&app, "Z") // uppercase Z is not bound: ZZ does not quit or scroll
	type(&app, "Z")
	testing.expect_value(t, cur_line(&app), 13)
	testing.expect(t, !app.pending_z)
}

// zz, zt, zb move the view, never the cursor, and stay inside the file.
@(test)
test_scroll_cursor_line :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	count_reader(&app)
	type(&app, "50G3l")
	cursor, jumps := app.view.cursor, len(app.jumps)
	type(&app, "zt")
	testing.expect_value(t, app.view.top, 49 - SCROLL_OFF)
	type(&app, "zb")
	testing.expect_value(t, app.view.top, 49 - 20 + 1 + SCROLL_OFF)
	type(&app, "zz")
	testing.expect_value(t, app.view.top, 49 - 10)
	type(&app, "5zt") // a count before z is dropped
	testing.expect_value(t, app.view.top, 49 - SCROLL_OFF)
	testing.expect_value(t, app.view.cursor, cursor)
	testing.expect_value(t, len(app.jumps), jumps)

	type(&app, "gg")
	type(&app, "zb")
	testing.expect_value(t, app.view.top, 0)
	type(&app, "zz")
	testing.expect_value(t, app.view.top, 0)
	type(&app, "G")
	type(&app, "zt")
	testing.expect_value(t, app.view.top, 80)
	type(&app, "zz")
	testing.expect_value(t, app.view.top, 80)

	// In a selection: the selection stays.
	type(&app, "40Gvjzt")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	testing.expect_value(t, app.view.top, 40 - SCROLL_OFF)
	testing.expect_value(t, cur_line(&app), 40)

	// A short file: the view stays at the top.
	d := doc_from_bytes(strings.clone("short.txt"), transmute([]u8)strings.clone("a\nb\nc\n"))
	app.docs[d.path] = d
	visual_cancel(&app)
	app.doc = d
	app.view = {cursor = line_start(d, 2)}
	type(&app, "zt")
	testing.expect_value(t, app.view.top, 0)
	type(&app, "zb")
	testing.expect_value(t, app.view.top, 0)
}
