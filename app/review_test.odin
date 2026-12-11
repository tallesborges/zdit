package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import MTL "vendor:darwin/Metal"

import nav "../navcore"

// A PR review through the real keys, on scratch repositories (a bare "remote" with
// refs/pull/7/head and a clone as the user's project) and a fixture PR source: Cmd-8
// lists the PR, Enter shows its overview, w asks before anything is fetched (No makes
// nothing), Yes opens the review worktree as its own session, not in the recent list;
// the project keeps its unsaved edit; remove is refused while the review has one; leave
// goes back; remove after a yes closes the review and deletes the clean worktree.
// ZDIT_PREVIEW_DIR: the PRs tab with the overview, and the review with its badge.

@(private = "file")
Review_Fixture :: struct {
	head: string,
}

@(private = "file")
review_source :: proc(f: ^Review_Fixture) -> nav.Prs_Source {
	return {
		data = f,
		list = proc(data: rawptr, call: nav.Prs_Call, a: runtime.Allocator) -> (nav.Prs_List, string) {
			f := (^Review_Fixture)(data)
			prs := make([]nav.Prs_Item, 2, a)
			prs[0] = {group = .Review_Requested, number = 7, title = "Cache the parser", author = "alice", state = "OPEN", review_decision = "REVIEW_REQUIRED", updated_at = "2026-12-03T10:00:00Z", head_ref = "cache", base_ref = "main", head_oid = f.head}
			prs[1] = {group = .Other, number = 4, title = "Docs: fix typos in the guide", author = "bob", state = "OPEN", draft = true, updated_at = "2026-12-01T10:00:00Z", head_ref = "typos", base_ref = "main", cross_repo = true, head_repo = "bob/widgets", head_oid = f.head}
			return {repo = "example/widgets", prs = prs}, ""
		},
		detail = proc(data: rawptr, call: nav.Prs_Call, number: int, a: runtime.Allocator) -> (nav.Prs_Detail, string) {
			f := (^Review_Fixture)(data)
			posts := make([]nav.Prs_Post, 2, a)
			posts[0] = {author = "bob", body = "Does this keep the cache when the file changes?", at = "2026-12-02T08:00:00Z"}
			posts[1] = {review = true, author = "carol", state = "APPROVED", body = "Looks good to me.", at = "2026-12-03T08:00:00Z"}
			return {
				summary = {group = .Review_Requested, number = number, title = "Cache the parser", author = "alice", state = "OPEN", review_decision = "REVIEW_REQUIRED", updated_at = "2026-12-03T10:00:00Z", head_ref = "cache", base_ref = "main", head_oid = f.head, url = "https://github.com/example/widgets/pull/7"},
				created_at = "2026-12-01T09:00:00Z",
				body = "Parses each file once and keeps the tree.\n\n## Testing\n\n- `./build.sh test`\n",
				changed_files = 1, additions = 1, threads = 2, open_threads = 1,
				conversation = posts,
			}, ""
		},
	}
}

@(thread_local, private = "file")
review_asked: [dynamic]string

@(thread_local, private = "file")
review_answer: bool

@(test)
test_review_session :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	top, derr := os.make_directory_temp(tmp, "zdit-app-review-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(top)
		delete(top)
	}
	sh :: proc(dir, script: string) -> (string, bool) {
		state, out, errout, err := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
		return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
	}
	if out, ok := sh(top, `set -e
git init -q --bare -b main remote.git
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
printf 'base\n' > a.txt
printf 'fn parse() {}\n' > parser.rs
git add -A
git commit -q -m base
git remote add origin https://github.com/example/widgets.git
git config url."$(cd .. && pwd)/remote.git".insteadOf https://github.com/example/widgets.git
git push -q origin main
git checkout -q -b cache
printf 'fn parse() { cached() }\n' > parser.rs
git commit -q -am cache
git push -q origin cache:refs/pull/7/head
git checkout -q main
git branch -q -D cache`); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	wtop, _ := sh(fmt.tprintf("%s/work", top), "git rev-parse --show-toplevel")
	work := strings.clone(strings.trim_space(wtop), context.temp_allocator)
	head, _ := sh(top, "git -C remote.git rev-parse refs/pull/7/head")
	f := Review_Fixture{head = strings.trim_space(head)}
	review_path := fmt.tprintf("%s-worktrees/pr-7", work)
	recent := fmt.tprintf("%s/recent", top)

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
	review_asked = make([dynamic]string, context.temp_allocator)
	st.ask = proc(title, info, yes: string) -> bool {
		append(&review_asked, strings.clone(title, context.temp_allocator))
		return review_answer
	}
	nav.app_init(&st.app, work)
	nav.projects_init(&st.app, recent)
	st.app.prs.source = review_source(&f)
	st.term.dir = st.app.root
	st.r.gc.cell_w, st.r.gc.line_h = 16, 32
	st.layout = layout(&st.app, &st.r.gc, 1600, 800)
	origin := st.sess
	tick :: proc(st: ^State, pred: proc(st: ^State) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			prs_after(st)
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
	cmd8 :: proc(st: ^State) {handle_key(st, key_event("8", "8", 28, {.Command}))}
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done})) {
		return
	}

	// An unsaved edit in the project: the review must not touch it.
	testing.expect(t, nav.open_path(&st.app, "a.txt"))
	st.app.mode = .Normal
	type(st, "iedit ")
	esc(st)
	testing.expect(t, nav.doc_dirty(&st.app, st.app.doc))

	// Cmd-8: the PRs tab. Enter: the overview, read from the source only.
	cmd8(st)
	testing.expect_value(t, st.app.changes.tab, nav.Sidebar_Tab.PRs)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.loaded && len(st.app.prs.rows) > 0})) {
		return
	}
	testing.expect_value(t, nav.prs_sel_number(&st.app), 7)
	enter(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return nav.prs_doc_number(&st.app, st.app.doc) == 7})) {
		return
	}
	testing.expect(t, !os.exists(review_path), "the overview made a worktree")
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		nav.focus_changes(&st.app)
		review_png(t, st, fmt.tprintf("%s/prs-overview.png", d))
	}

	// w: asked first; No makes nothing.
	cmd8(st)
	if st.app.mode != .Changes {
		cmd8(st)
	}
	review_answer = false
	type(st, "w")
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(review_asked) == 1}))
	testing.expect_value(t, review_asked[0], "Fetch PR #7 and open it for review?")
	testing.expect(t, !os.exists(review_path), "made after No")
	testing.expect(t, st.sess == origin)

	// Yes: fetched and made, then opened as its own session.
	review_answer = true
	type(st, "w")
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.review.on})) {
		return
	}
	review := st.sess
	testing.expect(t, review != origin)
	testing.expect_value(t, len(review_asked), 2)
	testing.expect_value(t, review.app.root, review_path)
	testing.expect_value(t, review.app.prs.review.origin, work)
	testing.expect_value(t, review.app.prs.review.pinned, f.head)
	testing.expect_value(t, nav.prs_session_title(&review.app), "PR #7 review")
	testing.expect_value(t, nav.prs_doc_number(&review.app, review.app.doc), 7) // it starts on the overview
	data, _ := os.read_entire_file(fmt.tprintf("%s/parser.rs", review_path), context.temp_allocator)
	testing.expect_value(t, string(data), "fn parse() { cached() }\n")
	data, _ = os.read_entire_file(fmt.tprintf("%s/parser.rs", work), context.temp_allocator)
	testing.expect_value(t, string(data), "fn parse() {}\n")
	listed, _ := os.read_entire_file(recent, context.temp_allocator)
	testing.expect(t, !strings.contains(string(listed), "pr-7"), "the review is in the recent list")
	testing.expect_value(t, len(nav.edit_dirty_paths(&origin.app)), 1) // the project keeps its edit
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(st.app.prs.review.remote_head) > 0}))
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		review_png(t, st, fmt.tprintf("%s/prs-review.png", d))
	}

	// Remove is refused while the review has an unsaved edit; nothing is asked.
	testing.expect(t, nav.open_path(&st.app, "parser.rs"))
	st.app.mode = .Normal
	type(st, "ix")
	esc(st)
	run_global(st, .PR_Remove, false)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(st.app.prs.busy) == 0}))
	testing.expect_value(t, len(review_asked), 2)
	testing.expectf(t, strings.contains(st.app.message, "unsaved edits"), "message: %s", st.app.message)
	testing.expect(t, os.exists(review_path))
	nav.edit_discard(&st.app, st.app.doc)

	// Leave: back to the project as it was; the review stays in the window.
	run_global(st, .PR_Leave, false)
	testing.expect(t, st.sess == origin)
	testing.expect_value(t, len(nav.edit_dirty_paths(&st.app)), 1)
	testing.expect_value(t, len(st.sessions), 2)
	testing.expect(t, os.exists(review_path))

	// Back in the review, remove after a yes: the review closes, the worktree goes.
	session_activate(st, review)
	run_global(st, .PR_Remove, false)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(review_asked) == 3})) {
		return
	}
	testing.expect_value(t, review_asked[2], "Remove the PR #7 review worktree?")
	testing.expect(t, st.sess == origin)
	testing.expect_value(t, len(st.sessions), 1)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(st.app.prs.busy) == 0}))
	testing.expectf(t, !os.exists(review_path), "still there: %s", st.app.message)
	testing.expect_value(t, len(nav.edit_dirty_paths(&st.app)), 1)
	branches, _ := sh(work, "git branch --list; git status --porcelain")
	testing.expect_value(t, branches, "* main\n")
}

@(private = "file")
review_png :: proc(t: ^testing.T, st: ^State, path: string) {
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
