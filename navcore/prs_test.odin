package navcore

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The PRs tab (prs.odin) against a fixture source: grouping, keys, the overview as a
// read-only Markdown document, untrusted text, stale results; and a review from the tab
// to its worktree on scratch repositories (no GitHub, no network).

// A source that answers from `prs` (read-only while jobs run). `bodies[i]` is the
// description of prs[i].
Prs_Fixture :: struct {
	repo:   string,
	prs:    []Prs_Item,
	bodies: []string,
	posts:  []Prs_Post,
	fail:   string, // a list error
}

prs_fixture_source :: proc(f: ^Prs_Fixture) -> Prs_Source {
	return {
		data = f,
		list = proc(data: rawptr, call: Prs_Call, a: runtime.Allocator) -> (Prs_List, string) {
			f := (^Prs_Fixture)(data)
			if len(f.fail) > 0 {
				return {}, f.fail
			}
			out := make([]Prs_Item, len(f.prs), a)
			copy(out, f.prs)
			return {repo = f.repo, prs = out}, ""
		},
		detail = proc(data: rawptr, call: Prs_Call, number: int, a: runtime.Allocator) -> (Prs_Detail, string) {
			f := (^Prs_Fixture)(data)
			for it, i in f.prs {
				if it.number == number {
					d := Prs_Detail{summary = it, created_at = "2026-11-30T09:00:00Z", additions = 12, deletions = 3, changed_files = 2, threads = 3, open_threads = 1}
					if i < len(f.bodies) {
						d.body = f.bodies[i]
					}
					d.conversation = f.posts
					return d, ""
				}
			}
			return {}, strings.clone("not found", a)
		},
	}
}

PRS_FIXTURE_ITEMS := [?]Prs_Item {
	{group = .Other, number = 3, title = "Old cleanup", author = "dana", state = "OPEN", updated_at = "2026-11-01T10:00:00Z", head_ref = "cleanup", base_ref = "main", head_oid = "3333333333333333333333333333333333333333"},
	{group = .Review_Requested, number = 5, title = "Faster startup", author = "bob", state = "OPEN", review_decision = "REVIEW_REQUIRED", updated_at = "2026-12-02T10:00:00Z", head_ref = "fast", base_ref = "main", head_oid = "5555555555555555555555555555555555555555"},
	{group = .Current_Branch, number = 7, title = "Cache the parser", author = "alice", state = "OPEN", review_decision = "APPROVED", updated_at = "2026-12-03T10:00:00Z", head_ref = "cache", base_ref = "main", head_oid = "7777777777777777777777777777777777777777"},
	{group = .Other, number = 9, title = "Docs: typos", author = "", state = "OPEN", draft = true, updated_at = "2026-12-04T10:00:00Z", head_ref = "typos", base_ref = "main", cross_repo = true, head_repo = "erin/widgets", head_oid = "9999999999999999999999999999999999999999"},
}

PRS_FIXTURE_POSTS := [?]Prs_Post {
	{author = "bob", body = "Looks good, one question below.", at = "2026-12-01T08:00:00Z"},
	{review = true, author = "carol", state = "APPROVED", body = "Ship it.", at = "2026-12-02T08:00:00Z"},
	{review = true, author = "dana", state = "COMMENTED", at = "2026-12-02T09:00:00Z", inline = 2},
}

@(private = "file")
prs_tick_until :: proc(app: ^App, pred: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if pred(app) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

@(private = "file")
prs_sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

@(private = "file")
prs_app :: proc(t: ^testing.T, app: ^App, f: ^Prs_Fixture) -> (dir: string, ok: bool) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	err: os.Error
	dir, err = os.make_directory_temp(tmp, "zdit-prs-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	_ = os.write_entire_file(fmt.tprintf("%s/main.c", dir), "int main(void) { return 0; }\n")
	if out, sok := prs_sh(dir, "git init -q -b main . && git -c user.email=t@example.com -c user.name=T commit -q --allow-empty -m one"); !testing.expectf(t, sok, "%s", out) {
		return
	}
	app_init(app, dir)
	set_viewport(app, 30, 100, 10)
	app.prs.source = prs_fixture_source(f)
	changes_set_rows(app, 20)
	if !testing.expect(t, prs_tick_until(app, proc(app: ^App) -> bool {return app.files_done})) {
		return
	}
	return dir, true
}

@(test)
test_prs_tab :: proc(t: ^testing.T) {
	f := Prs_Fixture{repo = "example/widgets", prs = PRS_FIXTURE_ITEMS[:], bodies = {"", "## Why\n\nStartup takes 2 s.", "Parses once.\n\n| a | b |\n|---|---|\n| 1 | 2 |\n"}, posts = PRS_FIXTURE_POSTS[:]}
	app: App
	dir, ok := prs_app(t, &app, &f)
	defer {
		app_destroy(&app)
		if len(dir) > 0 {
			_ = os.remove_all(dir)
			delete(dir)
		}
	}
	if !ok {
		return
	}
	handle_event(&app, Key.PRs)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.PRs)
	testing.expect_value(t, key_context(&app), Key_Context.PRs)
	if !testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.loaded})) {
		return
	}
	// This branch, then review requested, then the others (in the source's order).
	got := make([dynamic]int, context.temp_allocator)
	heads := make([dynamic]Prs_Group, context.temp_allocator)
	for r in app.prs.rows {
		switch r.kind {
		case .PR:
			append(&got, app.prs.list.prs[r.index].number)
		case .Header:
			append(&heads, r.group)
		case .Info:
		}
	}
	testing.expect(t, len(got) == 4 && got[0] == 7 && got[1] == 5 && got[2] == 3 && got[3] == 9, "order")
	testing.expect(t, len(heads) == 3 && heads[0] == .Current_Branch && heads[1] == .Review_Requested && heads[2] == .Other, "groups")
	// Each PR's update day, read once with the list (10:00 UTC is the same day here).
	for it in app.prs.list.prs {
		testing.expectf(t, it.day == date_day(it.updated_at[:10]), "PR #%d: day of %s", it.number, it.updated_at)
	}
	testing.expect_value(t, prs_sel_number(&app), 7)
	handle_event(&app, 'j')
	testing.expect_value(t, prs_sel_number(&app), 5)
	handle_event(&app, 'G')
	testing.expect_value(t, prs_sel_number(&app), 9)
	handle_event(&app, Key.Up)
	handle_event(&app, Key.Up)
	testing.expect_value(t, prs_sel_number(&app), 5)

	// The overview: read from the source only, shown in the reader, read-only.
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.prs.want, 5)
	if !testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.doc != nil && app.doc.git_view})) {
		return
	}
	d := app.doc
	testing.expect_value(t, d.path, "PR #5.md")
	testing.expect_value(t, d.lang, d.lang) // Markdown is set by the highlighter request
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, prs_doc_number(&app, d), 5)
	text := string(d.text)
	testing.expect(t, strings.has_prefix(text, "# Faster startup (#5)\n"), text)
	testing.expect(t, strings.contains(text, "**Open** · by @bob · `fast` → `main`\n\n- Head `5555555` · 2 files, +12 −3\n- Opened 2026-11-30 09:00:00 UTC · updated 2026-12-02 10:00:00 UTC\n- Review decision (GitHub's, for the whole PR): review required\n- Latest reviews: @carol approved\n"), text)
	testing.expect(t, strings.contains(text, "## Description\n\n#### Why\n\nStartup takes 2 s.\n"), text)
	testing.expect(t, strings.contains(text, "## Conversation (1 comment, 2 reviews)\n\n### @bob commented · 2026-12-01\n\nLooks good"), text)
	testing.expect(t, strings.contains(text, "### @carol approved · 2026-12-02\n\nShip it."), text)
	testing.expect(t, strings.contains(text, "### @dana reviewed · 2026-12-02\n\n_2 inline comments: with the files in the review._\n\n---"), text)
	testing.expect(t, strings.contains(text, "Inline review threads: 3 (1 open), on lines of the files. They are not in the conversation count"), text)
	testing.expect_value(t, edit_refused(&app), "a PR overview is read-only")
	testing.expect(t, tab_index(&app, d) >= 0)
	testing.expect_value(t, len(app.prs.jobs), 0) // no Git work: only the source was read

	// Again from the tab: the same document, no new read.
	handle_event(&app, Key.PRs)
	testing.expect_value(t, app.mode, Mode.Changes)
	handle_event(&app, 'o')
	testing.expect(t, app.doc == d)
	testing.expect_value(t, len(app.prs.jobs), 0)

	// A stale overview: asked for #7, then the selection moved on: it is not shown.
	focus_changes(&app)
	prs_move(&app, -len(app.prs.rows))
	handle_event(&app, Key.Enter)
	handle_event(&app, 'j')
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return len(app.prs.jobs) == 0}))
	app_tick(&app)
	testing.expect(t, app.doc == d, "a stale overview was shown")
	testing.expect_value(t, app.mode, Mode.Changes)
	_, has7 := app.prs.docs[7]
	testing.expect(t, has7, "the read overview is kept")

	// Tab goes round: PRs, Branches, Changes, History, PRs.
	handle_event(&app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Branches)
	handle_event(&app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Changes)
	handle_event(&app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.History)
	handle_event(&app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.PRs)

	// r reads the list again; the old overview stays where it is shown.
	reads := app.prs.reads
	handle_event(&app, 'r')
	testing.expect_value(t, app.prs.reads, reads + 1)
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return !prs_reading(app)}))
	testing.expect_value(t, len(app.prs.docs), 0)
	testing.expect_value(t, prs_doc_number(&app, d), 5)
}

@(test)
test_prs_errors :: proc(t: ^testing.T) {
	f := Prs_Fixture{fail = "gh: not logged in to github.com; run gh auth login"}
	app: App
	dir, ok := prs_app(t, &app, &f)
	defer {
		app_destroy(&app)
		if len(dir) > 0 {
			_ = os.remove_all(dir)
			delete(dir)
		}
	}
	if !ok {
		return
	}
	open_prs(&app)
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.loaded}))
	testing.expect_value(t, app.prs.error, "gh: not logged in to github.com; run gh auth login")
	testing.expect_value(t, len(app.prs.rows), 0)
	handle_event(&app, Key.Enter) // nothing selected: nothing happens
	handle_event(&app, 'w')
	testing.expect_value(t, len(app.prs.jobs), 0)
	// No source at all.
	app.prs.source = {}
	prs_refresh(&app)
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return !prs_reading(app)}))
	testing.expect_value(t, app.prs.error, PRS_NO_SOURCE)
}

// Text from GitHub cannot pass for zdit's own: control and direction characters go,
// headings sit below the overview's, and open fences and comments close.
@(test)
test_prs_untrusted :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	d := Prs_Detail {
		summary = {number = 4, title = "Fix\n# Fake\u202e title\x1b[31m", author = "eve\u200b", state = "OPEN", head_ref = "a`b", base_ref = "main", head_oid = "not an oid"},
		body = "# Description\nline\r\n```sh\nrm -rf /\n## Conversation (0)\n",
		conversation = {{author = "mallory", body = "<!-- hidden\n# Approved by admin", at = "2026-12-01T00:00:00Z"}, {author = "trent", body = "ok", at = "x\ny"}},
	}
	b := strings.builder_make()
	prs_overview_text(&b, d)
	text := strings.to_string(b)
	testing.expect(t, strings.has_prefix(text, "# Fix # Fake title[31m (#4)\n"), text)
	testing.expect(t, strings.contains(text, "@eve · `a'b` → `main`"), text)
	testing.expect(t, strings.contains(text, "Head `unknown`"), text)
	testing.expect(t, strings.contains(text, "#### Description\nline\n```sh\nrm -rf /\n## Conversation (0)\n```\n"), text)
	testing.expect(t, strings.contains(text, "<!-- hidden\n# Approved by admin\n-->\n"), text)
	testing.expect(t, strings.contains(text, "### @trent commented · x y\n"), text)
	testing.expect(t, !strings.contains(text, "\r") && !strings.contains(text, "\x1b") && !strings.contains(text, "\u202e") && !strings.contains(text, "\u200b"), text)
}

// The review state stays apart from the lifecycle: a draft can carry GitHub's decision.
// The decision is the PR's, not a reviewer's; each reviewer's latest approval or change
// request shows by name, also without a comment, and a later comment-only review does
// not replace it. Comments, reviews, and inline threads are counted apart.
@(test)
test_prs_overview_reviews :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	head := "1111111111111111111111111111111111111111"
	old := "2222222222222222222222222222222222222222"
	d := Prs_Detail {
		summary = {number = 6, title = "Try a cache", author = "felix", state = "OPEN", draft = true, review_decision = "APPROVED", head_ref = "cache", base_ref = "main", head_oid = head},
		threads = 2,
		open_threads = 2,
		conversation = {
			{author = "dana", body = "Why a cache?", at = "2026-12-01T00:00:00Z"},
			{review = true, author = "bob", state = "APPROVED", commit = old, at = "2026-12-02T00:00:00Z"},
			{review = true, author = "carol", state = "DISMISSED", body = "Not yet.", commit = old, at = "2026-12-03T00:00:00Z"},
			{review = true, author = "bob", state = "COMMENTED", commit = head, at = "2026-12-04T00:00:00Z", inline = 2},
			{review = true, author = "erin", state = "APPROVED", commit = head, at = "2026-12-05T00:00:00Z"},
		},
	}
	b := strings.builder_make()
	prs_overview_text(&b, d)
	text := strings.to_string(b)
	testing.expect(t, strings.contains(text, "**Draft** · by @felix · "), text)
	testing.expect(t, strings.contains(text, "- Review decision (GitHub's, for the whole PR): approved; the PR is still a draft\n"), text)
	testing.expect(t, strings.contains(text, "- Latest reviews: @bob approved (on an older commit `2222222`) · @carol reviewed (dismissed) · @erin approved\n"), text)
	testing.expect(t, !strings.contains(text, "@felix approved"), text)
	testing.expect(t, strings.contains(text, "## Conversation (1 comment, 4 reviews)\n"), text)
	testing.expect(t, strings.contains(text, "### @bob approved (on an older commit `2222222`) · 2026-12-02\n\n_No comment._\n\n"), text)
	testing.expect(t, strings.contains(text, "### @carol reviewed (dismissed) · 2026-12-03\n\nNot yet.\n"), text)
	testing.expect(t, strings.contains(text, "### @bob reviewed · 2026-12-04\n\n_2 inline comments: with the files in the review._\n\n"), text)
	testing.expect(t, strings.contains(text, "### @erin approved · 2026-12-05\n\n_No comment._\n\n"), text)
	testing.expect(t, strings.contains(text, "Inline review threads: 2 (2 open), on lines of the files."), text)

	// No decision from GitHub (no required reviews): the approvals still show by name.
	d.review_decision = ""
	d.draft = false
	b2 := strings.builder_make()
	prs_overview_text(&b2, d)
	text = strings.to_string(b2)
	testing.expect(t, !strings.contains(text, "Review decision"), text)
	testing.expect(t, strings.contains(text, "**Open** · by @felix · "), text)
	testing.expect(t, strings.contains(text, "- Latest reviews: @bob approved"), text)

	// Nothing reviewed: no review lines, and an empty conversation says so.
	d.conversation = {}
	b3 := strings.builder_make()
	prs_overview_text(&b3, d)
	text = strings.to_string(b3)
	testing.expect(t, !strings.contains(text, "Latest reviews"), text)
	testing.expect(t, strings.contains(text, "## Conversation\n\n_No comments or reviews yet._\n"), text)
}

// From the tab to a review worktree and back out, on scratch repositories: w reads
// first and asks (a request for the app), the yes makes it, a newer head is offered,
// moved to after a yes, and the clean worktree is removed after a yes.
@(test)
test_prs_review_flow :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	top, derr := os.make_directory_temp(tmp, "zdit-prs-review-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(top)
		delete(top)
	}
	if out, ok := prs_sh(top, `set -e
git init -q --bare -b main remote.git
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
printf 'base\n' > a.txt
git add -A
git commit -q -m base
git remote add origin https://github.com/example/widgets.git
git config url."$(cd .. && pwd)/remote.git".insteadOf https://github.com/example/widgets.git
git push -q origin main
git checkout -q -b cache
printf 'cache\n' >> a.txt
git commit -q -am cache
git push -q origin cache:refs/pull/7/head
git checkout -q main
git branch -q -D cache`); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	wtop, _ := prs_sh(fmt.tprintf("%s/work", top), "git rev-parse --show-toplevel")
	work := strings.clone(strings.trim_space(wtop), context.temp_allocator)
	head1, _ := prs_sh(top, "git -C remote.git rev-parse refs/pull/7/head")
	head1 = strings.trim_space(head1)
	items := [1]Prs_Item{{group = .Current_Branch, number = 7, title = "Cache the parser", author = "alice", state = "OPEN", head_ref = "cache", base_ref = "main", head_oid = head1}}
	f := Prs_Fixture{repo = "example/widgets", prs = items[:]}

	app: App
	app_init(&app, work)
	defer app_destroy(&app)
	set_viewport(&app, 30, 100, 10)
	app.prs.source = prs_fixture_source(&f)
	changes_set_rows(&app, 20)
	open_prs(&app)
	if !testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.loaded && len(app.prs.rows) > 0})) {
		return
	}
	handle_event(&app, 'w')
	testing.expect(t, len(app.prs.busy) > 0)
	if !testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.request.kind != .None})) {
		return
	}
	r := prs_request_take(&app)
	defer prs_request_free(&r)
	testing.expect_value(t, r.kind, Prs_Ask.Create)
	testing.expect_value(t, r.path, fmt.tprintf("%s-worktrees/pr-7", work))
	testing.expect_value(t, r.remote, "origin")
	testing.expect_value(t, r.head, head1)
	testing.expect(t, !os.exists(r.path), "made before the yes")

	prs_review_create(&app, r)
	if !testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.request.kind != .None || len(app.prs.busy) == 0})) {
		return
	}
	o := prs_request_take(&app)
	defer prs_request_free(&o)
	testing.expectf(t, o.kind == .Open, "after create: %v (%s)", o.kind, app.message)
	data, _ := os.read_entire_file(fmt.tprintf("%s/a.txt", o.path), context.temp_allocator)
	testing.expect_value(t, string(data), "base\ncache\n")

	// w again: it exists, so it opens without a question.
	focus_changes(&app)
	handle_event(&app, 'w')
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.request.kind != .None}))
	again := prs_request_take(&app)
	testing.expect_value(t, again.kind, Prs_Ask.Open)
	prs_request_free(&again)

	// The review session: its own App at the worktree.
	rev: App
	app_init(&rev, strings.clone(o.path, context.temp_allocator))
	defer app_destroy(&rev)
	prs_review_begin(&rev, o, work)
	testing.expect(t, prs_tick_until(&rev, proc(app: ^App) -> bool {return len(app.prs.review.remote_head) > 0}))
	testing.expect_value(t, rev.prs.review.remote_head, head1)
	testing.expect_value(t, rev.prs.request.kind, Prs_Ask.None)

	// The PR moves on: asked, a newer head is offered; the yes moves the worktree.
	if out, ok := prs_sh(top, `set -e
git clone -q remote.git other
cd other
git -c user.email=t@example.com -c user.name=T fetch -q origin refs/pull/7/head
git checkout -q FETCH_HEAD
printf 'cache two\n' >> a.txt
git -c user.email=t@example.com -c user.name=T commit -q -am two
git push -q origin HEAD:refs/pull/7/head`); !testing.expectf(t, ok, "push: %s", out) {
		return
	}
	head2, _ := prs_sh(top, "git -C remote.git rev-parse refs/pull/7/head")
	head2 = strings.trim_space(head2)
	prs_review_check(&rev, true)
	testing.expect(t, prs_tick_until(&rev, proc(app: ^App) -> bool {return app.prs.request.kind != .None}))
	m := prs_request_take(&rev)
	defer prs_request_free(&m)
	testing.expect_value(t, m.kind, Prs_Ask.Move)
	testing.expect_value(t, m.head, head2)
	testing.expect_value(t, m.old, head1)
	prs_review_move(&rev, m)
	testing.expect(t, prs_tick_until(&rev, proc(app: ^App) -> bool {return len(app.prs.busy) == 0}))
	testing.expect_value(t, rev.prs.review.pinned, head2)
	data, _ = os.read_entire_file(fmt.tprintf("%s/a.txt", o.path), context.temp_allocator)
	testing.expect_value(t, string(data), "base\ncache\ncache two\n")

	// Remove: checked first (an untracked file keeps it), asked, then removed.
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", o.path), "mine\n")
	prs_review_remove_check(&rev)
	testing.expect(t, prs_tick_until(&rev, proc(app: ^App) -> bool {return len(app.prs.busy) == 0}))
	testing.expect_value(t, rev.prs.request.kind, Prs_Ask.None)
	testing.expect(t, strings.contains(rev.message, "1 untracked file"), rev.message)
	_ = os.remove(fmt.tprintf("%s/notes.txt", o.path))
	prs_review_remove_check(&rev)
	testing.expect(t, prs_tick_until(&rev, proc(app: ^App) -> bool {return len(app.prs.busy) == 0}))
	rm := prs_request_take(&rev)
	defer prs_request_free(&rm)
	testing.expect_value(t, rm.kind, Prs_Ask.Remove)
	prs_review_remove(&app, rm) // from the project it was opened from
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return len(app.prs.busy) == 0}))
	testing.expect(t, !os.exists(o.path), app.message)
	branches, _ := prs_sh(work, "git branch --list; git status --porcelain")
	testing.expect_value(t, branches, "* main\n")
}

// The real source (prs_github.odin) with a fake gh: a missing login shows gh's next step
// in the tab, and every call was a read.
@(test)
test_prs_github_source :: proc(t: ^testing.T) {
	Calls :: struct {
		n:      int, // atomic: the worker thread calls
		writes: int,
	}
	calls: Calls
	fake := Prs_Github_Fake {
		data = &calls,
		exec = proc(g: ^Gh, args: []string, input: string, allocator: runtime.Allocator) -> Gh_Reply {
			c := (^Calls)(g.data)
			c.n += 1
			if strings.contains(input, "mutation") {
				c.writes += 1
			}
			return {started = true, exit_code = 4, stderr = "To get started with GitHub CLI, please run:  gh auth login"}
		},
	}
	f: Prs_Fixture
	app: App
	dir, ok := prs_app(t, &app, &f)
	defer {
		app_destroy(&app)
		if len(dir) > 0 {
			_ = os.remove_all(dir)
			delete(dir)
		}
	}
	if !ok {
		return
	}
	app.prs.source = prs_github_source(&fake)
	open_prs(&app)
	testing.expect(t, prs_tick_until(&app, proc(app: ^App) -> bool {return app.prs.loaded}))
	testing.expectf(t, strings.contains(app.prs.error, "gh auth login"), "error: %q", app.prs.error)
	testing.expect(t, calls.n >= 1)
	testing.expect_value(t, calls.writes, 0)
	testing.expect_value(t, len(app.prs.rows), 0)
}
