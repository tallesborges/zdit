package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Editing through the window's key handler (handle_key), headless: i and typed text,
// Cmd-V, Esc, Cmd-S (asks before overwriting a change made on disk), and the question
// before unsaved edits are dropped by Cmd-W and Cmd-Q (Cancel keeps them; the answer
// drops them, and the file on disk stays as it was). A frame in Insert mode is saved as
// edit-insert.png under ZDIT_PREVIEW_DIR when set.

@(thread_local, private = "file")
asked: [dynamic]string

@(thread_local, private = "file")
answer: bool

@(test)
test_edit_keys_and_questions :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zedit-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	file :: proc(dir, name: string) -> string {return fmt.tprintf("%s/%s", dir, name)}
	read :: proc(path: string) -> string {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		return string(data)
	}
	_ = os.write_entire_file(file(dir, "cart.py"), "TAX = 0.08  # old rate\nprint(TAX)\n")
	_ = os.write_entire_file(file(dir, "notes.md"), "notes\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	asked = make([dynamic]string, context.temp_allocator)
	st.ask = proc(title, info, yes: string) -> bool {
		append(&asked, strings.clone(yes, context.temp_allocator))
		return answer
	}
	app.paste = proc(_: runtime.Allocator) -> (string, bool) {return "0.1", true}
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "cart.py"))
	app.mode = .Normal
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	cmd :: proc(st: ^State, ch: string, code: u16) {handle_key(st, key_event(ch, ch, code, {.Command}))}
	esc :: proc(st: ^State) {handle_key(st, key_event("\x1b", "\x1b", 53, {}))}

	// A value: f0 to it, 4x deletes "0.08", i, Cmd-V puts "0.1", 5 is typed, Esc.
	type(st, "f0")
	type(st, "4x")
	type(st, "i")
	testing.expect(t, app.edit.insert)
	cmd(st, "v", 9) // Cmd-V
	type(st, "5") // typed: not a count
	esc(st)
	testing.expect_value(t, string(app.doc.text), "TAX = 0.15  # old rate\nprint(TAX)\n")
	testing.expect(t, nav.doc_dirty(app, app.doc))
	testing.expect_value(t, read(file(dir, "cart.py")), "TAX = 0.08  # old rate\nprint(TAX)\n")

	// Cmd-W asks; Cancel keeps the tab and the edits.
	answer = false
	cmd(st, "w", 13)
	testing.expect_value(t, len(asked), 1)
	testing.expect_value(t, asked[0], "Close Without Saving")
	testing.expect(t, app.doc != nil && app.doc.path == "cart.py" && nav.doc_dirty(app, app.doc))
	// Cmd-Q asks too; Cancel: zdit stays.
	cmd(st, "q", 12)
	testing.expect_value(t, len(asked), 2)
	testing.expect_value(t, asked[1], "Quit Without Saving")
	testing.expect(t, !st.quit)

	// Cmd-S writes it; then Cmd-W closes without a question.
	cmd(st, "s", 1)
	testing.expect_value(t, read(file(dir, "cart.py")), "TAX = 0.15  # old rate\nprint(TAX)\n")
	testing.expect(t, !nav.doc_dirty(app, app.doc))

	// A change on disk while edits are unsaved: Cmd-S asks before overwriting it.
	type(st, "A")
	type(st, "!")
	esc(st)
	_ = os.write_entire_file(file(dir, "cart.py"), "TAX = 0.2\n")
	nav.reload_doc(app, app.doc)
	testing.expect(t, nav.doc_conflict(app, app.doc))
	answer = false
	cmd(st, "s", 1)
	testing.expect_value(t, asked[len(asked) - 1], "Overwrite")
	testing.expect_value(t, read(file(dir, "cart.py")), "TAX = 0.2\n")
	testing.expect(t, nav.doc_dirty(app, app.doc))

	// The frame: Insert mode, the file marked as modified and changed on disk.
	type(st, "i")
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		device := MTL.CreateSystemDefaultDevice()
		if device != nil && renderer_init(&st.r, device) {
			glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
			defer delete(st.r.insts)
			for i := 0; i < 500 && nav.doc_spans(app.doc) == nil; i += 1 {
				nav.app_tick(app)
				time.sleep(5 * time.Millisecond)
			}
			offscreen_png(t, st, 1600, 700, fmt.tprintf("%s/edit-insert.png", d))
		}
	}
	esc(st)

	answer = true
	cmd(st, "s", 1)
	testing.expect_value(t, read(file(dir, "cart.py")), "TAX = 0.15  # old rate!\nprint(TAX)\n")

	// Cmd-W with unsaved edits, answered: the tab closes, the edits go, the file stays.
	type(st, "dd")
	testing.expect(t, nav.doc_dirty(app, app.doc))
	n := len(asked)
	cmd(st, "w", 13)
	testing.expect_value(t, len(asked), n + 1)
	testing.expect(t, app.doc == nil || app.doc.path != "cart.py")
	testing.expect_value(t, read(file(dir, "cart.py")), "TAX = 0.15  # old rate!\nprint(TAX)\n")
	testing.expect_value(t, len(nav.edit_dirty_paths(app)), 0)
	// Cmd-Q without unsaved edits: no question.
	n = len(asked)
	cmd(st, "q", 12)
	testing.expect_value(t, len(asked), n)
	testing.expect(t, st.quit)
}

// Ctrl-S as typed: in the code it saves as Cmd-S does (Normal mode, Insert mode, and with
// a selection; a change on disk asks first). In other views it saves nothing, and it is
// no shortcut, so the terminal's shell gets it.
@(test)
test_ctrl_s_saves :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zctrls-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	path := fmt.tprintf("%s/a.txt", dir)
	read :: proc(path: string) -> string {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		return string(data)
	}
	_ = os.write_entire_file(path, "one\ntwo\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	asked = make([dynamic]string, context.temp_allocator)
	st.ask = proc(title, info, yes: string) -> bool {
		append(&asked, strings.clone(yes, context.temp_allocator))
		return answer
	}
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	key :: proc(st: ^State, ch: string) {handle_key(st, key_event(ch, ch, 0, {}))}
	S :: 1 // the S key
	ctrl_s :: proc(st: ^State) {handle_key(st, key_event("\x13", "s", S, {.Control}))}

	// Not a shortcut: the terminal passes it to its shell.
	buf: [48]u8
	testing.expect_value(t, global_spec(false, true, false, false, S, "s", buf[:]), "")
	testing.expect_value(t, nav.global_action("Ctrl-S"), nav.Key_Action.None)

	// Normal mode.
	key(st, "x")
	ctrl_s(st)
	testing.expect_value(t, read(path), "ne\ntwo\n")
	testing.expect(t, !nav.doc_dirty(app, app.doc))
	// Insert mode: saved, back in Normal mode, as Cmd-S.
	key(st, "A")
	key(st, "!")
	ctrl_s(st)
	testing.expect_value(t, read(path), "ne!\ntwo\n")
	testing.expect(t, !app.edit.insert)
	// With a selection: saved; the selection stays.
	key(st, "x")
	key(st, "v")
	ctrl_s(st)
	testing.expect_value(t, read(path), "ne\ntwo\n")
	testing.expect(t, app.visual.kind == .Char)
	key(st, "\x1b")
	// A change on disk: it asks, as Cmd-S.
	key(st, "x")
	_ = os.write_entire_file(path, "theirs\n")
	nav.reload_doc(app, app.doc)
	answer = false
	n := len(asked)
	ctrl_s(st)
	testing.expect_value(t, len(asked), n + 1)
	testing.expect_value(t, asked[n], "Overwrite")
	testing.expect_value(t, read(path), "theirs\n")
	// Another view (the tree has the keyboard): nothing is saved.
	app.tree_shown = true
	app.mode = .Tree
	ctrl_s(st)
	testing.expect_value(t, len(asked), n + 1)
	testing.expect_value(t, read(path), "theirs\n")
	testing.expect(t, nav.doc_dirty(app, app.doc))
}

// S surrounds a selection through the window's key handler, with the key events a US
// keyboard sends: v, e, Shift-S, then Shift-9 for ( (a space inside) or Shift-' for ";
// Cmd-S writes it, and only then.
@(test)
test_edit_surround_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zsur-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	path := fmt.tprintf("%s/cart.py", dir)
	_ = os.write_entire_file(path, "total = price * qty\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "cart.py"))
	app.mode = .Normal
	read :: proc(path: string) -> string {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		return string(data)
	}
	// "price * qty": from price, v, then e e e.
	handle_key(st, key_event("w", "w", 13, {}))
	handle_key(st, key_event("w", "w", 13, {}))
	handle_key(st, key_event("v", "v", 9, {}))
	for _ in 0 ..< 3 {
		handle_key(st, key_event("e", "e", 14, {}))
	}
	handle_key(st, key_event("S", "s", 1, {.Shift}))
	handle_key(st, key_event("(", "9", 25, {.Shift}))
	testing.expect_value(t, string(app.doc.text), "total = ( price * qty )\n")
	testing.expect_value(t, read(path), "total = price * qty\n")
	handle_key(st, key_event("u", "u", 32, {}))
	testing.expect_value(t, string(app.doc.text), "total = price * qty\n")
	handle_key(st, key_event("v", "v", 9, {}))
	handle_key(st, key_event("e", "e", 14, {}))
	handle_key(st, key_event("S", "s", 1, {.Shift}))
	handle_key(st, key_event("\"", "'", 39, {.Shift}))
	testing.expect_value(t, string(app.doc.text), "total = \"price\" * qty\n")
	handle_key(st, key_event("s", "s", 1, {.Command}))
	testing.expect_value(t, read(path), "total = \"price\" * qty\n")
}
