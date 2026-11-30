package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Space b o through the window's key handler (the main loop's tabs_after after it):
// with an unsaved file among the other tabs it asks once; Cancel keeps every tab and
// edit; the answer drops those edits (the file on disk stays) and closes the other
// tabs. The shown file keeps its tab, place, and focus; another project of the window
// keeps its tabs. Without unsaved edits it asks nothing. The Cmd-P palette runs it too,
// and Space b waits for its key (the which-key prefix).

@(thread_local, private = "file")
co_asked: [dynamic]string
@(thread_local, private = "file")
co_answer: bool

@(test)
test_close_other_tabs :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	cwd, _ := os.get_working_directory(context.temp_allocator)
	base := fmt.tprintf("%s/build", cwd)
	_ = os.make_directory_all(base)
	dir, err := os.make_directory_temp(base, "zdit-app-close-others-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	here := fmt.tprintf("%s/here", dir)
	other := fmt.tprintf("%s/other", dir)
	_ = os.make_directory_all(here)
	_ = os.make_directory_all(other)
	for name in ([]string{"a.txt", "b.txt", "c.txt", "d.txt"}) {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", here, name), "one\ntwo\nthree\n")
	}
	_ = os.write_entire_file(fmt.tprintf("%s/x.txt", other), "x\n")

	st := state_new()
	app := &st.app
	defer {
		for s in st.sessions {
			terminal_destroy(&s.term)
			root := s.app.root
			nav.app_destroy(&s.app)
			delete(root)
		}
		state_free(st)
	}
	co_asked = make([dynamic]string, context.temp_allocator)
	st.ask = proc(title, info, yes: string) -> bool {
		append(&co_asked, strings.clone(title, context.temp_allocator))
		return co_answer
	}
	settle :: proc(app: ^nav.App) {
		start := time.tick_now()
		for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(app)
			time.sleep(time.Millisecond)
		}
	}
	nav.app_init(app, strings.clone(here))
	settle(app)
	nav.projects_init(app, fmt.tprintf("%s/recent-projects", dir))
	here_sess := st.sess

	// Another project of the window, with a tab of its own.
	project_open_here(st, other)
	settle(&st.app)
	testing.expect(t, nav.open_path(&st.app, "x.txt"))
	other_sess := st.sess
	session_activate(st, here_sess)
	app = &st.app

	key :: proc(st: ^State, s: string, code: u16) {handle_key(st, key_event(s, s, code, {}))}
	space_b_o :: proc(st: ^State) {
		key(st, " ", 49)
		key(st, "b", 11)
		key(st, "o", 31)
		tabs_after(st) // as the main loop does after the events
	}
	open :: proc(app: ^nav.App, name: string) {
		_ = nav.open_path(app, name)
		app.mode = .Normal
	}
	tab_paths :: proc(app: ^nav.App) -> string {
		names := make([dynamic]string, context.temp_allocator)
		for d in app.tabs {
			append(&names, d.path)
		}
		return strings.join(names[:], " ", context.temp_allocator)
	}
	for name in ([]string{"a.txt", "b.txt", "c.txt", "d.txt"}) {
		open(app, name)
	}
	// b.txt gets an unsaved edit; c.txt is shown with its cursor on line 2.
	open(app, "b.txt")
	key(st, "i", 34)
	key(st, "B", 11)
	key(st, "\x1b", 53)
	testing.expect(t, nav.path_dirty(app, "b.txt"))
	open(app, "c.txt")
	key(st, "j", 38)
	key(st, "l", 37)
	view := app.view
	testing.expect_value(t, tab_paths(app), "a.txt b.txt c.txt d.txt")

	// Space b waits for its key.
	key(st, " ", 49)
	key(st, "b", 11)
	testing.expect_value(t, nav.key_pending(app), nav.Key_Prefix.Space_B)
	key(st, "\x1b", 53)
	testing.expect_value(t, nav.key_pending(app), nav.Key_Prefix.None)

	// Cancel: every tab and the edit stay.
	co_answer = false
	space_b_o(st)
	testing.expect_value(t, len(co_asked), 1)
	if len(co_asked) == 1 {
		testing.expect_value(t, co_asked[0], "Close 3 other tabs without saving 1 file?")
	}
	testing.expect_value(t, tab_paths(app), "a.txt b.txt c.txt d.txt")
	testing.expect(t, nav.path_dirty(app, "b.txt"))
	testing.expect(t, app.doc.path == "c.txt" && app.view == view && app.mode == .Normal)
	testing.expect(t, strings.contains(app.message, "no tab closed"), app.message)

	// The answer: the edit is dropped, the other tabs close; c.txt stays as it was.
	co_answer = true
	space_b_o(st)
	testing.expect_value(t, len(co_asked), 2)
	testing.expect_value(t, tab_paths(app), "c.txt")
	testing.expect(t, app.doc.path == "c.txt" && app.view == view && app.mode == .Normal)
	testing.expect(t, !nav.path_dirty(app, "b.txt"))
	data, _ := os.read_entire_file(fmt.tprintf("%s/b.txt", here), context.temp_allocator)
	testing.expect_value(t, string(data), "one\ntwo\nthree\n")
	testing.expect(t, strings.contains(app.message, "closed 3 other tabs"), app.message)
	// The other project keeps its tab.
	testing.expect(t, len(other_sess.app.tabs) == 1 && other_sess.app.tabs[0].path == "x.txt")

	// No unsaved edits: no question. Only one tab: nothing to close.
	open(app, "a.txt")
	open(app, "c.txt")
	space_b_o(st)
	testing.expect_value(t, len(co_asked), 2)
	testing.expect_value(t, tab_paths(app), "c.txt")
	space_b_o(st)
	testing.expect(t, strings.contains(app.message, "no other tabs"), app.message)

	// From the Cmd-P palette: the same command.
	open(app, "d.txt")
	open(app, "c.txt")
	nav.handle_event(app, nav.Key.Palette)
	for ch in "close the other tabs" {
		buf := [1]u8{u8(ch)}
		handle_key(st, key_event(string(buf[:]), string(buf[:]), 0, {}))
	}
	key(st, "\r", KEY_RETURN)
	palette_after(st)
	tabs_after(st)
	testing.expect_value(t, tab_paths(app), "c.txt")
	testing.expect(t, !app.keys.open)
}
