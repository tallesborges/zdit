package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The Branches tab on a real repository opened at a subfolder: its worktrees (this one,
// one with a branch and local changes, a detached one, one whose folder is gone, a PR
// review worktree zdit made, a pr-N folder without a marker, and one whose marker is
// not at its PR's path) and its branches. Enter on a branch shows its commits in History
// and its files' diffs, and b comes back; Enter on a worktree asks the app for the right
// folder, or the review's own open path; nothing writes Git state. A branch deleted
// after the list was read shows as gone, and an older list read is dropped.

@(private = "file")
BR_SCRIPT :: `set -e
git init -q -b main repo
cd repo
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p sub
printf 'one\n' > sub/a.txt
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start'
git branch feat-a
git branch gone
git checkout -q -b feat-b
printf 'two\n' > sub/b.txt
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git commit -q -m 'Feature B work'
git checkout -q main
printf 'main\n' >> sub/a.txt
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git commit -q -am 'Main moves'
git remote add origin https://github.com/example/widgets.git
w=../repo-worktrees
git worktree add -q $w/wt-a feat-a
printf 'dirty\n' >> $w/wt-a/sub/a.txt
git worktree add -q --detach $w/detached HEAD~1
git worktree add -q --detach $w/missing HEAD
rm -rf $w/missing
git worktree add -q --detach $w/pr-9 HEAD
git worktree add -q --detach $w/pr-7 feat-b
printf 'zdit review worktree\npr 7\nhead %s\nremote origin\nbase %s\nrepo github.com/example/widgets\n' "$(git rev-parse feat-b)" "$(git rev-parse main~1)" > "$(git -C $w/pr-7 rev-parse --absolute-git-dir)/zdit-review"
git worktree add -q --detach $w/pr-8 HEAD
printf 'zdit review worktree\npr 7\nhead %s\nremote origin\nbase %s\nrepo github.com/example/widgets\n' "$(git rev-parse feat-b)" "$(git rev-parse main~1)" > "$(git -C $w/pr-8 rev-parse --absolute-git-dir)/zdit-review"
git worktree add -q --detach $w/pr-6 HEAD
printf 'zdit review worktree\npr 6\nhead %s\nremote origin\nbase %s\nrepo github.com/other/thing\n' "$(git rev-parse HEAD)" "$(git rev-parse main~1)" > "$(git -C $w/pr-6 rev-parse --absolute-git-dir)/zdit-review"
git worktree add -q --detach $w/pr-5 HEAD
printf 'zdit review worktree\npr 5\nhead %s\nremote origin\n' "$(git rev-parse HEAD)" > "$(git -C $w/pr-5 rev-parse --absolute-git-dir)/zdit-review"
git worktree add -q --detach $w/later HEAD
`

// Git state the tab must not change: refs, worktrees, every HEAD, the index files
// (their bytes: a status that refreshed them would change them), the working files, and
// any file written in the Git folder since `stamp`.
@(private = "file")
BR_SNAPSHOT :: `set -e
cd repo
git for-each-ref --format='%(refname) %(objectname)'
git worktree list --porcelain
for d in . ../repo-worktrees/wt-a ../repo-worktrees/detached ../repo-worktrees/pr-7 ../repo-worktrees/pr-8 ../repo-worktrees/pr-9; do
	echo "== $d"
	(cd $d && git rev-parse HEAD && (git symbolic-ref -q HEAD || echo detached) && shasum "$(git rev-parse --git-path index)" | cut -d' ' -f1)
	cat $d/sub/a.txt
done
find "$(git rev-parse --git-common-dir)" -type f -newer ../stamp | sort
git --no-optional-locks status --porcelain
`

@(private = "file")
br_sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

@(private = "file")
br_wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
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

// The worktree Enter asked for was read again and opened (or refused).
@(private = "file")
br_opened :: proc(app: ^App) -> bool {
	return app.branches.opening == 0
}

@(private = "file")
br_idle :: proc(app: ^App) -> bool {
	return app.branches.loaded && len(app.branches.jobs) == 0
}

// The index of the worktree whose folder is named `name`, or -1.
@(private = "file")
br_wt :: proc(app: ^App, name: string) -> int {
	for w, i in app.branches.worktrees {
		if project_name(w.path) == name {
			return i
		}
	}
	return -1
}

// Selects the row of worktree `name` (or branch `name` with `branch`) with j / k, as a
// user would: from the first item, down until it is selected.
@(private = "file")
br_select :: proc(app: ^App, name: string, branch := false) -> bool {
	b := &app.branches
	handle_event(app, 'g')
	handle_event(app, 'g')
	for _ in 0 ..< len(b.rows) {
		r := b.rows[b.sel]
		if branch && r.kind == .Branch && b.branches[r.index].name == name || !branch && r.kind == .Worktree && project_name(b.worktrees[r.index].path) == name {
			return true
		}
		handle_event(app, 'j')
	}
	return false
}

@(test)
test_branches_tab :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-branches-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	real, _ := br_sh(made, "pwd -P")
	top := strings.trim_space(real)
	if out, ok := br_sh(top, BR_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	_, _ = br_sh(top, "touch stamp; sleep 1")
	before, sok := br_sh(top, BR_SNAPSHOT)
	testing.expectf(t, sok, "snapshot: %s", before)
	repo := fmt.tprintf("%s/repo", top)
	wts := fmt.tprintf("%s/repo-worktrees", top)

	app: App
	app_init(&app, fmt.tprintf("%s/sub", repo)) // a project at a subfolder of the main worktree
	defer app_destroy(&app)
	set_viewport(&app, 40, 100, 40)
	app.preview_on = {}
	changes_set_rows(&app, 60)
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.files_done}))

	// Cmd-7: the tab, read in the background; each worktree's status after it.
	handle_event(&app, Key.Branches)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Branches)
	testing.expect_value(t, key_context(&app), Key_Context.Branches)
	statuses_read :: proc(app: ^App) -> bool {
		if !br_idle(app) {
			return false
		}
		for w in app.branches.worktrees {
			if !w.missing && !w.bare && (w.status == .Unknown || w.status == .Reading) {
				return false
			}
		}
		return true
	}
	if !testing.expect(t, br_wait(&app, statuses_read)) {
		return
	}
	b := &app.branches
	testing.expect_value(t, len(b.worktrees), 10)
	testing.expect_value(t, b.prefix, "sub/")
	main_i, a_i, det_i, gone_i := br_wt(&app, "repo"), br_wt(&app, "wt-a"), br_wt(&app, "detached"), br_wt(&app, "missing")
	p7, p8, p9 := br_wt(&app, "pr-7"), br_wt(&app, "pr-8"), br_wt(&app, "pr-9")
	if !testing.expect(t, main_i == 0 && a_i > 0 && det_i > 0 && gone_i > 0 && p7 > 0 && p8 > 0 && p9 > 0) {
		return
	}
	wt := b.worktrees
	testing.expect(t, wt[main_i].current && !wt[a_i].current, "this worktree")
	testing.expect_value(t, wt[main_i].branch, "main")
	testing.expect_value(t, wt[main_i].status, Branches_Status.Clean)
	testing.expect_value(t, wt[a_i].branch, "feat-a")
	testing.expect_value(t, wt[a_i].status, Branches_Status.Changes)
	testing.expect(t, wt[det_i].detached && len(wt[det_i].branch) == 0)
	testing.expect(t, wt[gone_i].missing, "the missing worktree")
	testing.expect_value(t, wt[gone_i].status, Branches_Status.Unknown) // never read, never clean
	testing.expect_value(t, wt[p7].review, 7)
	testing.expect_value(t, wt[p8].review, 0) // a marker for PR #7 away from its path
	testing.expect_value(t, wt[p9].review, 0) // a pr-N folder without a marker
	p6, p5 := br_wt(&app, "pr-6"), br_wt(&app, "pr-5")
	testing.expect(t, wt[p6].review == 6 && len(wt[p6].review_why) > 0, "its remote is another repository's")
	testing.expect(t, wt[p5].review == 5 && len(wt[p5].review_why) == 0, "an older marker: its remote's repository")
	testing.expect_value(t, wt[p5].marker.repo, "github.com/example/widgets")
	// Branches: this worktree's first, then by date; feat-a is checked out in wt-a.
	testing.expect_value(t, b.branches[0].name, "main")
	names := make([dynamic]string, context.temp_allocator)
	for br in b.branches {
		append(&names, br.name)
		if br.name == "feat-a" {
			testing.expect_value(t, br.worktree, a_i)
		}
		if br.name == "feat-b" {
			testing.expect_value(t, br.worktree, -1) // pr-7 is detached at it, not on it
		}
	}
	testing.expect_value(t, len(names), 4)
	testing.expect_value(t, names[1], "feat-b")
	// A branch's tip date: a calendar day for the list, the exact time in its details.
	app.dates.now = proc() -> time.Time {return time.unix(1800000200 + 86400, 0)}
	testing.expect_value(t, b.branches[0].day, date_day("2027-01-15"))
	testing.expect(t, br_select(&app, "feat-b", true))
	handle_event(&app, 'k')
	handle_event(&app, 'j')
	testing.expect(t, strings.contains(app.message, "feat-b ") && strings.contains(app.message, " · committed 2027-01-15 03:01:40 -05:00 (yesterday) · Feature B work"), app.message)

	// Enter on this worktree, on the missing one, on wt-a, on the marker-less pr-9, and
	// on the review: only wt-a and pr-9 ask the app for a folder; the review asks for
	// its own open, at its pinned head.
	testing.expect(t, br_select(&app, "repo"))
	handle_event(&app, Key.Enter)
	testing.expect(t, strings.contains(app.message, "already"), app.message)
	testing.expect_value(t, len(b.open.dir), 0)
	testing.expect(t, br_select(&app, "missing"))
	handle_event(&app, Key.Enter)
	testing.expect(t, strings.contains(app.message, "folder is gone"), app.message)
	testing.expect_value(t, len(b.open.dir), 0)
	testing.expect(t, br_select(&app, "pr-6"))
	handle_event(&app, Key.Enter)
	testing.expect(t, br_wait(&app, br_opened))
	testing.expect(t, strings.contains(app.message, "PR #6 review, but its remote origin does not point at github.com/other/thing"), app.message)
	testing.expect_value(t, len(b.open.dir), 0)
	testing.expect_value(t, app.prs.request.kind, Prs_Ask.None)
	testing.expect(t, br_select(&app, "wt-a"))
	handle_event(&app, Key.Enter)
	testing.expect(t, br_wait(&app, br_opened))
	o := branches_open_take(&app)
	testing.expect_value(t, o.dir, fmt.tprintf("%s/wt-a", wts)) // the worktree's own folder
	branches_open_free(&o)
	// With a project of this window in a subfolder of wt-a, Enter goes back to it.
	projects_set_window(&app, {fmt.tprintf("%s/sub", repo), fmt.tprintf("%s/wt-a/sub", wts)}, 0)
	handle_event(&app, Key.Enter)
	testing.expect(t, br_wait(&app, br_opened))
	o = branches_open_take(&app)
	testing.expect_value(t, o.dir, fmt.tprintf("%s/wt-a/sub", wts))
	branches_open_free(&o)
	projects_set_window(&app, {}, 0)
	testing.expect(t, br_select(&app, "pr-9"))
	handle_event(&app, 'w')
	testing.expect(t, br_wait(&app, br_opened))
	o = branches_open_take(&app)
	testing.expect_value(t, o.dir, fmt.tprintf("%s/pr-9", wts))
	branches_open_free(&o)
	testing.expect(t, br_select(&app, "pr-7"))
	handle_event(&app, Key.Enter)
	testing.expect(t, br_wait(&app, br_opened))
	testing.expect_value(t, len(b.open.dir), 0)
	r := prs_request_take(&app)
	testing.expect_value(t, r.kind, Prs_Ask.Open)
	testing.expect_value(t, r.number, 7)
	testing.expect_value(t, r.path, fmt.tprintf("%s/pr-7", wts))
	testing.expect_value(t, r.main, repo)
	testing.expect_value(t, r.remote, "origin")
	testing.expect_value(t, r.repo.owner, "example")
	feat_b, _ := br_sh(repo, "git rev-parse feat-b")
	testing.expect_value(t, r.head, strings.trim_space(feat_b))
	prs_request_free(&r)

	// w on a branch checked out in a worktree opens that worktree; on one that is not,
	// it says so.
	testing.expect(t, br_select(&app, "feat-a", true))
	handle_event(&app, 'w')
	testing.expect(t, br_wait(&app, br_opened))
	o = branches_open_take(&app)
	testing.expect_value(t, o.dir, fmt.tprintf("%s/wt-a", wts))
	branches_open_free(&o)

	// The filter: names and paths, both parts.
	handle_event(&app, '/')
	testing.expect_value(t, key_context(&app), Key_Context.Branches_Filter_Input)
	for c in "wt-a" {
		handle_event(&app, c)
	}
	testing.expect_value(t, branches_matches(&app), 2) // the worktree, and feat-a checked out there
	handle_event(&app, Key.Enter)
	testing.expect_value(t, key_context(&app), Key_Context.Branches_Filter)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, key_context(&app), Key_Context.Branches)
	testing.expect_value(t, branches_matches(&app), 10 + 4)

	// Enter on feat-b: its commits in History, not HEAD's; a commit's file in the diff
	// view (d s: Split); b comes back with feat-b selected, and History reads HEAD again.
	testing.expect(t, br_select(&app, "feat-b", true))
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.History)
	testing.expect_value(t, app.history.ref_name, "feat-b")
	if !testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.history.loaded && !history_reading(app)})) {
		return
	}
	h := &app.history
	testing.expect_value(t, h.rows[0].kind, History_Row_Kind.Branch)
	testing.expect_value(t, len(h.commits), 2)
	testing.expect_value(t, h.commits[0].subject, "Feature B work")
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.Commit) // its newest commit
	handle_event(&app, Key.Enter) // the commit's files
	if !testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.history.commits[0].hash in app.history.files})) {
		return
	}
	handle_event(&app, 'j')
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.File)
	handle_event(&app, Key.Enter)
	if !testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.doc != nil && strings.has_prefix(app.doc.path, "b.txt @")})) {
		return
	}
	v := diff_view_shown(&app)
	if testing.expect(t, v != nil) {
		testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {v := diff_view_shown(app); return v != nil && v.loaded}))
		app.mode = .Normal
		handle_event(&app, 'd')
		handle_event(&app, 's')
		testing.expect(t, diff_view_shown(&app) != nil)
	}
	open_history(&app)
	testing.expect_value(t, key_context(&app), Key_Context.History)
	handle_event(&app, 'b')
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Branches)
	testing.expect_value(t, len(h.ref), 0)
	sel := b.rows[b.sel]
	testing.expect(t, sel.kind == .Branch && b.branches[sel.index].name == "feat-b", "feat-b selected again")
	handle_event(&app, Key.Tab) // Changes
	handle_event(&app, Key.Tab) // History: HEAD's commits again
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.History)
	if testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.history.loaded && !history_reading(app)})) {
		testing.expect_value(t, h.commits[0].subject, "Main moves")
		testing.expect(t, len(h.rows) > 0 && h.rows[0].kind == .Commit)
	}

	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return len(app.branches.jobs) == 0 && len(app.history.jobs) == 0 && len(app.diff.jobs) == 0}))
	after, _ := br_sh(top, BR_SNAPSHOT)
	testing.expect_value(t, after, before)
}

// A branch deleted after the list was read: History says it is gone. Two list reads in
// a row: only the newer one is taken.
@(test)
test_branches_gone_and_stale :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-branches-gone-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	real, _ := br_sh(made, "pwd -P")
	top := strings.trim_space(real)
	if out, ok := br_sh(top, BR_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	repo := fmt.tprintf("%s/repo", top)
	app: App
	app_init(&app, repo)
	defer app_destroy(&app)
	set_viewport(&app, 40, 100, 40)
	changes_set_rows(&app, 60)
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.files_done}))
	handle_event(&app, Key.Branches)
	branches_refresh(&app) // a second read: the first one's result is dropped
	testing.expect_value(t, app.branches.reads, 2)
	if !testing.expect(t, br_wait(&app, br_idle)) {
		return
	}
	testing.expect_value(t, len(app.branches.worktrees), 10)

	// A worktree whose folder went after the list was read: read again on Enter, it is
	// not opened, and the list says it is missing.
	testing.expect(t, br_select(&app, "later"))
	_, gone_ok := br_sh(top, "rm -rf repo-worktrees/later")
	testing.expect(t, gone_ok)
	handle_event(&app, Key.Enter)
	testing.expect(t, br_wait(&app, br_opened))
	testing.expect(t, strings.contains(app.message, "folder is gone"), app.message)
	testing.expect_value(t, len(app.branches.open.dir), 0)
	testing.expect(t, app.branches.worktrees[br_wt(&app, "later")].missing)

	// w on a branch whose worktree has another one checked out now: not opened.
	_, ok_detach := br_sh(top, "git -C repo-worktrees/wt-a checkout -q --detach")
	testing.expect(t, ok_detach)
	testing.expect(t, br_select(&app, "feat-a", true))
	handle_event(&app, 'w')
	testing.expect(t, br_wait(&app, br_opened))
	testing.expect(t, strings.contains(app.message, "does not have feat-a checked out now"), app.message)
	testing.expect_value(t, len(app.branches.open.dir), 0)

	// Enter on a worktree, then on a branch before it was read: only the branch shows.
	testing.expect(t, br_select(&app, "pr-9"))
	handle_event(&app, Key.Enter)
	testing.expect(t, br_select(&app, "feat-b", true))
	handle_event(&app, Key.Enter)
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return len(app.branches.jobs) == 0}))
	testing.expect_value(t, len(app.branches.open.dir), 0)
	testing.expect_value(t, app.history.ref_name, "feat-b")
	history_back_to_branches(&app)

	testing.expect(t, br_select(&app, "gone", true))
	_, ok := br_sh(repo, "git branch -q -D gone")
	testing.expect(t, ok)
	handle_event(&app, Key.Enter)
	if !testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.history.loaded && !history_reading(app)})) {
		return
	}
	testing.expect_value(t, app.history.error, HISTORY_REF_GONE)
	testing.expect_value(t, len(app.history.commits), 0)
	testing.expect_value(t, len(app.history.rows), 1) // the branch's row: b goes back
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Branches)
	testing.expect_value(t, len(app.history.ref), 0)
}

// Which project of the window a worktree holds: its own folder first, then one at the
// same subfolder as this project, then another subfolder; never one inside a worktree
// nested in it.
@(test)
test_branches_session_pick :: proc(t: ^testing.T) {
	list := []Worktree_Entry{{path = "/x/repo"}, {path = "/x/repo/nested"}, {path = "/x/other"}}
	testing.expect_value(t, branches_session("/x/repo", list, {"/x/repo/nested", "/x/repo/nested/sub"}, ""), "")
	testing.expect_value(t, branches_session("/x/repo", list, {"/x/repo/nested", "/x/repo/docs", "/x/repo/sub"}, "sub/"), "/x/repo/sub")
	testing.expect_value(t, branches_session("/x/repo", list, {"/x/repo/sub", "/x/repo"}, "sub/"), "/x/repo")
	testing.expect_value(t, branches_session("/x/repo", list, {"/x/repo/docs"}, ""), "/x/repo/docs")
	testing.expect_value(t, branches_session("/x/repo", list, {"/x/repository", "/x/other"}, ""), "")
	testing.expect_value(t, branches_session("/x/repo/nested", list, {"/x/repo/sub", "/x/repo/nested/a"}, ""), "/x/repo/nested/a")
	free_all(context.temp_allocator)
}

@(private = "file")
BR_SMALL_SCRIPT :: `set -e
git init -q -b main repo
cd repo
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p sub
printf 'one\n' > sub/a.txt
git add -A
git commit -q -m 'Start'
git worktree add -q -b feat-a ../repo-worktrees/wt-a
`

// Every listed worktree's status is read, and no job runs.
@(private = "file")
br_statuses_read :: proc(app: ^App) -> bool {
	if !br_idle(app) {
		return false
	}
	for w in app.branches.worktrees {
		if !w.missing && !w.bare && (w.status == .Unknown || w.status == .Reading) {
			return false
		}
	}
	return true
}

// A file change as the watcher records it (the test stops the real watcher).
@(private = "file")
br_file_event :: proc(app: ^App, rel: string) {
	w := &app.watcher
	sync.mutex_lock(&w.mutex)
	append(&w.pending, Change{strings.clone(rel, runtime.heap_allocator()), 0})
	sync.mutex_unlock(&w.mutex)
}

// This project's worktree.
@(private = "file")
br_current :: proc(app: ^App) -> ^Branches_Worktree {
	for &w in app.branches.worktrees {
		if w.current {
			return &w
		}
	}
	return nil
}

// While the Branches tab is not shown (never opened, another sidebar tab, the sidebar
// hidden), file and Git changes start no Git read: the list and this worktree's status
// are only marked old, and showing the tab reads them once. A read that runs when the
// tab is hidden finishes, and a change during it is read on the next show. The tab
// shown without the keyboard still reads.
@(test)
test_branches_hidden_reads :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-branches-hidden-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	real, _ := br_sh(made, "pwd -P")
	top := strings.trim_space(real)
	if out, ok := br_sh(top, BR_SMALL_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	repo := fmt.tprintf("%s/repo", top)
	app: App
	app_init(&app, repo)
	defer app_destroy(&app)
	set_viewport(&app, 40, 100, 40)
	changes_set_rows(&app, 60)
	if !testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.files_done && app.watch_started})) {
		return
	}
	watcher_stop(&app.watcher) // only the events below
	b := &app.branches
	changes_and_git :: proc(app: ^App) {
		for _ in 0 ..< 3 {
			br_file_event(app, "sub/a.txt")
			sync.atomic_store(&app.watcher.git_changed, true)
			app_tick(app)
		}
	}

	// Never shown, with the Changes tab shown: Changes reads again, Branches does not.
	handle_event(&app, Key.Changes)
	before := app.changes.refreshes
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.changes.job == nil}))
	changes_and_git(&app)
	testing.expect(t, app.changes.refreshes > before, "Changes reads again")
	testing.expect_value(t, b.reads, 0)
	testing.expect_value(t, b.stat_reads, 0)
	testing.expect_value(t, len(b.jobs), 0)

	// Shown: the list and both statuses.
	handle_event(&app, Key.Branches)
	if !testing.expect(t, br_wait(&app, br_statuses_read)) {
		return
	}
	testing.expect_value(t, b.reads, 1)
	testing.expect_value(t, b.stat_reads, 2)
	if cur := br_current(&app); testing.expect(t, cur != nil) {
		testing.expect_value(t, cur.status, Branches_Status.Clean)
	}

	// Another tab: this worktree gets a local change, and many events come; none reads.
	handle_event(&app, Key.Tab)
	testing.expect(t, app.changes.shown && app.changes.tab == .Changes)
	_, wok := br_sh(repo, "printf 'two\\n' >> sub/a.txt")
	testing.expect(t, wok)
	changes_and_git(&app)
	testing.expect_value(t, b.reads, 1)
	testing.expect_value(t, b.stat_reads, 2)
	testing.expect_value(t, len(b.jobs), 0)
	testing.expect(t, b.dirty, "the list is marked old")
	testing.expect_value(t, br_current(&app).status, Branches_Status.Unknown)

	// Shown again: one list read, then each status once (not this one twice).
	handle_event(&app, Key.Branches)
	if !testing.expect(t, br_wait(&app, br_statuses_read)) {
		return
	}
	testing.expect_value(t, b.reads, 2)
	testing.expect_value(t, b.stat_reads, 4)
	testing.expect_value(t, br_current(&app).status, Branches_Status.Changes)

	// Hidden and shown with nothing changed: nothing is read.
	handle_event(&app, Key.Branches)
	testing.expect(t, !app.changes.shown)
	for _ in 0 ..< 5 {
		app_tick(&app)
	}
	handle_event(&app, Key.Branches)
	testing.expect(t, branches_shown(&app))
	for _ in 0 ..< 5 {
		app_tick(&app)
	}
	testing.expect_value(t, b.reads, 2)
	testing.expect_value(t, b.stat_reads, 4)
	testing.expect_value(t, len(b.jobs), 0)

	// A status read runs when the sidebar is hidden, and a file changes then: the read
	// finishes, its result is old, and no read starts until the tab is shown.
	_, cok := br_sh(repo, "printf 'one\\n' > sub/a.txt")
	testing.expect(t, cok)
	br_file_event(&app, "sub/a.txt")
	app_tick(&app)
	testing.expect_value(t, b.stat_reads, 5)
	testing.expect_value(t, br_current(&app).status, Branches_Status.Reading)
	handle_event(&app, Key.Branches)
	testing.expect(t, !app.changes.shown)
	br_file_event(&app, "sub/a.txt")
	app_tick(&app)
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return len(app.branches.jobs) == 0}))
	for _ in 0 ..< 5 {
		app_tick(&app)
	}
	testing.expect_value(t, b.stat_reads, 5)
	testing.expect_value(t, br_current(&app).status, Branches_Status.Unknown)
	handle_event(&app, Key.Branches)
	if !testing.expect(t, br_wait(&app, br_statuses_read)) {
		return
	}
	testing.expect_value(t, b.reads, 2)
	testing.expect_value(t, b.stat_reads, 6)
	testing.expect_value(t, br_current(&app).status, Branches_Status.Clean)

	// Shown without the keyboard: a change is read.
	handle_event(&app, Key.Escape)
	testing.expect(t, branches_shown(&app) && app.mode != .Changes)
	br_file_event(&app, "sub/a.txt")
	app_tick(&app)
	testing.expect_value(t, b.stat_reads, 7)
	testing.expect(t, br_wait(&app, br_statuses_read))
	testing.expect_value(t, br_current(&app).status, Branches_Status.Clean)
	testing.expect_value(t, b.reads, 2)
}

// Two worktrees with the same folder name are told apart by the folder above them.
@(test)
test_branches_worktree_label :: proc(t: ^testing.T) {
	ws := []Branches_Worktree{{path = "/x/repo"}, {path = "/x/a-worktrees/fix"}, {path = "/x/b-worktrees/fix"}}
	b := Branches{worktrees = ws}
	testing.expect_value(t, branches_worktree_label(&b, 0), "repo")
	testing.expect_value(t, branches_worktree_label(&b, 1), "fix (a-worktrees)")
	testing.expect_value(t, branches_worktree_label(&b, 2), "fix (b-worktrees)")
	free_all(context.temp_allocator)
}

// The help (the Space overview and the Cmd-/ list) shows what o, l, Enter, Right, and w
// do on the selected row, and follows the selection as j / k move it: one line on a
// worktree, two on a branch, and "nothing" where the keys open nothing.
@(test)
test_branches_help_follows_row :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-branches-help-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	real, _ := br_sh(made, "pwd -P")
	top := strings.trim_space(real)
	if out, ok := br_sh(top, BR_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	app: App
	app_init(&app, fmt.tprintf("%s/repo", top))
	defer app_destroy(&app)
	set_viewport(&app, 40, 100, 40)
	changes_set_rows(&app, 60)
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return app.files_done}))

	// The open keys' lines of the Space overview, "keys: does", in order.
	open_lines :: proc(app: ^App) -> string {
		handle_event(app, ' ')
		app.hint.since = time.tick_add(time.tick_now(), -KEY_HINT_DELAY)
		key_hint_tick(app)
		items := make([dynamic]Key_Overview_Item, context.temp_allocator)
		key_overview(app, &items)
		handle_event(app, Key.Escape) // ends the prefix only
		lines := make([dynamic]string, context.temp_allocator)
		for it in items {
			if strings.contains(it.keys, "Enter") || it.keys == "w" {
				append(&lines, fmt.tprintf("%s: %s", it.keys, it.does))
			}
		}
		return strings.join(lines[:], " | ", context.temp_allocator)
	}
	// The same keys' lines of the Cmd-/ list, in the view's part.
	list_lines :: proc(app: ^App) -> string {
		handle_event(app, Key.Keys)
		lines := make([dynamic]string, context.temp_allocator)
		for row in app.keys.rows[:app.keys.split] {
			if row.binding >= 0 && !BINDINGS[row.binding].chat {
				b := &BINDINGS[row.binding]
				if slice.contains(b.keys, "w") || slice.contains(b.keys, "Enter") {
					append(&lines, fmt.tprintf("%s: %s", binding_keys(b), overview_does(b.does)))
				}
			}
		}
		handle_event(app, Key.Escape)
		return strings.join(lines[:], " | ", context.temp_allocator)
	}

	// Before the list is read: no row.
	handle_event(&app, Key.Branches)
	testing.expect_value(t, branches_key_target(&app), Key_Target.Nothing_Selected)
	testing.expect_value(t, open_lines(&app), "o, l, Enter, Right, w: nothing: no worktree or branch is selected")
	if !testing.expect(t, br_wait(&app, br_idle)) {
		return
	}

	Want :: struct {
		name:   string,
		branch: bool,
		target: Key_Target,
		lines:  string,
	}
	wants := []Want {
		{"wt-a", false, .Worktree, "o, l, Enter, Right, w: open worktree"},
		{"feat-a", true, .Branch_Worktree, "o, l, Enter, Right: view commit history | w: open associated worktree"},
		{"repo", false, .Worktree_Here, "o, l, Enter, Right, w: nothing: already open as this project"},
		{"main", true, .Branch_Here, "o, l, Enter, Right: view commit history | w: nothing: its worktree is this project"},
		{"feat-b", true, .Branch, "o, l, Enter, Right: view commit history | w: nothing: no worktree has it checked out"},
		{"missing", false, .Worktree_Missing, "o, l, Enter, Right, w: nothing: its folder is gone"},
		{"pr-7", false, .Worktree_Review, "o, l, Enter, Right, w: resume its PR review"},
		{"pr-6", false, .Worktree_Review_Elsewhere, "o, l, Enter, Right, w: nothing: resume this PR review from PRs"},
		{"pr-9", false, .Worktree, "o, l, Enter, Right, w: open worktree"},
	}
	for w in wants {
		if !testing.expectf(t, br_select(&app, w.name, w.branch), "%s: not listed", w.name) {
			continue
		}
		testing.expectf(t, branches_key_target(&app) == w.target, "%s: %v", w.name, branches_key_target(&app))
		testing.expect_value(t, open_lines(&app), w.lines)
		// Cmd-/: the same lines in the view's part, and none for other rows.
		testing.expect_value(t, list_lines(&app), w.lines)
		testing.expect_value(t, key_context(&app), Key_Context.Branches)
	}

	// The filter (after its typing): the row it keeps decides.
	handle_event(&app, '/')
	for r in "feat-a" {
		handle_event(&app, r)
	}
	handle_event(&app, Key.Enter)
	testing.expect_value(t, key_context(&app), Key_Context.Branches_Filter)
	testing.expect(t, br_select(&app, "feat-a", true))
	testing.expect_value(t, open_lines(&app), "o, l, Enter, Right: view commit history | w: open associated worktree")
	testing.expect(t, br_select(&app, "wt-a"))
	testing.expect_value(t, open_lines(&app), "o, l, Enter, Right, w: open worktree")

	// The palette has no line for them (they are single keys), as before.
	handle_event(&app, Key.Palette)
	for row in app.keys.rows {
		testing.expect(t, row.binding < 0 || BINDINGS[row.binding].on == {})
	}
	handle_event(&app, Key.Escape)
	testing.expect(t, br_wait(&app, proc(app: ^App) -> bool {return len(app.branches.jobs) == 0}))
}
