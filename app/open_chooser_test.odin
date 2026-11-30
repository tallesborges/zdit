package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Cmd-O through the window's key handler with a stand-in chooser: cancel changes
// nothing; a file of this project opens here; a new folder is added with its README; a
// folder open here is shown as it was left; a file of another project of this window
// shows that project (its unsaved edit stays) and opens the file; a file of a recent
// project adds that project (the file, not its README); a file elsewhere adds its
// folder. From the terminal Cmd-O goes to the navigator.

@(thread_local, private = "file")
oc_answer: string
@(thread_local, private = "file")
oc_asked: int

@(test)
test_open_chooser :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	cwd, _ := os.get_working_directory(context.temp_allocator)
	base := fmt.tprintf("%s/build", cwd)
	_ = os.make_directory_all(base)
	dir, err := os.make_directory_temp(base, "zdit-app-open-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	here := fmt.tprintf("%s/here", dir)
	docs := fmt.tprintf("%s/docs", dir)
	recent := fmt.tprintf("%s/recent", dir)
	loose := fmt.tprintf("%s/loose", dir)
	for p in ([]string{here, fmt.tprintf("%s/sub", docs), fmt.tprintf("%s/pkg", recent), loose}) {
		_ = os.make_directory_all(p)
	}
	write :: proc(path, text: string) {_ = os.write_entire_file(path, text)}
	write(fmt.tprintf("%s/a.txt", here), "alpha\n")
	write(fmt.tprintf("%s/b.txt", here), "beta\n")
	write(fmt.tprintf("%s/README.md", docs), "# Docs\n")
	write(fmt.tprintf("%s/sub/guide.md", docs), "guide\n")
	write(fmt.tprintf("%s/README.md", recent), "# Recent\n")
	write(fmt.tprintf("%s/pkg/main.go", recent), "package main\n")
	write(fmt.tprintf("%s/note.txt", loose), "note\n")
	list := fmt.tprintf("%s/recent-projects", dir)
	testing.expect(t, nav.recent_add(list, recent))

	st := state_new()
	defer {
		for s in st.sessions {
			terminal_destroy(&s.term)
			root := s.app.root
			nav.app_destroy(&s.app)
			delete(root)
		}
		state_free(st)
	}
	st.choose_open = proc(start: string) -> (string, bool) {
		oc_asked += 1
		return strings.clone(oc_answer, context.temp_allocator), len(oc_answer) > 0
	}
	oc_answer, oc_asked = "", 0
	nav.app_init(&st.app, strings.clone(here))
	start := time.tick_now()
	for !st.app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(&st.app)
		time.sleep(time.Millisecond)
	}
	nav.projects_init(&st.app, list)
	testing.expect(t, nav.open_path(&st.app, "a.txt"))
	st.app.mode = .Normal
	here_sess := st.sess
	cmd_o :: proc(st: ^State, path: string) {
		oc_answer = path
		handle_key(st, key_event("o", "o", 31, {.Command}))
	}
	paths :: proc(app: ^nav.App) -> string {
		names := make([dynamic]string, context.temp_allocator)
		for d in app.tabs {
			append(&names, d.path)
		}
		return strings.join(names[:], " ", context.temp_allocator)
	}

	// Cancel: nothing changes.
	view := st.app.view
	cmd_o(st, "")
	testing.expect_value(t, oc_asked, 1)
	testing.expect(t, len(st.sessions) == 1 && st.app.doc.path == "a.txt" && st.app.view == view && paths(&st.app) == "a.txt")

	// A file of this project: opened here, with the keyboard in the code.
	cmd_o(st, fmt.tprintf("%s/b.txt", here))
	testing.expect(t, len(st.sessions) == 1 && st.app.doc.path == "b.txt" && st.app.mode == .Normal)
	testing.expect_value(t, paths(&st.app), "a.txt b.txt")
	// An unsaved edit in it, to see it stay.
	handle_key(st, key_event("i", "i", 34, {}))
	handle_key(st, key_event("Z", "z", 6, {.Shift}))
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect(t, nav.path_dirty(&st.app, "b.txt"))

	// A new folder: added with its README.
	cmd_o(st, fmt.tprintf("%s/", docs)) // a trailing slash too
	testing.expect_value(t, len(st.sessions), 2)
	testing.expect(t, st.app.root == docs && st.app.doc != nil && st.app.doc.path == "README.md")
	docs_sess := st.sess

	// A file of the first project (open here, not shown): it is shown, its edit stays.
	cmd_o(st, fmt.tprintf("%s/a.txt", here))
	testing.expect(t, st.sess == here_sess && st.app.doc.path == "a.txt" && nav.path_dirty(&st.app, "b.txt"))
	testing.expect_value(t, paths(&st.app), "a.txt b.txt")

	// The docs folder again: shown as it was left, no second session.
	cmd_o(st, docs)
	testing.expect(t, st.sess == docs_sess && len(st.sessions) == 2 && st.app.doc.path == "README.md")
	// A file below it: opened in it.
	cmd_o(st, fmt.tprintf("%s/sub/guide.md", docs))
	testing.expect(t, st.sess == docs_sess && st.app.doc.path == "sub/guide.md")

	// A file of a recent project: that project is added and shows the file, not its README.
	cmd_o(st, fmt.tprintf("%s/pkg/main.go", recent))
	testing.expect_value(t, len(st.sessions), 3)
	testing.expect(t, st.app.root == recent && st.app.doc != nil && st.app.doc.path == "pkg/main.go")
	testing.expect_value(t, paths(&st.app), "pkg/main.go")

	// A file elsewhere: its folder is added.
	cmd_o(st, fmt.tprintf("%s/note.txt", loose))
	testing.expect_value(t, len(st.sessions), 4)
	testing.expect(t, st.app.root == loose && st.app.doc.path == "note.txt")

	// Gone: said so, nothing added.
	cmd_o(st, fmt.tprintf("%s/missing.txt", loose))
	testing.expect(t, len(st.sessions) == 4 && strings.contains(st.app.message, "gone"), st.app.message)

	// The first project kept its edit through all of it.
	testing.expect(t, nav.path_dirty(&here_sess.app, "b.txt"))
	// From the terminal, Cmd-O goes to the navigator.
	testing.expect_value(t, terminal_route(.Open_Chooser), Terminal_Route.Navigator)
}
