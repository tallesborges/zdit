package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Space t on screen, with real keys and a real renderer: the panel shows the table under
// the cursor (the cursor's cell marked); a / match only in a link's hidden target marks
// the link's label and the title names the target; a click on a cell's character moves
// the cursor there; Esc hides the panel and the cursor and file stay; Cmd-P finds the
// command and runs it. With ZDIT_PREVIEW_DIR set: code-table-preview.png.

@(test)
test_md_table_preview_screen :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	dir := mt_dir(t)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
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
	lh := gc.line_h
	testing.expect(t, nav.open_path(app, "notes.md"))
	app.mode = .Normal
	mt_relayout(st)
	text := strings.clone(string(app.doc.text), context.temp_allocator)
	at := strings.index(text, "Bo |")
	app.view.cursor = at
	mt_type(st, " t")
	testing.expect(t, nav.table_preview_on(app), app.message)
	testing.expect_value(t, app.view.cursor, at)
	build_frame(&st.r, app, st.layout)
	p, shown := table_panel(app, gc, st.layout)
	testing.expect(t, shown && p.ok)
	n, _ := mt_rects(&st.r, st.layout.code_x, p.y, p.rows * lh, C_PANEL)
	testing.expect_value(t, n, 1)
	// The cursor's cell: one block in the panel, on the row its byte shows on.
	cy := p.y + (p.crow - app.table.scroll + 1) * lh
	cn, cx := mt_rects(&st.r, st.layout.code_x, cy, lh, C_CURSOR)
	testing.expect_value(t, cn, 1)
	testing.expect_value(t, cx, st.layout.gutter_w + nav.md_table_col(&p.t, at) * gc.cell_w)

	// / finds text only in a link's hidden target: the panel marks the label.
	mt_type(st, "/com/guide")
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	mt_relayout(st)
	testing.expect_value(t, app.view.cursor, strings.index(text, "com/guide"))
	testing.expect(t, nav.table_preview_on(app))
	build_frame(&st.r, app, st.layout)
	p, _ = table_panel(app, gc, st.layout)
	ly := p.y + (p.crow - app.table.scroll + 1) * lh
	mn, _ := mt_rects(&st.r, st.layout.code_x, ly, lh, C_MATCH)
	matched := 0
	for g in p.t.glyphs[p.t.rows[p.crow].lo:p.t.rows[p.crow].hi] {
		matched += 1 if g.link >= 0 else 0
	}
	testing.expect_value(t, mn, matched)
	testing.expect(t, strings.contains(nav.table_preview_title(app, &p.t), "https://example.com/guide"))
	if d, has_dir := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has_dir {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/code-table-preview.png", d))
	}
	// A click on a cell's character puts the cursor on its byte.
	ana := strings.index(text, "Ana")
	g := p.t.glyphs[nav.md_table_glyph(&p.t, ana)]
	mouse_down(st, st.layout.gutter_w + g.col * gc.cell_w + 1, p.y + (g.row - app.table.scroll + 1) * lh + 1, 1, false)
	testing.expect_value(t, app.view.cursor, ana)
	testing.expect(t, nav.table_preview_on(app))

	// Esc hides it; the cursor and the file stay.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect(t, !nav.table_preview_on(app))
	testing.expect_value(t, app.view.cursor, ana)
	testing.expect_value(t, string(app.doc.text), text)

	// Cmd-P finds it and runs it.
	nav.handle_event(app, nav.Key.Palette)
	mt_type(st, "preview the table")
	found := false
	for row in app.keys.rows {
		found ||= row.binding >= 0 && nav.BINDINGS[row.binding].act == .Table_Preview
	}
	testing.expect(t, found)
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	testing.expect(t, nav.table_preview_on(app), app.message)
	testing.expect_value(t, app.view.cursor, ana)
}
