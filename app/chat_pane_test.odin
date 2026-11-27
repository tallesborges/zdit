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
		return `{"reply":"status","report":{"protocol":2,"capabilities":["ordinary_submit","acp_submit","subscribe_thread","thread_views","catalog","reopen_thread","code_selections"],"settled":true,"threads":[]}}`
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
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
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
	testing.expect(t, c.keys && c.models.loaded)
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

	// Code selected, Cmd-L: the pane opens with the keyboard and the selection is
	// attached to the message (nothing is sent); the selection in the code ends.
	app.view.cursor = nav.line_start(app.doc, 2) // "main :: proc() {}"
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	type(st, "vll")
	testing.expect(t, app.visual.kind == .Char)
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect(t, c.shown && c.keys && app.visual.kind == .None)
	testing.expect_value(t, len(c.draft), 1)
	testing.expect_value(t, c.draft[0].text, "mai")
	// Esc, a second selection (a line), Cmd-L: two attachments, one row each over
	// the input.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	app.view.cursor = 0
	type(st, "V")
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect_value(t, len(c.draft), 2)
	relayout(st)
	g = chat_geom(app, gc, st.layout)
	testing.expect_value(t, g.chip_rows, 2)
	testing.expect(t, g.chips_y + 2 * LH <= g.input_y && g.status_y < g.chips_y)
	// A click on the second's × drops it; a click on the first opens its place.
	testing.expect(t, chat_mouse_down(st, g.text_x + (g.cols - 2) * CW + CW / 2, g.chips_y + LH + LH / 2, 1))
	testing.expect_value(t, len(c.draft), 1)
	relayout(st)
	g = chat_geom(app, gc, st.layout)
	app.view.cursor = 0
	testing.expect(t, chat_mouse_down(st, g.text_x + 4 * CW, g.chips_y + LH / 2, 1))
	testing.expect_value(t, nav.line_of(app.doc, app.view.cursor), 2)
	testing.expect(t, !c.keys && len(c.draft) == 1)
	// Back in the pane: the question, then Enter sends both.
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect(t, c.keys)
	clear(&c.input) // the "j" typed earlier
	c.cur = 0
	type(st, "what is it?")
	handle_key(st, key_event("\r", "\r", 36, {}))
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.chat.saved && !app.chat.sending}))
	testing.expect_value(t, len(c.draft), 0)
	sync.mutex_lock(&f.mutex)
	sent := strings.clone(f.submits[len(f.submits) - 1], context.temp_allocator) if len(f.submits) > 0 else ""
	sync.mutex_unlock(&f.mutex)
	testing.expect(t, strings.contains(sent, `"text":"what is it?"`), sent)
	testing.expect(t, strings.contains(sent, `"selections":[{"path":"src/main.odin","start":{"line":3,"column":1},"end":{"line":3,"column":4},"text":"mai"}]`), sent)
	// The message shows its reference; Ctrl-E shows the saved text.
	handle_key(st, key_event("\x05", "e", 14, {.Control}))
	nav.app_tick(app)
	testing.expect(t, strings.contains(string(c.doc.text), "what is it?\n▾ src/main.odin:3:1-4\n```odin\nmai\n```"), string(c.doc.text))
	// Backspace on the empty message drops the last attachment.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	app.view.cursor = 0
	type(st, "vl")
	handle_key(st, key_event("l", "l", L, {.Command}))
	testing.expect_value(t, len(c.draft), 1)
	handle_key(st, key_event("", "", 51, {}))
	testing.expect_value(t, len(c.draft), 0)
	// One more for the frame below.
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	app.view.cursor = nav.line_start(app.doc, 2)
	type(st, "V")
	handle_key(st, key_event("l", "l", L, {.Command}))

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
