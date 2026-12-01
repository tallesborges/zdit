package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// File-first (app_init_lone): the file at once, and nothing of its folder until a
// command needs the project. Ticks do not open it: no file list, folder watcher, Git,
// or README; the file itself is watched. Editing, saving (with its conflict check), /,
// vif, and text objects work. Space f (here) and Cmd-B open the project in place: the
// same document, cursor, unsaved edit, and undo; the command runs.
@(test)
test_lone_file_first :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-lone-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/.git", dir))
	_ = os.make_directory_all(fmt.tprintf("%s/src", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", dir), "# readme\n")
	_ = os.write_entire_file(fmt.tprintf("%s/src/other.rs", dir), "fn other() {}\n")
	path := fmt.tprintf("%s/src/a.rs", dir)
	src := "fn main() {\n    let total = add(1, 2);\n}\n"
	_ = os.write_entire_file(path, src)

	app: App
	app_init_lone(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 20, 80, 10)
	testing.expect(t, open_path(&app, "src/a.rs"))
	ticks :: proc(app: ^App, n: int) {
		for _ in 0 ..< n {
			app_tick(app)
			time.sleep(time.Millisecond)
		}
	}
	ticks(&app, 100)
	// Deferred, not only hidden: nothing of the folder was started.
	testing.expect(t, app.lone && !app.has_files && !app.tree_shown && app.mode == .Normal)
	testing.expect(t, app.files.worker == nil && app.snap == nil && app.rescans == 0)
	testing.expect(t, app.watcher.stream == nil && app.file_watch.worker != nil) // the file only
	testing.expect(t, app.changes.job == nil && app.changes.result == nil)
	testing.expect(t, app.doc != nil && app.doc.path == "src/a.rs")

	// The file changes on disk: it refreshes.
	changed := "fn main() {\n    let total = add(1, 2, 3);\n}\n"
	_ = os.write_entire_file(path, changed)
	start := time.tick_now()
	for string(app.doc.text) != changed && time.duration_seconds(time.tick_since(start)) < 10 {
		ticks(&app, 1)
	}
	testing.expect_value(t, string(app.doc.text), changed)

	// / search, vif, and an edit, then a save; a change on disk meanwhile is a conflict.
	keys :: proc(app: ^App, s: string) {
		for r in s {
			handle_event(app, r)
		}
	}
	keys(&app, "/add")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	keys(&app, "vif")
	start = time.tick_now()
	for app.select.pending && time.duration_seconds(time.tick_since(start)) < 10 {
		ticks(&app, 1)
	}
	lo, hi, ok := visual_range(&app)
	testing.expect(t, ok && strings.has_prefix(string(app.doc.text[lo:hi]), "    let total"))
	handle_event(&app, Key.Escape)
	keys(&app, "x")
	testing.expect(t, doc_dirty(&app, app.doc))
	testing.expect_value(t, edit_save(&app), Save_Result.Saved)
	disk, _ := os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(disk), string(app.doc.text))
	keys(&app, "x")
	_ = os.write_entire_file(path, "fn changed_elsewhere() {}\n")
	testing.expect_value(t, edit_save(&app), Save_Result.Conflict)
	keys(&app, "u")
	edit_discard(&app, app.doc)
	start = time.tick_now()
	for !strings.has_prefix(string(app.doc.text), "fn changed_elsewhere") && time.duration_seconds(time.tick_since(start)) < 10 {
		ticks(&app, 1)
	}
	ticks(&app, 20)
	testing.expect(t, app.lone && app.files.worker == nil) // still no project

	// An unsaved edit, then Space f: the project opens in place, the picker shows.
	keys(&app, "x")
	d, view := app.doc, app.view
	keys(&app, " f")
	testing.expect(t, !app.lone && app.has_files && app.files.worker != nil)
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect(t, app.doc == d && doc_dirty(&app, d))
	start = time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		ticks(&app, 1)
	}
	testing.expect(t, app.snap != nil && "src/other.rs" in app.snap.index_of)
	handle_event(&app, Key.Escape)
	testing.expect(t, app.doc == d && app.view.cursor == view.cursor && !app.tree_shown)
	keys(&app, "u") // the edit made before the project opened
	testing.expect(t, !doc_dirty(&app, d))
	// Cmd-B now shows the tree with the file in it.
	handle_event(&app, Key.Toggle_Tree)
	testing.expect(t, app.tree_shown)
	ticks(&app, 50)
	testing.expect(t, app.watcher.stream != nil) // the folder is watched now
}

// Cmd-B on a file-first window opens its project and shows the tree at once, with the
// file still open; a folder window is as before (its file list from the start).
@(test)
test_lone_tree_key :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-lone-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", dir), "notes\n")
	app: App
	app_init_lone(&app, dir)
	defer app_destroy(&app)
	testing.expect(t, open_path(&app, "notes.txt"))
	handle_event(&app, Key.Toggle_Tree)
	testing.expect(t, !app.lone && app.has_files && app.tree_shown && app.doc != nil && app.doc.path == "notes.txt")
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, app.snap != nil && "notes.txt" in app.snap.index_of)

	folder: App
	app_init(&folder, dir)
	defer app_destroy(&folder)
	testing.expect(t, folder.has_files && folder.files.worker != nil && folder.tree_shown && !folder.lone)
	testing.expect(t, !project_activate(&App{})) // a plain viewer has no project
}
