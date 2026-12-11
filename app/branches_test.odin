package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import NS "core:sys/darwin/Foundation"

import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The Branches tab through the real keys, on scratch repositories: the user's project
// (with an unsaved edit), a linked worktree on a branch, and a PR review worktree zdit
// made (its marker; a bare "remote" with refs/pull/7/head behind the GitHub URL, so
// nothing goes to the network). Cmd-7 lists them; Enter on the worktree shows it as its
// own project session, the project keeps its edit; Enter on the project's worktree
// there switches back to the same session; Enter on the review resumes it at its pinned
// head, from the project; Enter on a branch shows its commits. No Git state changes.
// ZDIT_PREVIEW_DIR: the tab, and a branch's commit diff.

@(private = "file")
BRA_SCRIPT :: `set -e
git init -q --bare -b main remote.git
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
printf 'base\n' > a.txt
mkdir -p src
printf 'fn lib() {}\n' > src/lib.rs
printf 'fn parse() {}\n' > parser.rs
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start the parser'
git remote add origin https://github.com/example/widgets.git
git config url."$(cd .. && pwd)/remote.git".insteadOf https://github.com/example/widgets.git
git push -q origin main
git checkout -q -b cache
printf 'fn parse() { cached() }\n' > parser.rs
printf 'fn lib() { cached() }\n' > src/lib.rs
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git commit -q -am 'Cache the parser'
git push -q origin cache:refs/pull/7/head
git checkout -q main
git branch feat-docs
git worktree add -q ../work-worktrees/docs feat-docs
printf 'draft\n' >> ../work-worktrees/docs/a.txt
git worktree add -q --detach ../work-worktrees/pr-7 cache
printf 'zdit review worktree\npr 7\nhead %s\nremote origin\nbase %s\nrepo github.com/example/widgets\n' "$(git rev-parse cache)" "$(git rev-parse main)" > "$(git -C ../work-worktrees/pr-7 rev-parse --absolute-git-dir)/zdit-review"
`

@(private = "file")
BRA_SNAPSHOT :: `set -e
cd work
git for-each-ref --format='%(refname) %(objectname)'
git worktree list --porcelain
for d in . ../work-worktrees/docs ../work-worktrees/pr-7; do
	(cd $d && git rev-parse HEAD && (git symbolic-ref -q HEAD || echo detached) && shasum "$(git rev-parse --git-path index)" | cut -d' ' -f1 && git --no-optional-locks status --porcelain)
done
find "$(git rev-parse --git-common-dir)" ../remote.git -type f -newer ../stamp | sort
`

@(test)
test_branches_sessions :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-app-branches-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	sh :: proc(dir, script: string) -> (string, bool) {
		state, out, errout, err := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
		return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
	}
	real, _ := sh(made, "pwd -P")
	top := strings.clone(strings.trim_space(real), context.temp_allocator)
	if out, ok := sh(top, BRA_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	_, _ = sh(top, "touch stamp; sleep 1")
	before, sok := sh(top, BRA_SNAPSHOT)
	testing.expectf(t, sok, "snapshot: %s", before)
	work := fmt.tprintf("%s/work", top)
	docs := fmt.tprintf("%s/work-worktrees/docs", top)
	review := fmt.tprintf("%s/work-worktrees/pr-7", top)
	recent := fmt.tprintf("%s/recent", top)
	pinned, _ := sh(work, "git rev-parse cache")
	pinned = strings.trim_space(pinned)

	st := state_new()
	defer {
		for s in st.sessions {
			terminal_destroy(&s.term)
			if s.term.divider != nil {
				s.term.divider->release()
			}
			nav.app_destroy(&s.app)
		}
		state_free(st)
	}
	// The project is a subfolder of the main worktree: Enter on a worktree opens the
	// worktree's own folder, and coming back finds this subfolder project.
	nav.app_init(&st.app, fmt.tprintf("%s/src", work))
	nav.projects_init(&st.app, recent)
	st.term.dir = st.app.root
	st.r.gc.cell_w, st.r.gc.line_h = 16, 32
	st.layout = layout(&st.app, &st.r.gc, 1600, 800)
	origin := st.sess
	tick :: proc(st: ^State, pred: proc(st: ^State) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			prs_after(st)
			branches_after(st)
			st.layout = layout(&st.app, &st.r.gc, 1600, 800)
			if pred(st) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	esc :: proc(st: ^State) {handle_key(st, key_event("\x1b", "\x1b", 53, {}))}
	enter :: proc(st: ^State) {handle_key(st, key_event("\r", "\r", 36, {}))}
	cmd7 :: proc(st: ^State) {handle_key(st, key_event("7", "7", 26, {.Command}))}
	listed :: proc(st: ^State) -> bool {
		b := &st.app.branches
		return b.loaded && len(b.jobs) == 0 && len(b.rows) > 0
	}
	// Selects the worktree folder (or branch) `name` with g g and j, as typed.
	pick :: proc(st: ^State, name: string, branch := false) -> bool {
		type(st, "gg")
		b := &st.app.branches
		for _ in 0 ..< len(b.rows) {
			r := b.rows[b.sel]
			if branch && r.kind == .Branch && b.branches[r.index].name == name || !branch && r.kind == .Worktree && nav.project_name(b.worktrees[r.index].path) == name {
				return true
			}
			type(st, "j")
		}
		return false
	}
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done})) {
		return
	}

	// An unsaved edit in the project: switching must keep it.
	testing.expect(t, nav.open_path(&st.app, "lib.rs"))
	st.app.mode = .Normal
	type(st, "iedit ")
	esc(st)
	testing.expect(t, nav.doc_dirty(&st.app, st.app.doc))

	// Cmd-7: the Branches tab, the keyboard in it (also from the terminal).
	testing.expect_value(t, terminal_route(.Branches_Open), Terminal_Route.Navigator)
	cmd7(st)
	testing.expect_value(t, st.app.changes.tab, nav.Sidebar_Tab.Branches)
	testing.expect_value(t, st.app.mode, nav.Mode.Changes)
	if !testing.expect(t, tick(st, listed)) {
		return
	}
	testing.expect_value(t, len(st.app.branches.worktrees), 3)
	tick(st, proc(st: ^State) -> bool {
		for w in st.app.branches.worktrees {
			if w.status == .Unknown || w.status == .Reading {
				return false
			}
		}
		return true
	})

	// One row per item: the headers and 3 worktrees, then the headers and 3 branches.
	b := &st.app.branches
	testing.expect_value(t, len(b.rows), 2 + 3 + 3)
	for r in b.rows {
		testing.expect(t, r.kind == .Header || r.kind == .Worktree || r.kind == .Branch)
	}
	// A press hits the row drawn there, at the default and at the narrowest width.
	for cols in ([]int{0, nav.CHANGES_PANE_MIN}) {
		st.app.changes.cols = cols
		st.layout = layout(&st.app, &st.r.gc, 1600, 800)
		l := st.layout
		x := l.pane[0] + l.pane[2] / 2
		for i in 0 ..< len(b.rows) {
			y := st.r.gc.line_h + (i - b.scroll) * st.r.gc.line_h + st.r.gc.line_h / 2
			testing.expectf(t, changes_row_at(&st.app, &st.r.gc, l, x, y) == i, "cols %d: row %d not hit", cols, i)
		}
	}
	st.app.changes.cols = 0
	st.layout = layout(&st.app, &st.r.gc, 1600, 800)
	// The details are in the status bar: j to a worktree says its path, branch, and status.
	testing.expect(t, pick(st, "work"))
	type(st, "j")
	testing.expect(t, strings.contains(st.app.message, "docs · branch feat-docs") && strings.contains(st.app.message, "local changes"), st.app.message)
	type(st, "j")
	testing.expect(t, strings.contains(st.app.message, "detached at") && strings.contains(st.app.message, "PR #7 review"), st.app.message)
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		testing.expect(t, pick(st, "docs"))
		type(st, "k")
		type(st, "j") // its details in the status bar
		branches_png(t, st, fmt.tprintf("%s/branches-tab.png", d))
		st.app.changes.cols = nav.CHANGES_PANE_MIN + 4
		st.layout = layout(&st.app, &st.r.gc, 1600, 800)
		branches_png(t, st, fmt.tprintf("%s/branches-tab-narrow.png", d))
		st.app.changes.cols = 0
		st.layout = layout(&st.app, &st.r.gc, 1600, 800)
	}

	// A click on the docs worktree, as Enter: its own session; the project keeps its edit.
	{
		i := -1
		for r, k in b.rows {
			if r.kind == .Worktree && nav.project_name(b.worktrees[r.index].path) == "docs" {
				i = k
			}
		}
		l := st.layout
		y := st.r.gc.line_h + (i - b.scroll) * st.r.gc.line_h + st.r.gc.line_h / 2
		testing.expect(t, changes_pane_mouse_down(st, l.pane[0] + l.pane[2] / 2, y, 1))
	}
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.sess != st.sessions[0]})) {
		return
	}
	wt := st.sess
	testing.expect_value(t, wt.app.root, docs)
	testing.expect(t, strings.contains(st.app.message, "worktree docs"), st.app.message)
	testing.expect_value(t, len(nav.edit_dirty_paths(&origin.app)), 1)
	testing.expect_value(t, len(st.sessions), 2)
	// An edit there too.
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done}))
	testing.expect(t, nav.open_path(&st.app, "a.txt"))
	st.app.mode = .Normal
	type(st, "ixx")
	esc(st)

	// From the docs worktree, Enter on the project's worktree: the same session again.
	cmd7(st)
	if !testing.expect(t, tick(st, listed)) {
		return
	}
	cur := st.app.branches.worktrees[1]
	testing.expect(t, cur.current && project_name_is(cur.path, "docs"), "the docs worktree is current there")
	testing.expect(t, pick(st, "work"))
	enter(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.sess == st.sessions[0]}))
	testing.expect(t, st.sess == origin)
	testing.expect_value(t, len(st.sessions), 2)
	testing.expect_value(t, len(nav.edit_dirty_paths(&origin.app)), 1)
	testing.expect_value(t, len(nav.edit_dirty_paths(&wt.app)), 1)

	// Enter on the review worktree: the review resumes at its pinned head, from here.
	cmd7(st)
	if st.app.mode != .Changes {
		cmd7(st)
	}
	if !testing.expect(t, tick(st, listed)) {
		return
	}
	testing.expect(t, pick(st, "pr-7"))
	enter(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.review.on})) {
		return
	}
	rv := &st.app.prs.review
	testing.expect_value(t, st.app.root, review)
	testing.expect_value(t, rv.number, 7)
	testing.expect_value(t, rv.pinned, pinned)
	testing.expect_value(t, rv.origin, fmt.tprintf("%s/src", work))
	testing.expect_value(t, rv.remote, "origin")
	testing.expect_value(t, len(st.sessions), 3)
	list, _ := os.read_entire_file(recent, context.temp_allocator)
	testing.expect(t, !strings.contains(string(list), "pr-7"), "the review is in the recent list")
	// Its head on the remote (git ls-remote through the insteadOf URL): the same, no move.
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(st.app.prs.review.remote_head) > 0}))
	testing.expect_value(t, st.app.prs.review.remote_head, pinned)

	// Back to the project from the review's Branches tab.
	cmd7(st)
	if !testing.expect(t, tick(st, listed)) {
		return
	}
	testing.expect(t, pick(st, "work"))
	enter(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.sess == st.sessions[0]}))
	testing.expect_value(t, len(nav.edit_dirty_paths(&st.app)), 1)

	// Enter on a branch: its commits in History (read-only), a file's diff.
	cmd7(st)
	if st.app.mode != .Changes {
		cmd7(st)
	}
	if !testing.expect(t, tick(st, listed)) {
		return
	}
	testing.expect(t, pick(st, "cache", true))
	enter(st)
	testing.expect_value(t, st.app.changes.tab, nav.Sidebar_Tab.History)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.history.loaded && len(st.app.history.commits) > 0})) {
		return
	}
	testing.expect_value(t, st.app.history.commits[0].subject, "Cache the parser")
	enter(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.history.commits[0].hash in st.app.history.files}))
	type(st, "j")
	enter(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {v := nav.diff_view_shown(&st.app); return v != nil && v.loaded}))
	type(st, "ds")
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		nav.focus_changes(&st.app)
		branches_png(t, st, fmt.tprintf("%s/branches-history-split.png", d))
	}
	testing.expect_value(t, len(nav.edit_dirty_paths(&st.app)), 1)

	for s in st.sessions {
		for i := 0; i < 500 && (len(s.app.branches.jobs) > 0 || len(s.app.history.jobs) > 0 || len(s.app.prs.jobs) > 0); i += 1 {
			nav.app_tick(&s.app)
			time.sleep(2 * time.Millisecond)
		}
	}
	after, _ := sh(top, BRA_SNAPSHOT)
	testing.expect_value(t, after, before)
}

@(private = "file")
project_name_is :: proc(path, name: string) -> bool {
	return nav.project_name(path) == name
}

@(private = "file")
branches_png :: proc(t: ^testing.T, st: ^State, path: string) {
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		return
	}
	r: Renderer
	if !renderer_init(&r, device) {
		return
	}
	saved := st.r
	st.r = r
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	for i := 0; i < 500 && st.app.doc != nil && nav.doc_spans(st.app.doc) == nil; i += 1 {
		nav.app_tick(&st.app)
		time.sleep(5 * time.Millisecond)
	}
	offscreen_png(t, st, 1600, 800, path)
	delete(st.r.insts)
	st.r = saved
}

// Two repositories, alpha (example/widgets) and beta (example/gadgets), each with a PR
// #7 review worktree zdit made, and a PR source that answers each with its own PR #7.
// Each review opens with its own repository, title, and overview, side by side. Then
// beta's marker is changed to name alpha's repository through a second remote: the beta
// review session that is open is left as it is (not reused for another repository's
// PR #7), and once it is closed the new review gets no overview of beta's PR #7.
@(private = "file")
IDENT_SCRIPT :: `set -e
top=$(pwd)
for n in alpha beta; do
	repo=widgets
	[ $n = beta ] && repo=gadgets
	git init -q --bare -b main $n-remote.git
	git init -q -b main $n
	cd $n
	git config user.email t@example.com
	git config user.name T
	git config commit.gpgsign false
	printf '%s\n' $n > a.txt
	git add -A
	git commit -q -m "Start $n"
	git remote add origin https://github.com/example/$repo.git
	git config url."$top/$n-remote.git".insteadOf https://github.com/example/$repo.git
	git push -q origin main
	git checkout -q -b seven
	printf '%s seven\n' $n > a.txt
	git commit -q -am "$n seven"
	git push -q origin seven:refs/pull/7/head
	git checkout -q main
	git worktree add -q --detach ../$n-worktrees/pr-7 seven
	printf 'zdit review worktree\npr 7\nhead %s\nremote origin\nbase %s\nrepo github.com/example/%s\n' "$(git rev-parse seven)" "$(git rev-parse main)" $repo > "$(git -C ../$n-worktrees/pr-7 rev-parse --absolute-git-dir)/zdit-review"
	cd ..
done
`

@(private = "file")
Ident_Fixture :: struct {
	heads: [2]string, // alpha's PR #7 head, beta's
}

@(private = "file")
ident_source :: proc(f: ^Ident_Fixture) -> nav.Prs_Source {
	return {
		data = f,
		list = proc(data: rawptr, call: nav.Prs_Call, a: runtime.Allocator) -> (nav.Prs_List, string) {
			f := (^Ident_Fixture)(data)
			beta := strings.contains(call.root, "/beta")
			prs := make([]nav.Prs_Item, 1, a)
			prs[0] = {group = .Other, number = 7, title = "Beta seven" if beta else "Alpha seven", author = "ana", state = "OPEN", updated_at = "2026-12-03T10:00:00Z", head_ref = "seven", base_ref = "main", head_oid = f.heads[1] if beta else f.heads[0]}
			return {repo = "example/gadgets" if beta else "example/widgets", prs = prs}, ""
		},
		detail = proc(data: rawptr, call: nav.Prs_Call, number: int, a: runtime.Allocator) -> (nav.Prs_Detail, string) {
			f := (^Ident_Fixture)(data)
			beta := strings.contains(call.root, "/beta")
			return {
				summary = {group = .Other, number = number, title = "Beta seven" if beta else "Alpha seven", author = "ana", state = "OPEN", updated_at = "2026-12-03T10:00:00Z", head_ref = "seven", base_ref = "main", head_oid = f.heads[1] if beta else f.heads[0]},
				created_at = "2026-12-01T09:00:00Z",
				body = "Beta body: gadgets." if beta else "Alpha body: widgets.",
			}, ""
		},
	}
}

@(test)
test_branches_review_identity :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-app-ident-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	sh :: proc(dir, script: string) -> (string, bool) {
		state, out, errout, err := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
		return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
	}
	real, _ := sh(made, "pwd -P")
	top := strings.clone(strings.trim_space(real), context.temp_allocator)
	if out, ok := sh(top, IDENT_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	alpha, beta := fmt.tprintf("%s/alpha", top), fmt.tprintf("%s/beta", top)
	alpha_pr, beta_pr := fmt.tprintf("%s/alpha-worktrees/pr-7", top), fmt.tprintf("%s/beta-worktrees/pr-7", top)
	ha, _ := sh(alpha, "git rev-parse seven")
	hb, _ := sh(beta, "git rev-parse seven")
	f := Ident_Fixture{heads = {strings.trim_space(ha), strings.trim_space(hb)}}

	st := state_new()
	defer {
		for s in st.sessions {
			terminal_destroy(&s.term)
			if s.term.divider != nil {
				s.term.divider->release()
			}
			nav.app_destroy(&s.app)
		}
		state_free(st)
	}
	nav.app_init(&st.app, alpha)
	nav.projects_init(&st.app, fmt.tprintf("%s/recent", top))
	st.app.prs.source = ident_source(&f)
	st.term.dir = st.app.root
	st.r.gc.cell_w, st.r.gc.line_h = 16, 32
	st.layout = layout(&st.app, &st.r.gc, 1600, 800)
	tick :: proc(st: ^State, pred: proc(st: ^State) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			prs_after(st)
			branches_after(st)
			if pred(st) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	key :: proc(st: ^State, s: string, code: u16 = 0, flags: NS.EventModifierFlags = {}) {handle_key(st, key_event(s, s, code, flags))}
	// The PRs tab read, PR #7's overview shown, then the Branches tab's pr-7 entered.
	overview_then_review :: proc(t: ^testing.T, st: ^State, tick: proc(st: ^State, pred: proc(st: ^State) -> bool) -> bool) -> bool {
		key(st, "8", 28, {.Command})
		if !tick(st, proc(st: ^State) -> bool {return st.app.prs.loaded && len(st.app.prs.rows) > 0}) {
			return false
		}
		key(st, "\r", 36)
		if !tick(st, proc(st: ^State) -> bool {return nav.prs_doc_number(&st.app, st.app.doc) == 7}) {
			return false
		}
		return enter_review(t, st, tick)
	}
	enter_review :: proc(t: ^testing.T, st: ^State, tick: proc(st: ^State, pred: proc(st: ^State) -> bool) -> bool) -> bool {
		key(st, "7", 26, {.Command})
		if st.app.mode != .Changes || st.app.changes.tab != .Branches {
			key(st, "7", 26, {.Command})
		}
		if !tick(st, proc(st: ^State) -> bool {return st.app.branches.loaded && len(st.app.branches.jobs) == 0}) {
			return false
		}
		b := &st.app.branches
		key(st, "g")
		key(st, "g")
		for _ in 0 ..< len(b.rows) {
			r := b.rows[b.sel]
			if r.kind == .Worktree && nav.project_name(b.worktrees[r.index].path) == "pr-7" {
				break
			}
			key(st, "j")
		}
		key(st, "\r", 36)
		return tick(st, proc(st: ^State) -> bool {return st.app.branches.opening == 0 && st.app.prs.request.kind == .None})
	}
	overview_of :: proc(s: ^Session) -> string {
		d := s.app.prs.docs[7] or_else nil
		return string(d.text) if d != nil else ""
	}
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done})) {
		return
	}

	// Alpha's PR #7: its own repository, title, and overview.
	if !testing.expect(t, overview_then_review(t, st, tick)) {
		return
	}
	ra := st.sess
	testing.expect_value(t, ra.app.root, alpha_pr)
	testing.expect(t, ra.app.prs.review.on && ra.app.prs.review.repo.name == "widgets", "alpha's review")
	testing.expect_value(t, ra.app.prs.review.title, "Alpha seven")
	testing.expect_value(t, ra.app.prs.review.pinned, f.heads[0])
	testing.expect(t, strings.contains(overview_of(ra), "Alpha body"), overview_of(ra))

	// Beta's PR #7, while alpha's stays open: its own, nothing of alpha's.
	project_open_here(st, beta)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done})) {
		return
	}
	beta_origin := st.sess
	if !testing.expect(t, overview_then_review(t, st, tick)) {
		return
	}
	rb := st.sess
	testing.expect(t, rb != ra)
	testing.expect_value(t, rb.app.root, beta_pr)
	testing.expect(t, rb.app.prs.review.on && rb.app.prs.review.repo.name == "gadgets", "beta's review")
	testing.expect_value(t, rb.app.prs.review.title, "Beta seven")
	testing.expect_value(t, rb.app.prs.review.pinned, f.heads[1])
	testing.expect(t, strings.contains(overview_of(rb), "Beta body") && !strings.contains(overview_of(rb), "Alpha"), overview_of(rb))
	testing.expect(t, ra.app.prs.review.repo.name == "widgets" && strings.contains(overview_of(ra), "Alpha body"), "alpha's review changed")
	testing.expect_value(t, len(st.sessions), 4)

	// Beta's marker now names alpha's repository (through a second remote): the open
	// beta review is not reused for it, and stays as it was.
	if out, ok := sh(beta, `git remote add upstream https://github.com/example/widgets.git
git config url."$(cd .. && pwd)/alpha-remote.git".insteadOf https://github.com/example/widgets.git
printf 'zdit review worktree\npr 7\nhead %s\nremote upstream\nbase %s\nrepo github.com/example/widgets\n' "$(git rev-parse seven)" "$(git rev-parse main)" > "$(git -C ../beta-worktrees/pr-7 rev-parse --absolute-git-dir)/zdit-review"`); !testing.expectf(t, ok, "marker: %s", out) {
		return
	}
	session_activate(st, beta_origin)
	if !testing.expect(t, enter_review(t, st, tick)) {
		return
	}
	testing.expect(t, st.sess == beta_origin, "switched to a review of another repository")
	testing.expect(t, strings.contains(st.app.message, "stays as it is"), st.app.message)
	testing.expect(t, rb.app.prs.review.repo.name == "gadgets" && rb.app.prs.review.title == "Beta seven", "the open review was changed")
	testing.expect_value(t, len(st.sessions), 4)

	// Closed, it opens again as alpha's repository's PR #7: beta's PR #7 overview, read
	// here for gadgets, is not given to it, nor its title.
	testing.expect(t, project_close(st, beta_pr))
	session_activate(st, beta_origin)
	if !testing.expect(t, enter_review(t, st, tick)) {
		return
	}
	rc := st.sess
	testing.expect_value(t, rc.app.root, beta_pr)
	testing.expect(t, rc.app.prs.review.on && rc.app.prs.review.repo.name == "widgets", "the marker's repository")
	testing.expect_value(t, rc.app.prs.review.remote, "upstream")
	testing.expect_value(t, rc.app.prs.review.title, "")
	testing.expect_value(t, overview_of(rc), "")
	testing.expect(t, strings.contains(overview_of(beta_origin), "Beta body"), "beta's own overview")
	for s in st.sessions {
		for i := 0; i < 500 && (len(s.app.branches.jobs) > 0 || len(s.app.prs.jobs) > 0); i += 1 {
			nav.app_tick(&s.app)
			time.sleep(2 * time.Millisecond)
		}
	}
}
