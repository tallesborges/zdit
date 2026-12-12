package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

import nav "../navcore"

// The Changes sidebar a project folder shows by itself (nav.changes_auto_show), through
// the window's sessions: a folder added with the project list shows it beside the code
// when its first Git read lists changes, without the keyboard; a file opened in a
// project, a PR review's session, and a session left before its read do not; and a
// window too narrow for it next to the code does not get it over the code.

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32

@(private = "file")
DIRTY :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
printf 'a1\na2\n' > a.txt
git add -A && git commit -q -m base
printf 'a1\nA2\n' > a.txt
printf 'new\n' > fresh.txt
`

@(private = "file")
read_done :: proc(app: ^nav.App) -> bool {
	return app.changes.result != nil && app.changes.job == nil
}

@(private = "file")
tick_until_read :: proc(app: ^nav.App) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		if read_done(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(test)
test_changes_auto_show_sessions :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	base, err := os.make_directory_temp(tmp, "zas-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	real, _ := os.get_absolute_path(base, context.temp_allocator)
	home := fmt.aprintf("%s/home", real)
	defer delete(home)
	_ = os.make_directory_all(home)
	dirs: [5]string
	defer for d in dirs {
		delete(d)
	}
	for &d, i in dirs {
		d = fmt.aprintf("%s/p%d", real, i)
		_ = os.make_directory_all(d)
		state, _, _, perr := nav.process_exec({working_dir = d, command = {"/bin/sh", "-c", DIRTY}}, context.temp_allocator)
		if !testing.expectf(t, perr == nil && state.exit_code == 0, "fixture %d failed", i) {
			return
		}
	}
	st := state_new()
	defer {
		for s in st.sessions {
			terminal_destroy(&s.term)
			if len(s.app.root) > 0 {
				nav.app_destroy(&s.app)
			}
		}
		state_free(st)
	}
	nav.app_init(&st.app, home)
	first := st.sess
	gc: Glyph_Cache
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2

	// A dirty project added here: shown beside the code, the tree keeps the keyboard.
	project_open_here(st, dirs[0])
	testing.expect(t, st.app.root == dirs[0])
	testing.expect(t, st.app.changes.auto_arm)
	mode := st.app.mode
	testing.expect(t, tick_until_read(&st.app))
	testing.expect(t, st.app.changes.shown)
	l := layout(&st.app, &gc, 2400, 1600)
	testing.expect(t, l.pane[2] > 0 && l.code_r == l.pane[0])
	testing.expect_value(t, st.app.mode, mode)
	// Cmd-0 reaches it.
	nav.handle_event(&st.app, nav.Key.Changes)
	testing.expect_value(t, st.app.mode, nav.Mode.Changes)

	// A file opened in a new project: not armed.
	project_open_here(st, dirs[1], "a.txt")
	testing.expect(t, st.app.root == dirs[1])
	testing.expect(t, !st.app.changes.auto_arm)
	testing.expect(t, tick_until_read(&st.app))
	testing.expect(t, !st.app.changes.shown)

	// A PR review's session (opened unrecorded): not armed.
	if s := project_open_unrecorded(st, dirs[2]); testing.expect(t, s != nil) {
		testing.expect(t, !s.app.changes.auto_arm)
	}

	// Left before its first read: its read, taken later, shows nothing.
	project_open_here(st, dirs[3])
	late := st.sess
	testing.expect(t, late.app.changes.auto_arm)
	session_activate(st, first)
	testing.expect(t, !late.app.changes.auto_arm)
	session_activate(st, late)
	testing.expect(t, tick_until_read(&st.app))
	testing.expect(t, !st.app.changes.shown)

	// A window too narrow for it next to the code: it does not open over the code, not
	// later either; Cmd-0 still shows it (over the code, as before).
	project_open_here(st, dirs[4])
	testing.expect(t, tick_until_read(&st.app))
	testing.expect(t, st.app.changes.shown)
	l = layout(&st.app, &gc, 900, 1600)
	testing.expect(t, !st.app.changes.shown)
	testing.expect_value(t, l.pane[2], 0)
	testing.expect_value(t, l.code_r, 900)
	l = layout(&st.app, &gc, 2400, 1600)
	testing.expect(t, !st.app.changes.shown && l.pane[2] == 0)
	nav.handle_event(&st.app, nav.Key.Changes)
	l = layout(&st.app, &gc, 900, 1600)
	testing.expect(t, st.app.changes.shown && l.pane[2] > 0)
	testing.expect_value(t, st.app.mode, nav.Mode.Changes)
}
