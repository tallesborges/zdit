package navcore

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// A file's diff in History is shown when it is read only when the user did not move on:
// History has the keyboard and that file is still selected. A size read that rebuilds
// the rows meanwhile does not stop it; another selection, a closed sidebar, or a newer
// request does. Each case sets the order of the reads by hand.

@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p src
printf 'fn main() {}\n' > src/main.rs
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start'
printf 'pub fn helper() {}\n' > src/lib.rs
printf 'pub fn util() {}\n' > src/util.rs
git add -A
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git commit -q -m 'Add a helper'
`

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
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
no_jobs :: proc(app: ^App) -> bool {
	return len(app.history.jobs) == 0
}

// Waits until the newest History read has finished, without taking it.
@(private = "file")
wait_read :: proc(t: ^testing.T, app: ^App) {
	job := app.history.jobs[len(app.history.jobs) - 1]
	start := time.tick_now()
	for !sync.atomic_load(&job.done) && time.duration_seconds(time.tick_since(start)) < 10 {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, sync.atomic_load(&job.done), "the read did not finish")
}

// History shown with "Add a helper" open and its files read; nothing else runs.
@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-history-open-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	state, out, errout, perr := process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return false
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 20, 100, 20)
	app := &e.app
	if !testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.files_done})) {
		return false
	}
	handle_event(app, Key.History)
	if !testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.loaded && no_jobs(app)})) {
		return false
	}
	h := &app.history
	h.stats_due = false // the sizes are read by hand here
	h.stats_sig = 0
	select_commit(app, "Add a helper")
	history_activate(app)
	return testing.expect(t, wait(app, proc(app: ^App) -> bool {return no_jobs(app) && len(app.history.files) > 0}))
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
select_commit :: proc(app: ^App, subject: string) {
	h := &app.history
	for row, i in h.rows {
		if row.kind == .Commit && h.commits[row.commit].subject == subject {
			h.sel = i
		}
	}
}

@(private = "file")
select_file :: proc(app: ^App, path: string) -> bool {
	h := &app.history
	for row, i in h.rows {
		if row.kind == .File && history_row_file(app, row).path == path {
			h.sel = i
			return true
		}
	}
	return false
}

@(private = "file")
commit_of :: proc(app: ^App, subject: string) -> History_Commit {
	for c in app.history.commits {
		if c.subject == subject {
			return c
		}
	}
	return {}
}

@(private = "file")
shown :: proc(app: ^App, path: string) -> bool {
	return app.doc != nil && app.doc.git_view && strings.has_prefix(app.doc.path, path)
}

@(test)
test_history_diff_after_size_read :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e) {
		return
	}
	app := &e.app
	// A size read of another commit finishes first: it rebuilds the rows.
	history_files_wanted(app, commit_of(app, "Start"))
	wait_read(t, app)
	rev := app.history.rows_rev
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, app.history.rows_rev > rev, "the size read did not rebuild the rows")
	testing.expect(t, shown(app, "src/lib.rs @"), "the diff was not shown")
	testing.expect(t, app.mode == .Normal)
}

@(test)
test_history_diff_moved_on :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e) {
		return
	}
	app := &e.app
	// The user selects another row before the diff is read: it is not shown.
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	history_move(app, -1)
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, !shown(app, "src/lib.rs @") && app.mode == .Changes)
	// Back on the file: the diff was read, so Enter shows it at once.
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	testing.expect(t, shown(app, "src/lib.rs @") && no_jobs(app))
}

@(test)
test_history_diff_sidebar_closed :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e) {
		return
	}
	app := &e.app
	// The sidebar closes before the diff is read: the reader keeps its document.
	doc := app.doc
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	hide_changes(app)
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, app.doc == doc && !app.changes.shown && app.mode != .Changes)
}

@(test)
test_history_diff_newer_request :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e) {
		return
	}
	app := &e.app
	// lib.rs is asked for and read; util.rs is asked for before lib.rs is taken. The
	// older read never shows; the newer one does.
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	wait_read(t, app)
	testing.expect(t, select_file(app, "src/util.rs"))
	history_activate(app)
	app_tick(app)
	testing.expect(t, !shown(app, "src/lib.rs @"), "an older request took the reader")
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, shown(app, "src/util.rs @"), "the newer diff was not shown")
}
