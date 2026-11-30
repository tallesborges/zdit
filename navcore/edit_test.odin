package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Editing through the reader's keys (handle_event) on files in a temporary folder:
// Insert mode and its keys (which never run Normal mode commands), Esc, x, dd, p,
// Cmd-V, undo and redo, an explicit save that keeps the permissions and the line
// breaks, a change on disk while edits are unsaved (kept; saving asks), a save that
// fails (the edits stay), dropping the edits, and the files that stay read-only.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-edit-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, files[i]), files[i + 1])
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 20, 80, 10)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&e.app)
		time.sleep(2 * time.Millisecond)
	}
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
disk :: proc(e: ^Env, name: string) -> string {
	data, _ := os.read_entire_file(fmt.tprintf("%s/%s", e.dir, name), context.temp_allocator)
	return string(data)
}

@(private = "file")
text :: proc(app: ^App) -> string {
	return string(app.doc.text)
}

@(private = "file", thread_local)
clip: string

@(test)
test_edit_insert_undo_save :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"a.txt", "alpha = 1\n    beta = 2\ngamma = 3\n", "b.txt", "other\n"})
	defer teardown(&e)
	app := &e.app
	path := fmt.tprintf("%s/a.txt", e.dir)
	_ = os.chmod(path, {.Read_User, .Write_User, .Execute_User, .Read_Group, .Read_Other})
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal

	// i: typing goes in; keys of Normal mode (dd, u, G, :, Space, g) are text there.
	keys(app, "fl") // f then l: the l of alpha
	testing.expect_value(t, app.view.cursor, 1)
	keys(app, "$i")
	testing.expect(t, app.edit.insert)
	keys(app, "0 dd u G: g")
	testing.expect_value(t, text(app), "alpha = 0 dd u G: g1\n    beta = 2\ngamma = 3\n")
	testing.expect(t, doc_dirty(app, app.doc))
	testing.expect_value(t, key_context(app), Key_Context.Insert)
	handle_event(app, Key.Ctrl_O) // not a jump in Insert mode
	testing.expect(t, app.edit.insert && app.doc.path == "a.txt")
	// Backspace, Delete, and the arrows; Esc: Normal mode, one step left.
	for _ in 0 ..< len(" dd u G: g") {
		handle_event(app, Key.Backspace)
	}
	handle_event(app, Key.Delete) // the 1
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\ngamma = 3\n")
	handle_event(app, Key.Escape)
	testing.expect(t, !app.edit.insert)
	testing.expect_value(t, app.view.cursor, len("alpha = "))
	// The file is not written before Cmd-S.
	testing.expect_value(t, disk(&e, "a.txt"), "alpha = 1\n    beta = 2\ngamma = 3\n")

	// o: a new line below with the indentation; Enter keeps it too.
	keys(app, "j")
	keys(app, "o")
	keys(app, "delta = 4")
	handle_event(app, Key.Enter)
	keys(app, "eps")
	handle_event(app, Key.Escape)
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\n    delta = 4\n    eps\ngamma = 3\n")
	// u: the whole Insert stretch at once; Ctrl-R again.
	keys(app, "u")
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\ngamma = 3\n")
	handle_event(app, Key.Ctrl_R)
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\n    delta = 4\n    eps\ngamma = 3\n")
	// dd (a comment line), 2x, x on a selection.
	keys(app, "dd")
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\n    delta = 4\ngamma = 3\n")
	keys(app, "gg2x")
	testing.expect_value(t, text(app), "pha = 0\n    beta = 2\n    delta = 4\ngamma = 3\n")
	keys(app, "vex")
	testing.expect_value(t, text(app), " = 0\n    beta = 2\n    delta = 4\ngamma = 3\n")
	// Undo all of it: no unsaved edits again.
	keys(app, "uuuuu") // vex, 2x, dd, o, i
	testing.expect_value(t, text(app), "alpha = 1\n    beta = 2\ngamma = 3\n")
	testing.expect(t, !doc_dirty(app, app.doc))
	keys(app, "u")
	testing.expect_value(t, app.message, "nothing to undo")
	handle_event(app, Key.Ctrl_R)
	handle_event(app, Key.Ctrl_R)
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\n    delta = 4\n    eps\ngamma = 3\n")

	// The edits stay with the file while another one is shown. Insert mode does not
	// follow to the other file (a tab click shows it without a key).
	keys(app, "i")
	testing.expect(t, open_path(app, "b.txt"))
	keys(app, "zz")
	testing.expect(t, !app.edit.insert)
	testing.expect_value(t, text(app), "other\n")
	testing.expect(t, !doc_dirty(app, app.doc))
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect(t, doc_dirty(app, app.doc))
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\n    delta = 4\n    eps\ngamma = 3\n")

	// Cmd-S: written in one step, with the file's permissions.
	testing.expect_value(t, edit_save(app), Save_Result.Saved)
	testing.expect_value(t, disk(&e, "a.txt"), "alpha = 0\n    beta = 2\n    delta = 4\n    eps\ngamma = 3\n")
	testing.expect(t, !doc_dirty(app, app.doc))
	info, _ := os.stat(path, context.temp_allocator)
	testing.expect_value(t, info.mode, os.Permissions{.Read_User, .Write_User, .Execute_User, .Read_Group, .Read_Other})
	testing.expect_value(t, edit_save(app), Save_Result.Nothing)
	ents, _ := os.read_all_directory_by_path(e.dir, context.temp_allocator)
	testing.expect_value(t, len(ents), 2) // no temporary file left
	// The watcher sees the save: the file is the same, nothing changes.
	for i := 0; i < 50; i += 1 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, text(app), "alpha = 0\n    beta = 2\n    delta = 4\n    eps\ngamma = 3\n")
}

@(test)
test_edit_paste_crlf_and_conflict :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"w.txt", "one\r\ntwo\r\n"})
	defer teardown(&e)
	app := &e.app
	clip = "PASTE"
	app.paste = proc(_: runtime.Allocator) -> (string, bool) {return clip, true}
	testing.expect(t, open_path(app, "w.txt"))
	app.mode = .Normal

	// CRLF: Enter and a pasted line keep the file's line breaks; other bytes stay.
	keys(app, "A")
	handle_event(app, Key.Enter)
	keys(app, "new")
	edit_paste(app) // Cmd-V in Insert mode
	handle_event(app, Key.Escape)
	testing.expect_value(t, text(app), "one\r\nnewPASTE\r\ntwo\r\n")
	clip = "lineA\nlineB\n"
	keys(app, "p") // whole lines: below
	testing.expect_value(t, text(app), "one\r\nnewPASTE\r\nlineA\r\nlineB\r\ntwo\r\n")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 2)
	clip = "X"
	keys(app, "gg0P")
	testing.expect_value(t, text(app), "Xone\r\nnewPASTE\r\nlineA\r\nlineB\r\ntwo\r\n")

	// Another program writes the file: the edits stay, marked; Cmd-S does not overwrite.
	_ = os.write_entire_file(fmt.tprintf("%s/w.txt", e.dir), "theirs\r\n")
	reload_doc(app, app.doc)
	for i := 0; i < 50; i += 1 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, text(app), "Xone\r\nnewPASTE\r\nlineA\r\nlineB\r\ntwo\r\n")
	testing.expect(t, doc_dirty(app, app.doc) && doc_conflict(app, app.doc))
	testing.expect_value(t, edit_save(app), Save_Result.Conflict)
	testing.expect_value(t, disk(&e, "w.txt"), "theirs\r\n")
	// Forced (the app asked): written.
	testing.expect_value(t, edit_save(app, force = true), Save_Result.Saved)
	testing.expect_value(t, disk(&e, "w.txt"), "Xone\r\nnewPASTE\r\nlineA\r\nlineB\r\ntwo\r\n")
	testing.expect(t, !doc_conflict(app, app.doc))

	// A save that fails keeps the edits.
	keys(app, "x")
	ro := os.Permissions{.Read_User, .Execute_User}
	_ = os.chmod(e.dir, ro)
	testing.expect_value(t, edit_save(app), Save_Result.Failed)
	_ = os.chmod(e.dir, {.Read_User, .Write_User, .Execute_User})
	testing.expect(t, doc_dirty(app, app.doc))
	testing.expect(t, strings.has_prefix(app.message, "cannot save w.txt"), app.message)
	testing.expect_value(t, text(app), "one\r\nnewPASTE\r\nlineA\r\nlineB\r\ntwo\r\n")

	// Dropping the edits: the saved text again, nothing unsaved.
	edit_discard(app, app.doc)
	testing.expect(t, !doc_dirty(app, app.doc))
	testing.expect_value(t, text(app), "Xone\r\nnewPASTE\r\nlineA\r\nlineB\r\ntwo\r\n")
}

@(test)
test_edit_read_only :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"bin.dat", "a\x00b\n", "latin.txt", "caf\xe9\n", "real.txt", "real\n"})
	defer teardown(&e)
	app := &e.app
	_ = os.symlink(fmt.tprintf("%s/real.txt", e.dir), fmt.tprintf("%s/link.txt", e.dir))
	refused :: proc(t: ^testing.T, app: ^App, want: string, loc := #caller_location) {
		before := string(app.doc.text)
		keys(app, "i")
		testing.expect(t, !app.edit.insert, loc = loc)
		testing.expect_value(t, app.message, want, loc = loc)
		keys(app, "x")
		keys(app, "dd")
		testing.expect_value(t, string(app.doc.text), before, loc = loc)
		testing.expect(t, !doc_dirty(app, app.doc), loc = loc)
	}
	for c in ([][2]string{{"bin.dat", "a binary file is read-only"}, {"latin.txt", "not UTF-8 text: read-only"}, {"link.txt", "a link: zdit edits only regular files"}}) {
		testing.expect(t, open_path(app, c[0]))
		app.mode = .Normal
		refused(t, app, c[1])
	}
	// A commit's diff (History) is not a file.
	d := doc_from_bytes(strings.clone("x.rs @abc1234"), transmute([]u8)strings.clone("diff --git a/x b/x\n"))
	d.git_view = true
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	refused(t, app, "a commit's diff is read-only")
	testing.expect(t, open_path(app, "real.txt"))
	app.mode = .Normal
	keys(app, "x")
	testing.expect(t, doc_dirty(app, app.doc)) // a regular file: editable
	testing.expect_value(t, disk(&e, "real.txt"), "real\n")
}

// d with a v or V selection, through the reader's keys: it deletes the selection at once
// (V: whole lines, the last line too), u brings it back. Without a selection dd and 3dd
// are unchanged, and d o still opens the inline diff's request (it is not a delete).
@(test)
test_edit_visual_d :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"v.txt", "keep this\n// remove me\nvalue = 1\nlast line"})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "v.txt"))
	app.mode = .Normal
	start := "keep this\n// remove me\nvalue = 1\nlast line"

	// Characterwise: "this" on line 1 (w to it, v, e to its end).
	keys(app, "wve")
	keys(app, "d")
	testing.expect_value(t, text(app), "keep \n// remove me\nvalue = 1\nlast line")
	testing.expect(t, app.visual.kind == .None && !app.edit.insert)
	testing.expect_value(t, app.view.cursor, len("keep")) // the line ended: on its last character, as in Vim
	keys(app, "u")
	testing.expect_value(t, text(app), start)

	// Linewise: the comment line.
	keys(app, "jVd")
	testing.expect_value(t, text(app), "keep this\nvalue = 1\nlast line")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	keys(app, "u")
	testing.expect_value(t, text(app), start)
	// Two lines down to the last one (no line break at the end): no empty line left.
	keys(app, "GkVjd")
	testing.expect_value(t, text(app), "keep this\n// remove me")
	keys(app, "u")
	testing.expect_value(t, text(app), start)

	// Without a selection: dd and 3dd as before; one undo each.
	keys(app, "ggjdd")
	testing.expect_value(t, text(app), "keep this\nvalue = 1\nlast line")
	keys(app, "u")
	keys(app, "gg3dd")
	testing.expect_value(t, text(app), "last line")
	keys(app, "u")
	testing.expect_value(t, text(app), start)
	// d o is still the inline diff's key: no text is deleted.
	keys(app, "do")
	testing.expect_value(t, text(app), start)
	testing.expect(t, !doc_dirty(app, app.doc))
	// Read-only files: d with a selection deletes nothing.
	d := doc_from_bytes(strings.clone("x.rs @abc1234"), transmute([]u8)strings.clone("diff line\n"))
	d.git_view = true
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	keys(app, "Vd")
	testing.expect_value(t, string(app.doc.text), "diff line\n")
	testing.expect_value(t, app.message, "a commit's diff is read-only")
}
