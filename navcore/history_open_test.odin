package navcore

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// A file of a commit in History opens in the diff view at once ("Reading git…"); its
// read applies only to its own view, so a size read that rebuilds the rows, another
// file opened before it is read, or a closed sidebar never puts it in the wrong place.
// A commit never changes: a view read once is shown again without Git. Each case sets
// the order of the reads by hand.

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
	return len(app.history.jobs) == 0 && len(app.diff.jobs) == 0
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

// The text of the commit's side of the diff view of `path`, read.
@(private = "file")
view_text :: proc(app: ^App, path: string) -> string {
	for _, v in app.diff.views {
		if v.src.commit && v.src.path == path && v.loaded && v.data.new != nil {
			return string(v.data.new.text)
		}
	}
	return ""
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
	testing.expect(t, shown(app, "src/lib.rs @"), "the diff view was not shown at once")
	testing.expect(t, app.mode == .Normal)
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, app.history.rows_rev > rev, "the size read did not rebuild the rows")
	testing.expect(t, shown(app, "src/lib.rs @"), "the diff view did not stay")
	testing.expect_value(t, view_text(app, "src/lib.rs"), "pub fn helper() {}\n")
}

@(test)
test_history_diff_reads_apply_to_their_view :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e) {
		return
	}
	app := &e.app
	// lib.rs opens; util.rs opens before lib.rs's read is taken. Each read fills its own
	// view; the reader stays on the newer one.
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	lib := app.doc
	focus_changes(app)
	testing.expect(t, select_file(app, "src/util.rs"))
	history_activate(app)
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, shown(app, "src/util.rs @"), "the newer file was not shown")
	testing.expect(t, app.doc != lib)
	testing.expect_value(t, view_text(app, "src/lib.rs"), "pub fn helper() {}\n")
	testing.expect_value(t, view_text(app, "src/util.rs"), "pub fn util() {}\n")
	// Back on lib.rs: shown at once, without reading Git again.
	focus_changes(app)
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	testing.expect(t, app.doc == lib && no_jobs(app))
}

@(test)
test_history_diff_sidebar_closed :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e) {
		return
	}
	app := &e.app
	// The sidebar closes before the diff is read: the reader keeps the diff view, and
	// the read fills it.
	testing.expect(t, select_file(app, "src/lib.rs"))
	history_activate(app)
	doc := app.doc
	hide_changes(app)
	testing.expect(t, wait(app, no_jobs))
	testing.expect(t, app.doc == doc && !app.changes.shown && app.mode != .Changes)
	testing.expect_value(t, view_text(app, "src/lib.rs"), "pub fn helper() {}\n")
}
