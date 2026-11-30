package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// A folder opened with no file named shows its README.md in the code, at launch (the
// command line and the macOS app, which runs `zdit -- folder`) and when the project
// list adds it to this window. A named file wins; a folder without a README opens with
// the tree as before; self-tests and timings do not open it; a project that is already
// open here comes back with its own tab and place.

@(private = "file")
Readme_Env :: struct {
	dir, plain, docs, list: string,
	st:                     ^State,
}

// In build/ (the recent list does not record the system's temporary folders).
@(private = "file")
readme_setup :: proc(t: ^testing.T, env: ^Readme_Env) {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	base := fmt.tprintf("%s/build", cwd)
	_ = os.make_directory_all(base)
	dir, err := os.make_directory_temp(base, "zdit-app-readme-*", context.allocator)
	testing.expect(t, err == nil)
	env.dir = dir
	env.plain = fmt.aprintf("%s/plain", dir)
	env.docs = fmt.aprintf("%s/docs", dir)
	env.list = fmt.aprintf("%s/recent-projects", dir)
	_ = os.make_directory_all(fmt.tprintf("%s/sub", env.plain))
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", env.plain), "alpha\nbeta\n")
	_ = os.write_entire_file(fmt.tprintf("%s/sub/README.md", env.plain), "# Below\n")
	_ = os.make_directory_all(env.docs)
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", env.docs), "# Docs\n\none\ntwo\nthree\nfour\n")
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", env.docs), "n1\nn2\nn3\n")
	env.st = state_new()
}

@(private = "file")
readme_teardown :: proc(env: ^Readme_Env) {
	for s in env.st.sessions {
		terminal_destroy(&s.term)
		if len(s.app.root) > 0 {
			root := s.app.root // cloned by the test and by session_new
			nav.app_destroy(&s.app)
			delete(root)
		}
	}
	state_free(env.st)
	_ = os.remove_all(env.dir)
	delete(env.dir)
	delete(env.plain)
	delete(env.docs)
	delete(env.list)
}

@(private = "file")
readme_files_done :: proc(app: ^nav.App) {
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
}

// The launch's choice (launch_open, as run() calls it) from real arguments.
@(test)
test_readme_launch :: proc(t: ^testing.T) {
	env: Readme_Env
	readme_setup(t, &env)
	defer readme_teardown(&env)
	launch :: proc(args: []string, normal: bool) -> (^nav.App, bool) {
		opt, res, _ := parse_args(args)
		app := new(nav.App)
		dir, _ := os.get_absolute_path(opt.dir, context.allocator)
		nav.app_init(app, dir)
		ok := res == .Run && launch_open(app, opt, normal)
		return app, ok
	}
	done :: proc(app: ^nav.App) {
		readme_files_done(app)
		root := app.root
		nav.app_destroy(app)
		delete(root)
		free(app)
	}

	// The folder only: its README in the code, one tab.
	app, ok := launch({"--", env.docs}, true)
	testing.expect(t, ok)
	testing.expect(t, app.doc != nil && app.doc.path == "README.md")
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, len(app.tabs), 1)
	done(app)
	// A named file wins: the README is not opened too.
	app, ok = launch({env.docs, "notes.txt"}, true)
	testing.expect(t, ok)
	testing.expect(t, app.doc != nil && app.doc.path == "notes.txt" && len(app.tabs) == 1)
	done(app)
	// Self-tests and timings (not a normal session): the tree, as before.
	app, ok = launch({"--", env.docs}, false)
	testing.expect(t, ok && app.doc == nil && app.mode == .Tree)
	done(app)
	// No README of its own (one in a folder below does not count): the tree, nothing
	// written.
	app, ok = launch({"--", env.plain}, true)
	testing.expect(t, ok && app.doc == nil && app.mode == .Tree && len(app.tabs) == 0)
	testing.expect_value(t, app.message, "")
	testing.expect(t, !os.exists(fmt.tprintf("%s/README.md", env.plain)))
	done(app)
	// A named file that cannot be read still fails the launch.
	app, ok = launch({env.docs, "missing.txt"}, true)
	testing.expect(t, !ok && strings.contains(app.message, "missing.txt"))
	done(app)
}

// The project list, with keys: a recent folder added to this window shows its README;
// keys move in it; back to the first project and to this one again, each keeps its own
// tab and place (the README is not opened again over another file).
@(test)
test_readme_project_list :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	env: Readme_Env
	readme_setup(t, &env)
	defer readme_teardown(&env)
	testing.expect(t, nav.recent_add(env.list, env.docs))
	st := env.st
	nav.app_init(&st.app, strings.clone(env.plain))
	readme_files_done(&st.app)
	nav.projects_init(&st.app, env.list)
	nav.set_viewport(&st.app, 30, 80, 10)
	testing.expect(t, st.app.doc == nil && st.app.mode == .Tree) // no README of its own
	plain := st.sess

	keys :: proc(st: ^State, s: string) {
		for r in s {
			c := fmt.tprintf("%c", r)
			handle_key(st, key_event(c, c, 0, {}))
		}
	}
	enter :: proc(st: ^State) {
		handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
		projects_after(st)
	}
	cmd_option_n :: proc(st: ^State) {
		handle_key(st, key_event("˜", "n", 45, {.Command, .Option}))
	}

	cmd_option_n(st)
	testing.expect(t, st.app.projects.open)
	keys(st, "docs")
	ps := &st.app.projects
	testing.expect_value(t, nav.project_row_path(&st.app, ps.rows[ps.sel]), env.docs)
	enter(st)
	testing.expect_value(t, len(st.sessions), 2)
	docs := st.sess
	testing.expect(t, docs != plain && st.app.root == env.docs)
	testing.expect(t, st.app.doc != nil && st.app.doc.path == "README.md")
	testing.expect_value(t, st.app.mode, nav.Mode.Normal)
	testing.expect(t, strings.contains(st.app.message, "added to this window"))
	readme_files_done(&st.app)
	nav.set_viewport(&st.app, 30, 80, 10)
	keys(st, "jjj")
	testing.expect_value(t, nav.line_of(st.app.doc, st.app.view.cursor), 3)
	readme_view := st.app.view

	// Back to the first project: as it was, no README opened there.
	cmd_option_n(st)
	keys(st, "plain")
	enter(st)
	testing.expect(t, st.sess == plain && st.app.doc == nil && st.app.mode == .Tree)

	// Again to docs: the README tab at the same place, not a new tab.
	cmd_option_n(st)
	keys(st, "docs")
	enter(st)
	testing.expect(t, st.sess == docs && len(st.sessions) == 2)
	testing.expect(t, st.app.doc.path == "README.md" && st.app.view == readme_view && len(st.app.tabs) == 1)

	// Another file shown in docs stays shown when docs comes back.
	testing.expect(t, nav.open_path(&st.app, "notes.txt"))
	session_activate(st, plain)
	project_open_here(st, env.docs)
	testing.expect(t, st.sess == docs && st.app.doc.path == "notes.txt" && len(st.app.tabs) == 2)
}
