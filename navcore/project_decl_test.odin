package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// gD through the reader's keys (handle_event), on a real project index: a jump to the
// one declaration in another file and Ctrl-O back; a request made before the index is
// complete waits for it (one file is held back, so the index stays unfinished for as
// long as the test checks) and is dropped when the cursor moves; several declarations
// open the list with file and line, the keys move and Enter opens one; exact names only;
// no match, the only declaration, and no name say so.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, files: []string, hold := "") {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-gD-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		rel := files[i]
		if k := strings.last_index_byte(rel, '/'); k >= 0 {
			_ = os.make_directory_all(fmt.tprintf("%s/%s", dir, rel[:k]))
		}
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, rel), files[i + 1])
	}
	_, out, errout, _ := process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.allocator)
	delete(out)
	delete(errout)
	app_init(&e.app, dir)
	e.app.psym.w.hold = hold // before gD starts the index
	set_viewport(&e.app, 20, 100, 30)
	until(e, proc(app: ^App) -> bool {return app.files_done && app.snap != nil})
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
until :: proc(e: ^Env, pred: proc(app: ^App) -> bool, seconds := 20.0, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		if pred(&e.app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	fmt.eprintfln("%v: condition not reached in %.0f s", loc, seconds)
	return false
}

// Opens `path` with the cursor on the `nth` (from 0) occurrence of `word`.
@(private = "file")
at_word :: proc(t: ^testing.T, app: ^App, path, word: string, nth := 0) -> int {
	testing.expect(t, open_path(app, path))
	app.mode = .Normal
	text := string(app.doc.text)
	off := -1
	for k := 0; k <= nth; k += 1 {
		i := strings.index(text[off + 1:], word)
		if !testing.expectf(t, i >= 0, "%s: no %q", path, word) {
			return 0
		}
		off += 1 + i
	}
	app.view.cursor = off
	return off
}

@(private = "file")
gD :: proc(app: ^App) {
	handle_event(app, 'g')
	handle_event(app, 'D')
}

@(test)
test_gD_jump_and_cold_index :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"src/main.rs", "fn main() {\n    helper_one();\n}\n",
		"src/util.rs", "fn other() {}\nfn helper_one() {}\n",
		"src/held.rs", "fn held_thing() {}\n",
	}, hold = "src/held.rs")
	defer teardown(&e)
	app := &e.app
	testing.expect_value(t, chord_action(.Reader, .G, 'D'), Key_Action.Project_Declaration)
	testing.expect_value(t, chord_action(.Reader, .G, 'd'), Key_Action.Declaration) // gd stays

	// The index starts with gD; while a file is still parsed, nothing moves, even when
	// the declaration's own file is already in.
	use := at_word(t, app, "src/main.rs", "helper_one")
	gD(app)
	testing.expect(t, app.pdecl.pending)
	testing.expect(t, strings.has_prefix(app.message, "gD: "), app.message)
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return "src/util.rs" in app.psym.files && psym_pending(app) == 1}))
	for _ in 0 ..< 20 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, app.pdecl.pending && !psym_idle(app))
	testing.expect_value(t, app.doc.path, "src/main.rs")
	testing.expect_value(t, app.view.cursor, use)

	// Complete: the jump to the other file, at the name.
	psym_release_hold(&app.psym.w)
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return !app.pdecl.pending}))
	testing.expect_value(t, app.doc.path, "src/util.rs")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	testing.expect(t, strings.has_prefix(string(app.doc.text[app.view.cursor:]), "helper_one"))
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, strings.contains(app.message, "src/util.rs:2"), app.message)
	// Ctrl-O: back to the use.
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "src/main.rs")
	testing.expect_value(t, app.view.cursor, use)

	// Warm index: at once.
	gD(app)
	testing.expect(t, !app.pdecl.pending)
	testing.expect_value(t, app.doc.path, "src/util.rs")
	handle_event(app, Key.Ctrl_O)

	// A file changed on disk: the request waits for its new parse; a cursor move drops it.
	app.psym.w.hold = "src/util.rs"
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.rs", e.dir), "fn other() {}\n\nfn helper_one() {}\n")
	psym_file_changed(app, "src/util.rs")
	gD(app)
	testing.expect(t, app.pdecl.pending)
	handle_event(app, 'j')
	psym_release_hold(&app.psym.w)
	testing.expect(t, until(&e, psym_idle))
	app_tick(app)
	testing.expect(t, !app.pdecl.pending)
	testing.expect_value(t, app.doc.path, "src/main.rs")
}

@(test)
test_gD_choices_and_misses :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"a.rs", "fn shared() {}\nfn caller() { shared(); }\n",
		"b.rs", "fn other_b() {}\nfn shared() {}\n",
		"c.rs", "struct Shared {}\nfn lone() { nothing_here(); }\n",
	})
	defer teardown(&e)
	app := &e.app
	gD_wait :: proc(e: ^Env) -> bool {
		gD(&e.app)
		return until(e, proc(app: ^App) -> bool {return !app.pdecl.pending})
	}

	// Two declarations named shared (the struct Shared is another name): the list,
	// only them, with file and line; Down and Enter open the second; Ctrl-O comes back.
	use := at_word(t, app, "a.rs", "shared", 1)
	testing.expect(t, gD_wait(&e))
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	testing.expect(t, app.psym.exact)
	testing.expect_value(t, psym_match_count(app), 2)
	rows := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< psym_match_count(app) {
		path, row := psym_row(app, i)
		append(&rows, fmt.tprintf("%s %s:%d", row.label, path, row.line + 1))
	}
	testing.expect_value(t, strings.join(rows[:], ", ", context.temp_allocator), "shared a.rs:1, shared b.rs:2")
	testing.expect_value(t, app.psym.sel, 0)
	testing.expect_value(t, app.message, "gD: 2 declarations named shared")
	handle_event(app, Key.Down)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "b.rs")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "a.rs")
	testing.expect_value(t, app.view.cursor, use)
	// From a declaration: the list starts on the other one. Typing lists by name again
	// (Shared too); Esc closes it with the reader as it was.
	decl := at_word(t, app, "a.rs", "shared")
	testing.expect(t, gD_wait(&e))
	_, first := psym_row(app, app.psym.sel)
	path, _ := psym_row(app, app.psym.sel)
	testing.expect(t, path == "b.rs" && first.label == "shared")
	handle_event(app, Key.Backspace)
	testing.expect(t, !app.psym.exact)
	testing.expect_value(t, psym_match_count(app), 3)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.doc.path == "a.rs" && app.view.cursor == decl)
	// Cmd-Shift-R after a gD list: the fuzzy list.
	gD(app)
	handle_event(app, Key.Project_Symbols)
	testing.expect(t, app.mode == .Project_Symbols && !app.psym.exact)
	handle_event(app, Key.Escape)

	// No declaration with that name: it says so, nothing moves.
	miss := at_word(t, app, "c.rs", "nothing_here")
	testing.expect(t, gD_wait(&e))
	testing.expect_value(t, app.message, "gD: no declaration named nothing_here in the indexed files")
	testing.expect(t, app.mode == .Normal && app.doc.path == "c.rs" && app.view.cursor == miss)
	// The only declaration, under the cursor.
	at_word(t, app, "c.rs", "lone")
	testing.expect(t, gD_wait(&e))
	testing.expect_value(t, app.message, "gD: this is the only declaration named lone")
	// No word under the cursor.
	at_word(t, app, "c.rs", "(")
	gD(app)
	testing.expect_value(t, app.message, "gD: no name under the cursor")
	testing.expect(t, !app.pdecl.pending)
}
