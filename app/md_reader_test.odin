package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Markdown tables drawn in place in the code, with real keys (handle_key) and a real
// renderer: two tables drawn as cells (the cursor's block on the cell it shows), Insert
// mode draws the cursor's table as source and Esc as cells again, Space t switches one
// table, / in a hidden link target marks the link's label and the status bar shows the
// target, a click on a cell's character puts the cursor on its byte, and a narrow window
// scrolls the table sideways with the same layout. Cmd-P lists Space t. With
// ZDIT_PREVIEW_DIR set: code-tables.png (two tables, a / match in a hidden target) and
// code-tables-narrow.png.

@(private = "file")
MRS_TEXT :: "# Mirrors\n\n" +
	"| Mirror | Region | Link |\n" +
	"|:-------|:------:|-----:|\n" +
	"| one | `eu \\| west` | [download](https://example.com/files/a) |\n" +
	"| two | **us** | [download](https://example.com/files/b) |\n\n" +
	"Pick the nearest one.\n\n" +
	"| Step | Note |\n" +
	"|---|---|\n" +
	"| sync | read [the guide](docs/guide.md) first, then check the retry rules and the timeouts |\n"

@(test)
test_md_reader_screen :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	mouse = {} // a click here starts a drag: the runner reuses this thread for other tests
	defer mouse = {}
	context.allocator = runtime.heap_allocator()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zmr-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/mirrors.md", dir), MRS_TEXT)
	st, ok := mt_state(t, dir)
	defer state_free(st)
	app := &st.app
	defer nav.app_destroy(app)
	defer delete(st.r.insts)
	mt_copied, mt_opened = "", ""
	defer {
		delete(mt_copied)
		delete(mt_opened)
		mt_copied, mt_opened = "", ""
	}
	if !ok {
		return
	}
	gc := &st.r.gc
	cw, lh := gc.cell_w, gc.line_h
	testing.expect(t, nav.open_path(app, "mirrors.md"))
	app.mode = .Normal
	mt_relayout(st)
	text := strings.clone(string(app.doc.text), context.temp_allocator)
	line_y :: proc(st: ^State, line: int) -> int {
		return st.layout.text_y + (line - st.app.view.top) * st.r.gc.line_h
	}
	cursor_x :: proc(st: ^State) -> (n, x: int) {
		n, x = mt_rects(&st.r, st.layout.code_x, line_y(st, nav.line_of(st.app.doc, st.app.view.cursor)), st.r.gc.line_h, C_CURSOR)
		return
	}
	// The cursor on "us" (after the hidden **): its block where the cell draws it.
	us := strings.index(text, "us**")
	app.view.cursor = us
	build_frame(&st.r, app, st.layout)
	n, x := cursor_x(st)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, x, st.layout.gutter_w + (nav.reader_col(app, us) - app.view.left) * cw)
	testing.expect(t, nav.reader_col(app, us) != nav.visual_col(app.doc, us)) // the cell, not the source column

	// Insert mode: this table as source (the cursor at its source column); Esc: cells.
	mt_type(st, "i")
	build_frame(&st.r, app, st.layout)
	testing.expect(t, app.edit.insert)
	_, _, drawn := nav.md_reader_line(app, nav.line_of(app.doc, us))
	testing.expect(t, !drawn)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	mt_relayout(st)
	_, _, drawn = nav.md_reader_line(app, nav.line_of(app.doc, us))
	testing.expect(t, drawn)
	testing.expect_value(t, string(app.doc.text), text) // nothing typed: unchanged

	// Space t: this table's source only; again: cells.
	mt_type(st, " t")
	_, _, drawn = nav.md_reader_line(app, nav.line_of(app.doc, us))
	sync_line := nav.line_of(app.doc, strings.index(text, "| sync"))
	_, _, other := nav.md_reader_line(app, sync_line)
	testing.expect(t, !drawn && other)
	mt_type(st, " t")
	_, _, drawn = nav.md_reader_line(app, nav.line_of(app.doc, us))
	testing.expect(t, drawn)

	// / in a hidden target: the label marked, the target in the status bar.
	mt_type(st, "gg/files/b")
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	mt_relayout(st)
	testing.expect(t, strings.has_prefix(text[app.view.cursor:], "download](https://example.com/files/b)"), text[app.view.cursor:])
	build_frame(&st.r, app, st.layout)
	mn, _ := mt_rects(&st.r, st.layout.code_x, line_y(st, nav.line_of(app.doc, app.view.cursor)), lh, C_MATCH)
	testing.expect_value(t, mn, len("download"))
	hint := 0
	for i in st.r.insts {
		if int(i.pos.y) >= st.layout.text_h && i.uv_size.x != 0 && i.color == C_ACCENT {
			hint += 1
		}
	}
	testing.expect(t, hint >= len("https://example.com/files/b"), fmt.tprint(hint))
	testing.expect_value(t, mt_opened, "")
	if d, has := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/code-tables.png", d))
	}

	// A click on a cell's character: the cursor on its byte.
	t2, row, _ := nav.md_reader_line(app, sync_line)
	guide := strings.index(text, "the guide")
	g := t2.glyphs[nav.md_table_glyph(t2, guide)]
	testing.expect_value(t, g.row, row)
	mouse_down(st, st.layout.gutter_w + (g.col - app.view.left) * cw + 1, line_y(st, sync_line) + 1, 1, false)
	testing.expect_value(t, app.view.cursor, guide)

	// A narrow window: the same layout, scrolled sideways to keep the cursor in view.
	widths := t2.width
	st.px_w = st.layout.gutter_w + 20 * cw
	mt_relayout(st)
	testing.expect(t, app.cols < widths, fmt.tprint(app.cols, widths))
	app.view.cursor = strings.index(text, "timeouts |")
	nav.ensure_visible(app, false)
	t3, _, _ := nav.md_reader_line(app, sync_line)
	testing.expect_value(t, t3.width, widths)
	col := nav.reader_col(app, app.view.cursor)
	testing.expect(t, app.view.left > 0 && col >= app.view.left && col < app.view.left + app.cols, fmt.tprint(col, app.view.left, app.cols))
	build_frame(&st.r, app, st.layout)
	n, x = cursor_x(st)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, x, st.layout.gutter_w + (col - app.view.left) * cw)
	if d, has := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/code-tables-narrow.png", d))
	}
	st.px_w = 2400
	mt_relayout(st)

	// Cmd-P finds Space t.
	nav.handle_event(app, nav.Key.Palette)
	mt_type(st, "table at the cursor")
	found := false
	for r in app.keys.rows {
		found ||= r.binding >= 0 && nav.BINDINGS[r.binding].act == .Table_Source
	}
	testing.expect(t, found)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect_value(t, string(app.doc.text), text)
}
