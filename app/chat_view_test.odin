package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The transcript's VIEW cursor with real keys (handle_key) on a reply that wraps: Esc
// then k enters it, w and e move by words across wrapped rows, v selects over the wrap,
// and the frame shows the cursor as a block on its character and the selection on both
// rows; Cmd-C copies it. f goes to the second of two file references on one line and
// Enter opens that one. The frame with the selection is saved as chat-view-select.png
// under ZDIT_PREVIEW_DIR.

@(private = "file")
cv_copied: string

@(test)
test_chat_view_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcv-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/app.odin", dir), "package app\n")
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.odin", dir), "package util\n")

	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.copy = proc(text: string) -> bool {
		delete(cv_copied)
		cv_copied = strings.clone(text)
		return true
	}
	defer delete(cv_copied)
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	gc := &st.r.gc
	cw, lh := gc.cell_w, gc.line_h
	st.scale = 2
	W, H :: 2400, 1400
	st.px_w, st.px_h = W, H

	c := &app.chat
	c.shown, c.started, c.root, c.keys = true, true, app.root, true // no engine: the transcript only
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.cols = 30 // the narrowest pane: the reply wraps
	it := nav.Chat_Item{kind = .Agent, who = strings.clone("Z")}
	append(&it.text, ..transmute([]u8)string("The handler lives in src/app.odin and src/util.odin; read both before you change the wrapped paragraph."))
	append(&c.items, it)
	c.dirty = true
	nav.chat_poll(app)
	testing.expect_value(t, len(c.links), 2)
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf := [1]u8{u8(ch)}
			handle_key(st, key_event(string(buf[:]), string(buf[:]), 0, {}))
			relayout(st)
		}
	}
	relayout(st)
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // Normal mode
	type(st, "k")
	testing.expect(t, c.focus == .Transcript && c.vim == .Normal)
	type(st, "ggjw")
	under :: proc(c: ^nav.Chat) -> string {return string(c.doc.text[c.tpos:])}
	testing.expect(t, strings.has_prefix(under(c), "handler"), under(c))

	// v over the wrap: "handler ... app.odin" spans two rows.
	type(st, "v3e")
	lo, hi, ok := nav.chat_tselection(c)
	testing.expect(t, ok)
	testing.expect_value(t, string(c.doc.text[lo:hi]), "handler lives in")
	type(st, "5e") // src / app . odin: on the next row
	lo, hi, ok = nav.chat_tselection(c)
	testing.expect_value(t, string(c.doc.text[lo:hi]), "handler lives in src/app.odin")
	g := chat_geom(app, gc, st.layout)
	rows := nav.chat_wrap(c, chat_wrap_cols(g))
	first, last := -1, -1
	for row, i in rows {
		if lo >= row[0] && lo < row[1] {
			first = i
		}
		if hi - 1 >= row[0] && hi - 1 < row[1] {
			last = i
		}
	}
	testing.expectf(t, first >= 0 && last > first, "the selection's rows: %d to %d", first, last)

	// Drawn: the selection on both rows, the cursor's block on its character.
	r := &st.r
	build_frame(r, app, st.layout)
	rects_on :: proc(r: ^Renderer, g: Chat_Geom, y, lh: int, color: Color) -> (n, min_x: int) {
		min_x = max(int)
		for i in r.insts {
			if i.uv_size.x == 0 && i.color == color && int(i.pos.y) == y && int(i.pos.x) >= g.x && int(i.size.y) == lh {
				n += 1
				min_x = min(min_x, int(i.pos.x))
			}
		}
		return
	}
	x0 := g.text_x + 2 * cw
	for i in first ..= last {
		y := g.body_y + (i - c.scroll) * lh
		n, _ := rects_on(r, g, y, lh, C_VISUAL)
		testing.expectf(t, n > 0, "row %d: no selection drawn", i)
	}
	trow := nav.chat_trow(c)
	testing.expect_value(t, trow, last)
	n, cx := rects_on(r, g, g.body_y + (trow - c.scroll) * lh, lh, C_CURSOR)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, cx, x0 + nav.chat_row_col(c, trow, c.tpos) * cw)
	if d, has := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has {
		offscreen_png(t, st, W, H, fmt.tprintf("%s/chat-view-select.png", d))
	}

	// Cmd-C copies the selection, with the space where the row wraps (no line break
	// that the text does not have); the cursor goes to its start.
	handle_key(st, key_event("c", "c", 8, {.Command}))
	testing.expect_value(t, cv_copied, "handler lives in src/app.odin")
	testing.expect(t, c.tvis == .None && strings.has_prefix(under(c), "handler"))

	// The second of two references on the line: f to it, Enter opens it.
	type(st, "fu")
	testing.expect(t, strings.has_prefix(under(c), "util.odin"), under(c))
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	testing.expect(t, app.doc != nil && app.doc.path == "src/util.odin")
	testing.expect(t, !c.keys)
}
