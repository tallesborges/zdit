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

@(private = "file", thread_local)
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
	cv_copied = "" // a test before on this thread freed its own
	defer {
		delete(cv_copied)
		cv_copied = "" // the runner reuses threads: the next test must not free it again
	}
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

// Shift-Tab with real keys: from a multiline message in Insert mode (on its second
// line, where k would not reach the transcript) to the transcript, the first time at
// the lowest row shown; back to the message in Insert mode, its cursor where it was, so
// typing goes on there. From Normal mode the same, and the transcript comes back at the
// place last read. Another thread starts at its own first place. Plain Tab still shows
// Threads, where Shift-Tab does nothing; an open picker keeps the key; an empty
// transcript keeps the keyboard in the message. Nothing in the transcript changes.
@(test)
test_chat_view_shift_tab :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcst-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = 16, 32, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	st.px_w, st.px_h = 2400, 1400
	c := &app.chat
	c.shown, c.started, c.root, c.keys = true, true, app.root, true // no engine: the transcript only
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.thread_id = strings.clone("thread-a")
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	shift_tab :: proc(st: ^State) {
		handle_key(st, key_event("\x19", "\x19", 48, {.Shift}))
		relayout(st)
	}
	tab :: proc(st: ^State) {
		handle_key(st, key_event("\t", "\t", 48, {}))
		relayout(st)
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf := [1]u8{u8(ch)}
			handle_key(st, key_event(string(buf[:]), string(buf[:]), 0, {}))
			relayout(st)
		}
	}
	draft :: proc(c: ^nav.Chat) -> string {return string(c.input[:])}

	// An empty transcript: the message keeps the keyboard.
	relayout(st)
	nav.chat_input_insert(c, "first line\nsecond")
	shift_tab(st)
	testing.expect(t, c.focus == .Draft && c.vim == .Insert)
	testing.expect(t, strings.contains(c.status, "empty"), c.status)

	it := nav.Chat_Item{kind = .Agent, who = strings.clone("Z", runtime.heap_allocator())}
	append(&it.text, ..transmute([]u8)string("One reply line.\nTwo reply line.\nThree reply line."))
	append(&c.items, it)
	c.dirty = true
	nav.chat_poll(app)
	relayout(st)
	before := strings.clone(string(c.doc.text), context.temp_allocator)

	// Insert mode, the second line: Shift-Tab reads the transcript from its lowest row.
	cur := c.cur
	testing.expect_value(t, cur, len(draft(c)))
	shift_tab(st)
	testing.expect(t, c.focus == .Transcript && c.vim == .Normal)
	testing.expect(t, strings.has_prefix(string(c.doc.text[c.tpos:]), "Three"), string(c.doc.text[c.tpos:]))
	type(st, "kw") // to "reply" of the second line
	read := c.tpos
	testing.expect(t, strings.has_prefix(string(c.doc.text[read:]), "reply line.\nThree"))
	testing.expect_value(t, c.cur, cur)
	// Back: Insert mode, the cursor where it was; typing goes on there.
	shift_tab(st)
	testing.expect(t, c.focus == .Draft && c.vim == .Insert && c.cur == cur)
	type(st, "!")
	testing.expect_value(t, draft(c), "first line\nsecond!")

	// Normal mode on the second line: the transcript at the place last read.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	relayout(st)
	testing.expect(t, c.vim == .Normal && c.focus == .Draft)
	type(st, "0")
	cur = c.cur
	shift_tab(st)
	testing.expect(t, c.focus == .Transcript && c.tpos == read)
	type(st, "j")
	read = c.tpos
	shift_tab(st)
	testing.expect(t, c.focus == .Draft && c.vim == .Normal && c.cur == cur)
	type(st, "x") // Normal mode keys work on the message again
	testing.expect_value(t, draft(c), "first line\necond!")

	// Plain Tab: Threads; Shift-Tab there does nothing; Tab back to the chat.
	tab(st)
	testing.expect(t, c.tab == .Threads)
	shift_tab(st)
	testing.expect(t, c.tab == .Threads && c.focus == .Draft)
	tab(st)
	testing.expect(t, c.tab == .Chat)
	// A picker keeps the key.
	c.pick = .Model
	shift_tab(st)
	testing.expect(t, c.focus == .Draft && c.pick == .Model)
	c.pick = .None

	// Another thread: its own first place; the first thread's place comes back.
	delete(c.thread_id)
	c.thread_id = strings.clone("thread-b")
	shift_tab(st)
	testing.expect(t, strings.has_prefix(string(c.doc.text[c.tpos:]), "Three"))
	shift_tab(st)
	delete(c.thread_id)
	c.thread_id = strings.clone("thread-a")
	shift_tab(st)
	testing.expect_value(t, c.tpos, read)
	shift_tab(st)
	testing.expect_value(t, string(c.doc.text), before)
}

// The message's selection with real keys on a line that wraps in the input: Esc, then
// 0 v $ selects the whole line over its wrapped rows, drawn on each of them; Cmd-C
// copies it to the clipboard with no line break where the rows wrap; the message stays.
@(test)
test_chat_draft_visual_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcdv-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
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
	cv_copied = "" // a test before on this thread freed its own
	defer {
		delete(cv_copied)
		cv_copied = "" // the runner reuses threads: the next test must not free it again
	}
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	gc := &st.r.gc
	lh := gc.line_h
	st.px_w, st.px_h = 2400, 1400
	c := &app.chat
	c.shown, c.started, c.root, c.keys = true, true, app.root, true
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.cols = 30 // the narrowest pane: the message wraps
	LINE :: "Ask why the cart total rounds twice before the tax is added"
	nav.chat_input_insert(c, LINE + "\nsecond")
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
	type(st, "gg0v$")
	lo, hi, ok := nav.chat_dselection(c)
	testing.expect(t, ok && string(c.input[lo:hi]) == LINE)
	g := chat_geom(app, gc, st.layout)
	rows := chat_input_rows(c, chat_input_cols(g))
	wrapped := 0
	for row in rows {
		if row[1] <= len(LINE) {
			wrapped += 1
		}
	}
	testing.expectf(t, wrapped >= 2, "the line takes %d rows", wrapped)
	build_frame(&st.r, app, st.layout)
	for i in 0 ..< wrapped {
		y := g.input_y + (i - c.input_scroll) * lh
		n := 0
		for inst in st.r.insts {
			if inst.uv_size.x == 0 && inst.color == C_VISUAL && int(inst.pos.y) == y && int(inst.pos.x) >= g.x {
				n += 1
			}
		}
		testing.expectf(t, n > 0, "input row %d: no selection drawn", i)
	}
	handle_key(st, key_event("c", "c", 8, {.Command}))
	testing.expect_value(t, cv_copied, LINE)
	testing.expect(t, c.dvis == .None && string(c.input[:]) == LINE + "\nsecond")
}
