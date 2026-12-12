package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// A project folder opened as a new session shows the Changes sidebar once, from its first
// Git read, when that read lists changes (changes_auto_show): without the keyboard, with
// the code, its cursor, and its unsaved edit kept and nothing previewed. A clean folder
// (ignored files only), a folder outside Git, a choice made before the read, a sidebar
// hidden after it, and an unarmed or disarmed session show nothing, also on later reads.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
sh :: proc(t: ^testing.T, dir, script: string, loc := #caller_location) -> bool {
	state, _, _, perr := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return testing.expectf(t, perr == nil && state.exit_code == 0, "script failed (exit %d)", state.exit_code, loc = loc)
}

// The fixture, a folder-mode App on it (no tick yet), armed when `arm`.
@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, script: string, arm := true) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zas-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return false
	}
	e.dir = dir
	if !sh(t, dir, script) {
		return false
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 30, 120, 30)
	if arm {
		changes_auto_show_arm(&e.app)
		testing.expect(t, e.app.changes.auto_arm)
	}
	return true
}

@(private = "file")
teardown :: proc(e: ^Env) {
	if len(e.app.root) > 0 {
		app_destroy(&e.app)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if done(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
read_done :: proc(app: ^App) -> bool {
	return app.changes.result != nil && app.changes.job == nil
}

// Ticks for `secs` (to see that nothing happens).
@(private = "file")
settle :: proc(app: ^App, secs: f64) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
}

// Writes `name` and waits for a Git read that lists it.
@(private = "file")
change_and_read :: proc(t: ^testing.T, app: ^App, dir, name: string, loc := #caller_location) -> bool {
	if !sh(t, dir, fmt.tprintf("printf 'later\\n' > %s", name), loc) {
		return false
	}
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if name in app.changes.by_path && app.changes.job == nil {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return testing.expectf(t, false, "no Git read listed %s", name, loc = loc)
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
GIT_BASE :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
printf 'build/\n*.log\n' > .gitignore
printf 'a1\na2\na3\n' > a.txt
printf 'o1\no2\n' > other.txt
git add -A && git commit -q -m base
`

@(private = "file")
DIRTY :: GIT_BASE + `printf 'a1\nA2\na3\n' > a.txt
printf 'new\n' > fresh.txt
`

@(private = "file")
CLEAN_IGNORED :: GIT_BASE + `mkdir -p build && printf 'x\n' > build/out.o
printf 'log\n' > run.log
`

@(test)
test_changes_auto_show_dirty :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e, DIRTY) {
		return
	}
	app := &e.app
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.files_done}))
	// The user is in the code: other.txt with an unsaved edit, the cursor on line 2.
	testing.expect(t, open_path(app, "other.txt"))
	app.mode = .Normal
	app.view.cursor = line_start(app.doc, 1)
	keys(app, "iEDIT ")
	handle_event(app, Key.Escape)
	origin, view := app.doc, app.view
	edited := strings.clone(string(origin.text), context.temp_allocator)
	tabs, jumps := len(app.tabs), len(app.jumps)

	testing.expect(t, wait(app, read_done))
	c := &app.changes
	testing.expect(t, c.shown, "a dirty project: the sidebar is shown")
	testing.expect_value(t, c.tab, Sidebar_Tab.Changes)
	testing.expect(t, !c.auto_arm)
	// Without the keyboard, and nothing previewed over the code, also on later ticks.
	settle(app, 0.2)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.doc == origin)
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, string(app.doc.text), edited)
	testing.expect(t, doc_dirty(app, app.doc))
	testing.expect(t, !c.peek.active && len(app.diff.views) == 0)
	testing.expect(t, len(app.tabs) == tabs && len(app.jumps) == jumps)
	testing.expect(t, find_change_file(c.result, .Unstaged, "a.txt") != nil)
	testing.expect(t, find_change_file(c.result, .Untracked, "fresh.txt") != nil)

	// Cmd-0 gives it the keyboard (it was shown, not focused); Esc gives it back to the
	// code as it was; Cmd-0 twice hides it.
	handle_event(app, Key.Changes)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect(t, c.shown)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.doc == origin)
	testing.expect_value(t, string(app.doc.text), edited)
	handle_event(app, Key.Changes)
	handle_event(app, Key.Changes)
	testing.expect(t, !c.shown)
	testing.expect_value(t, app.mode, Mode.Normal)

	// Hidden by the user: later reads do not show it again.
	if change_and_read(t, app, e.dir, "later.txt") {
		testing.expect(t, !c.shown, "shown again after it was hidden")
	}
}

// Hidden with q right after it showed itself (no other key): later reads keep it hidden.
@(test)
test_changes_auto_show_dismiss :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e, DIRTY) {
		return
	}
	app := &e.app
	testing.expect(t, wait(app, read_done))
	testing.expect(t, app.changes.shown)
	testing.expect_value(t, app.mode, Mode.Tree) // the tree kept the keyboard
	handle_event(app, Key.Changes)
	keys(app, "q")
	testing.expect(t, !app.changes.shown)
	if change_and_read(t, app, e.dir, "later.txt") {
		testing.expect(t, !app.changes.shown)
	}
}

// Clean, with ignored files only: nothing shows, also not after a later edit.
@(test)
test_changes_auto_show_clean :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e, CLEAN_IGNORED) {
		return
	}
	app := &e.app
	testing.expect(t, wait(app, read_done))
	testing.expect_value(t, len(app.changes.result.error), 0)
	testing.expect_value(t, len(app.changes.result.files), 0)
	testing.expect(t, !app.changes.shown && !app.changes.auto_arm)
	if change_and_read(t, app, e.dir, "a.txt") {
		testing.expect(t, !app.changes.shown, "shown after an edit to a clean project")
	}
}

// Not a Git folder: no read runs and nothing shows.
@(test)
test_changes_auto_show_not_git :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e, "printf 'x\\n' > a.txt") {
		return
	}
	app := &e.app
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.files_done}))
	settle(app, 0.3)
	testing.expect(t, !app.changes.shown)
	testing.expect_value(t, app.changes.refreshes, 0)
}

// A choice made before the first read ends wins: shown and hidden again with Cmd-0, or
// another tab of the sidebar.
@(test)
test_changes_auto_show_choice_first :: proc(t: ^testing.T) {
	{
		e: Env
		defer teardown(&e)
		if !setup(t, &e, DIRTY) {
			return
		}
		app := &e.app
		handle_event(app, Key.Changes)
		handle_event(app, Key.Changes)
		testing.expect(t, !app.changes.shown && !app.changes.auto_arm)
		testing.expect(t, wait(app, read_done))
		settle(app, 0.1)
		testing.expect(t, !app.changes.shown, "shown after the user hid it")
	}
	{
		e: Env
		defer teardown(&e)
		if !setup(t, &e, DIRTY) {
			return
		}
		app := &e.app
		handle_event(app, Key.History)
		testing.expect(t, app.changes.shown)
		testing.expect_value(t, app.changes.tab, Sidebar_Tab.History)
		testing.expect(t, wait(app, read_done))
		testing.expect_value(t, app.changes.tab, Sidebar_Tab.History)
		testing.expect_value(t, app.mode, Mode.Changes)
	}
}

// Not armed (an existing session, a PR review), disarmed (left before the read), or a
// file-first window: a dirty project shows nothing.
@(test)
test_changes_auto_show_unarmed :: proc(t: ^testing.T) {
	{
		e: Env
		defer teardown(&e)
		if !setup(t, &e, DIRTY, arm = false) {
			return
		}
		testing.expect(t, wait(&e.app, read_done))
		testing.expect(t, !e.app.changes.shown)
	}
	{
		e: Env
		defer teardown(&e)
		if !setup(t, &e, DIRTY) {
			return
		}
		changes_auto_show_disarm(&e.app)
		testing.expect(t, wait(&e.app, read_done))
		testing.expect(t, !e.app.changes.shown)
	}
	{
		e: Env
		defer teardown(&e)
		if !setup(t, &e, DIRTY, arm = false) {
			return
		}
		app_destroy(&e.app)
		e.app = {}
		app_init_lone(&e.app, e.dir)
		changes_auto_show_arm(&e.app)
		testing.expect(t, !e.app.changes.auto_arm)
	}
}
