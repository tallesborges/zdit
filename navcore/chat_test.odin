package navcore

import "base:runtime"
import "core:encoding/json"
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
	ops:       [dynamic]string, // guarded by mutex: "submit THREAD", "model THREAD SPEC|null ROOT?"
	lines:     [dynamic]string, // guarded by mutex: the submit request lines
	override:  map[string]string, // guarded by mutex: each thread's stored model ("" none)
	caps:      string, // set before the first status: the capabilities reported ("" the full list)
}

@(private = "file")
FAKE_CAPS :: `"ordinary_submit","zdit_submit","subscribe_thread","thread_views","catalog","reopen_thread","generate","update_thread"`

@(private = "file")
OLD_ID :: "11111111-1111-4111-8111-111111111111"
@(private = "file")
WORKER_ID :: "22222222-2222-4222-8222-222222222222"
@(private = "file")
SEL_ID :: "44444444-4444-4444-8444-444444444444"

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
	f.ops = make([dynamic]string, runtime.heap_allocator())
	f.lines = make([dynamic]string, runtime.heap_allocator())
	f.override = make(map[string]string, 8, runtime.heap_allocator())
	f.acceptor = thread.create_and_start_with_poly_data(f, proc(f: ^Fake) {
		for {
			c := posix.accept(f.fd, nil, nil)
			if c < 0 {
				return
			}
			one: i32 = 1 // a client that hung up must not stop the test (SIGPIPE)
			posix.setsockopt(c, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &one, size_of(one))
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
	for o in f.ops {
		delete(o, runtime.heap_allocator())
	}
	delete(f.ops)
	for o in f.lines {
		delete(o, runtime.heap_allocator())
	}
	delete(f.lines)
	for k, v in f.override {
		delete(k, runtime.heap_allocator())
		delete(v, runtime.heap_allocator())
	}
	delete(f.override)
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
		fake_send(fd, fmt.tprintf(`{{"reply":"status","report":{{"protocol":2,"capabilities":[%s],"settled":true,"threads":[]}}}}`, f.caps if len(f.caps) > 0 else FAKE_CAPS))
	case "catalog":
		switch jstr(v, "kind") {
		case "picker":
			sync.mutex_lock(&f.mutex)
			o := strings.clone(f.override[id], context.temp_allocator)
			sync.mutex_unlock(&f.mutex)
			fake_send(fd, fake_picker(o))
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
		case id == SEL_ID:
			// A saved message with its selections: one partial line, one through a line
			// break (the file changed since: the saved text is what shows).
			// The blocks are in the message's text, as zdit sent them.
			// Version 2 (chips in place), then an older version 1 message.
			sels := []Code_Sel {
				{path = "src/main.odin", start_line = 3, start_col = 1, end_line = 3, end_col = 5, text = "main"},
				{path = "notes.md", start_line = 1, start_col = 3, end_line = 2, end_col = 1, text = "Old notes ``` x\n"},
			}
			text := sel_text_compose("Why does " + SEL_CHIP + " differ from " + SEL_CHIP + "?", sels)
			old := sel_text_v1("an old one", sels[:1])
			fake_send(fd, fmt.tprintf(`{{"reply":"view","body":{{"id":"s","title":"Selections","run":null,"activity":[` +
				`{{"type":"message","role":"user","speaker":"You","time":"09:00 PM","text":%s}},` +
				`{{"type":"message","role":"assistant","speaker":"Z","time":"09:00 PM","text":"Because."}},` +
				`{{"type":"message","role":"user","speaker":"You","time":"09:01 PM","text":%s}}]}}}}`, jq(text), jq(old)))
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
		append(&f.ops, fmt.aprintf("submit %s", id, allocator = runtime.heap_allocator()))
		append(&f.lines, strings.clone(line, runtime.heap_allocator()))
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
		if m := jget(v, "model"); m != nil {
			spec, _ := m.(json.String)
			_, null := m.(json.Null)
			sync.mutex_lock(&f.mutex)
			append(&f.ops, fmt.aprintf("model %s %s%s", id, "null" if null else spec, " +root" if len(jstr(v, "root")) > 0 else "", allocator = runtime.heap_allocator()))
			if old, has := f.override[id]; has {
				delete(old, runtime.heap_allocator())
				f.override[id] = strings.clone(spec, runtime.heap_allocator())
			} else {
				f.override[strings.clone(id, runtime.heap_allocator())] = strings.clone(spec, runtime.heap_allocator())
			}
			sync.mutex_unlock(&f.mutex)
			fake_send(fd, fmt.tprintf(`{{"reply":"thread_updated","model_label":%s}}`, jq(spec if len(spec) > 0 else "default")))
		} else {
			fake_send(fd, fmt.tprintf(`{{"reply":"thread_updated","title":%s}}`, jq(jstr(v, "title"))))
		}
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

// The engine's model picker for a thread whose stored model is `o` ("" none).
@(private = "file")
fake_picker :: proc(o: string) -> string {
	label, model, thinking := "mode:smart → p:big@high", "p:big@high", "high"
	switch o {
	case "":
	case "mode:fast":
		label, model, thinking = "mode:fast → p:tiny", "p:tiny", ""
	case "p:big":
		label, model, thinking = "p:big", "p:big@high", "high"
	case:
		label, model, thinking = o, o, o[strings.index_byte(o, '@') + 1:] if strings.index_byte(o, '@') >= 0 else ""
	}
	return fmt.tprintf(`{{"reply":"catalog","body":{{"label":%s,"default_label":"mode:smart → p:big@high","model":%s,"thinking":%s,"overridden":%v,"override":%s,` +
		`"modes":[{{"name":"fast","ref":"mode:fast"}},{{"name":"smart","ref":"mode:smart"}}],` +
		`"models":[{{"id":"p:big","name":"p:big","specs":{{"high":"p:big@high","low":"p:big@low","off":"p:big@off"}}}},{{"id":"p:tiny","name":"p:tiny","specs":{{"default":"p:tiny"}}}}],"provider_labels":{{"p":"P"}}}}}}`,
		jq(label), jq(model), jq(thinking), len(o) > 0, jq(o) if len(o) > 0 else "null")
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
	testing.expect_value(t, date_relative(c.threads[0].day, date_day("2026-11-28")), "yesterday") // 14:18 in New York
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

// An engine without zdit's surface (built before zdit_submit): the pane names what is
// missing, and a message is not sent as another surface's turn.
@(test)
test_chat_engine_without_zdit_submit :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zc-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	f := fake_start(t, dir)
	defer fake_stop(f)
	f.caps = `"ordinary_submit","acp_submit","subscribe_thread","thread_views","catalog","reopen_thread"`

	app: App
	app_init_viewer(&app, dir)
	app.has_files = true
	defer app_destroy(&app)
	app.chat.socket = strings.clone(f.path)
	chat_toggle(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return len(app.chat.caps_error) > 0}))
	testing.expect(t, !app.chat.caps_ok)
	testing.expect(t, strings.contains(app.chat.caps_error, "zdit_submit"), app.chat.caps_error)
	chat_input_insert(&app.chat, "hi")
	chat_send(&app)
	testing.expect(t, app.chat.status_bad && len(app.chat.items) == 0)
	sync.mutex_lock(&f.mutex)
	testing.expect_value(t, len(f.lines), 0)
	sync.mutex_unlock(&f.mutex)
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
		delete(c.row_table)
		delete(c.tables)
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

@(private = "file")
pick_labels :: proc(c: ^Chat) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in chat_pick_rows(c) {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, r.label)
		if r.current {
			strings.write_string(&b, "*")
		}
	}
	return strings.to_string(b)
}

// The model and thinking picker (Ctrl-L, Ctrl-T): it shows what the thread runs and
// what it may run; a pick before the first message goes with it; later picks are
// stored on that thread only; the default clears both; another thread keeps its own.
@(test)
test_chat_models :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zcm-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	f := fake_start(t, dir)
	defer fake_stop(f)
	sync.atomic_store(&f.release, true) // turns end at once
	app: App
	app_init_viewer(&app, dir)
	app.has_files = true
	defer app_destroy(&app)
	c := &app.chat
	c.socket = strings.clone(f.path)
	chat_toggle(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.sub_ready && app.chat.models.loaded}))
	testing.expect_value(t, chat_model_label(c), "mode:smart → p:big@high")
	id := strings.clone(c.thread_id, context.temp_allocator)
	ops :: proc(f: ^Fake) -> string {
		sync.mutex_lock(&f.mutex)
		defer sync.mutex_unlock(&f.mutex)
		return fmt.tprint(f.ops[:])
	}

	// Ctrl-L: the default (current), the modes, the models; typing filters.
	testing.expect(t, chat_pick_open(&app, .Model))
	testing.expect_value(t, pick_labels(c), "Default*, mode fast, mode smart, p:big, p:tiny")
	chat_pick_type(c, "FAST")
	testing.expect_value(t, pick_labels(c), "mode fast")
	// Picked before the first message: shown, nothing stored yet.
	chat_pick_accept(&app)
	testing.expect(t, c.pick == .None)
	testing.expect_value(t, chat_model_label(c), "mode:fast")
	testing.expect_value(t, ops(f), "[]")
	// The first message: the pick is stored with the thread's root, then the message.
	chat_input_insert(c, "hi")
	chat_send(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.saved && !app.chat.working && app.chat.models.label == "mode:fast → p:tiny"}))
	testing.expect_value(t, ops(f), fmt.tprintf(`["model %s mode:fast +root", "submit %s"]`, id, id))
	testing.expect_value(t, len(c.models.pending), 0)

	// The mode runs a model with one level: Ctrl-T says so.
	testing.expect(t, !chat_pick_open(&app, .Thinking))
	testing.expect(t, strings.contains(c.status, "no thinking levels"), c.status)
	// Another model: stored on this thread at once (no root: the thread has its own).
	testing.expect(t, chat_pick_open(&app, .Model))
	testing.expect_value(t, pick_labels(c), "Default, mode fast*, mode smart, p:big, p:tiny")
	chat_pick_type(c, "big")
	chat_pick_accept(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.models.label == "p:big"}))
	// Ctrl-T: its levels in order, the current one marked; low is stored.
	testing.expect(t, chat_pick_open(&app, .Thinking))
	testing.expect_value(t, pick_labels(c), "off, low, high*")
	chat_pick_move(c, -1)
	chat_pick_accept(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.models.label == "p:big@low"}))
	// A model keeps the level shown now: back to p:big gives p:big@low.
	testing.expect(t, chat_pick_open(&app, .Model))
	testing.expect_value(t, pick_labels(c), "Default, mode fast, mode smart, p:big*, p:tiny")
	chat_pick_close(c)
	// The default: model and thinking cleared.
	testing.expect(t, chat_pick_open(&app, .Model))
	c.pick_sel = 0
	chat_pick_accept(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.models.label == "mode:smart → p:big@high"}))
	testing.expect_value(t, ops(f), fmt.tprintf(`["model %s mode:fast +root", "submit %s", "model %s p:big", "model %s p:big@low", "model %s null"]`, id, id, id, id, id))

	// Another thread shows its own model; a new conversation starts on the default.
	c.threads_sel = 1
	chat_threads_open(&app)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.models.loaded && !app.chat.loading}))
	testing.expect_value(t, chat_model_label(c), "mode:smart → p:big@high")
	// Ctrl-L right after Cmd-N, before the models came: the list opens when they do.
	chat_new(&app)
	testing.expect(t, !chat_pick_open(&app, .Model))
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.pick == .Model}))
	chat_pick_type(c, "tiny")
	chat_pick_accept(&app)
	testing.expect_value(t, chat_model_label(c), "p:tiny")
	chat_new(&app) // the pick belonged to the conversation left
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.models.loaded}))
	testing.expect_value(t, chat_model_label(c), "mode:smart → p:big@high")
	testing.expect_value(t, len(c.models.pending), 0)
}

// Code chips with Cmd-L: a snapshot of the selection (partial lines kept, exact text)
// put at the message's cursor, which stays where it was while the code has the
// keyboard; several chips between words; each one character for the cursor and
// Backspace; Ctrl-E shows its code, Ctrl-G opens it. Sent in order in the message's
// own text; a saved message shows each chip in its place, which opens the file there
// and expands to the saved text, also when the file changed; version 1 messages too.
@(test)
test_chat_selections :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zcs-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/main.odin", dir), "package main\n\nmain :: proc() {\n\tx := \"é\"\n}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), "# New notes\n")
	f := fake_start(t, dir)
	defer fake_stop(f)
	sync.atomic_store(&f.release, true)
	app: App
	app_init_viewer(&app, dir)
	app.has_files = true
	defer app_destroy(&app)
	c := &app.chat
	c.socket = strings.clone(f.path)
	testing.expect(t, open_path(&app, "src/main.odin"))
	app.mode = .Normal
	d := app.doc
	select :: proc(app: ^App, from, to: int, kind: rune = 'v') {
		app.chat.keys = false // the code has the keyboard
		handle_event(app, Key.Escape)
		app.view.cursor = from
		handle_event(app, kind)
		app.view.cursor = to
	}

	// No selection: nothing to add (Cmd-L shows the pane as before).
	testing.expect(t, !chat_attach_selection(&app))
	// Typed text, then a chip at the cursor: a partial selection over a line break with
	// a non-ASCII character (`x := "é"\n}`, line 4 column 2 to line 5 column 1).
	chat_input_insert(c, "Why does  differ from ?")
	c.cur = len("Why does ")
	select(&app, line_start(d, 3) + 1, line_start(d, 4))
	testing.expect(t, chat_attach_selection(&app))
	testing.expect(t, c.shown && c.keys && app.visual.kind == .None)
	testing.expect_value(t, len(c.draft), 1)
	testing.expect_value(t, c.draft[0].text, "x := \"é\"\n}")
	testing.expect_value(t, code_sel_ref(c.draft[0]), "src/main.odin:4:2-5:2")
	testing.expect_value(t, code_sel_chip(c.draft[0]), "main.odin:4–5")
	testing.expect_value(t, c.cur, len("Why does ") + len(SEL_CHIP)) // right after it
	// Back to the code: the message's cursor stays. A second chip (a whole line) at the
	// cursor after moving it to the second gap with the keys.
	for _ in 0 ..< len(" differ from ") {
		chat_input_move(c, 1, false)
	}
	select(&app, line_start(d, 2), line_start(d, 2), 'V')
	testing.expect(t, chat_attach_selection(&app))
	testing.expect_value(t, len(c.draft), 2)
	testing.expect_value(t, c.draft[1].text, "main :: proc() {\n")
	testing.expect_value(t, code_sel_ref(c.draft[1]), "src/main.odin:3:1-4:1")
	testing.expect_value(t, string(c.input[:]), "Why does " + SEL_CHIP + " differ from " + SEL_CHIP + "?")
	// A third one between them, then removed with one Backspace; the others keep their
	// order. Left steps over a chip at once; Option-Left too.
	c.cur = len("Why does ") + len(SEL_CHIP) + len(" differ")
	select(&app, line_start(d, 0), line_start(d, 0) + 6)
	testing.expect(t, chat_attach_selection(&app))
	testing.expect_value(t, len(c.draft), 3)
	testing.expect_value(t, c.draft[1].text, "package")
	chat_input_backspace(c, false)
	testing.expect_value(t, len(c.draft), 2)
	testing.expect_value(t, c.draft[1].text, "main :: proc() {\n")
	c.cur = len("Why does ") + len(SEL_CHIP)
	chat_input_move(c, -1, false)
	testing.expect_value(t, c.cur, len("Why does "))
	chat_input_move(c, 1, true) // a word to the right: the chip
	testing.expect_value(t, c.cur, len("Why does ") + len(SEL_CHIP))
	// Typed or pasted text never makes a chip.
	chat_input_insert(c, SEL_CHIP)
	testing.expect_value(t, len(c.draft), 2)
	testing.expect_value(t, strings.count(string(c.input[:]), SEL_CHIP), 2)
	// Ctrl-E on the chip: its saved code; again: back. Ctrl-G opens it in the code at
	// its line and column; the message's cursor stays.
	chat_peek_toggle(c)
	testing.expect_value(t, c.peek, 1)
	chat_peek_toggle(c)
	testing.expect_value(t, c.peek, 0)
	keep := c.cur
	testing.expect(t, chat_open_chip(&app))
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 3)
	testing.expect_value(t, app.view.cursor, line_start(app.doc, 3) + 1)
	testing.expect(t, !c.keys && c.cur == keep)
	// Forward Delete on a chip removes it too; put it back.
	c.cur = len("Why does ")
	chat_input_delete(c, false)
	testing.expect_value(t, len(c.draft), 1)
	select(&app, line_start(d, 3) + 1, line_start(d, 4))
	testing.expect(t, chat_attach_selection(&app))

	// Sent as one ordinary submit: the chips as links in their places, the blocks after
	// the question in chip order.
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.sub_ready}))
	chat_send(&app)
	testing.expect_value(t, len(c.draft), 0)
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return app.chat.saved && !app.chat.sending}))
	sync.mutex_lock(&f.mutex)
	submit := strings.clone(f.lines[len(f.lines) - 1], context.temp_allocator) if len(f.lines) > 0 else ""
	sync.mutex_unlock(&f.mutex)
	v, _ := json_line(submit, context.temp_allocator)
	sent := jstr(v, "text")
	// zdit's own surface on the engine, not an editor (ACP) turn.
	testing.expect(t, jbool(v, "ordinary") && jbool(v, "zdit") && jget(v, "acp") == nil, submit)
	testing.expect(t, !strings.contains(submit, `"selections"`), submit)
	testing.expect(t, strings.has_prefix(sent, "Why does [src/main.odin:4-5](#zdit-sel-"), sent)
	testing.expect(t, strings.contains(sent, ") differ from [src/main.odin:3](#zdit-sel-"), sent)
	i1 := strings.index(sent, `path="src/main.odin" start="4:2"`)
	i2 := strings.index(sent, `path="src/main.odin" start="3:1"`)
	testing.expect(t, i1 > 0 && i2 > i1, sent)
	q, back := sel_text_parse(sent)
	testing.expect_value(t, q, "Why does " + SEL_CHIP + " differ from " + SEL_CHIP + "?")
	testing.expect(t, len(back) == 2 && back[0].text == "x := \"é\"\n}" && back[1].text == "main :: proc() {\n")
	code_sels_free(&back)
	delete(back)

	// A saved thread: chips in place (version 2) and at the end (version 1).
	chat_open_thread(&app, SEL_ID, "Selections")
	testing.expect(t, chat_wait(&app, proc(app: ^App) -> bool {return !app.chat.loading && app.chat.doc != nil && len(app.chat.items) == 3}))
	text := string(c.doc.text)
	testing.expect(t, strings.contains(text, "Why does ▸main.odin:3 differ from ▸notes.md:1?"), text)
	testing.expect(t, strings.contains(text, "an old one\n▸main.odin:3"), text)
	testing.expect(t, !strings.contains(text, "Old notes"))
	// The chip's name opens the file at its line and column.
	link := -1
	for l, i in c.links {
		if l.path == "src/main.odin" && l.line == 3 && link < 0 {
			link = i
		}
	}
	testing.expect(t, link >= 0)
	if link >= 0 {
		l := c.links[link]
		testing.expect_value(t, text[l.start:l.end], "main.odin:3")
		testing.expect(t, chat_open_link(&app, l))
		testing.expect_value(t, app.doc.path, "src/main.odin")
		testing.expect_value(t, app.view.cursor, line_start(app.doc, 2))
	}
	// Ctrl-E (the cursor on no chip): every chip's saved text, under its message.
	chat_peek_toggle(c)
	app_tick(&app)
	text = string(c.doc.text)
	testing.expect(t, strings.contains(text, "▾notes.md:1?\n▾ src/main.odin:3:1-5\n```odin\nmain\n```\n▾ notes.md:1:3-2:1\n````md\nOld notes ``` x\n````"), text)
	// One closes with its ▸ mark.
	row, on := chat_sel_row_at(c, strings.index(text, "▾notes.md"))
	testing.expect(t, on && row.sel == 1 && row.chip)
	chat_sel_toggle(c, row.item, row.sel)
	app_tick(&app)
	testing.expect(t, !strings.contains(string(c.doc.text), "Old notes"))
	testing.expect(t, strings.contains(string(c.doc.text), "▸notes.md:1?"))
}

@(private = "file")
sel_eq :: proc(a, b: Code_Sel) -> bool {
	return a.path == b.path && a.start_line == b.start_line && a.start_col == b.start_col && a.end_line == b.end_line && a.end_col == b.end_col && a.text == b.text
}

// A version 1 message (the blocks after the question, no chips), as zdit wrote it.
sel_text_v1 :: proc(question: string, sels: []Code_Sel) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, question)
	for sel in sels {
		strings.write_string(&b, "\n\n")
		sel_text_block(&b, sel, "")
	}
	return strings.to_string(b)
}

// The text format of code chips (selection_text.odin) gives back the question with
// each chip in its place and every selection exactly: partial lines, non-ASCII text,
// line breaks or none at the end, CRLF, fences, chip links, and block markers inside
// the excerpt, text ZDX's thread view would strip, odd paths. Version 1 messages read
// as before. Anything that is not a whole valid block stays text.
@(test)
test_selection_text :: proc(t: ^testing.T) {
	sels := []Code_Sel {
		{path = "src/a.odin", start_line = 4, start_col = 2, end_line = 5, end_col = 2, text = "x := \"é\"\n}"},
		{path = "dir with space/q\"uote\\[x].md", start_line = 1, start_col = 1, end_line = 3, end_col = 1, text = "````\n<zdit-selection v=\"2\" ref=\"a-1\" path=\"x\" start=\"1:1\" end=\"1:2\" bytes=\"1\">\n[x](#zdit-sel-a-1)\n</zdit-selection>\n"},
		{path = "Makefile", start_line = 2, start_col = 7, end_line = 2, end_col = 20, text = "a\r\nb <media>/tmp/x</media> & &lt; <followups>"},
		{path = "z.txt", start_line = 9, start_col = 1, end_line = 9, end_col = 2, text = "\n"},
	}
	prose := "Why does " + SEL_CHIP + " fail\nwhen " + SEL_CHIP + SEL_CHIP + " and [a](#b) " + SEL_CHIP + "?"
	text := sel_text_compose(prose, sels)
	question, got := sel_text_parse(text)
	testing.expect_value(t, question, prose)
	testing.expect_value(t, len(got), len(sels))
	for s, i in sels {
		if i < len(got) {
			testing.expectf(t, sel_eq(got[i], s), "selection %d: %v", i, got[i])
		}
	}
	code_sels_free(&got)
	delete(got)
	// For people: links in the question, the path's brackets kept out of the label.
	testing.expect(t, strings.has_prefix(text, "Why does [src/a.odin:4-5](#zdit-sel-"), text)
	testing.expect(t, strings.contains(text, "[dir with space/q\"uote\\(x).md:1-2](#zdit-sel-"), text)
	testing.expect_value(t, sel_text_plain(prose, sels[:]), "Why does src/a.odin:4-5 fail\nwhen dir with space/q\"uote\\(x).md:1-2Makefile:2 and [a](#b) z.txt:9?")
	// The thread view strips <media> and <followups>: the escaped excerpt holds neither.
	testing.expect(t, !strings.contains(text, "<media>") && !strings.contains(text, "<followups>"))
	// Trimmed as the thread view trims, and a message of chips only.
	q2, g2 := sel_text_parse(strings.concatenate({"  \n", sel_text_compose(SEL_CHIP, sels[:1]), "\n  "}, context.temp_allocator))
	testing.expect(t, q2 == SEL_CHIP && len(g2) == 1 && sel_eq(g2[0], sels[0]), q2)
	code_sels_free(&g2)
	delete(g2)
	// Version 1: the chips at the end of the question.
	q1, g1 := sel_text_parse(sel_text_v1("why?\nreally", sels[:2]))
	testing.expect_value(t, q1, "why?\nreally\n" + SEL_CHIP + " " + SEL_CHIP)
	testing.expect(t, len(g1) == 2 && sel_eq(g1[0], sels[0]) && sel_eq(g1[1], sels[1]))
	code_sels_free(&g1)
	delete(g1)
	// A block whose chip is gone from the question goes at the end; a chip whose block
	// is gone stays text.
	one := sel_text_compose("a " + SEL_CHIP + " b " + SEL_CHIP, sels[:2])
	link_end := strings.index(one, ")") + 1
	lost_chip := strings.concatenate({one[:2], one[link_end:]}, context.temp_allocator)
	q3, g3 := sel_text_parse(lost_chip)
	testing.expect(t, len(g3) == 2 && sel_eq(g3[0], sels[1]) && sel_eq(g3[1], sels[0]), q3)
	testing.expect(t, strings.has_prefix(q3, "a  b " + SEL_CHIP + "\n" + SEL_CHIP), q3)
	code_sels_free(&g3)
	delete(g3)
	// Invalid blocks stay text: another version, a wrong byte count, no closing tag, a
	// block that does not start a line, a bad range.
	good := sel_text_v1("", sels[:1])[2:]
	bad := []string {
		strings.concatenate({"q\n\n", `<zdit-selection v="3"`, good[len(`<zdit-selection v="1"`):]}, context.temp_allocator),
		strings.concatenate({"q\n\n", strings.replace_all(good, `bytes="11"`, `bytes="10"`, context.temp_allocator) or_else ""}, context.temp_allocator),
		strings.concatenate({"q\n\n", good[:len(good) - len(SEL_TEXT_CLOSE)]}, context.temp_allocator),
		strings.concatenate({"q ", good}, context.temp_allocator),
		strings.concatenate({"q\n\n", strings.replace_all(good, `end="5:2"`, `end="3:2"`, context.temp_allocator) or_else ""}, context.temp_allocator),
	}
	for b, i in bad {
		q, g := sel_text_parse(b)
		testing.expectf(t, len(g) == 0 && q == strings.trim_space(b), "bad %d folded: %q", i, q)
		code_sels_free(&g)
		delete(g)
	}
}

// The chat pane's width: automatic (a third, 40 to 72, leaving 30 cells of code) and set
// by a drag or Ctrl-B H / L (any width from 30 that leaves CHAT_CODE_SLIVER cells of
// code, no upper limit); overlay when the window cannot hold the pane beside the code.
@(test)
test_chat_pane_width :: proc(t: ^testing.T) {
	Case :: struct {
		window, tree, user: int,
		cols:               int,
		overlay:            bool,
	}
	for c in ([]Case {
		{300, 40, 0, 72, false}, // automatic: at most 72
		{150, 0, 0, 50, false}, // a third
		{80, 0, 0, 40, false}, // at least 40
		{60, 0, 0, 30, false}, // 30 cells of code: the rest
		{40, 0, 0, 36, true}, // no room for 30 and 30: over the code
		{300, 40, 220, 220, false}, // set: more than 160
		{300, 40, 400, 252, false}, // set: up to the code's sliver
		{300, 40, 10, 30, false}, // set: at least 30
		{60, 0, 500, 52, false}, // a narrow window: the sliver still
		{36, 0, 100, 32, true}, // no room for the pane and the sliver
	}) {
		cols, overlay := chat_pane_cols(c.window, c.tree, c.user)
		testing.expectf(t, cols == c.cols && overlay == c.overlay, "window %d tree %d set %d: got %d %v, want %d %v", c.window, c.tree, c.user, cols, overlay, c.cols, c.overlay)
	}
	testing.expect_value(t, chat_drag_cols(300, 40, 1000), 300 - 40 - CHAT_CODE_SLIVER)
	testing.expect_value(t, chat_drag_cols(300, 40, 5), CHAT_PANE_MIN)
	testing.expect_value(t, chat_drag_cols(36, 0, 100), 32) // too narrow: up to 4 cells less than the window
}
