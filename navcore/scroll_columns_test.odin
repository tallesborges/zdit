package navcore

import "core:strings"
import "core:testing"

// zl and zh through the reader's keys: the view moves by a column, or by a count; the
// cursor stays while it is on screen and moves to the nearest column shown when the
// scroll would hide it; the scroll stops at the left edge, at the widest line, and at
// the end of the cursor's line. A count before z is used only by zl and zh.
@(test)
test_scroll_columns_keys :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	long := strings.repeat("abcdefghij", 12, context.temp_allocator) // 120 columns
	text := strings.concatenate({long, "\n", long, "\nshort line\n"}, context.temp_allocator)
	d := doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone(text))
	app.docs[d.path] = d
	app.doc = d
	app.mode = .Normal
	set_viewport(&app, 10, 40, 10) // 40 columns: margin 4
	type :: proc(app: ^App, s: string) {
		for r in s {
			handle_event(app, r)
		}
	}
	col :: proc(app: ^App) -> int {return visual_col(app.doc, app.view.cursor)}

	// Cursor on column 10 of line 1: zl moves the view, the cursor stays.
	app.view.cursor = 10
	type(&app, "zl")
	testing.expect_value(t, app.view.left, 1)
	testing.expect_value(t, col(&app), 10)
	type(&app, "5zl")
	testing.expect_value(t, app.view.left, 6)
	testing.expect_value(t, col(&app), 10)
	// The scroll would hide it: it moves to the first column shown past the margin.
	type(&app, "10zl")
	testing.expect_value(t, app.view.left, 16)
	testing.expect_value(t, col(&app), 20)
	// j keeps the view (the cursor stays on screen) and the column.
	type(&app, "j")
	testing.expect_value(t, app.view.left, 16)
	testing.expect_value(t, col(&app), 20)
	// zh: left; the cursor moves in from the right edge when it would go off.
	type(&app, "10zh")
	testing.expect_value(t, app.view.left, 6)
	testing.expect_value(t, col(&app), 20)
	type(&app, "100zh")
	testing.expect_value(t, app.view.left, 0)
	testing.expect_value(t, col(&app), 20) // on screen: it stays
	type(&app, "zh")
	testing.expect_value(t, app.view.left, 0)
	// The widest line: the scroll stops with it in view.
	type(&app, "999zl")
	testing.expect_value(t, app.view.left, 120 - 40) // its last column at the right edge
	testing.expect(t, col(&app) >= app.view.left + 4)
	// On the short line, the scroll stops at its end: the cursor stays on screen.
	app.view.cursor = line_start(d, 2)
	app.view.left = 0
	type(&app, "30zl")
	testing.expect_value(t, line_of(d, app.view.cursor), 2)
	testing.expect_value(t, col(&app), len("short line") - 1)
	testing.expect(t, app.view.left <= col(&app))
	// A count before zz is dropped, as before; zz still centers.
	type(&app, "5zz")
	testing.expect_value(t, app.count, 0)
}
