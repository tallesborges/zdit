package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-keys-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		rel := files[i]
		if k := strings.last_index_byte(rel, '/'); k >= 0 {
			_ = os.make_directory_all(fmt.tprintf("%s/%s", dir, rel[:k]))
		}
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, rel), files[i + 1])
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 10, 80, 10)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&e.app)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
press :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
cursor_line :: proc(app: ^App) -> int {
	return line_of(app.doc, app.view.cursor)
}

@(private = "file")
numbered :: proc(n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= n {
		fmt.sbprintf(&b, "line %d\n", i)
	}
	return strings.to_string(b)
}

// Ctrl-O and Ctrl-I walk the same list both ways and restore the exact views.
@(test)
test_jump_back_and_forward :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", numbered(100), "b.txt", numbered(50)})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	press(app, "jjj")
	v0 := app.view // a.txt line 4
	press(app, "G") // jump 1: a.txt last line
	v1 := app.view
	press(app, "gg") // jump 2: a.txt top
	press(app, "jj")
	v2 := app.view // a.txt line 3, moved after the jump
	testing.expect(t, open_path(app, "b.txt")) // jump 3: into b.txt
	app.mode = .Normal
	press(app, "jjjjj")
	vb := app.view

	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, app.view, v2)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, v1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, v0)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.message, "at the oldest jump")
	testing.expect_value(t, app.view, v0)

	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.view, v1)
	handle_event(app, Key.Tab) // Tab = Ctrl-I in the reader
	testing.expect_value(t, app.view, v2)
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, app.view, vb) // the newest place, as it was left
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.message, "at the newest jump")
	testing.expect_value(t, app.view, vb)

	// Moving after Ctrl-O, then Ctrl-I and Ctrl-O again returns to the moved place.
	handle_event(app, Key.Ctrl_O) // a.txt line 3
	press(app, "jj") // line 5 (not a jump)
	moved := app.view
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.doc.path, "b.txt")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, moved)
}

// A new jump after Ctrl-O starts a new branch: the places ahead are dropped.
@(test)
test_jump_branching :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", numbered(100), "b.txt", numbered(50), "c.txt", numbered(20)})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect(t, open_path(app, "b.txt"))
	testing.expect(t, open_path(app, "c.txt"))
	app.mode = .Normal
	handle_event(app, Key.Ctrl_O) // b
	handle_event(app, Key.Ctrl_O) // a
	testing.expect_value(t, app.doc.path, "a.txt")
	press(app, "G") // new jump from a: drops b and c ahead
	testing.expect_value(t, len(app.jumps), 1)
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.message, "at the newest jump")
	testing.expect_value(t, cursor_line(app), 99)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, cursor_line(app), 0)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.message, "at the oldest jump")
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, cursor_line(app), 99)

	// From the tree and from the Git changes view, Ctrl-I also jumps and focuses the code.
	handle_event(app, Key.Ctrl_O)
	app.mode = .Tree
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, cursor_line(app), 99)
	// Tab does nothing outside the reader.
	app.mode = .Tree
	handle_event(app, Key.Ctrl_O)
	app.mode = .Tree
	handle_event(app, Key.Tab)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect_value(t, cursor_line(app), 0)
}

// The history keeps working when a file in it changes on disk.
@(test)
test_jump_forward_stale :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", "one\ntwo\nthree\n", "b.txt", "bee\n"})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect(t, open_path(app, "b.txt"))
	app.mode = .Normal
	handle_event(app, Key.Ctrl_O) // a.txt
	press(app, "jj") // on "three"
	handle_event(app, Key.Ctrl_I) // b.txt
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", e.dir), "zero\none\ntwo\nthree\n")
	start := time.tick_now()
	for !app.docs["a.txt"].stale && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect(t, !app.doc.stale)
	testing.expect_value(t, string(app.doc.text[app.view.cursor:][:5]), "three")
}

@(test)
test_star_hash :: proc(t: ^testing.T) {
	e: Env
	text := "foo foobar foo_x\nçafé = café + 1\n  bar(foo) // foo\nCAFÉ café.x\n--- ===\n"
	setup(t, &e, {"w.txt", text})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "w.txt"))
	app.mode = .Normal
	at := proc(app: ^App) -> int {return app.view.cursor}

	// * on "foo": skips "foobar" and "foo_x", goes to "bar(foo)".
	press(app, "*")
	testing.expect(t, app.search_word)
	testing.expect_value(t, app.last_search, "foo")
	testing.expect_value(t, at(app), strings.index(text, "(foo)") + 1)
	testing.expect_value(t, app.message, "/foo (whole word)")
	press(app, "n")
	testing.expect_value(t, at(app), strings.index(text, "// foo") + 3)
	press(app, "n") // wraps to the first one
	testing.expect_value(t, at(app), 0)
	testing.expect_value(t, app.message, "search wrapped")
	press(app, "N")
	testing.expect_value(t, at(app), strings.index(text, "// foo") + 3)

	// # with the cursor on the 2-byte "é" of "café": the word is "café", and "çafé"
	// is a different word; the only earlier match does not exist, so it wraps.
	app.view.cursor = strings.index(text, "café +") + len("caf")
	press(app, "#")
	testing.expect_value(t, app.last_search, "café")
	testing.expect_value(t, at(app), strings.index(text, "café.x"))
	testing.expect_value(t, app.message, "search wrapped to bottom")
	// * from there wraps to the "café" on line 2, not "çafé" or "CAFÉ" (case-sensitive).
	press(app, "*")
	testing.expect_value(t, at(app), strings.index(text, "café +"))

	// On a non-word character: the first word after it on the line.
	app.view.cursor = strings.index(text, " = café")
	press(app, "*")
	testing.expect_value(t, app.last_search, "café")
	testing.expect_value(t, at(app), strings.index(text, "café.x"))
	// No word on the rest of the line.
	app.view.cursor = strings.index(text, "===")
	press(app, "*")
	testing.expect_value(t, app.message, "no word under the cursor")

	// * is a jump: Ctrl-O returns to where it started.
	app.view.cursor = 0
	press(app, "*")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, at(app), 0)

	// A / search turns whole-word matching off again.
	press(app, "/foo")
	handle_event(app, Key.Enter)
	testing.expect(t, !app.search_word)
	testing.expect_value(t, at(app), strings.index(text, "foobar"))
}

@(test)
test_word_helpers :: proc(t: ^testing.T) {
	s := transmute([]u8)string("日本語 日本 x_1 1x")
	testing.expect(t, !is_word_match(s, 0, len("日本"))) // inside "日本語"
	testing.expect(t, is_word_match(s, len("日本語 "), len("日本")))
	d := doc_from_bytes(strings.clone("x"), transmute([]u8)strings.clone(string(s)))
	defer doc_destroy(d)
	st, en, ok := word_at(d, 3) // on 本 of 日本語
	testing.expect(t, ok)
	testing.expect_value(t, string(d.text[st:en]), "日本語")
	st, en, ok = word_at(d, strings.index(string(s), "x_1"))
	testing.expect_value(t, string(d.text[st:en]), "x_1")
	pos, wrapped, found := find_word(d.text, "1x", 0, true)
	testing.expect(t, found && !wrapped && pos == strings.index(string(s), "1x"))
	_, _, found = find_word(d.text, "日", 0, true)
	testing.expect(t, !found) // only inside longer words
}

// Zed panel keys: Key.Files toggles the picker, Cmd-Shift-E reveals and returns, Cmd-W
// (close_panel) closes the focused panel and reports when none is open.
@(test)
test_zed_panel_keys :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"src/deep/main.rs", "fn main() {}\n", "README.md", "# hi\n"})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/deep/main.rs"))
	app.mode = .Normal

	handle_event(app, Key.Files)
	testing.expect_value(t, app.mode, Mode.Picker)
	press(app, "read")
	handle_event(app, Key.Files) // again: closes, back to the code
	testing.expect_value(t, app.mode, Mode.Normal)
	handle_event(app, Key.Files)
	testing.expect_value(t, string(app.picker.query[:]), "") // a fresh query
	testing.expect(t, close_panel(app))
	testing.expect_value(t, app.mode, Mode.Normal)

	app.tree_shown = false
	handle_event(app, Key.Reveal)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect(t, app.tree_shown)
	testing.expect_value(t, tree_selected(&app.tree).path, "src/deep/main.rs")
	handle_event(app, Key.Reveal) // from the tree: back to the code
	testing.expect_value(t, app.mode, Mode.Normal)

	// Cmd-W closes each panel the way Esc does, keeping where focus came from.
	app.mode = .Tree
	handle_event(app, Key.Grep)
	testing.expect_value(t, app.mode, Mode.Grep)
	testing.expect(t, close_panel(app))
	testing.expect_value(t, app.mode, Mode.Tree)
	app.mode = .Normal
	press(app, "/fn")
	testing.expect_value(t, app.mode, Mode.Search)
	testing.expect(t, close_panel(app))
	testing.expect_value(t, app.mode, Mode.Normal)
	handle_event(app, Key.Ctrl_P)
	testing.expect(t, close_panel(app))
	testing.expect_value(t, app.mode, Mode.Normal)
	// No panel: the caller closes the window.
	testing.expect(t, !close_panel(app))
	app.mode = .Tree
	testing.expect(t, !close_panel(app))

	// g / opens project search from the code and from the tree.
	app.mode = .Normal
	press(app, "g/")
	testing.expect_value(t, app.mode, Mode.Grep)
	testing.expect(t, close_panel(app))
	app.mode = .Tree
	press(app, "g/")
	testing.expect_value(t, app.mode, Mode.Grep)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
	// A lone / in the code is still the in-file search.
	app.mode = .Normal
	press(app, "/")
	testing.expect_value(t, app.mode, Mode.Search)
	handle_event(app, Key.Escape)
}

// With a v / V selection: * and # extend it (they are motions); Ctrl-I and Tab end it.
@(test)
test_shortcuts_with_visual :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"v.txt", "alpha beta\ngamma alpha\n", "o.txt", "x\n"})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "o.txt"))
	testing.expect(t, open_path(app, "v.txt"))
	app.mode = .Normal
	press(app, "v*")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	lo, hi, ok := visual_range(app)
	testing.expect(t, ok && lo == 0 && string(app.doc.text[lo:hi]) == "alpha beta\ngamma a")
	handle_event(app, Key.Tab)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
}
