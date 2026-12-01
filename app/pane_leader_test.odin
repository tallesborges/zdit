package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The window's leader (terminal_leader.odin, panes.odin) with the real key handler,
// headless: the tree, the code, the Git sidebar, and the chat pane side by side. Ctrl-B
// h / l walks them; from the chat's transcript, Enter on a file reference opens it, and
// Ctrl-B p comes back to the transcript with its cursor and scroll as they were and the
// message untouched, also with the Git sidebar between. Ctrl-B H / L resize the focused
// pane: again by tapping, and by the system's key repeat, without Ctrl-B; another key
// ends resizing and goes on as usual; a pause ends it; sizes stop at their limits. The
// tree and the chat move their one edge either way (H narrows the tree, L the chat),
// both while other panes are beside them. A pane with no divider on that side says so
// (the message's height is not one), and nothing hidden opens (the terminal). In a
// list over the code Ctrl-B is not the leader.

@(private = "file")
CTRL_B :: 11

@(test)
test_pane_leader :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zpl-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/app.odin", dir), "package app\n\nmain :: proc() {}\n")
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
	gc.cell_w, gc.line_h, gc.scale = 16, 32, 2
	st.px_w, st.px_h = 3200, 1400
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	testing.expect(t, nav.open_path(app, "notes.md"))
	app.mode = .Normal
	app.tree_shown = true

	// The chat pane with a reply that names a file, its transcript in VIEW.
	c := &app.chat
	c.shown, c.started, c.root = true, true, app.root
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	it := nav.Chat_Item{kind = .Agent, who = strings.clone("Z")}
	append(&it.text, ..transmute([]u8)string("First line.\nThe entry point is src/app.odin:3 and the notes are in notes.md here.\nLast line."))
	append(&c.items, it)
	c.dirty = true
	nav.chat_poll(app)
	relayout(st)
	key :: proc(st: ^State, chars, ign: string, code: u16, flags: NS.EventModifierFlags = {}) {
		handle_key(st, key_event(chars, ign, code, flags))
		relayout(st)
	}
	ctrl_b :: proc(st: ^State) {key(st, "\x02", "b", CTRL_B, {.Control})}
	leader :: proc(st: ^State, k: string, code: u16) {
		ctrl_b(st)
		shift: NS.EventModifierFlags = {.Shift} if k == strings.to_upper(k, context.temp_allocator) && k != strings.to_lower(k, context.temp_allocator) else {}
		key(st, k, k, code, shift)
		leader_key_up(&st.term, CTRL_B)
		leader_key_up(&st.term, code)
	}
	cur :: proc(st: ^State) -> Pane_Kind {return pane_current(st).kind}
	testing.expect_value(t, cur(st), Pane_Kind.Code)

	// h / l walk the panes; at the edge nothing moves and it says so.
	leader(st, "h", 4)
	testing.expect_value(t, cur(st), Pane_Kind.Tree)
	leader(st, "h", 4)
	testing.expect(t, cur(st) == .Tree && strings.contains(app.message, "no pane to the left"), app.message)
	leader(st, "l", 37)
	testing.expect_value(t, cur(st), Pane_Kind.Code)
	leader(st, "l", 37)
	testing.expect_value(t, cur(st), Pane_Kind.Chat)
	// The chat: the transcript's VIEW on the reference's line.
	key(st, "\x1b", "\x1b", 53) // Normal mode
	key(st, "k", "k", 40)
	testing.expect(t, c.focus == .Transcript)
	for _ in 0 ..< 10 {
		if strings.contains(string(c.doc.text[c.tpos:]), "src/app.odin") && nav.line_of(c.doc, c.tpos) == nav.line_of(c.doc, strings.index(string(c.doc.text), "src/app.odin")) {
			break
		}
		key(st, "k", "k", 40)
	}
	key(st, "0", "0", 29)
	key(st, "f", "f", 3)
	key(st, "/", "/", 44)
	key(st, "b", "b", 11)
	tpos, scroll, draft := c.tpos, c.scroll, strings.clone(string(c.input[:]), context.temp_allocator)
	testing.expect(t, strings.has_prefix(string(c.doc.text[tpos:]), "src/app.odin"), string(c.doc.text[tpos:]))
	key(st, "\r", "\r", KEY_RETURN) // opens the file, the keyboard in the code
	testing.expect(t, cur(st) == .Code && app.doc.path == "src/app.odin" && nav.line_of(app.doc, app.view.cursor) == 2)
	// Ctrl-B p: back in the transcript, as it was.
	leader(st, "p", 35)
	testing.expect(t, cur(st) == .Chat && c.focus == .Transcript && c.vim == .Normal && c.tpos == tpos && c.scroll == scroll)
	testing.expect_value(t, string(c.input[:]), draft)

	// With the Git sidebar between the code and the chat: l stops at it; p still goes
	// straight back to the transcript after a reference opens.
	nav.toggle_changes_pane(app)
	relayout(st)
	testing.expect(t, st.layout.pane[2] > 0 && st.layout.chat[2] > 0)
	leader(st, "h", 4)
	testing.expect_value(t, cur(st), Pane_Kind.Sidebar)
	leader(st, "h", 4)
	testing.expect_value(t, cur(st), Pane_Kind.Code)
	leader(st, "l", 37)
	testing.expect_value(t, cur(st), Pane_Kind.Sidebar)
	leader(st, "l", 37)
	testing.expect(t, cur(st) == .Chat && c.focus == .Transcript && c.tpos == tpos)
	key(st, "\r", "\r", KEY_RETURN)
	testing.expect_value(t, cur(st), Pane_Kind.Code)
	leader(st, "p", 35)
	testing.expect(t, cur(st) == .Chat && c.focus == .Transcript && c.tpos == tpos)

	// Resize from the chat: H grows it; H again (tapped) and held (the system's repeat)
	// go on without Ctrl-B.
	w0 := st.layout.chat[2]
	leader(st, "H", 4)
	testing.expect(t, st.term.leader.armed && st.term.leader.resizing)
	testing.expect_value(t, st.layout.chat[2], w0 + RESIZE_CELLS * 16)
	key(st, "H", "H", 4, {.Shift}) // tapped again
	testing.expect_value(t, st.layout.chat[2], w0 + 2 * RESIZE_CELLS * 16)
	testing.expect(t, terminal_leader(st, 4, "H", {.Shift}, true)) // the OS's repeat while held
	relayout(st)
	testing.expect_value(t, st.layout.chat[2], w0 + 3 * RESIZE_CELLS * 16)
	leader_key_up(&st.term, 4)
	// Another key ends resizing and goes on as usual (here: the transcript's w; h j k l
	// would move to a pane, as in zmux).
	before := c.tpos
	key(st, "w", "w", 13)
	testing.expect(t, !st.term.leader.armed && c.tpos != before)
	key(st, "b", "b", 11)
	// A pause ends it: H then goes to the view, not to the divider.
	// L from the chat moves its one edge right: the chat narrows and the room goes to the
	// code and the Git sidebar beside it (its automatic width follows the room, as when
	// L from the code moves the same edge); the keyboard stays in the chat.
	wl, side_w, code_w := st.layout.chat[2], st.layout.pane[2], st.layout.code_r - st.layout.code_x
	leader(st, "L", 37)
	testing.expect(t, st.term.leader.armed && st.term.leader.resizing && cur(st) == .Chat)
	testing.expect_value(t, st.layout.chat[2], wl - RESIZE_CELLS * 16)
	testing.expect(t, st.layout.pane[2] >= side_w && st.layout.code_r - st.layout.code_x > code_w)
	testing.expect_value(t, st.layout.pane[2] + st.layout.code_r - st.layout.code_x, side_w + code_w + RESIZE_CELLS * 16)
	key(st, "H", "H", 4, {.Shift}) // H again in the same resize: back
	testing.expect_value(t, st.layout.chat[2], wl)
	st.term.leader.since = time.tick_add(time.tick_now(), -LEADER_RESIZE_MIN - time.Millisecond)
	w1 := st.layout.chat[2]
	testing.expect(t, !terminal_leader(st, 4, "H", {.Shift}, false))
	testing.expect(t, !st.term.leader.armed && st.layout.chat[2] == w1)
	// Held long enough, the chat stops at its limit.
	leader(st, "H", 4)
	for _ in 0 ..< 200 {
		terminal_leader(st, 4, "H", {.Shift}, true)
	}
	relayout(st)
	top := st.layout.chat[2]
	terminal_leader(st, 4, "H", {.Shift}, true)
	relayout(st)
	testing.expect(t, st.layout.chat[2] == top && st.layout.code_r - st.layout.code_x > 0)
	leader_key_up(&st.term, 4)
	key(st, "\x1b", "\x1b", 53) // Esc ends resizing
	testing.expect(t, !st.term.leader.armed && cur(st) == .Chat)
	app.chat.cols = 0
	relayout(st)

	// The code: H shrinks the tree, L the Git sidebar; the tree: L grows it, H says no.
	leader(st, "h", 4)
	leader(st, "h", 4)
	testing.expect_value(t, cur(st), Pane_Kind.Code)
	tree0, side0 := st.layout.side_w, st.layout.pane[2]
	leader(st, "H", 4)
	testing.expect_value(t, st.layout.side_w, tree0 - RESIZE_CELLS * 16)
	key(st, "\x1b", "\x1b", 53)
	leader(st, "L", 37)
	testing.expect_value(t, st.layout.pane[2], side0 - RESIZE_CELLS * 16)
	key(st, "\x1b", "\x1b", 53)
	leader(st, "h", 4)
	testing.expect_value(t, cur(st), Pane_Kind.Tree)
	tree1 := st.layout.side_w
	leader(st, "L", 37)
	testing.expect_value(t, st.layout.side_w, tree1 + RESIZE_CELLS * 16)
	key(st, "\x1b", "\x1b", 53)
	// H from the tree moves its one edge left: the tree narrows, the keyboard stays.
	leader(st, "H", 4)
	testing.expect_value(t, st.layout.side_w, tree1)
	testing.expect_value(t, cur(st), Pane_Kind.Tree)
	// Held, it stops at the tree's limit (12 cells); held L, at its other limit.
	for _ in 0 ..< 100 {
		terminal_leader(st, 4, "H", {.Shift}, true)
	}
	relayout(st)
	testing.expect_value(t, st.layout.side_cols, 12)
	leader_key_up(&st.term, 4)
	key(st, "\x1b", "\x1b", 53)
	leader(st, "L", 37)
	for _ in 0 ..< 100 {
		terminal_leader(st, 37, "L", {.Shift}, true)
	}
	relayout(st)
	testing.expect_value(t, st.layout.side_cols, st.px_w / 16 - 30)
	testing.expect(t, cur(st) == .Tree)
	leader_key_up(&st.term, 37)
	key(st, "\x1b", "\x1b", 53)
	app.tree_cols = 0
	relayout(st)
	// No terminal shown: nothing below, and it does not open.
	leader(st, "j", 38)
	testing.expect(t, strings.contains(app.message, "no pane below") && !st.term.shown, app.message)
	leader(st, "J", 38)
	testing.expect(t, strings.contains(app.message, "no divider below") && !st.term.shown, app.message)
	key(st, "\x1b", "\x1b", 53)

	// The message in Insert mode: K is not its height.
	leader(st, "l", 37)
	leader(st, "l", 37)
	leader(st, "l", 37)
	testing.expect_value(t, cur(st), Pane_Kind.Chat)
	key(st, "i", "i", 34)
	testing.expect(t, c.focus == .Draft && c.vim == .Insert)
	set := c.input_set
	leader(st, "K", 40)
	testing.expect(t, c.input_set == set && strings.contains(app.message, "no divider above"), app.message)
	key(st, "\x1b", "\x1b", 53) // ends resizing only
	testing.expect(t, c.vim == .Insert)
	key(st, "o", "o", 31)
	testing.expect_value(t, string(c.input[:]), "o") // typing goes on

	// In a list over the code, Ctrl-B is not the leader.
	leader(st, "h", 4)
	leader(st, "h", 4)
	testing.expect_value(t, cur(st), Pane_Kind.Code)
	nav.handle_event(app, nav.Key.Files)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	testing.expect(t, !terminal_leader(st, CTRL_B, "b", {.Control}, false) && !st.term.leader.armed)
	nav.handle_event(app, nav.Key.Escape)

	// The keys are listed for Cmd-/.
	found := 0
	for &b in nav.BINDINGS {
		for k in b.keys {
			if k == "Ctrl-B h" || k == "Ctrl-B H" || k == "Ctrl-B p" || k == "Ctrl-B Ctrl-B" {
				found += 1
			}
		}
	}
	testing.expect_value(t, found, 4)
}
