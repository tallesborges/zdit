package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

// The Chat pane's engine client (chat.odin) against a fake engine service on a Unix
// socket that answers as zdx's protocol.rs does: the capability check, the project's
// threads, a saved thread shown with its tool calls, a thread refused for this pane, a
// new conversation sent and streamed (subscription first, then submit), its title,
// a stop, and file references that open in the code.

@(private = "file")
Fake :: struct {
	path:      string,
	fd:        posix.FD,
	mutex:     sync.Mutex,
	subs:      [dynamic]posix.FD, // subscription connections, guarded by mutex
	submits:   [dynamic]string, // texts, guarded by mutex
	cancels:   int, // guarded by mutex
	release:   bool, // atomic: the streamed turn may end
	sent:      bool, // atomic: the turn's first events went out
	acceptor:  ^thread.Thread,
	handlers:  [dynamic]^thread.Thread, // guarded by mutex
	new_id:    string, // guarded by mutex: the thread a submit created
}

@(private = "file")
OLD_ID :: "11111111-1111-4111-8111-111111111111"
@(private = "file")
WORKER_ID :: "22222222-2222-4222-8222-222222222222"

@(private = "file")
fake_start :: proc(t: ^testing.T, dir: string) -> ^Fake {
	f := new(Fake)
	f.path = fmt.aprintf("%s/e.sock", dir)
	f.fd = posix.socket(.UNIX, .STREAM)
	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], f.path)
	testing.expect(t, posix.bind(f.fd, (^posix.sockaddr)(&addr), size_of(addr)) == .OK, "bind")
	testing.expect(t, posix.listen(f.fd, 16) == .OK, "listen")
	// Filled on the fake's threads: heap memory, freed with it.
	f.subs = make([dynamic]posix.FD, runtime.heap_allocator())
	f.submits = make([dynamic]string, runtime.heap_allocator())
	f.handlers = make([dynamic]^thread.Thread, runtime.heap_allocator())
	f.acceptor = thread.create_and_start_with_poly_data(f, proc(f: ^Fake) {
		for {
			c := posix.accept(f.fd, nil, nil)
			if c < 0 {
				return
			}
			conn := new(Fake_Conn)
			conn^ = {f, c}
			sync.mutex_lock(&f.mutex)
			append(&f.handlers, thread.create_and_start_with_poly_data(conn, fake_handle))
			sync.mutex_unlock(&f.mutex)
		}
	})
	return f
}

@(private = "file")
Fake_Conn :: struct {
	f:  ^Fake,
	fd: posix.FD,
}

@(private = "file")
fake_stop :: proc(f: ^Fake) {
	sync.atomic_store(&f.release, true)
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
	delete(f.new_id, runtime.heap_allocator())
	os.remove(f.path)
	delete(f.path)
	free(f)
}

@(private = "file")
fake_send :: proc(fd: posix.FD, line: string) {
	engine_write_line(fd, line)
}

@(private = "file")
fake_event :: proc(f: ^Fake, ev: string) {
	sync.mutex_lock(&f.mutex)
	defer sync.mutex_unlock(&f.mutex)
	for s in f.subs {
		fake_send(s, fmt.tprintf(`{{"reply":"event","event":%s}}`, ev))
	}
}

@(private = "file")
fake_handle :: proc(conn: ^Fake_Conn) {
	f, fd := conn.f, conn.fd
	free(conn)
	r := Line_Reader{fd = fd}
	defer line_reader_destroy(&r)
	line, ok := line_read(&r, context.temp_allocator)
	if !ok {
		posix.close(fd)
		return
	}
	v, _ := json_line(line, context.temp_allocator)
	op := jstr(v, "op")
	id := jstr(v, "thread_id")
	keep := false
	switch op {
	case "status":
		fake_send(fd, `{"reply":"status","report":{"protocol":2,"capabilities":["ordinary_submit","acp_submit","subscribe_thread","thread_views","catalog","reopen_thread","generate","update_thread"],"settled":true,"threads":[]}}`)
	case "catalog":
		switch jstr(v, "kind") {
		case "resumable":
			fake_send(fd, fmt.tprintf(`{{"reply":"catalog","body":{{"threads":[{{"id":"%s","title":"An old talk","modified":"2026-11-27T19:18:23+00:00"}},{{"id":"%s","title":"A worker","modified":"2026-11-27T18:00:00+00:00"}}]}}}}`, OLD_ID, WORKER_ID))
		case "reopen":
			if id == WORKER_ID {
				fake_send(fd, fmt.tprintf(`{{"reply":"error","message":"thread %s cannot be reopened here: it is a worker thread","code":"invalid"}}`, id))
			} else {
				fake_send(fd, fmt.tprintf(`{{"reply":"catalog","body":{{"id":"%s","title":"An old talk","root":"/x"}}}}`, id))
			}
		}
	case "thread_view":
		sync.mutex_lock(&f.mutex)
		new_id := strings.clone(f.new_id, context.temp_allocator)
		sync.mutex_unlock(&f.mutex)
		switch {
		case id == OLD_ID:
			fake_send(fd, `{"reply":"view","source_id":"x","body":{"id":"x","title":"An old talk","run":null,"activity":[` +
				`{"type":"message","role":"user","speaker":"You","time":"07:18 PM","text":"whats this?"},` +
				`{"type":"usage","input_tokens":3},` +
				`{"type":"reasoning","text":"secret thoughts"},` +
				`{"type":"tool_use","id":"t1","name":"read","input":{"file_path":"src/main.odin"}},` +
				`{"type":"tool_result","tool_use_id":"t1","ok":true,"view":{"head":{"kind":"path","path":"src/main.odin"}}},` +
				`{"type":"tool_use","id":"t2","name":"bash","input":{"command":"false"}},` +
				`{"type":"tool_result","tool_use_id":"t2","ok":false},` +
				`{"type":"message","role":"assistant","speaker":"Z","time":"07:19 PM","text":"It is **zdit**. See ` + "`src/main.odin:2`" + ` and notes.md#L1."}]}}`)
		case id == new_id:
			fake_send(fd, `{"reply":"view","body":{"id":"n","title":"Greeting","run":null,"activity":[` +
				`{"type":"message","role":"user","speaker":"You","time":"08:00 PM","text":"hi"},` +
				`{"type":"message","role":"assistant","speaker":"Z","time":"08:00 PM","text":"Hello! Look at ` + "`src/main.odin:2-3`" + `."}]}}`)
		case:
			fake_send(fd, `{"reply":"error","message":"thread not found","code":"not_found"}`)
		}
	case "subscribe":
		fake_send(fd, `{"reply":"ok"}`)
		sync.mutex_lock(&f.mutex)
		append(&f.subs, fd)
		sync.mutex_unlock(&f.mutex)
		keep = true
	case "submit":
		sync.mutex_lock(&f.mutex)
		append(&f.submits, strings.clone(jstr(v, "text"), runtime.heap_allocator()))
		delete(f.new_id, runtime.heap_allocator())
		f.new_id = strings.clone(id, runtime.heap_allocator())
		sync.mutex_unlock(&f.mutex)
		fake_send(fd, fmt.tprintf(`{{"reply":"submitted","thread_id":"%s","input_id":7,"queued_ahead":0,"in_turn":false}}`, id))
		fake_event(f, fmt.tprintf(`{{"type":"turn_started","thread_id":"%s","turn_id":1,"kind":"user","inputs":[{{"input_id":7}}],"route":null,"followed":false}}`, id))
		agent :: proc(f: ^Fake, id, e: string) {
			fake_event(f, fmt.tprintf(`{{"type":"agent","thread_id":"%s","turn_id":1,"event":%s}}`, id, e))
		}
		agent(f, id, `{"type":"reasoning_delta","text":"hm"}`)
		agent(f, id, `{"type":"tool_requested","id":"r1","name":"read","input":{}}`)
		agent(f, id, `{"type":"tool_input_completed","id":"r1","name":"read","input":{"file_path":"src/main.odin"}}`)
		agent(f, id, `{"type":"tool_completed","id":"r1","result":{"ok":true,"data":{}}}`)
		agent(f, id, `{"type":"assistant_delta","text":"Hello! "}`)
		agent(f, id, `{"type":"assistant_delta","text":"Look at `+"`src/main.odin:2-3`"+`."}`)
		sync.atomic_store(&f.sent, true)
		for !sync.atomic_load(&f.release) {
			time.sleep(2 * time.Millisecond)
		}
		agent(f, id, `{"type":"assistant_completed","text":"Hello! Look."}`)
		fake_event(f, fmt.tprintf(`{{"type":"turn_ended","thread_id":"%s","turn_id":1,"held":false,"touched_workers":[]}}`, id))
	case "generate":
		fake_send(fd, `{"reply":"generated","text":"Greeting"}`)
	case "update_thread":
		fake_send(fd, fmt.tprintf(`{{"reply":"thread_updated","title":%s}}`, jq(jstr(v, "title"))))
	case "cancel":
		sync.mutex_lock(&f.mutex)
		f.cancels += 1
		sync.mutex_unlock(&f.mutex)
		fake_send(fd, `{"reply":"cancelled"}`)
	case:
		fake_send(fd, `{"reply":"error","message":"unknown op"}`)
	}
	if keep {
		// The subscription stays until the client or the server closes it.
		for {
			if _, more := line_read(&r, context.temp_allocator); !more {
				break
			}
		}
		sync.mutex_lock(&f.mutex)
		for s, i in f.subs {
			if s == fd {
				unordered_remove(&f.subs, i)
				break
			}
		}
		sync.mutex_unlock(&f.mutex)
	}
	posix.close(fd)
	free_all(context.temp_allocator)
}

@(private = "file")
chat_wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		if done(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
doc_text :: proc(app: ^App) -> string {
	return string(app.chat.doc.text) if app.chat.doc != nil else ""
}

@(test)
test_chat_engine :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zc-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/main.odin", dir), "package main\n\nmain :: proc() {}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), "# Notes\n")
	f := fake_start(t, dir)
	defer fake_stop(f)

	app: App
	app_init_viewer(&app, dir)
	app.has_files = true
	defer app_destroy(&app)
	c := &app.chat
	c.socket = strings.clone(f.path)

	// Cmd-L: the pane with the keyboard; the threads and the capabilities are read, and
	// a new conversation is subscribed to.
	chat_toggle(&app)
	testing.expect(t, c.shown && c.keys)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.caps_ok && !app.chat.threads_loading && app.chat.sub_ready}))
	testing.expect_value(t, len(c.threads), 2)
	testing.expect_value(t, c.threads[0].title, "An old talk")
	testing.expect(t, len(c.thread_id) == 36 && !c.saved)
	first_id := strings.clone(c.thread_id, context.temp_allocator)

	// Send: the message shows at once; the reply streams in, with its tool call.
	chat_input_insert(c, "hi")
	chat_send(&app)
	testing.expect_value(t, len(c.input), 0)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return strings.contains(doc_text(app), "Look at")}), "the reply did not stream")
	testing.expect(t, c.working)
	text := doc_text(&app)
	testing.expect(t, strings.contains(text, "▌ You\nhi"), text)
	testing.expect(t, strings.contains(text, "✓ read src/main.odin"), text)
	testing.expect(t, strings.contains(text, "Hello! Look at `src/main.odin:2-3`."), text)
	sync.mutex_lock(&f.mutex)
	testing.expect(t, len(f.submits) == 1 && f.submits[0] == "hi")
	sync.mutex_unlock(&f.mutex)
	// Ctrl-C while it runs: a cancel reaches the engine.
	chat_cancel(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return len(app.chat.jobs) <= 1}))
	sync.mutex_lock(&f.mutex)
	testing.expect_value(t, f.cancels, 1)
	sync.mutex_unlock(&f.mutex)
	// The turn ends: the saved thread replaces what streamed; the title is generated.
	sync.atomic_store(&f.release, true)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return !app.chat.working && app.chat.title == "Greeting" && strings.contains(doc_text(app), "▌ Z  08:00 PM")}))
	testing.expect(t, c.saved)
	testing.expect_value(t, c.thread_id, first_id)
	// The file reference opens in the code at its line.
	testing.expect_value(t, len(c.links), 1)
	if len(c.links) == 1 {
		l := c.links[0]
		testing.expect_value(t, l.path, "src/main.odin")
		testing.expect_value(t, l.line, 2)
		testing.expect_value(t, doc_text(&app)[l.start:l.end], "src/main.odin:2-3")
		k, ok := chat_link_at(c, l.start + 3)
		testing.expect(t, ok && k.path == l.path)
		testing.expect(t, chat_open_link(&app, l))
		testing.expect(t, app.doc != nil && app.doc.path == "src/main.odin")
		testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
		testing.expect(t, !c.keys && app.mode == .Normal)
	}

	// A saved thread of the list: its history, tool calls with their outcome; no
	// reasoning or usage. Both reference forms are links.
	c.threads_sel = 1
	chat_threads_open(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return !app.chat.loading && len(app.chat.items) > 0}))
	text = doc_text(&app)
	testing.expect(t, strings.contains(text, "▌ You  07:18 PM\nwhats this?\n\n▌ Z  07:19 PM\n✓ read src/main.odin\n✗ bash $ false\n\nIt is **zdit**."), text)
	testing.expect(t, !strings.contains(text, "secret"))
	testing.expect(t, len(c.refused) == 0)
	paths: [dynamic]string
	defer delete(paths)
	for l in c.links {
		append(&paths, fmt.tprintf("%s:%d", l.path, l.line))
	}
	testing.expect_value(t, fmt.tprint(paths[:]), `["src/main.odin:0", "src/main.odin:2", "notes.md:1"]`)

	// A worker thread is shown but not continued: sending says why and sends nothing.
	c.threads_sel = 2
	chat_threads_open(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return len(app.chat.refused) > 0}))
	chat_input_insert(c, "more")
	chat_send(&app)
	testing.expect(t, strings.contains(c.status, "worker thread"), c.status)
	testing.expect_value(t, string(c.input[:]), "more")
	sync.mutex_lock(&f.mutex)
	testing.expect_value(t, len(f.submits), 1)
	sync.mutex_unlock(&f.mutex)

	// Cmd-L: the keyboard back to the pane (a link gave it to the code); again: hidden.
	chat_toggle(&app)
	testing.expect(t, c.shown && c.keys)
	chat_toggle(&app)
	testing.expect(t, !c.shown && !c.keys)
}

// An engine that is not running: the pane says so and how to start it.
@(test)
test_chat_no_engine :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	app.has_files = true
	defer app_destroy(&app)
	app.chat.socket = strings.clone("/tmp/zdit-no-such-engine.sock")
	chat_toggle(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return len(app.chat.caps_error) > 0 && len(app.chat.threads_error) > 0}))
	testing.expect(t, strings.contains(app.chat.caps_error, "zdx service start engine"), app.chat.caps_error)
	chat_input_insert(&app.chat, "hi")
	chat_send(&app)
	testing.expect(t, app.chat.status_bad && len(app.chat.items) == 0)
}

@(test)
test_parse_file_ref :: proc(t: ^testing.T) {
	Case :: struct {
		tok, path: string,
		line:      int,
		ok:        bool,
	}
	for c in ([]Case{
		{"src/a.odin", "src/a.odin", 0, true},
		{"src/a.odin:12", "src/a.odin", 12, true},
		{"src/a.odin:12:3", "src/a.odin", 12, true},
		{"src/a.odin:12-20", "src/a.odin", 12, true},
		{"a.md#L4", "a.md", 4, true},
		{"a.md#L4-L9", "a.md", 4, true},
		{"file:///x/a.go:2", "/x/a.go", 2, true},
		{"https://example.com/a", "", 0, false},
		{"key:value", "", 0, false},
		{"word", "", 0, false},
	}) {
		p, l, ok := parse_file_ref(c.tok)
		testing.expectf(t, p == c.path && l == c.line && ok == c.ok, "%s: %s %d %v", c.tok, p, l, ok)
	}
}

// Long lines wrap at a space, else inside the word; empty lines stay.
@(test)
test_chat_wrap :: proc(t: ^testing.T) {
	c: Chat
	defer {
		delete(c.rows)
		doc_destroy(c.doc)
	}
	c.doc = doc_from_bytes(strings.clone("chat.md"), transmute([]u8)strings.clone("one two three four\n\nabcdefghij"))
	rows := chat_wrap(&c, 8)
	got: [dynamic]string
	defer delete(got)
	for r in rows {
		append(&got, string(c.doc.text[r[0]:r[1]]))
	}
	testing.expect_value(t, fmt.tprint(got[:]), `["one two", "three", "four", "", "abcdefgh", "ij"]`)
}
