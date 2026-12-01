package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The shared motions (navcore/motion.odin) through the app's key handler (handle_key) on
// the three surfaces, on the same line: the code, the chat transcript (VIEW), and the
// chat message in Normal mode. Each gets 2w, f(, ;, and t, with the same result. In the
// message's Insert mode the same keys are text; / in the transcript is still its search.

@(private = "file")
SMA_LINE :: "call fetch(url, opts) then parse(body)"

@(test)
test_shared_motions_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zsma-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/line.txt", dir), SMA_LINE + "\n")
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
	c := &app.chat
	c.shown, c.started, c.root, c.keys = true, true, app.root, false
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.cols = 70
	it := nav.Chat_Item{kind = .Agent, who = strings.clone("Z")}
	append(&it.text, ..transmute([]u8)string(SMA_LINE))
	append(&c.items, it)
	c.dirty = true
	nav.chat_poll(app)
	testing.expect(t, nav.open_path(app, "line.txt"))
	app.mode = .Normal
	mt_relayout(st)
	view0 := strings.index(string(c.doc.text), SMA_LINE)
	line := SMA_LINE

	Step :: struct {
		keys, at: string,
	}
	steps := []Step{{"2w", "(url"}, {"0f(", "(url"}, {";", "(body"}, {"0t)", "s) then"}, {",", "s) then"}}

	// The code.
	for s in steps {
		mt_type(st, s.keys)
		testing.expectf(t, strings.has_prefix(line[app.view.cursor:], s.at), "code %q: at %q", s.keys, line[app.view.cursor:])
	}
	// The message: Insert mode types the keys; Esc, then the same motions.
	handle_key(st, key_event("l", "l", 37, {.Command})) // Cmd-L: the chat, Insert mode
	mt_relayout(st)
	testing.expect(t, c.keys && c.vim == .Insert)
	mt_type(st, SMA_LINE)
	testing.expect_value(t, string(c.input[:]), SMA_LINE)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	mt_relayout(st)
	mt_type(st, "0")
	for s in steps {
		mt_type(st, s.keys)
		testing.expectf(t, strings.has_prefix(line[c.cur:], s.at), "message %q: at %q", s.keys, line[c.cur:])
	}
	testing.expect_value(t, string(c.input[:]), SMA_LINE)
	// The transcript (k from the message's only line).
	mt_type(st, "k")
	testing.expect(t, c.focus == .Transcript)
	mt_type(st, "ggj0") // the message's line, under its header
	for s in steps {
		mt_type(st, s.keys)
		at := c.tpos - view0
		testing.expectf(t, at >= 0 && strings.has_prefix(line[at:], s.at), "transcript %q: at %q", s.keys, line[max(at, 0):])
	}
	// / is still the transcript's search; its query takes f and ; as text.
	mt_type(st, "/f;")
	testing.expect(t, nav.chat_search_typing(c))
	testing.expect_value(t, string(c.search.input[:]), "f;")
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect(t, !nav.chat_search_typing(c))
}
