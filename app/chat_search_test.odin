package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// / in the chat transcript with real keys (handle_key) and a real renderer: in the
// message's Insert mode / is a character of the message; in the transcript (VIEW) it
// starts a search, which takes the keys typed (Tab too does nothing), marks every match
// and puts letters on the ones shown, and Esc puts the cursor and the view back. Enter
// goes to a match only in a table link's hidden target: the label is marked and the
// status line shows the target; nothing opens; the next search goes on to the other
// link with the same label. With ZDIT_PREVIEW_DIR set: chat-search-typing.png and chat-search-url.png.

@(private = "file")
CSA_REPLY :: "The report lists two mirrors.\n\n" +
	"| Mirror | Link |\n" +
	"|---|---|\n" +
	"| one | [download](https://example.com/files/a) |\n" +
	"| two | [download](https://example.com/files/b) |\n\n" +
	"Pick the files mirror nearest to you; the files are the same."

@(test)
test_chat_search_screen :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcs-*", context.allocator)
	testing.expect(t, err == nil)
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
	c := &app.chat
	c.shown, c.started, c.root, c.keys = true, true, app.root, true // no engine: the transcript only
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.cols = 60
	it := nav.Chat_Item{kind = .Agent, who = strings.clone("Z")}
	append(&it.text, ..transmute([]u8)string(CSA_REPLY))
	append(&c.items, it)
	c.dirty = true
	nav.chat_poll(app)
	mt_relayout(st)
	text := strings.clone(string(c.doc.text), context.temp_allocator)

	// Insert mode: / is text of the message.
	mt_type(st, "see a/b")
	testing.expect_value(t, string(c.input[:]), "see a/b")
	testing.expect(t, !nav.chat_search_typing(c))

	// VIEW: / starts the search; the keys typed are its query, Tab does nothing.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	mt_relayout(st)
	mt_type(st, "k")
	testing.expect(t, c.focus == .Transcript)
	mt_type(st, "gg")
	start, scroll := c.tpos, c.scroll
	mt_type(st, "/files")
	testing.expect(t, nav.chat_search_typing(c))
	handle_key(st, key_event("\t", "\t", 48, {}))
	mt_relayout(st)
	testing.expect(t, c.tab == .Chat && nav.chat_search_typing(c))
	testing.expect_value(t, len(nav.chat_search_hits(c)), 4) // two targets, two words
	testing.expect_value(t, c.tpos, start)
	// Drawn: the matches marked, a letter on those shown.
	build_frame(&st.r, app, st.layout)
	g := chat_geom(app, gc, st.layout)
	labels, marks := 0, 0
	for i in st.r.insts {
		if i.uv_size.x == 0 && int(i.pos.x) >= g.x && int(i.size.y) == lh && int(i.pos.y) >= g.body_y && int(i.pos.y) < g.status_y {
			labels += 1 if i.color == C_LABEL else 0
			marks += 1 if i.color == C_MATCH else 0
		}
	}
	testing.expect_value(t, labels, len(nav.chat_search_labels(c)))
	testing.expect(t, labels >= 2, fmt.tprint(labels))
	testing.expect(t, marks >= 2 * len("files") + 2 * len("download"), fmt.tprint(marks))
	if d, has := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/chat-search-typing.png", d))
	}
	// Esc: the cursor and the view as they were; the message too.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	mt_relayout(st)
	testing.expect(t, !nav.chat_search_typing(c))
	testing.expect_value(t, c.tpos, start)
	testing.expect_value(t, c.scroll, scroll)
	testing.expect(t, c.focus == .Transcript && c.keys)

	// A match only in a hidden target: the cursor on the first link's label; the status
	// line shows the target; nothing opens. n: the other link with the same label.
	mt_type(st, "/files/a")
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	mt_relayout(st)
	testing.expect(t, strings.has_prefix(text[c.tpos:], "download](https://example.com/files/a)"), text[c.tpos:])
	testing.expect(t, strings.contains(nav.chat_link_hint(c), "https://example.com/files/a"))
	testing.expect_value(t, mt_opened, "")
	build_frame(&st.r, app, st.layout)
	trow := nav.chat_trow(c)
	y := g.body_y + (trow - c.scroll) * lh
	mn, _ := mt_rects(&st.r, g.x, y, lh, C_MATCH)
	testing.expect_value(t, mn, len("download")) // the whole label (the cursor over its first cell)
	status_hint := 0
	for i in st.r.insts {
		if int(i.pos.y) >= g.status_y && int(i.pos.y) < g.status_y + lh && i.uv_size.x != 0 && i.color == C_ACCENT {
			status_hint += 1
		}
	}
	testing.expect(t, status_hint >= len("https://example.com/files/a"), fmt.tprint(status_hint))
	if d, has := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/chat-search-url.png", d))
	}
	// From that match, / goes on after it: the other link with the same label; n wraps.
	mt_type(st, "/files/")
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	mt_relayout(st)
	testing.expect(t, strings.has_prefix(text[c.tpos:], "download](https://example.com/files/b)"), text[c.tpos:])
	testing.expect(t, strings.contains(nav.chat_link_hint(c), "https://example.com/files/b"))
	mt_type(st, "n")
	testing.expect(t, strings.has_prefix(text[c.tpos:], "download](https://example.com/files/a)"), text[c.tpos:])
	testing.expect(t, strings.contains(c.status, "wrapped"), c.status)
	testing.expect_value(t, mt_opened, "")
	testing.expect_value(t, string(c.input[:]), "see a/b")
	testing.expect_value(t, string(c.doc.text), text)
}
