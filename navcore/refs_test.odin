package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

// The @ list while the engine's thread list changes under it (refs.odin): the list was
// asked for when the @ was typed, and its answer replaced the threads the rows showed
// (other order, a new title, a thread gone). The rows keep what they showed, by their
// own copy; the selected row is the one picked, by its id, not by its place; Enter
// puts in that thread's id and title, in the chat message and in the inline prompt.
// While the list is first read the rows say so; a thread list that arrives then fills
// them once.

@(private = "file")
TA :: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
@(private = "file")
TB :: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
@(private = "file")
TC :: "cccccccc-cccc-4ccc-8ccc-cccccccccccc"

// The engine's answer to the thread list, as chat_poll takes it.
@(private = "file")
threads_reply :: proc(app: ^App, body: string) {
	c := &app.chat
	sync.mutex_lock(&c.mutex)
	append(&c.inbox, Chat_Msg{kind = .Threads, gen = c.gen, line = strings.clone(fmt.tprintf(`{{"reply":"catalog","body":{{"threads":[%s]}}}}`, body), runtime.heap_allocator()), err = strings.clone("", runtime.heap_allocator())})
	sync.mutex_unlock(&c.mutex)
	chat_poll(app)
}

@(test)
test_ref_picker_threads_change :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-refs-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), "a\n")
	app: App
	app_init_viewer(&app, dir)
	defer app_destroy(&app)
	c := &app.chat
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir)) // the refresh is answered by hand
	threads_reply(&app, fmt.tprintf(`{{"id":"%s","title":"Alpha talk","modified":"2026-11-30T10:00:00Z"}},{{"id":"%s","title":"Beta talk","modified":"2026-11-30T09:00:00Z"}}`, TA, TB))
	testing.expect_value(t, len(c.threads), 2)

	// The chat message: @, the second row selected.
	c.keys, c.shown = true, true
	chat_input_insert(c, "see @")
	chat_ref_typed(&app, len("see "))
	p := &c.refs
	testing.expect(t, p.open && len(p.rows) >= 2 && p.rows[1].key == TB)
	ref_picker_move(p, 1)
	// The answer to the refresh the @ asked for: another order, a new title, a new thread.
	threads_reply(&app, fmt.tprintf(`{{"id":"%s","title":"","modified":"2026-11-30T11:00:00Z"}},{{"id":"%s","title":"Beta talk, renamed","modified":"2026-11-30T10:30:00Z"}},{{"id":"%s","title":"Alpha talk","modified":"2026-11-30T10:00:00Z"}}`, TC, TB, TA))
	chat_ref_sync(&app)
	testing.expect(t, p.rows[0].key == TA && p.rows[0].title == "Alpha talk", fmt.tprintf("%q %q", p.rows[0].key, p.rows[0].title))
	testing.expect(t, p.rows[1].key == TB && p.rows[1].title == "Beta talk", fmt.tprintf("%q %q", p.rows[1].key, p.rows[1].title))
	row, ok := ref_picker_row(p)
	testing.expect(t, ok && row.key == TB)
	testing.expect(t, chat_ref_pick(&app))
	testing.expect_value(t, string(c.input[:]), fmt.tprintf("see thread `%s` (\"Beta talk\")", TB))

	// The inline prompt: the same.
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", dir), "b\n")
	testing.expect(t, open_path(&app, "a.txt"))
	app.mode = .Normal
	handle_event(&app, Key.Assist)
	handle_event(&app, '@')
	ia := &app.assist
	testing.expect(t, ia.picker.open && len(ia.picker.rows) >= 3 && ia.picker.rows[2].key == TA)
	handle_event(&app, Key.Down)
	handle_event(&app, Key.Down)
	threads_reply(&app, fmt.tprintf(`{{"id":"%s","title":"Beta talk, renamed","modified":"x"}}`, TB)) // TA and TC gone
	app_tick(&app)
	row, ok = ref_picker_row(&ia.picker)
	testing.expect(t, ok && row.key == TA && row.title == "Alpha talk", fmt.tprintf("%q %q", row.key, row.title))
	handle_event(&app, Key.Enter)
	testing.expect(t, len(ia.refs) == 1 && ia.refs[0].key == TA && ia.refs[0].title == "Alpha talk")
}

// Opened before the thread list was read: the rows say so (files only) and the
// selected file stays selected when the threads arrive and fill the list once.
@(test)
test_ref_picker_threads_arrive :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-refs2-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for name in ([]string{"a.txt", "b.txt"}) {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, name), "x\n")
	}
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	for !app.files_done {
		app_tick(&app)
	}
	c := &app.chat
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	c.keys, c.shown = true, true
	chat_input_insert(c, "@")
	chat_ref_typed(&app, 0) // asks for the threads: reading (the answer is given by hand)
	p := &c.refs
	testing.expect(t, ref_picker_reading(&app, p))
	testing.expect(t, len(p.rows) == 2 && p.rows[0].kind == .File)
	ref_picker_move(p, 1)
	picked := strings.clone(p.rows[1].key, context.temp_allocator)
	threads_reply(&app, fmt.tprintf(`{{"id":"%s","title":"Alpha talk"}}`, TA))
	app_tick(&app)
	testing.expect(t, !ref_picker_reading(&app, p) && p.taken)
	testing.expect(t, len(p.rows) == 3 && p.rows[0].key == TA)
	row, ok := ref_picker_row(p)
	testing.expect(t, ok && row.kind == .File && row.key == picked)
}
