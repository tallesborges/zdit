package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Markdown pipe tables in the chat transcript, with real keys (handle_key) and a real
// renderer: a reply's table drawn as cells (the VIEW cursor and a selection on the cells,
// links underlined, the link target in the status line; Cmd-C copies the Markdown
// source; a click on a link label opens it), wide and in the narrowest pane, where a
// table with too many columns stays text. The helpers here serve md_reader_test.odin
// too. With ZDIT_PREVIEW_DIR set, the frames are saved there: chat-table-wide.png and
// chat-table-narrow.png.

@(private)
MT_TABLE :: "| Area | Owner | Notes |\n" +
	"|:-----|:-----:|------:|\n" +
	"| `cache \\| store` | **Ana** | see [design notes](docs/design.md) |\n" +
	"| Sync | Bo | read [the guide](https://example.com/guide) before you change the retry rules |\n" +
	"| Mail | Cy | [write](mailto:team@example.com) |"

@(private)
MT_WIDE :: "| a | b | c | d | e | f | g | h |\n|---|---|---|---|---|---|---|---|\n| 1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 |"

@(private)
MT_REPLY :: "Here is the split of the work.\n\n" + MT_TABLE + "\n\nAnd a wide one:\n\n" + MT_WIDE + "\n\nThat is all."

@(private, thread_local)
mt_copied: string

@(private, thread_local)
mt_opened: string

@(private)
mt_state :: proc(t: ^testing.T, dir: string) -> (st: ^State, ok: bool) {
	st = state_new()
	app := &st.app
	nav.app_init(app, dir)
	app.copy = proc(text: string) -> bool {
		delete(mt_copied)
		mt_copied = strings.clone(text)
		return true
	}
	app.open_url = proc(url: string) -> bool {
		delete(mt_opened)
		mt_opened = strings.clone(url)
		return true
	}
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return st, false
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	st.scale = 2
	st.px_w, st.px_h = 2400, 1400
	return st, true
}

@(private)
mt_dir :: proc(t: ^testing.T) -> string {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zmt-*", context.allocator)
	testing.expect(t, err == nil)
	_ = os.make_directory_all(fmt.tprintf("%s/docs", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/docs/design.md", dir), "# Design\n")
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), "# Notes\n\n" + MT_TABLE + "\n\nEnd.\n")
	return dir
}

@(private)
mt_relayout :: proc(st: ^State) {
	st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
}

@(private)
mt_type :: proc(st: ^State, s: string) {
	for ch in s {
		buf, n := utf8.encode_rune(ch)
		handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		mt_relayout(st)
	}
}

// The rects of `color` drawn `lh` tall at row top `y` (from x0 on): how many and the
// leftmost.
@(private)
mt_rects :: proc(r: ^Renderer, x0, y, h: int, color: Color) -> (n, min_x: int) {
	min_x = max(int)
	for i in r.insts {
		if i.uv_size.x == 0 && i.color == color && int(i.pos.y) == y && int(i.pos.x) >= x0 && int(i.size.y) == h {
			n += 1
			min_x = min(min_x, int(i.pos.x))
		}
	}
	return
}

@(test)
test_md_table_chat_screen :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	mouse = {} // a click here starts a drag: the runner reuses this thread for other tests
	defer mouse = {}
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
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
	cw, lh := gc.cell_w, gc.line_h
	c := &app.chat
	c.shown, c.started, c.root, c.keys = true, true, app.root, true // no engine: the transcript only
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.cols = 76
	it := nav.Chat_Item{kind = .Agent, who = strings.clone("Z")}
	append(&it.text, ..transmute([]u8)string(MT_REPLY))
	append(&c.items, it)
	c.dirty = true
	nav.chat_poll(app)
	mt_relayout(st)
	g := chat_geom(app, gc, st.layout)
	nav.chat_wrap(c, chat_wrap_cols(g))
	testing.expect_value(t, len(c.tables), 2)
	text := string(c.doc.text)

	// Into the transcript, then down to the table's first row with j.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	mt_type(st, "kgg")
	testing.expect(t, c.focus == .Transcript)
	for _ in 0 ..< 20 {
		if _, k, is := nav.chat_row_table(c, nav.chat_trow(c)); is && k >= 2 {
			break
		}
		mt_type(st, "j")
	}
	under :: proc(c: ^nav.Chat) -> string {return string(c.doc.text[c.tpos:])}
	testing.expect(t, strings.has_prefix(under(c), "cache"), under(c))
	// w moves by the source's words and lands on what the table draws; $ on the last
	// character drawn (the link target and outer pipe are hidden).
	mt_type(st, "$")
	testing.expect(t, strings.has_prefix(under(c), "s](docs/design.md)"), under(c))
	testing.expect(t, strings.contains(nav.chat_link_hint(c), "docs/design.md"), nav.chat_link_hint(c))
	// v over two cells: drawn on the cells; Cmd-C copies the Markdown source.
	mt_type(st, "0v")
	mt_type(st, "fA") // to Ana (the ** are hidden: f lands on the letter)
	testing.expect(t, strings.has_prefix(under(c), "Ana"), under(c))
	lo, hi, has := nav.chat_tselection(c)
	testing.expect(t, has)
	build_frame(&st.r, app, st.layout)
	trow := nav.chat_trow(c)
	y := g.body_y + (trow - c.scroll) * lh
	x0 := g.text_x + 2 * cw
	n, _ := mt_rects(&st.r, g.x, y, lh, C_VISUAL)
	testing.expectf(t, n >= len("cache | store") + 1, "selection cells drawn: %d", n)
	cn, cx := mt_rects(&st.r, g.x, y, lh, C_CURSOR)
	testing.expect_value(t, cn, 1)
	testing.expect_value(t, cx, x0 + nav.chat_row_col(c, trow, c.tpos) * cw)
	handle_key(st, key_event("c", "c", 8, {.Command}))
	testing.expect_value(t, mt_copied, text[lo:hi])
	testing.expect_value(t, mt_copied, "cache \\| store` | **A") // the source bytes, hidden ones too
	if d, has_dir := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has_dir {
		mt_type(st, "j") // the cursor on the link row, its target in the status line
		mt_type(st, "fg")
		build_frame(&st.r, app, st.layout)
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/chat-table-wide.png", d))
	}

	// A click on a link's label opens it (the stub opener: the system in the app).
	label := strings.index(text, "the guide")
	row := -1
	rows := nav.chat_wrap(c, chat_wrap_cols(g))
	for _, i in rows {
		if tb, k, is := nav.chat_row_table(c, i); is && nav.md_table_glyph(tb, label) >= 0 && tb.glyphs[nav.md_table_glyph(tb, label)].row == k {
			row = i
		}
	}
	testing.expect(t, row >= 0)
	tb, _, _ := nav.chat_row_table(c, row)
	col := tb.glyphs[nav.md_table_glyph(tb, label)].col
	c.scroll = max(row - 2, 0)
	c.follow = false
	mt_relayout(st)
	mouse_down(st, x0 + col * cw + cw / 2, g.body_y + (row - c.scroll) * lh + lh / 2, 1, false)
	testing.expect_value(t, mt_opened, "https://example.com/guide")
	// Underlined: the label's cells have a line in the link color under them.
	build_frame(&st.r, app, st.layout)
	ul := 0
	for i in st.r.insts {
		if i.uv_size.x == 0 && i.color == KIND_COLOR[.Link_Text] && int(i.size.y) < lh / 4 && int(i.pos.y) > g.body_y + (row - c.scroll) * lh && int(i.pos.y) < g.body_y + (row - c.scroll + 1) * lh {
			ul += 1
		}
	}
	testing.expect_value(t, ul, len("the guide"))

	// The narrowest pane: the first table wraps in its cells, the eight-column one is
	// text (its cells would not fit).
	c.cols = 30
	mt_relayout(st)
	g = chat_geom(app, gc, st.layout)
	rows = nav.chat_wrap(c, chat_wrap_cols(g))
	testing.expect_value(t, len(c.tables), 1)
	testing.expect(t, c.tables[0].width <= chat_wrap_cols(g), fmt.tprint(c.tables[0].width))
	wide := strings.index(text, "| a | b |")
	plain := false
	for r, i in rows {
		if r[0] == wide && c.row_table[i][0] < 0 {
			plain = true
		}
	}
	testing.expect(t, plain)
	if d, has_dir := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has_dir {
		c.tpos = strings.index(text, "retry")
		nav.chat_trow_show(c)
		build_frame(&st.r, app, st.layout)
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/chat-table-narrow.png", d))
	}
}
