package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The chat pane in the window (render_chat.odin) with a fake ZDX engine on a Unix
// socket: Cmd-L opens it with the keyboard, typing goes to its input and not to the
// code, Esc gives the keyboard back, the Threads tab opens a saved thread, a click on a
// file reference opens the file at its line, and the Git sidebar sits left of the pane.
// Headless: fixed cell metrics, no window; a frame is rendered offscreen at the end
// (saved as PNG under ZDIT_PREVIEW_DIR when set).

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32
@(private = "file")
SAVED_ID :: "33333333-3333-4333-8333-333333333333"

@(private = "file")
Fake :: struct {
	fd:       posix.FD,
	path:     string,
	mutex:    sync.Mutex,
	subs:     [dynamic]posix.FD,
	submits:  [dynamic]string, // the submit request lines (heap)
	acceptor: ^thread.Thread,
	handlers: [dynamic]^thread.Thread,
}

@(private = "file")
fake_reply :: proc(op, kind, id: string) -> string {
	switch op {
	case "status":
		return `{"reply":"status","report":{"protocol":2,"capabilities":["ordinary_submit","zdit_submit","subscribe_thread","thread_views","catalog","reopen_thread"],"settled":true,"threads":[]}}`
	case "update_thread":
		return `{"reply":"thread_updated","model_label":"mode:fast → p:tiny"}`
	case "catalog":
		if kind == "picker" {
			return `{"reply":"catalog","body":{"label":"mode:smart → p:big@high","default_label":"mode:smart → p:big@high","model":"p:big@high","thinking":"high","overridden":false,` +
				`"modes":[{"name":"fast","ref":"mode:fast"},{"name":"smart","ref":"mode:smart"}],` +
				`"models":[{"id":"p:big","name":"p:big","specs":{"high":"p:big@high","low":"p:big@low"}}],"provider_labels":{"p":"P"}}}`
		}
		if kind == "resumable" {
			return fmt.tprintf(`{{"reply":"catalog","body":{{"threads":[{{"id":"%s","title":"About main","modified":"2026-11-27T19:18:23+00:00"}}]}}}}`, SAVED_ID)
		}
		return fmt.tprintf(`{{"reply":"catalog","body":{{"id":"%s","title":"About main","root":"/x"}}}}`, id)
	case "thread_view":
		if id != SAVED_ID {
			return `{"reply":"error","message":"thread not found","code":"not_found"}`
		}
		return `{"reply":"view","body":{"id":"x","title":"About main","run":null,"activity":[` +
			`{"type":"message","role":"user","speaker":"You","time":"07:18 PM","text":"where is main?"},` +
			`{"type":"tool_use","id":"t1","name":"grep","input":{"pattern":"main"}},` +
			`{"type":"tool_result","tool_use_id":"t1","ok":true},` +
			`{"type":"message","role":"assistant","speaker":"Z","time":"07:19 PM","text":"## Where\n\nThe entry point is ` + "`src/main.odin:3`" + `, a **tiny** file that only declares main and returns; nothing else runs before it.\n\n` + "```odin\\nmain :: proc() {}\\n```" + `"}]}}`
	case "subscribe":
		return `{"reply":"ok"}`
	case "submit":
		return fmt.tprintf(`{{"reply":"submitted","thread_id":"%s","input_id":1,"queued_ahead":0,"in_turn":false}}`, id)
	}
	return `{"reply":"error","message":"unknown op"}`
}

@(private = "file")
fake_start :: proc(dir: string) -> ^Fake {
	f := new(Fake)
	f.path = fmt.aprintf("%s/e.sock", dir)
	f.subs = make([dynamic]posix.FD, runtime.heap_allocator())
	f.submits = make([dynamic]string, runtime.heap_allocator())
	f.handlers = make([dynamic]^thread.Thread, runtime.heap_allocator())
	f.fd = posix.socket(.UNIX, .STREAM)
	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], f.path)
	posix.bind(f.fd, (^posix.sockaddr)(&addr), size_of(addr))
	posix.listen(f.fd, 16)
	f.acceptor = thread.create_and_start_with_poly_data(f, proc(f: ^Fake) {
		for {
			c := posix.accept(f.fd, nil, nil)
			if c < 0 {
				return
			}
			one: i32 = 1 // SO_NOSIGPIPE: a client that hung up must not stop the test
			posix.setsockopt(c, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &one, size_of(one))
			Conn :: struct {
				f:  ^Fake,
				fd: posix.FD,
			}
			conn := new(Conn)
			conn^ = {f, c}
			sync.mutex_lock(&f.mutex)
			append(&f.handlers, thread.create_and_start_with_poly_data(conn, proc(conn: ^Conn) {
				f, fd := conn.f, conn.fd
				free(conn)
				r := nav.Line_Reader{fd = fd}
				defer nav.line_reader_destroy(&r)
				if line, ok := nav.line_read(&r, context.temp_allocator); ok {
					v, _ := nav.json_line(line, context.temp_allocator)
					op := nav.jstr(v, "op")
					if op == "submit" {
						sync.mutex_lock(&f.mutex)
						append(&f.submits, strings.clone(line, runtime.heap_allocator()))
						sync.mutex_unlock(&f.mutex)
					}
					nav.engine_write_line(fd, fake_reply(op, nav.jstr(v, "kind"), nav.jstr(v, "thread_id")))
					if op == "subscribe" {
						sync.mutex_lock(&f.mutex)
						append(&f.subs, fd)
						sync.mutex_unlock(&f.mutex)
						for {
							if _, more := nav.line_read(&r, context.temp_allocator); !more {
								break
							}
						}
					}
				}
				posix.close(fd)
				free_all(context.temp_allocator)
			}))
			sync.mutex_unlock(&f.mutex)
		}
	})
	return f
}

@(private = "file")
fake_stop :: proc(f: ^Fake) {
	posix.shutdown(f.fd, .RDWR)
	posix.close(f.fd)
	thread.join(f.acceptor)
	thread.destroy(f.acceptor)
	sync.mutex_lock(&f.mutex)
	for s in f.subs {
		posix.shutdown(s, .RDWR)
	}
	sync.mutex_unlock(&f.mutex)
	for h in f.handlers {
		thread.join(h)
		thread.destroy(h)
	}
	delete(f.handlers)
	delete(f.subs)
	for s in f.submits {
		delete(s, runtime.heap_allocator())
	}
	delete(f.submits)
	os.remove(f.path)
	delete(f.path)
	free(f)
}

@(test)
test_chat_pane :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcp-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/main.odin", dir), "package main\n\nmain :: proc() {}\n")
	f := fake_start(dir)
	defer fake_stop(f)

	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.chat.socket = strings.clone(f.path)
	c := &app.chat
	pick_png := ""
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, 2400, 1400)}
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/main.odin"))
	app.mode = .Normal

	// Cmd-L: the pane at the right edge, with the keyboard.
	L :: 37
	testing.expect_value(t, nav.global_action("Cmd-L"), nav.Key_Action.Chat_Toggle)
	testing.expect_value(t, terminal_route(.Chat_Toggle), Terminal_Route.Navigator)
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect(t, c.shown && c.keys)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.caps_ok && app.chat.sub_ready && len(app.chat.threads) == 1}))
	relayout(st)
	testing.expect(t, st.layout.chat[2] > 0 && st.layout.chat[0] + st.layout.chat[2] == 2400)
	testing.expect_value(t, st.layout.code_r, st.layout.chat[0])

	// Typing goes to the input, not to the code; Esc gives the keyboard back.
	cursor := app.view.cursor
	handle_key(st, key_event("j", "j", 38, {}))
	handle_key(st, key_event("é", "é", 14, {}))
	testing.expect_value(t, string(c.input[:]), "jé")
	testing.expect_value(t, app.view.cursor, cursor)
	handle_key(st, key_event("", "", 51, {})) // Backspace
	testing.expect_value(t, string(c.input[:]), "j")
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // Normal mode
	testing.expect(t, c.keys && c.vim == .Normal)
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // the code
	testing.expect(t, !c.keys && c.shown)
	handle_key(st, key_event("j", "j", 38, {}))
	testing.expect(t, app.view.cursor != cursor) // j moved the code's cursor
	testing.expect_value(t, string(c.input[:]), "j")

	// A click in the pane takes the keyboard again; Tab shows the Threads; a click on
	// the saved thread shows it.
	g := chat_geom(app, gc, st.layout)
	testing.expect(t, chat_mouse_down(st, g.text_x, g.status_y, 1))
	testing.expect(t, c.keys)
	handle_key(st, key_event("\t", "\t", 48, {}))
	testing.expect_value(t, c.tab, nav.Chat_Tab.Threads)
	// The list row says how many days ago; the selected thread's exact time is in the
	// status line.
	testing.expect_value(t, nav.chat_threads_status(c), "Enter opens · n new · r reload · Tab chat") // New conversation
	handle_key(st, key_event("j", "j", 38, {}))
	testing.expect_value(t, c.threads_sel, 1)
	testing.expect_value(t, nav.chat_threads_status(c), "updated 2026-11-27 19:18:23 UTC · Enter opens · n new · r reload · Tab chat")
	handle_key(st, key_event("k", "k", 40, {}))
	relayout(st)
	g = chat_geom(app, gc, st.layout)
	mouse_down(st, g.text_x + CW, g.body_y + LH + LH / 2, 1, false) // row 1: the thread
	testing.expect_value(t, c.tab, nav.Chat_Tab.Chat)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return !app.chat.loading && app.chat.doc != nil}))
	testing.expect_value(t, c.thread_id, SAVED_ID)
	testing.expect_value(t, c.title, "About main")
	relayout(st)

	// The reply wraps to the pane; its file reference is underlined there and a click on
	// it opens the file at its line, with the keyboard in the code.
	g = chat_geom(app, gc, st.layout)
	rows := nav.chat_wrap(c, chat_wrap_cols(g))
	for row in rows {
		testing.expect(t, utf8.rune_count(string(c.doc.text[row[0]:row[1]])) <= chat_wrap_cols(g))
	}
	testing.expect_value(t, len(c.links), 1)
	if len(c.links) == 1 {
		ln := c.links[0]
		testing.expect_value(t, string(c.doc.text[ln.start:ln.end]), "src/main.odin:3")
		x, y, found := 0, 0, false
		for row, i in rows {
			if ln.start >= row[0] && ln.start < row[1] {
				col := utf8.rune_count(string(c.doc.text[row[0]:ln.start]))
				x = g.text_x + (2 + col + 1) * CW + CW / 2
				y = g.body_y + (i - c.scroll) * LH + LH / 2
				found = true
			}
		}
		testing.expect(t, found && i_visible(c, rows, ln.start))
		app.view.cursor = 0
		mouse_down(st, x, y, 1, false)
		testing.expect(t, app.doc != nil && app.doc.path == "src/main.odin")
		testing.expect_value(t, nav.line_of(app.doc, app.view.cursor), 2)
		testing.expect(t, !c.keys && app.mode == .Normal)
	}

	// The model: Ctrl-L in the pane lists it with what this thread runs; typing filters;
	// Enter stores the pick on this thread. The label at the status line's right opens
	// it too; Esc closes it. Ctrl-T lists the thinking levels of the current model.
	handle_key(st, key_event("l", "l", L, {.Command})) // the keyboard back to the pane
	testing.expect(t, c.keys)
	// The models are read in the background since the thread opened.
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.models.loaded}))
	testing.expect_value(t, nav.chat_model_label(c), "mode:smart → p:big@high")
	handle_key(st, key_event("\x0c", "l", L, {.Control}))
	testing.expect_value(t, c.pick, nav.Chat_Pick.Model)
	for ch in "fast" {
		buf, n := utf8.encode_rune(ch)
		handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
	}
	testing.expect_value(t, len(nav.chat_pick_rows(c)), 1)
	testing.expect_value(t, string(c.input[:]), "j") // the filter, not the message
	relayout(st)
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		pick_png = fmt.tprintf("%s/chat-model-picker.png", d)
	}
	handle_key(st, key_event("\r", "\r", 36, {}))
	testing.expect(t, c.pick == .None)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return strings.contains(app.chat.status, "mode:fast")}), c.status)
	relayout(st)
	g = chat_geom(app, gc, st.layout)
	mx, mw := chat_model_button(app, gc, g)
	testing.expect(t, mw > 0)
	testing.expect(t, chat_mouse_down(st, mx + mw / 2, g.status_y + LH / 2, 1))
	testing.expect_value(t, c.pick, nav.Chat_Pick.Model)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect(t, c.pick == .None && c.keys)
	handle_key(st, key_event("\x14", "t", 17, {.Control}))
	testing.expect_value(t, c.pick, nav.Chat_Pick.Thinking)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // Normal mode
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // and the keyboard back to the code
	testing.expect(t, !c.keys)

	// The Git sidebar opens left of the pane; the pane keeps its place.
	chat_x := st.layout.chat[0]
	nav.handle_event(app, nav.Key.Changes)
	relayout(st)
	if st.layout.pane[2] > 0 {
		testing.expect_value(t, st.layout.pane[0] + st.layout.pane[2], chat_x)
		testing.expect_value(t, st.layout.chat[0], chat_x)
	}
	nav.handle_event(app, nav.Key.Escape)

	// Cmd-L twice from the code: the keyboard to the pane, then the pane hides.
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect(t, c.shown && c.keys)
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect(t, !c.shown && !c.keys)
	relayout(st)
	testing.expect_value(t, st.layout.chat[2], 0)

	handle_key(st, key_event("l", "l", L, {.Command})) // shown again

	// A real frame, offscreen.
	device := MTL.CreateSystemDefaultDevice()
	if device == nil || !renderer_init(&st.r, device) {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	png := ""
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		png = fmt.tprintf("%s/chat-pane.png", d)
	}
	cap := offscreen_capture(t, st, 2400, 1400, png)
	if cap.buffer != nil {
		cap.buffer->release()
	}
	// The picker, drawn.
	c.keys = true
	testing.expect(t, nav.chat_pick_open(app, .Model))
	cap = offscreen_capture(t, st, 2400, 1400, pick_png)
	if cap.buffer != nil {
		cap.buffer->release()
	}
	testing.expect(t, st.layout.chat[2] > 0)
}

@(private = "file")
i_visible :: proc(c: ^nav.Chat, rows: [][2]int, pos: int) -> bool {
	for row, i in rows {
		if pos >= row[0] && pos < row[1] {
			return i >= c.scroll && i < c.scroll + c.view_rows
		}
	}
	return false
}

// Code chips, by keyboard only: Cmd-L with code selected puts a chip at the message's
// cursor and gives the keyboard back to the message right after it; Esc gives it to
// the code, and the cursor waits. Two chips between words, Left steps over a chip,
// Ctrl-E shows its code (Esc: back), Ctrl-G opens it in the code, Cmd-L comes back to
// the same place, Backspace removes a chip at once. Option-Up/Down set the input's
// height, Option-0 gives it back to its text. Enter sends the text in order. A width
// change keeps the transcript where it was. A frame is drawn offscreen (saved as
// chat-inline-chips.png under ZDIT_PREVIEW_DIR when set).
@(test)
test_chat_chips_keyboard :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcc-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/cart.py", dir), "from items import price\n\ndef cart_total(items, discount=0, tax=0.08):\n    discounted = sum(price(i) for i in items) * (1 - discount / 100)\n    return round(discounted * (1 + tax), 2)\n")
	_ = os.write_entire_file(fmt.tprintf("%s/src/refund.py", dir), "def refund_total(items, fee=1.5):\n    return sum(price(i) for i in items) - fee\n")
	f := fake_start(dir)
	defer fake_stop(f)
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.chat.socket = strings.clone(f.path)
	c := &app.chat
	W := 2400
	relayout :: proc(st: ^State, w: int) {st.layout = layout(&st.app, &st.r.gc, w, 1400)}
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	key :: proc(st: ^State, chars: string, code: u16, flags: NS.EventModifierFlags = {}, ign := "") {
		handle_key(st, key_event(chars, ign if len(ign) > 0 else chars, code, flags))
		relayout(st, 2400)
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
		relayout(st, 2400)
	}
	cmd_l :: proc(st: ^State) {handle_key(st, key_event("l", "l", 37, {.Command})); relayout(st, 2400)}
	esc :: proc(st: ^State) {key(st, "\x1b", 53)}
	// The keyboard to the code: Esc gives Normal mode, Esc again the code.
	leave :: proc(st: ^State) {
		if st.app.chat.keys && st.app.chat.vim == .Insert && st.app.chat.peek == 0 {
			key(st, "\x1b", 53)
		}
		key(st, "\x1b", 53)
	}
	open_file :: proc(st: ^State, name: string) {
		type(st, " f") // Space f: the file picker
		type(st, name)
		key(st, "\r", 36)
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	relayout(st, W)

	// No selection: Cmd-L opens the pane with the keyboard; the question starts.
	cmd_l(st)
	testing.expect(t, c.shown && c.keys)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.sub_ready}))
	type(st, "Why does ")
	// Esc, Esc: the code has the keyboard. Lines 3-5 of cart.py, selected with V and j.
	leave(st)
	testing.expect(t, !c.keys)
	open_file(st, "cart")
	testing.expect(t, app.doc != nil && app.doc.path == "src/cart.py")
	type(st, "3GVjj")
	cmd_l(st)
	testing.expect(t, c.keys && app.visual.kind == .None)
	testing.expect_value(t, len(c.draft), 1)
	testing.expect_value(t, nav.code_sel_chip(c.draft[0]), "cart.py:3–5")
	type(st, " round but ")
	// The second, from another file: part of line 2 of refund.py ("sum").
	leave(st)
	open_file(st, "refund")
	type(st, "2Gwvll")
	cmd_l(st)
	type(st, " does not?")
	testing.expect_value(t, len(c.draft), 2)
	testing.expect_value(t, c.draft[1].text, "sum")
	testing.expect_value(t, string(c.input[:]), "Why does " + nav.SEL_CHIP + " round but " + nav.SEL_CHIP + " does not?")

	// Left over " does not?" and onto the second chip: Ctrl-E shows its code, Esc goes
	// back to the message; Ctrl-G opens it in the code, Cmd-L comes back to that place.
	for _ in 0 ..< len(" does not?") {
		key(st, "", 123)
	}
	after := c.cur
	key(st, "\x05", 14, {.Control}, "e")
	testing.expect_value(t, c.peek, 2)
	esc(st)
	testing.expect(t, c.peek == 0 && c.keys && c.cur == after)
	key(st, "\x07", 5, {.Control}, "g")
	testing.expect(t, !c.keys && app.doc.path == "src/refund.py")
	testing.expect_value(t, nav.line_of(app.doc, app.view.cursor), 1)
	cmd_l(st)
	testing.expect(t, c.keys && c.cur == after && len(c.draft) == 2)
	// Left once steps over the whole chip; Right back; Backspace removes it at once.
	key(st, "", 123)
	testing.expect_value(t, c.cur, after - len(nav.SEL_CHIP))
	key(st, "", 124)
	key(st, "", 51)
	testing.expect_value(t, len(c.draft), 1)
	testing.expect_value(t, string(c.input[:]), "Why does " + nav.SEL_CHIP + " round but  does not?")
	// Put back from the code, at the same place (the cursor in refund.py where Ctrl-G
	// left it: the word's start).
	leave(st)
	type(st, "vll")
	cmd_l(st)
	testing.expect_value(t, c.draft[1].text, "sum")
	testing.expect_value(t, string(c.input[:]), "Why does " + nav.SEL_CHIP + " round but " + nav.SEL_CHIP + " does not?")

	// The input's height: Option-Up taller, Option-Down shorter, Option-0 by its text.
	g := chat_geom(app, gc, st.layout)
	auto := g.input_rows
	key(st, "", 126, {.Option})
	key(st, "", 126, {.Option})
	key(st, "", 126, {.Option})
	testing.expect_value(t, chat_geom(app, gc, st.layout).input_rows, auto + 3)
	key(st, "", 125, {.Option})
	testing.expect_value(t, chat_geom(app, gc, st.layout).input_rows, auto + 2)
	key(st, "º", 29, {.Option})
	testing.expect_value(t, chat_geom(app, gc, st.layout).input_rows, auto)
	// Smaller than its text: one row; the cursor's row stays in view.
	c.cur = len(c.input)
	for _ in 0 ..< 10 {
		key(st, "", 125, {.Option})
	}
	g = chat_geom(app, gc, st.layout)
	testing.expect_value(t, g.input_rows, 1)
	rows := chat_input_rows(c, chat_input_cols(g))
	testing.expect(t, chat_input_cursor_row(c, rows) == c.input_scroll)
	key(st, "º", 29, {.Option})
	// The pointer too: the line over the input dragged up, a double click resets it.
	g = chat_geom(app, gc, st.layout)
	mouse_down(st, g.x + g.w / 2, g.split_y, 1, false)
	testing.expect(t, mouse.drag == .Chat_Split)
	mouse_dragged(st, g.x + g.w / 2, g.split_y - 4 * LH)
	mouse.drag = .None
	relayout(st, W)
	testing.expect(t, chat_geom(app, gc, st.layout).input_rows >= auto + 3)
	g = chat_geom(app, gc, st.layout)
	mouse_down(st, g.x + g.w / 2, g.split_y, 2, false)
	relayout(st, W)
	testing.expect_value(t, chat_geom(app, gc, st.layout).input_rows, auto)

	// Enter sends: the chips in their places, the code after the question in order.
	key(st, "\r", 36)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.saved && !app.chat.sending}))
	sync.mutex_lock(&f.mutex)
	sent := strings.clone(f.submits[len(f.submits) - 1], context.temp_allocator) if len(f.submits) > 0 else ""
	sync.mutex_unlock(&f.mutex)
	v, _ := nav.json_line(sent, context.temp_allocator)
	text := nav.jstr(v, "text")
	testing.expect(t, nav.jbool(v, "ordinary") && nav.jbool(v, "zdit") && nav.jget(v, "acp") == nil, sent)
	testing.expect(t, strings.has_prefix(text, "Why does [src/cart.py:3-5](#zdit-sel-"), text)
	testing.expect(t, strings.contains(text, ") round but [src/refund.py:2](#zdit-sel-"), text)
	testing.expect(t, strings.index(text, `path="src/cart.py"`) < strings.index(text, `path="src/refund.py"`), text)
	nav.app_tick(app)
	testing.expect(t, strings.contains(string(c.doc.text), "Why does ▸cart.py:3–5 round but ▸refund.py:2 does not?"), string(c.doc.text))

	// Ctrl-E with the cursor on no chip: the code of the thread's chips shows.
	key(st, "\x05", 14, {.Control}, "e")
	nav.app_tick(app)
	testing.expect(t, strings.contains(string(c.doc.text), "▾ src/refund.py:2:12-15\n```py\nsum\n```"), string(c.doc.text))

	// A narrower window keeps the transcript's first row on the same text.
	relayout(st, W)
	nav.chat_scroll(c, -2, len(c.rows))
	relayout(st, W)
	at := c.anchor
	relayout(st, 1800)
	g = chat_geom(app, gc, st.layout)
	narrow := nav.chat_wrap(c, chat_wrap_cols(g))
	if c.scroll < len(narrow) {
		testing.expectf(t, narrow[c.scroll][0] <= at && at <= narrow[c.scroll][1], "byte %d not on row %v", at, narrow[c.scroll])
	}
	c.follow = true
	relayout(st, W)

	// A new message for the frame: two chips between words, the input taller by hand.
	type(st, "And should ")
	leave(st)
	type(st, "1GVj")
	cmd_l(st)
	type(st, " round like ")
	leave(st)
	open_file(st, "cart")
	type(st, "5GV")
	cmd_l(st)
	type(st, " does, or keep the fee exact? Answer in two short sentences.")
	key(st, "", 126, {.Option})
	key(st, "", 126, {.Option})
	key(st, "", 123) // the cursor in the text, after "sentences"
	testing.expect_value(t, len(c.draft), 2)

	device := MTL.CreateSystemDefaultDevice()
	if device == nil || !renderer_init(&st.r, device) {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	c.cols = 70
	png := ""
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		png = fmt.tprintf("%s/chat-inline-chips.png", d)
	}
	cap := offscreen_capture(t, st, 2000, 1400, png)
	if cap.buffer != nil {
		cap.buffer->release()
	}
	fmt.printfln("CHAT_RECT %d %d %d %d", st.layout.chat[0], st.layout.chat[1], st.layout.chat[2], st.layout.chat[3])
}

// The chat input's modes through the real key handler: Insert at Cmd-L, Esc to Normal
// mode (b w dw u i a x on a chip), Esc to the code and Cmd-L back to the same place,
// Enter sends from Normal mode, k up into the read-only transcript (Enter opens a chip's
// code, yy copies a line, x is refused), i back to the message. A frame is drawn
// offscreen (chat-normal-mode.png under ZDIT_PREVIEW_DIR when set).
@(test)
test_chat_vim_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcv-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/cart.py", dir), "def cart_total(items, tax=0.08):\n    return round(sum(items) * (1 + tax), 2)\n")
	f := fake_start(dir)
	defer fake_stop(f)
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.chat.socket = strings.clone(f.path)
	app.copy = proc(text: string) -> bool {
		vim_copied = strings.clone(text, context.temp_allocator)
		return true
	}
	c := &app.chat
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, 2400, 1400)}
	key :: proc(st: ^State, chars: string, code: u16, flags: NS.EventModifierFlags = {}, ign := "") {
		handle_key(st, key_event(chars, ign if len(ign) > 0 else chars, code, flags))
		relayout(st)
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
		relayout(st)
	}
	esc :: proc(st: ^State) {key(st, "\x1b", 53)}
	cmd_l :: proc(st: ^State) {key(st, "l", 37, {.Command})}
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/cart.py"))
	app.mode = .Normal
	relayout(st)
	at :: proc(c: ^nav.Chat) -> string {
		s := string(c.input[:])
		return strings.concatenate({s[:c.cur], "|", s[c.cur:]}, context.temp_allocator)
	}

	// Cmd-L: Insert mode, ready to type.
	cmd_l(st)
	testing.expect(t, c.keys && c.vim == .Insert)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.sub_ready}))
	type(st, "Why does it always round here?")
	// Esc: Normal mode. b w move; dw deletes `always `; u brings it back.
	esc(st)
	testing.expect(t, c.keys && c.vim == .Normal)
	type(st, "bbb")
	testing.expect_value(t, at(c), "Why does it |always round here?")
	type(st, "dw")
	testing.expect_value(t, string(c.input[:]), "Why does it round here?")
	type(st, "u")
	testing.expect_value(t, string(c.input[:]), "Why does it always round here?")
	// w twice, then Esc Esc to the code and V on line 2: Cmd-L puts the chip at the
	// Normal cursor (it moved), in Insert mode.
	type(st, "ww")
	testing.expect_value(t, at(c), "Why does it always round |here?")
	esc(st)
	testing.expect(t, !c.keys)
	type(st, "2GV")
	cmd_l(st)
	testing.expect(t, c.keys && c.vim == .Insert && len(c.draft) == 1)
	testing.expect_value(t, at(c), "Why does it always round " + nav.SEL_CHIP + "|here?")
	type(st, " ")
	// Esc, x on the chip removes it, u brings it back; the code: Ctrl-E shows it.
	esc(st) // Normal mode: on the space just typed
	type(st, "h")
	testing.expect_value(t, nav.chat_chip_at_cursor(c), 0)
	type(st, "x")
	testing.expect_value(t, len(c.draft), 0)
	type(st, "u")
	testing.expect_value(t, len(c.draft), 1)
	key(st, "\x05", 14, {.Control}, "e")
	testing.expect_value(t, c.peek, 1)
	esc(st) // the peek closes; Normal mode stays
	testing.expect(t, c.peek == 0 && c.keys && c.vim == .Normal)

	// Enter sends from Normal mode too; Insert mode again, the message empty.
	key(st, "\r", 36)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.saved && !app.chat.sending}))
	testing.expect(t, c.vim == .Insert && len(c.input) == 0)
	nav.app_tick(app)
	relayout(st)
	// The transcript: Esc then k goes up into it (VIEW); Enter on the chip's line shows
	// its code under the message; yy copies a line; x changes nothing.
	esc(st)
	type(st, "k")
	testing.expect(t, c.focus == .Transcript)
	before := strings.clone(string(c.doc.text), context.temp_allocator)
	for _ in 0 ..< 10 {
		if strings.contains(string(c.doc.text[c.rows[nav.chat_trow(c)][0]:c.rows[nav.chat_trow(c)][1]]), "▸") {
			break
		}
		type(st, "k")
	}
	type(st, "za")
	nav.app_tick(app)
	relayout(st)
	testing.expect(t, strings.contains(string(c.doc.text), "▾ src/cart.py:2:1-3:1\n```py\n    return round"), string(c.doc.text))
	type(st, "yy")
	testing.expect(t, strings.contains(vim_copied, "Why does it always round"), vim_copied)
	text := strings.clone(string(c.doc.text), context.temp_allocator)
	type(st, "x")
	testing.expect_value(t, string(c.doc.text), text)
	testing.expect(t, strings.contains(c.status, "read-only"), c.status)
	_ = before

	// The frame: Normal mode in the transcript (VIEW), its cursor row marked.
	device := MTL.CreateSystemDefaultDevice()
	if device != nil && renderer_init(&st.r, device) {
		glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
		defer delete(st.r.insts)
		png := ""
		if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
			png = fmt.tprintf("%s/chat-normal-mode.png", d)
		}
		cap := offscreen_capture(t, st, 2400, 1400, png)
		if cap.buffer != nil {
			cap.buffer->release()
		}
	}
	// Enter on the chip's line opens its file at its place; Cmd-L comes back to the
	// message in Insert mode.
	key(st, "\r", 36)
	testing.expect(t, !c.keys && app.doc.path == "src/cart.py" && nav.line_of(app.doc, app.view.cursor) == 1)
	cmd_l(st)
	testing.expect(t, c.keys && c.focus == .Draft && c.vim == .Insert)
	esc(st)
	type(st, "k")
	testing.expect(t, c.focus == .Transcript)
	// i: back to the message, Insert mode; Esc Esc: the code.
	type(st, "i")
	testing.expect(t, c.focus == .Draft && c.vim == .Insert)
	esc(st)
	esc(st)
	testing.expect(t, !c.keys)
}

@(private = "file")
vim_copied: string

// The status bar's ZDX chat button, with a fake engine: it sits left of the Git button,
// which keeps its place. A click on it shows the pane with the keyboard, as Cmd-L, but
// with code selected it attaches nothing and sends nothing; a click while the pane is
// shown hides it, also when the keyboard is in the code (where Cmd-L takes the keyboard
// back instead). A click beside it or on the Git button does not touch the pane. Hover
// is its own; a narrow window drops it before it reaches the sidebar button, and the
// terminal button before it reaches it. Drawn: a dim outline while the pane is hidden,
// filled with an accent line while it is shown; the tooltip names the action and ⌘L.
// Accessibility: a button whose label follows the pane, and AXPress clicks it. The bar
// is saved as chat-button-hidden.png and chat-button-shown.png under ZDIT_PREVIEW_DIR.
@(test)
test_chat_button :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	mouse = {}
	defer mouse = {}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcb-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/cart.py", dir), "def cart_total(items, tax=0.08):\n    return round(sum(items) * (1 + tax), 2)\n")
	f := fake_start(dir)
	defer fake_stop(f)
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.chat.socket = strings.clone(f.path)
	c := &app.chat
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/cart.py"))
	app.mode = .Normal
	app.tree_shown = true

	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	gc := &st.r.gc
	st.scale = 2
	st.px_w, st.px_h = 2400, 1400
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	relayout(st)
	l := st.layout

	// Geometry: left of the Git button, which stays at the right; the terminal button
	// stays right of the sidebar button.
	bx, by, bw, bh := chat_button(app, gc, l)
	cx, cy, cw, ch := changes_button(app, gc, l)
	sx, _, sw, _ := sidebar_button(app, gc, l)
	tx, _, tw, _ := terminal_button(app, gc, l)
	testing.expect(t, bw == 3 * gc.cell_w && bx + bw == cx)
	testing.expect(t, by == l.text_h && bh == l.h - l.text_h)
	testing.expect(t, cw > 0 && cx + cw == l.w - gc.cell_w)
	testing.expect(t, tw > 0 && tx == sx + sw)
	mid_y := by + bh / 2

	// Drawn while hidden: a dim outline, no accent, no dots cut out.
	rects_in :: proc(r: ^Renderer, x, y, w, h: int, color: Color) -> int {
		n := 0
		for i in r.insts {
			if i.uv_size.x == 0 && i.color == color && int(i.pos.x) >= x && int(i.pos.x) < x + w && int(i.pos.y) >= y && int(i.pos.y) < y + h {
				n += 1
			}
		}
		return n
	}
	glyphs_in :: proc(r: ^Renderer, x, y, w, h: int, color: Color) -> int {
		n := 0
		for i in r.insts {
			if i.uv_size.x > 0 && i.color == color && int(i.pos.x) >= x && int(i.pos.x) < x + w && int(i.pos.y) >= y && int(i.pos.y) < y + h {
				n += 1
			}
		}
		return n
	}
	r := &st.r
	build_frame(r, app, st.layout)
	testing.expect(t, rects_in(r, bx, by, bw, bh, C_DIM) >= 4 + 3) // the outline, the dots
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_FG), 0)
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_ACCENT), 0)
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_STATUS), 0)
	preview, has_preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if has_preview {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/chat-button-hidden.png", preview))
	}

	// Code selected, then a click on the button: the pane with the keyboard; no chip,
	// nothing sent.
	handle_key(st, key_event("V", "V", 9, {.Shift}))
	testing.expect(t, app.visual.kind != .None)
	mouse_down(st, bx + bw / 2, mid_y, 1, false)
	testing.expect(t, c.shown && c.keys)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.caps_ok && app.chat.sub_ready}))
	testing.expect_value(t, len(c.draft), 0)
	testing.expect_value(t, len(c.input), 0)
	sync.mutex_lock(&f.mutex)
	testing.expect_value(t, len(f.submits), 0)
	sync.mutex_unlock(&f.mutex)
	relayout(st)
	testing.expect(t, st.layout.chat[2] > 0)
	// The buttons keep their places with the pane shown.
	nbx, _, nbw, _ := chat_button(app, gc, st.layout)
	testing.expect(t, nbx == bx && nbw == bw)

	// Drawn while shown: filled in the text color, the dots cut out, the accent line.
	build_frame(r, app, st.layout)
	testing.expect(t, rects_in(r, bx, by, bw, bh, C_FG) >= 1)
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_STATUS), 3)
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_ACCENT), 1)
	// Hover: its own state, and the tooltip names the action and the key.
	mouse_hover(st, bx + bw / 2, mid_y, true)
	testing.expect(t, mouse.on_chat_button && !mouse.on_sidebar && !mouse.on_terminal && !pane_mouse.on_button)
	mouse_hover(st, cx + cw / 2, cy + ch / 2, true)
	testing.expect(t, !mouse.on_chat_button && pane_mouse.on_button)
	mouse_hover(st, bx + bw / 2, mid_y, true)
	build_frame(r, app, st.layout)
	testing.expect_value(t, rects_in(r, 0, 0, l.w, by, C_TOOLTIP), 1)
	testing.expect(t, glyphs_in(r, 0, by - 2 * gc.line_h, l.w, 2 * gc.line_h, C_FG) >= len("Hide ZDX chat") - 2)
	testing.expect_value(t, chat_button_label(true), "Hide ZDX chat (⌘L)")
	testing.expect_value(t, chat_button_label(false), "Show ZDX chat (⌘L)")
	if has_preview {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/chat-button-shown.png", preview))
	}
	mouse_leave(st)
	testing.expect(t, !mouse.on_chat_button)

	// A click on its top-left pixel hides it.
	mouse_down(st, bx + 1, by + 1, 1, false)
	testing.expect(t, !c.shown && !c.keys)
	// Beside it (the status text) and on the Git button: the pane stays hidden.
	relayout(st)
	mouse_down(st, bx - gc.cell_w, mid_y, 1, false)
	testing.expect(t, !c.shown)
	changes := app.changes.shown
	mouse_down(st, cx + cw / 2, cy + ch / 2, 1, false)
	testing.expect(t, !c.shown && app.changes.shown != changes)
	nav.toggle_changes_pane(app)
	relayout(st)

	// Shown with the keyboard in the code: the click hides it; Cmd-L would take the
	// keyboard back (unchanged), and Cmd-L again hides it.
	nav.handle_event(app, nav.Key.Escape)
	mouse_down(st, bx + bw / 2, mid_y, 1, false)
	testing.expect(t, c.shown && c.keys)
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // Normal mode
	handle_key(st, key_event("\x1b", "\x1b", 53, {})) // the code
	testing.expect(t, c.shown && !c.keys)
	relayout(st)
	mouse_down(st, bx + bw / 2, mid_y, 1, false)
	testing.expect(t, !c.shown && !c.keys)
	handle_key(st, key_event("l", "l", 37, {.Command}))
	testing.expect(t, c.shown && c.keys)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	handle_key(st, key_event("l", "l", 37, {.Command}))
	testing.expect(t, c.shown && c.keys)
	handle_key(st, key_event("l", "l", 37, {.Command}))
	testing.expect(t, !c.shown && !c.keys)
	relayout(st)

	// A narrow window: the button goes before it reaches the sidebar button, the terminal
	// button before it reaches this one.
	for w := st.px_w; w >= 8 * gc.cell_w; w -= gc.cell_w {
		nl := layout(app, gc, w, st.px_h)
		ax, _, aw, _ := chat_button(app, gc, nl)
		nsx, _, nsw, _ := sidebar_button(app, gc, nl)
		ntx, _, ntw, _ := terminal_button(app, gc, nl)
		ncx, _, _, _ := changes_button(app, gc, nl)
		if aw > 0 {
			testing.expectf(t, ax >= nsx + nsw + gc.cell_w && ax + aw == ncx, "width %d: chat button at %d", w, ax)
			if ntw > 0 {
				testing.expectf(t, ntx + ntw <= ax - gc.cell_w, "width %d: terminal over the chat button", w)
			}
		}
	}
	nl := layout(app, gc, 10 * gc.cell_w, st.px_h)
	_, _, naw, _ := chat_button(app, gc, nl)
	_, _, ncw, _ := changes_button(app, gc, nl)
	testing.expect(t, naw == 0 && ncw > 0)

	// Accessibility: a button with the label, following the pane; AXPress clicks it.
	st.view = msgSend(^NS.View, NS.View.alloc(), "initWithFrame:", NS.Rect{{0, 0}, {1200, 700}})
	defer st.view->release()
	chrome_init(st)
	chrome_sync(st)
	ax_label :: proc(el: ^NS.Object) -> string {
		s := msgSend(^NS.String, el, "accessibilityLabel")
		return strings.clone(s->odinString(), context.temp_allocator) if s != nil else ""
	}
	ae := chrome.ax_chat
	testing.expect(t, ae != nil)
	testing.expect_value(t, ax_label(ae), "Show ZDX chat (⌘L)")
	kids := msgSend(^NS.Object, st.view, "accessibilityChildren")
	testing.expect(t, kids != nil && msgSend(NS.UInteger, kids, "count") >= 4)
	msgSend(NS.BOOL, ae, "accessibilityPerformPress")
	chrome_tick(st)
	testing.expect(t, c.shown && c.keys)
	chrome_sync(st)
	testing.expect_value(t, ax_label(ae), "Hide ZDX chat (⌘L)")
	msgSend(NS.BOOL, ae, "accessibilityPerformPress")
	chrome_tick(st)
	testing.expect(t, !c.shown)
}

// Cmd-Shift-> (Cmd-Shift-., named by its US key code) through the real key handler: with
// code selected it does what Cmd-L does (a chip at the message's cursor, where typing
// stopped, the keyboard in the message, nothing sent). With nothing selected it only
// says how, from the code and from the chat, and never opens, hides, or sends. Cmd-. is
// not a zdit key; in the terminal the key stays the shell's; Cmd-L is unchanged.
@(test)
test_chat_attach_alias :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zca-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/cart.py", dir), "def cart_total(items, tax=0.08):\n    return round(sum(items) * (1 + tax), 2)\n")
	f := fake_start(dir)
	defer fake_stop(f)
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.chat.socket = strings.clone(f.path)
	c := &app.chat
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	submits :: proc(f: ^Fake) -> int {
		sync.mutex_lock(&f.mutex)
		defer sync.mutex_unlock(&f.mutex)
		return len(f.submits)
	}
	PERIOD :: 47
	alias :: proc(st: ^State) {
		handle_key(st, key_event(">", ">", PERIOD, {.Command, .Shift}))
		st.layout = layout(&st.app, &st.r.gc, 2400, 1400)
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	esc :: proc(st: ^State) {handle_key(st, key_event("\x1b", "\x1b", 53, {}))}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/cart.py"))
	app.mode = .Normal
	st.layout = layout(app, gc, 2400, 1400)

	// The name: Shift names the key by its code, so the typed ">" is Cmd-Shift-.;
	// Cmd-. alone is free.
	buf: [48]u8
	testing.expect_value(t, global_spec(true, false, false, true, PERIOD, ">", buf[:]), "Cmd-Shift-.")
	testing.expect_value(t, nav.global_action("Cmd-Shift-."), nav.Key_Action.Chat_Attach)
	testing.expect_value(t, global_spec(true, false, false, false, PERIOD, ".", buf[:]), "Cmd-.")
	testing.expect_value(t, nav.global_action("Cmd-."), nav.Key_Action.None)
	testing.expect_value(t, terminal_route(.Chat_Attach), Terminal_Route.Shell)

	// Nothing selected, from the code: the hint; the pane stays hidden, nothing starts.
	alias(st)
	testing.expect(t, !c.shown && !c.keys && !c.started)
	testing.expect_value(t, app.message, CHAT_ATTACH_HINT)
	// Cmd-. does nothing.
	handle_key(st, key_event(".", ".", PERIOD, {.Command}))
	testing.expect(t, !c.shown && !c.keys && app.mode == .Normal)

	// V and Cmd-Shift->: the chip in the message, the keyboard there, nothing sent.
	type(st, "V")
	testing.expect(t, app.visual.kind != .None)
	alias(st)
	testing.expect(t, c.shown && c.keys && c.vim == .Insert)
	testing.expect(t, app.visual.kind == .None)
	testing.expect_value(t, len(c.draft), 1)
	testing.expect_value(t, string(c.input[:]), nav.SEL_CHIP)
	testing.expect_value(t, nav.code_sel_chip(c.draft[0]), "cart.py:1")
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.sub_ready}))

	// Text, then Esc Esc to the code, line 2 selected: the second chip goes where typing
	// stopped, after the text.
	type(st, " vs ")
	esc(st)
	esc(st)
	testing.expect(t, c.shown && !c.keys)
	type(st, "jV")
	alias(st)
	testing.expect(t, c.keys && len(c.draft) == 2)
	testing.expect_value(t, string(c.input[:]), nav.SEL_CHIP + " vs " + nav.SEL_CHIP)
	testing.expect_value(t, c.cur, len(c.input))

	// From the chat, nothing selected: the hint in the chat; the pane, the keyboard, and
	// the message stay.
	alias(st)
	testing.expect(t, c.shown && c.keys && len(c.draft) == 2)
	testing.expect_value(t, c.status, CHAT_ATTACH_HINT)
	testing.expect_value(t, string(c.input[:]), nav.SEL_CHIP + " vs " + nav.SEL_CHIP)

	// From the code with the pane shown and nothing selected: still only the hint (Cmd-L
	// would take the keyboard to the pane).
	esc(st)
	esc(st)
	testing.expect(t, c.shown && !c.keys)
	alias(st)
	testing.expect(t, c.shown && !c.keys)
	handle_key(st, key_event("l", "l", 37, {.Command}))
	testing.expect(t, c.shown && c.keys)
	handle_key(st, key_event("l", "l", 37, {.Command}))
	testing.expect(t, !c.shown)
	testing.expect_value(t, submits(f), 0)
}
