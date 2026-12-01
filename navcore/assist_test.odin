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

// The inline assistant (assist.odin) through the reader's keys, with a mock zdx (a shell
// script that records its arguments and the prompt file, then prints a turn_finished
// event): Ctrl-Enter on a V selection, the prompt, Enter; the exact arguments (no saved
// thread, no tools, no system prompt, the prompt in a 0600 file in a 0700 folder that is
// removed after); the preview changes nothing; Enter applies one undo step, not saved;
// Esc rejects; insertion at the cursor keeps the answer's whitespace; an empty answer
// deletes, an answer without the tags and a failed run are errors; an edit after the
// request refuses the answer; another file closes the request; Esc stops a running call
// (the program gets SIGTERM). References: @ lists the project's files and threads, Esc
// keeps the @, a pick sends the open buffer with its unsaved edits (said so), a cut one
// is shown before the second Enter sends it, a thread's messages come from the engine.

@(private = "file")
As_Env :: struct {
	dir:  string, // the project
	mock: string, // the mock's folder
	app:  App,
}

@(private = "file")
MOCK :: `#!/bin/sh
d='%s'
: > "$d/argv"
for a in "$@"; do printf '%%s\n' "$a" >> "$d/argv"; done
pf=""; prev=""
for a in "$@"; do [ "$prev" = "--prompt-file" ] && pf="$a"; prev="$a"; done
cp "$pf" "$d/prompt"
stat -f %%Lp "$pf" > "$d/perm"
stat -f %%Lp "$(dirname "$pf")" > "$d/dirperm"
printf '%%s' "$pf" > "$d/pfpath"
if [ -f "$d/hang" ]; then echo $$ > "$d/pid"; exec sleep 30; fi
if [ -f "$d/fail" ]; then echo "boom: no model" >&2; exit 3; fi
cat "$d/answer"
`

@(private = "file")
as_setup :: proc(t: ^testing.T, e: ^As_Env) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-assist-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	e.mock = fmt.aprintf("%s/.mock", dir)
	_ = os.make_directory_all(e.mock)
	files := []string {
		"a.py", "def total(items):\n    s = 0\n    for i in items:\n        s += i\n    return s\n",
		"b.py", "RATE = 0.08\n",
		"big.txt", strings.repeat("0123456789 a long line of text\n", 3000, context.temp_allocator),
	}
	for i := 0; i < len(files); i += 2 {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, files[i]), files[i + 1])
	}
	_ = os.symlink("b.py", fmt.tprintf("%s/link.py", dir))
	script := fmt.tprintf("%s/zdx", e.mock)
	_ = os.write_entire_file(script, fmt.tprintf(MOCK, e.mock))
	_ = os.chmod(script, {.Read_User, .Write_User, .Execute_User})
	app_init(&e.app, dir)
	set_viewport(&e.app, 30, 100, 10)
	e.app.assist.program = strings.clone(script)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&e.app)
		time.sleep(2 * time.Millisecond)
	}
}

@(private = "file")
as_teardown :: proc(e: ^As_Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
	delete(e.mock)
}

@(private = "file")
as_answer :: proc(e: ^As_Env, final: string, status := "completed") {
	line := fmt.tprintf(`{{"type":"turn_finished","status":{{"status":"%s","message":"the model refused"}},"final_text":%s,"messages":[],"prior_message_count":0}}`, status, jq(final))
	_ = os.write_entire_file(fmt.tprintf("%s/answer", e.mock), line)
}

@(private = "file")
as_read :: proc(e: ^As_Env, name: string) -> string {
	data, _ := os.read_entire_file(fmt.tprintf("%s/%s", e.mock, name), context.temp_allocator)
	return string(data)
}

@(private = "file")
as_keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// Ticks until the request leaves Running (or 10 s).
@(private = "file")
as_wait :: proc(app: ^App) -> bool {
	start := time.tick_now()
	for app.assist.phase == .Running && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	return app.assist.phase != .Running
}

@(private = "file")
as_text :: proc(app: ^App) -> string {
	return string(app.doc.text)
}

@(private = "file")
A_PY :: "def total(items):\n    s = 0\n    for i in items:\n        s += i\n    return s\n"

@(test)
test_assist_flow :: proc(t: ^testing.T) {
	e: As_Env
	as_setup(t, &e)
	defer as_teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.py"))
	app.mode = .Normal

	// V on lines 2-4, Ctrl-Enter, the request, Enter.
	app.view.cursor = line_start(app.doc, 1)
	as_keys(app, "Vjj")
	handle_event(app, Key.Assist)
	testing.expect_value(t, app.assist.phase, Assist_Phase.Prompt)
	testing.expect(t, app.visual.kind == .None && app.assist.lo == line_start(app.doc, 1))
	testing.expect_value(t, string(app.doc.text[app.assist.lo:app.assist.hi]), "    s = 0\n    for i in items:\n        s += i") // the last line break stays
	as_answer(&e, "<zdit-replacement>\n    s = sum(items)\n</zdit-replacement>")
	as_keys(app, "use sum")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.assist.phase, Assist_Phase.Running)
	testing.expect(t, as_wait(app))
	testing.expect_value(t, app.assist.phase, Assist_Phase.Preview)

	// The arguments: no saved thread, no tools, no system prompt, the prompt in a file.
	argv := strings.split_lines(strings.trim_suffix(as_read(&e, "argv"), "\n"), context.temp_allocator)
	want := []string{"--no-thread", "exec", "--no-tools", "--no-system-prompt", "--filter", "turn_finished", "--prompt-file"}
	testing.expect_value(t, len(argv), len(want) + 1)
	for a, i in want {
		if i < len(argv) {
			testing.expect_value(t, argv[i], a)
		}
	}
	testing.expect_value(t, strings.trim_space(as_read(&e, "perm")), "600")
	testing.expect_value(t, strings.trim_space(as_read(&e, "dirperm")), "700")
	testing.expect(t, !os.exists(as_read(&e, "pfpath")), "the prompt file stays")
	prompt := as_read(&e, "prompt")
	testing.expect(t, strings.contains(prompt, "You are the inline assistant of a code editor"))
	testing.expect(t, strings.contains(prompt, "File: a.py (as saved)"))
	testing.expect(t, strings.contains(prompt, "\n    s = 0\n    for i in items:\n        s += i\n</target-"))
	testing.expect(t, strings.contains(prompt, "Request:\nuse sum\n"))

	// The preview changes nothing; Enter applies one edit, not saved; u undoes it.
	testing.expect_value(t, as_text(app), A_PY)
	removed, added := assist_preview_lines(app)
	testing.expect(t, len(removed) == 3 && len(added) == 1 && added[0] == "    s = sum(items)")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.assist.phase, Assist_Phase.None)
	testing.expect_value(t, as_text(app), "def total(items):\n    s = sum(items)\n    return s\n")
	testing.expect(t, doc_dirty(app, app.doc))
	disk, _ := os.read_entire_file(fmt.tprintf("%s/a.py", e.dir), context.temp_allocator)
	testing.expect_value(t, string(disk), A_PY)
	as_keys(app, "u")
	testing.expect_value(t, as_text(app), A_PY)
	testing.expect_value(t, app.view.cursor, line_start(app.doc, 1))

	// At the cursor: the answer's whitespace as it is; Esc rejects.
	app.view.cursor = line_start(app.doc, 4)
	handle_event(app, Key.Assist)
	testing.expect(t, app.assist.insert && app.assist.lo == app.assist.hi)
	as_answer(&e, "<zdit-replacement>\n    # sum them\n\n</zdit-replacement>")
	as_keys(app, "comment")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && app.assist.phase == .Preview)
	testing.expect_value(t, app.assist.result, "    # sum them\n")
	handle_event(app, Key.Escape)
	testing.expect(t, app.assist.phase == .None && as_text(app) == A_PY)
	handle_event(app, Key.Assist)
	as_keys(app, "comment")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app))
	as_keys(app, "y")
	testing.expect_value(t, as_text(app), "def total(items):\n    s = 0\n    for i in items:\n        s += i\n    # sum them\n    return s\n")
	as_keys(app, "u")

	// An empty answer deletes; no tags and a failed turn are errors, not edits.
	app.view.cursor = line_start(app.doc, 0)
	as_keys(app, "ve")
	handle_event(app, Key.Assist)
	as_answer(&e, "<zdit-replacement>\n</zdit-replacement>")
	as_keys(app, "drop it")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && app.assist.phase == .Preview && app.assist.result == "")
	handle_event(app, Key.Assist) // back to the request
	testing.expect_value(t, app.assist.phase, Assist_Phase.Prompt)
	as_answer(&e, "Sure! Here is the code: def")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && app.assist.phase == .Failed)
	testing.expect(t, strings.contains(app.assist.message, "no <zdit-replacement> block"), app.assist.message)
	handle_event(app, Key.Enter)
	as_answer(&e, "", "failed")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && app.assist.phase == .Failed)
	testing.expect(t, strings.contains(app.assist.message, "the model refused"), app.assist.message)
	handle_event(app, Key.Enter)
	_ = os.write_entire_file(fmt.tprintf("%s/fail", e.mock), "")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && strings.contains(app.assist.message, "exit 3") && strings.contains(app.assist.message, "boom: no model"), app.assist.message)
	_ = os.remove(fmt.tprintf("%s/fail", e.mock))
	handle_event(app, Key.Escape)
	testing.expect(t, app.assist.phase == .None && as_text(app) == A_PY)

	// An edit after the request: the answer is refused, the edit stays.
	app.view.cursor = line_start(app.doc, 0)
	handle_event(app, Key.Assist)
	as_answer(&e, "<zdit-replacement>\n# header\n</zdit-replacement>")
	as_keys(app, "a header")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && app.assist.phase == .Preview)
	as_keys(app, "x") // a key of the code: deletes a character
	edited := strings.clone(as_text(app), context.temp_allocator)
	testing.expect(t, edited != A_PY)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.assist.phase, Assist_Phase.Failed)
	testing.expect(t, strings.contains(app.assist.message, "changed since the request"))
	testing.expect_value(t, as_text(app), edited)
	handle_event(app, Key.Escape)
	as_keys(app, "u")

	// Another file shown while it runs: closed, nothing applied anywhere.
	_ = os.write_entire_file(fmt.tprintf("%s/hang", e.mock), "")
	handle_event(app, Key.Assist)
	as_keys(app, "slow")
	handle_event(app, Key.Enter)
	pid := 0
	start := time.tick_now()
	for pid == 0 && time.duration_seconds(time.tick_since(start)) < 10 {
		pid = atoi(strings.trim_space(as_read(&e, "pid")))
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, pid > 0)
	testing.expect(t, open_path(app, "b.py"))
	app_tick(app)
	testing.expect_value(t, app.assist.phase, Assist_Phase.None)
	testing.expect(t, strings.contains(app.message, "another file"), app.message)
	testing.expect(t, as_gone(pid), "the program still runs")
	// Esc stops a running call.
	_ = os.remove(fmt.tprintf("%s/pid", e.mock))
	handle_event(app, Key.Assist)
	as_keys(app, "slow")
	handle_event(app, Key.Enter)
	pid = 0
	start = time.tick_now()
	for pid == 0 && time.duration_seconds(time.tick_since(start)) < 10 {
		pid = atoi(strings.trim_space(as_read(&e, "pid")))
		time.sleep(5 * time.Millisecond)
	}
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.assist.phase, Assist_Phase.Prompt)
	testing.expect(t, pid > 0 && as_gone(pid), "Esc did not stop it")
	handle_event(app, Key.Escape)
	testing.expect_value(t, as_text(app), "RATE = 0.08\n")
	_ = os.remove(fmt.tprintf("%s/hang", e.mock))

	// A link is not edited: refused.
	testing.expect(t, open_path(app, "link.py"))
	handle_event(app, Key.Assist)
	testing.expect(t, app.assist.phase == .None && strings.contains(app.message, "a link"), app.message)
}

@(private = "file")
atoi :: proc(s: string) -> int {
	n := 0
	for c in s {
		if c < '0' || c > '9' {
			return 0
		}
		n = n * 10 + int(c - '0')
	}
	return n
}

// Whether process `pid` has ended (within 5 s).
@(private = "file")
as_gone :: proc(pid: int) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 {
		if posix.kill(posix.pid_t(pid), .NONE) != .OK {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

// ---------------------------------------------------------------- references

@(private = "file")
As_Fake :: struct {
	path:     string,
	fd:       posix.FD,
	acceptor: ^thread.Thread,
	served:   int, // atomic
	mutex:    sync.Mutex,
	ops:      [dynamic]string, // guarded by mutex (heap)
}

@(private = "file")
THREAD_ID :: "99999999-9999-4999-8999-999999999999"
@(private = "file")
NEW_ID :: "77777777-7777-4777-8777-777777777777"
@(private = "file")
WRONG_ID :: "66666666-6666-4666-8666-666666666666"

@(private = "file")
as_fake_start :: proc(dir: string) -> ^As_Fake {
	f := new(As_Fake)
	f.path = fmt.aprintf("%s/e.sock", dir)
	f.fd = posix.socket(.UNIX, .STREAM)
	addr: posix.sockaddr_un
	addr.sun_family = .UNIX
	copy(addr.sun_path[:], f.path)
	posix.bind(f.fd, (^posix.sockaddr)(&addr), size_of(addr))
	posix.listen(f.fd, 8)
	f.ops = make([dynamic]string, runtime.heap_allocator())
	f.acceptor = thread.create_and_start_with_poly_data(f, proc(f: ^As_Fake) {
		context.allocator = runtime.heap_allocator()
		for {
			c := posix.accept(f.fd, nil, nil)
			if c < 0 {
				return
			}
			r := Line_Reader{fd = c}
			if line, ok := line_read(&r, context.temp_allocator); ok {
				v, _ := json_line(line, context.temp_allocator)
				op := jstr(v, "op")
				sync.mutex_lock(&f.mutex)
				append(&f.ops, strings.clone(op, runtime.heap_allocator()))
				sync.mutex_unlock(&f.mutex)
				switch op {
				case "catalog":
					if jstr(v, "kind") == "picker" {
						// As the engine: topic and staging need a thread id.
						scope := jstr(v, "scope")
						tid := jstr(v, "thread_id")
						sync.mutex_lock(&f.mutex)
						append(&f.ops, fmt.aprintf("picker %s thread=%q", scope, tid, allocator = runtime.heap_allocator()))
						sync.mutex_unlock(&f.mutex)
						if (scope == "topic" || scope == "staging") && len(tid) == 0 {
							engine_write_line(c, `{"reply":"error","message":"this picker needs `+"`thread_id`"+`","code":"invalid"}`)
							break
						}
						engine_write_line(c, `{"reply":"catalog","body":{"label":"mode:smart → p:big@high","default_label":"mode:smart → p:big@high","model":"p:big@high","thinking":"high","modes":[{"name":"fast","ref":"mode:fast"},{"name":"smart","ref":"mode:smart"}],"models":[{"id":"p:big","specs":{"high":"p:big@high","low":"p:big@low"}},{"id":"p:tiny","specs":{"default":"p:tiny"}}]}}`)
					} else {
						engine_write_line(c, fmt.tprintf(`{{"reply":"catalog","body":{{"threads":[{{"id":"%s","title":"Cart rounding talk"}}]}}}}`, THREAD_ID))
					}
				case "thread_view":
					id := jstr(v, "thread_id")
					sync.mutex_lock(&f.mutex)
					append(&f.ops, fmt.aprintf("thread_view %s", id, allocator = runtime.heap_allocator()))
					sync.mutex_unlock(&f.mutex)
					if id == WRONG_ID {
						engine_write_line(c, `{"reply":"view","body":{"id":"someone-else","title":"x","activity":[]}}`)
						break
					}
					if id == NEW_ID {
						engine_write_line(c, fmt.tprintf(`{{"reply":"view","body":{{"id":"%s","title":"A new talk","activity":[{{"type":"message","role":"user","text":"only in %s"}}]}}}}`, id, id))
						break
					}
					b := strings.builder_make(context.temp_allocator)
					fmt.sbprintf(&b, `{{"reply":"view","body":{{"id":"%s","title":"Cart rounding talk","run":null,"activity":[`, id)
					for i in 0 ..< 400 {
						fmt.sbprintf(&b, `{{"type":"message","role":"%s","text":"message %d %s"}},`, "user" if i % 2 == 0 else "assistant", i, strings.repeat("words ", 20, context.temp_allocator))
					}
					strings.write_string(&b, `{"type":"reasoning","text":"private thoughts"}]}}`)
					engine_write_line(c, strings.to_string(b))
				}
				sync.atomic_add(&f.served, 1)
			}
			line_reader_destroy(&r)
			posix.close(c)
			free_all(context.temp_allocator)
		}
	})
	return f
}

@(private = "file")
as_fake_stop :: proc(f: ^As_Fake) {
	posix.shutdown(f.fd, .RDWR)
	posix.close(f.fd)
	thread.join(f.acceptor)
	thread.destroy(f.acceptor)
	for o in f.ops {
		delete(o, runtime.heap_allocator())
	}
	delete(f.ops)
	os.remove(f.path)
	delete(f.path)
	free(f)
}

@(test)
test_assist_references :: proc(t: ^testing.T) {
	e: As_Env
	as_setup(t, &e)
	defer as_teardown(&e)
	app := &e.app
	fake := as_fake_start(e.mock)
	defer as_fake_stop(fake)
	app.chat.socket = strings.clone(fake.path)

	// b.py with an unsaved edit: its buffer is what goes, and says so.
	testing.expect(t, open_path(app, "b.py"))
	app.mode = .Normal
	as_keys(app, "A")
	as_keys(app, "  # per cent")
	handle_event(app, Key.Escape)
	testing.expect(t, doc_dirty(app, app.doc))
	testing.expect(t, open_path(app, "a.py"))
	app.mode = .Normal

	handle_event(app, Key.Assist)
	as_keys(app, "match ")
	// @ at a word's start: the list, with the project's threads and files.
	as_keys(app, "@")
	ia := &app.assist
	testing.expect(t, ia.picker.open)
	start := time.tick_now()
	for len(app.chat.threads) == 0 && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	as_keys(app, "b.p")
	testing.expect(t, len(ia.picker.rows) > 0 && ia.picker.rows[0].kind == .File && ia.picker.rows[0].key == "b.py")
	handle_event(app, Key.Enter)
	testing.expect(t, !ia.picker.open && string(ia.prompt[:]) == "match ")
	testing.expect_value(t, len(ia.refs), 1)
	if len(ia.refs) == 1 {
		testing.expect(t, ia.refs[0].state == "unsaved edits" && strings.contains(ia.refs[0].text, "# per cent"))
		testing.expect(t, strings.contains(assist_ref_label(ia.refs[0]), "unsaved edits"))
	}
	// Esc keeps a typed @ as text; an @ inside a word opens nothing.
	as_keys(app, "@x")
	handle_event(app, Key.Escape)
	testing.expect(t, !ia.picker.open && string(ia.prompt[:]) == "match @x" && ia.phase == .Prompt)
	as_keys(app, "a@b")
	testing.expect(t, !ia.picker.open)
	for _ in 0 ..< 5 {
		handle_event(app, Key.Backspace)
	}
	testing.expect_value(t, string(ia.prompt[:]), "match ")
	// A thread: its messages from the engine, the newest kept; a big file is cut.
	as_keys(app, "@cart")
	testing.expect(t, len(ia.picker.rows) > 0 && ia.picker.rows[0].kind == .Thread)
	handle_event(app, Key.Tab)
	as_keys(app, "@big")
	handle_event(app, Key.Enter)
	testing.expect_value(t, len(ia.refs), 3)
	start = time.tick_now()
	for len(ia.refs) == 3 && ia.refs[1].pending && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	if len(ia.refs) == 3 {
		th := ia.refs[1]
		testing.expect(t, !th.pending && th.cut && strings.contains(th.text, "message 399") && !strings.contains(th.text, "message 0 ") && !strings.contains(th.text, "private thoughts"), assist_ref_label(th))
		testing.expect(t, strings.has_prefix(th.text, "User: ") || strings.has_prefix(th.text, "Assistant: "))
		big := ia.refs[2]
		testing.expect(t, big.cut && len(big.text) <= ASSIST_FILE_MAX && strings.has_suffix(big.text, "\n"))
		testing.expect(t, strings.contains(assist_ref_label(big), "cut to"))
	}
	// The first Enter shows the cuts; the second sends them, said so in the prompt.
	as_answer(&e, "<zdit-replacement>\nx\n</zdit-replacement>")
	handle_event(app, Key.Enter)
	testing.expect(t, ia.phase == .Prompt && strings.contains(ia.message, "cut"), ia.message)
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && ia.phase == .Preview)
	prompt := as_read(&e, "prompt")
	testing.expect(t, strings.contains(prompt, "Reference: file b.py (unsaved edits)"))
	testing.expect(t, strings.contains(prompt, "RATE = 0.08  # per cent"))
	testing.expect(t, strings.contains(prompt, fmt.tprintf("Reference: thread %s \"Cart rounding talk\"", THREAD_ID)))
	testing.expect(t, strings.contains(prompt, "Reference: file big.txt (on disk), cut:"))
	handle_event(app, Key.Escape)
	// Backspace at the prompt's start drops the last reference.
	handle_event(app, Key.Assist)
	as_keys(app, "@b.p")
	handle_event(app, Key.Enter)
	testing.expect_value(t, len(ia.refs), 1)
	handle_event(app, Key.Left)
	handle_event(app, Key.Backspace)
	testing.expect_value(t, len(ia.refs), 0)
}

// While the prompt is open and nothing happens, a tick reports no change: the window
// does not draw frames in a loop (each tick that reports a change draws one, and keys
// then wait behind those frames). A key still draws, and so does a close by a file
// change. Typing in the prompt costs about what typing in the chat message does.
@(test)
test_assist_idle_ticks :: proc(t: ^testing.T) {
	e: As_Env
	as_setup(t, &e)
	defer as_teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.py"))
	app.mode = .Normal
	for _ in 0 ..< 5 {
		app_tick(app) // what opening the file started
	}
	idle := 0
	for _ in 0 ..< 100 {
		if app_tick(app) {
			idle += 1
		}
	}
	handle_event(app, Key.Assist)
	testing.expect_value(t, app.assist.phase, Assist_Phase.Prompt)
	busy := 0
	for _ in 0 ..< 100 {
		if app_tick(app) {
			busy += 1
		}
	}
	testing.expectf(t, busy <= idle, "idle ticks that report a change: %d with the prompt open, %d without", busy, idle)

	// The cost of a key in the prompt and in the chat message (no drawing).
	N :: 2000
	start := time.tick_now()
	for i in 0 ..< N {
		handle_event(app, 'a' if i % 2 == 0 else 'b')
	}
	prompt_ns := time.duration_nanoseconds(time.tick_since(start)) / N
	c := &app.chat
	c.keys = true
	start = time.tick_now()
	for i in 0 ..< N {
		chat_input_insert(c, "a" if i % 2 == 0 else "b")
	}
	draft_ns := time.duration_nanoseconds(time.tick_since(start)) / N
	c.keys = false
	fmt.printfln("assist idle: %d of 100 ticks report a change (prompt open), %d (closed); a key: %d ns in the prompt, %d ns in the chat message", busy, idle, prompt_ns, draft_ns)
	testing.expect(t, prompt_ns < 1_000_000, "a key in the prompt takes over 1 ms")

	// Another file shown: that tick reports the change.
	testing.expect(t, open_path(app, "b.py"))
	testing.expect(t, app_tick(app) && app.assist.phase == .None)
}

// Ctrl-L in the prompt: the model list from the engine (read in the background; typing
// waits for nothing), filtered by typing; Enter picks; the pick goes to zdx exec as
// --model for the next calls; the prompt and its references stay; Esc closes the list
// and keeps the prompt; Default sends no --model. The chat's thread model is not touched
// (no update_thread). Without the engine the list says so and Default still works.
@(test)
test_assist_model :: proc(t: ^testing.T) {
	e: As_Env
	as_setup(t, &e)
	defer as_teardown(&e)
	app := &e.app
	fake := as_fake_start(e.mock)
	defer as_fake_stop(fake)
	app.chat.socket = strings.clone(fake.path)
	testing.expect(t, open_path(app, "a.py"))
	app.mode = .Normal
	ia := &app.assist

	handle_event(app, Key.Assist)
	as_keys(app, "@b.p")
	handle_event(app, Key.Enter)
	as_keys(app, "tidy")
	testing.expect_value(t, len(ia.refs), 1)
	handle_event(app, Key.Ctrl_L)
	testing.expect(t, ia.mpick && ia.mreading)
	start := time.tick_now()
	for ia.mreading && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	rows := assist_model_rows(ia)
	testing.expect_value(t, len(rows), 5) // Default, two modes, two models
	testing.expect(t, rows[0].kind == .Default && rows[0].current)
	// Esc: the list closes, the prompt stays as it was.
	handle_event(app, Key.Escape)
	testing.expect(t, !ia.mpick && ia.phase == .Prompt && string(ia.prompt[:]) == "tidy" && len(ia.refs) == 1)
	// Typing filters; Enter picks the mode.
	handle_event(app, Key.Ctrl_L)
	as_keys(app, "fast")
	rows = assist_model_rows(ia)
	testing.expect(t, len(rows) == 1 && rows[0].value == "mode:fast")
	handle_event(app, Key.Enter)
	testing.expect(t, !ia.mpick && ia.model == "mode:fast" && string(ia.prompt[:]) == "tidy" && len(ia.refs) == 1)
	testing.expect(t, strings.contains(ia.message, "inline assistant only"), ia.message)
	as_answer(&e, "<zdit-replacement>\nx\n</zdit-replacement>")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app) && ia.phase == .Preview)
	argv := as_read(&e, "argv")
	testing.expect(t, strings.contains(argv, "--no-thread\nexec\n--no-tools\n--no-system-prompt\n--model\nmode:fast\n--filter\nturn_finished\n--prompt-file\n"), argv)
	handle_event(app, Key.Escape)
	// A model with one spec: that spec; with levels: the model (its own default level).
	handle_event(app, Key.Assist)
	handle_event(app, Key.Ctrl_L)
	testing.expect(t, assist_model_rows(ia)[1].current) // mode fast is current
	as_keys(app, "tiny")
	handle_event(app, Key.Enter)
	testing.expect_value(t, ia.model, "p:tiny")
	handle_event(app, Key.Ctrl_L)
	as_keys(app, "big")
	handle_event(app, Key.Enter)
	testing.expect_value(t, ia.model, "p:big")
	// Default: no --model.
	handle_event(app, Key.Ctrl_L)
	as_keys(app, "def")
	handle_event(app, Key.Enter)
	testing.expect_value(t, ia.model, "")
	as_keys(app, "go")
	handle_event(app, Key.Enter)
	testing.expect(t, as_wait(app))
	testing.expect(t, !strings.contains(as_read(&e, "argv"), "--model"))
	handle_event(app, Key.Escape)
	// The chat's thread was not changed, nor asked to; the list was asked for the
	// project's models (scope general), with no thread.
	sync.mutex_lock(&fake.mutex)
	pickers := 0
	for o in fake.ops {
		testing.expectf(t, o != "update_thread" && o != "set_chat_model", "the engine was asked %s", o)
		if strings.has_prefix(o, "picker ") {
			testing.expect_value(t, o, `picker general thread=""`)
			pickers += 1
		}
	}
	sync.mutex_unlock(&fake.mutex)
	testing.expect_value(t, pickers, 1) // read once, kept
	testing.expect(t, len(app.chat.models.pending) == 0 && len(app.chat.models.override) == 0)

	// Without the engine: the list says so, Default still picks, the prompt still types.
	ia.models.loaded = false
	delete(app.chat.socket)
	app.chat.socket = strings.clone(fmt.tprintf("%s/none.sock", e.mock))
	handle_event(app, Key.Assist)
	handle_event(app, Key.Ctrl_L)
	start = time.tick_now()
	for ia.mreading && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, len(ia.models.error) > 0 && strings.contains(ia.models.error, "not running"), ia.models.error)
	rows = assist_model_rows(ia)
	testing.expect(t, len(rows) == 1 && rows[0].kind == .Default)
	handle_event(app, Key.Escape)
	as_keys(app, "ok")
	testing.expect_value(t, string(ia.prompt[:]), "ok")
}

// An @thread reference reads exactly the picked thread: a thread created after the list
// was read shows on the next @ and its messages are its own; the list answered again
// in between (another order, the picked thread renamed) does not change what is read;
// an answer for another thread, or an id that is not one, is an error on the reference,
// nothing is sent, and the prompt stays.
@(test)
test_assist_thread_ref_identity :: proc(t: ^testing.T) {
	e: As_Env
	as_setup(t, &e)
	defer as_teardown(&e)
	app := &e.app
	fake := as_fake_start(e.mock)
	defer as_fake_stop(fake)
	c := &app.chat
	c.socket = strings.clone(fake.path)
	testing.expect(t, open_path(app, "a.py"))
	app.mode = .Normal
	ia := &app.assist
	reply :: proc(app: ^App, body: string) {
		c := &app.chat
		sync.mutex_lock(&c.mutex)
		append(&c.inbox, Chat_Msg{kind = .Threads, gen = c.gen, line = strings.clone(fmt.tprintf(`{{"reply":"catalog","body":{{"threads":[%s]}}}}`, body), runtime.heap_allocator()), err = strings.clone("", runtime.heap_allocator())})
		sync.mutex_unlock(&c.mutex)
		chat_poll(app)
	}
	wait_refs :: proc(app: ^App) {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			app_tick(app)
			pending := false
			for r in app.assist.refs {
				pending |= r.pending
			}
			if !pending && !app.chat.threads_loading {
				return
			}
			time.sleep(2 * time.Millisecond)
		}
	}
	// The project's list as read before the new thread existed.
	reply(app, fmt.tprintf(`{{"id":"%s","title":"Cart rounding talk"}}`, THREAD_ID))
	handle_event(app, Key.Assist)
	as_keys(app, "x ")
	as_keys(app, "@")
	wait_refs(app) // the refresh the @ asked for (the fake's own list) comes and goes
	testing.expect(t, ia.picker.open && ia.picker.rows[0].key == THREAD_ID)
	handle_event(app, Key.Escape)
	// The new thread now exists: the next @ lists it (once the list is read again).
	reply(app, fmt.tprintf(`{{"id":"%s","title":"A new talk"}},{{"id":"%s","title":"Cart rounding talk"}}`, NEW_ID, THREAD_ID))
	as_keys(app, " @")
	testing.expect(t, ia.picker.open && ia.picker.rows[0].key == NEW_ID && ia.picker.rows[0].title == "A new talk")
	// In between, the engine's list is answered again (other order, renamed): the
	// selection stays on the new thread.
	reply(app, fmt.tprintf(`{{"id":"%s","title":"Cart rounding talk"}},{{"id":"%s","title":"A renamed talk"}}`, THREAD_ID, NEW_ID))
	handle_event(app, Key.Enter)
	testing.expect_value(t, len(ia.refs), 1)
	wait_refs(app)
	if len(ia.refs) == 1 {
		r := ia.refs[0]
		testing.expect(t, r.key == NEW_ID && r.title == "A new talk" && len(r.error) == 0, assist_ref_label(r))
		testing.expect(t, strings.contains(r.text, fmt.tprintf("only in %s", NEW_ID)) && !strings.contains(r.text, "message 0"), r.text)
	}
	sync.mutex_lock(&fake.mutex)
	views := 0
	for o in fake.ops {
		if strings.has_prefix(o, "thread_view ") {
			views += 1
			testing.expect_value(t, o, fmt.tprintf("thread_view %s", NEW_ID))
		}
	}
	sync.mutex_unlock(&fake.mutex)
	testing.expect_value(t, views, 1)

	// An answer for another thread: an error on the reference; Enter sends nothing.
	reply(app, fmt.tprintf(`{{"id":"%s","title":"Wrong one"}}`, WRONG_ID))
	as_keys(app, " @")
	testing.expect(t, ia.picker.open && ia.picker.rows[0].key == WRONG_ID)
	handle_event(app, Key.Enter)
	wait_refs(app)
	testing.expect(t, len(ia.refs) == 2 && strings.contains(ia.refs[1].error, "another thread"), assist_ref_label(ia.refs[1]))
	prompt := strings.clone(string(ia.prompt[:]), context.temp_allocator)
	handle_event(app, Key.Enter)
	testing.expect(t, ia.phase == .Prompt && strings.contains(ia.message, "could not be read"), ia.message)
	testing.expect_value(t, string(ia.prompt[:]), prompt)
	testing.expect(t, !os.exists(fmt.tprintf("%s/argv", e.mock)), "zdx ran")
	// An id that is not one is not even asked for.
	testing.expect(t, !thread_id_ok("") && !thread_id_ok("..") && !thread_id_ok("a/b") && !thread_id_ok("a\x00b") && thread_id_ok(NEW_ID))
}
