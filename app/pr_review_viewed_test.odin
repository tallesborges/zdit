package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Viewed marks of folders in a PR review, through the real keys, with a scratch Git
// repository and a fake gh that keeps GitHub's marks per file: v on a folder (closed or
// open, with closed subfolders) marks only its files that are not viewed, or clears all
// when all are viewed; "src/a" never takes "src/ab"; a folder larger than one request
// goes in batches, and a batch that fails part way leaves GitHub's marks as the truth;
// reads write nothing; a newer head refuses the marks; after the review moves to the new
// head, GitHub keeps the marks of unchanged files, a changed file shows ↻, a new one is
// not viewed, and v on the folder sends only those.

@(private = "file")
Vfake :: struct {
	mu:           sync.Mutex,
	head:         string,
	base:         string,
	files:        [dynamic]string, // the PR's files on GitHub (heap)
	state:        map[string]string, // "VIEWED" or "DISMISSED"; absent: UNVIEWED (heap keys)
	requests:     int, // mutation requests
	marks:        [dynamic]string, // "mark <path>" / "unmark <path>" (heap)
	fail_request: int, // this mutation request (1-based) fails; 0: none
	fail_after:   int, // of its files, the ones done before it fails
}

@(private = "file")
vfake_exec :: proc(g: ^nav.Gh, args: []string, input: string, allocator: runtime.Allocator) -> nav.Gh_Reply {
	f := (^Vfake)(g.data)
	if len(args) >= 2 && args[0] == "repo" && args[1] == "view" {
		return {started = true, stdout = strings.clone(`{"nameWithOwner":"example/widgets","url":"https://github.com/example/widgets"}`, allocator)}
	}
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	q := input
	reply := ""
	switch {
	case strings.contains(q, "viewer{login}"):
		reply = `{"data":{"viewer":{"login":"me"}}}`
	case strings.contains(q, "mutation") && strings.contains(q, "FileAsViewed"):
		on := !strings.contains(q, "unmarkFileAsViewed")
		paths := make([dynamic]string, context.temp_allocator)
		if p := vfake_var(q, "path"); len(p) > 0 {
			append(&paths, p)
		}
		for i := 0; ; i += 1 {
			p := vfake_var(q, fmt.tprintf("p%d", i))
			if len(p) == 0 {
				break
			}
			append(&paths, p)
		}
		f.requests += 1
		fail := f.requests == f.fail_request
		n := min(f.fail_after, len(paths)) if fail else len(paths)
		for p in paths[:n] {
			if on {
				if _, has := f.state[p]; !has {
					f.state[strings.clone(p, runtime.heap_allocator())] = "VIEWED"
				} else {
					f.state[p] = "VIEWED"
				}
			} else {
				for k in f.state {
					if k == p {
						delete_key(&f.state, k)
						delete(k, runtime.heap_allocator())
						break
					}
				}
			}
			append(&f.marks, fmt.aprintf("%s %s", "mark" if on else "unmark", p, allocator = runtime.heap_allocator()))
		}
		if fail {
			return {started = true, exit_code = 1, stdout = strings.clone(`{"data":null,"errors":[{"message":"Something went wrong while executing your query."}]}`, allocator)}
		}
		parts := make([dynamic]string, context.temp_allocator)
		for _, i in paths {
			append(&parts, fmt.tprintf(`"f%d":{{"clientMutationId":null}}`, i))
		}
		reply = fmt.tprintf(`{{"data":{{%s}}}}`, strings.join(parts[:], ",", context.temp_allocator))
	case strings.contains(q, "mutation"):
		append(&f.marks, strings.clone("unexpected mutation", runtime.heap_allocator()))
		return {started = true, exit_code = 1, stderr = strings.clone("fake: unexpected mutation", allocator)}
	case strings.contains(q, "reviewThreads(first:50)"):
		files := make([dynamic]string, context.temp_allocator)
		for p in f.files {
			state := f.state[p] if p in f.state else "UNVIEWED"
			append(&files, fmt.tprintf(`{{"path":"%s","changeType":"MODIFIED","additions":1,"deletions":0,"viewerViewedState":"%s"}}`, p, state))
		}
		none := `{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]}`
		reply = strings.concatenate({`{"data":{"repository":{"pullRequest":{"id":"PR_7","number":7,"title":"Split the parser","url":"https://github.com/example/widgets/pull/7","state":"OPEN","isDraft":false,"updatedAt":"2026-12-03T10:00:00Z","author":{"login":"alice"},"headRefName":"feat","headRefOid":"`, f.head, `","baseRefName":"main","baseRefOid":"`, f.base, `","isCrossRepository":false,"headRepository":{"nameWithOwner":"example/widgets"},"headRepositoryOwner":{"login":"example"},"reviewDecision":"REVIEW_REQUIRED","body":"","createdAt":"2026-12-01T09:00:00Z","viewerDidAuthor":false,"maintainerCanModify":true,"additions":1,"deletions":0,"changedFiles":`, fmt.tprint(len(f.files)), `,"files":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[`, strings.join(files[:], ",", context.temp_allocator), `]},"comments":`, none, `,"reviews":`, none, `,"reviewThreads":`, none, `,"pending":{"nodes":[]}}}}}`}, context.temp_allocator)
	case strings.contains(q, "pending:reviews"):
		reply = strings.concatenate({`{"data":{"repository":{"pullRequest":{"id":"PR_7","headRefOid":"`, f.head, `","viewerDidAuthor":false,"pending":{"nodes":[]}}}}}`}, context.temp_allocator)
	case:
		return {started = true, exit_code = 1, stderr = strings.clone("fake: unexpected call", allocator)}
	}
	return {started = true, stdout = strings.clone(reply, allocator)}
}

@(private = "file")
vfake_var :: proc(body, name: string) -> string {
	key := fmt.tprintf(`"%s":"`, name)
	i := strings.index(body, key)
	if i < 0 {
		return ""
	}
	rest := body[i + len(key):]
	end := strings.index_byte(rest, '"')
	return rest[:end] if end >= 0 else rest
}

@(private = "file")
vfake_requests :: proc(f: ^Vfake) -> int {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	return f.requests
}

// The marks sent since mark `from`, joined by ", ".
@(private = "file")
vfake_marks :: proc(f: ^Vfake, from: int) -> string {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	return strings.join(f.marks[min(from, len(f.marks)):], ", ", context.temp_allocator)
}

@(private = "file")
vfake_marks_len :: proc(f: ^Vfake) -> int {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	return len(f.marks)
}

@(private = "file")
vfake_free :: proc(f: ^Vfake) {
	h := runtime.heap_allocator()
	for s in f.files {
		delete(s, h)
	}
	delete(f.files)
	for k in f.state {
		delete(k, h)
	}
	delete(f.state)
	for s in f.marks {
		delete(s, h)
	}
	delete(f.marks)
}

@(private = "file")
Vfix :: struct {
	head: string,
	base: string,
}

@(private = "file")
vfake_source :: proc(fx: ^Vfix, gh: ^Vfake) -> nav.Prs_Source {
	return {
		data = fx,
		gh = true,
		gh_exec = vfake_exec,
		gh_data = gh,
		list = proc(data: rawptr, call: nav.Prs_Call, a: runtime.Allocator) -> (nav.Prs_List, string) {
			fx := (^Vfix)(data)
			prs := make([]nav.Prs_Item, 1, a)
			prs[0] = {group = .Review_Requested, number = 7, title = "Split the parser", author = "alice", state = "OPEN", review_decision = "REVIEW_REQUIRED", updated_at = "2026-12-03T10:00:00Z", head_ref = "feat", base_ref = "main", head_oid = fx.head, base_oid = fx.base}
			return {repo = "example/widgets", prs = prs}, ""
		},
		detail = proc(data: rawptr, call: nav.Prs_Call, number: int, a: runtime.Allocator) -> (nav.Prs_Detail, string) {
			fx := (^Vfix)(data)
			return {summary = {number = number, title = "Split the parser", author = "alice", state = "OPEN", head_ref = "feat", base_ref = "main", head_oid = fx.head, base_oid = fx.base}}, ""
		},
	}
}

@(thread_local, private = "file")
vasked: int

@(test)
test_pr_review_folder_viewed :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	top, derr := os.make_directory_temp(tmp, "zdit-app-prv-*", context.allocator)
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
	// The PR (refs/pull/7/head): src/a (with src/a/deep), src/ab, src/b.rs, and 60 files
	// in tests. Its next commit (refs/heads/next, not the PR's yet) changes src/a/one.rs
	// and adds src/a/new.rs.
	if out, ok := sh(top, `set -e
git init -q --bare -b main remote.git
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
printf 'base\n' > README.md
git add -A
git commit -q -m base
git remote add origin https://github.com/example/widgets.git
git config url."$(cd .. && pwd)/remote.git".insteadOf https://github.com/example/widgets.git
git push -q origin main
git checkout -q -b feat
mkdir -p src/a/deep src/ab tests
printf 'one\n' > src/a/one.rs
printf 'two\n' > src/a/two.rs
printf 'three\n' > src/a/deep/three.rs
printf 'x\n' > src/ab/x.rs
printf 'b\n' > src/b.rs
for i in $(seq -w 1 60); do printf 't\n' > tests/t$i.rs; done
git add -A
git commit -q -m feat
git push -q origin feat:refs/pull/7/head
printf 'one two\n' > src/a/one.rs
printf 'new\n' > src/a/new.rs
git add -A
git commit -q -m more
git push -q origin feat:refs/heads/next
git checkout -q main
git branch -q -D feat`); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	wtop, _ := sh(fmt.tprintf("%s/work", top), "git rev-parse --show-toplevel")
	work := strings.clone(strings.trim_space(wtop), context.temp_allocator)
	h1_out, _ := sh(top, "git -C remote.git rev-parse refs/pull/7/head")
	h2_out, _ := sh(top, "git -C remote.git rev-parse refs/heads/next")
	base_out, _ := sh(top, "git -C remote.git rev-parse refs/heads/main")
	h1 := strings.clone(strings.trim_space(h1_out), context.temp_allocator)
	h2 := strings.clone(strings.trim_space(h2_out), context.temp_allocator)
	base := strings.clone(strings.trim_space(base_out), context.temp_allocator)

	// The fake's data is on the heap: its gh runs on the review's worker threads.
	h := runtime.heap_allocator()
	gh := Vfake{head = h1, base = base}
	gh.state = make(map[string]string, h)
	gh.files = make([dynamic]string, h)
	gh.marks = make([dynamic]string, h)
	for p in ([]string{"src/a/deep/three.rs", "src/a/one.rs", "src/a/two.rs", "src/ab/x.rs", "src/b.rs"}) {
		append(&gh.files, strings.clone(p, h))
	}
	for i in 1 ..= 60 {
		append(&gh.files, fmt.aprintf("tests/t%02d.rs", i, allocator = h))
	}
	gh.state[strings.clone("src/a/two.rs", h)] = "VIEWED"
	gh.state[strings.clone("src/ab/x.rs", h)] = "VIEWED"
	defer vfake_free(&gh)
	fx := Vfix{head = h1, base = base}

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
	vasked = 0
	st.ask = proc(title, info, yes: string) -> bool {
		vasked += 1
		return true
	}
	nav.app_init(&st.app, work)
	nav.projects_init(&st.app, fmt.tprintf("%s/recent", top))
	st.app.prs.source = vfake_source(&fx, &gh)
	st.term.dir = st.app.root
	st.r.gc.cell_w, st.r.gc.line_h = 16, 32
	st.layout = layout(&st.app, &st.r.gc, 1600, 900)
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
	idle :: proc(st: ^State) -> bool {
		rs := &st.app.prs.rs
		return rs.write == nil && rs.read == nil && rs.files_job == nil && rs.loaded && rs.files_loaded
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	cmd8 :: proc(st: ^State) {handle_key(st, key_event("8", "8", 28, {.Command}))}
	// The cursor to folder `path`'s row, by keys.
	to_dir :: proc(st: ^State, path: string) -> bool {
		rs := &st.app.prs.rs
		type(st, "gg")
		for _ in 0 ..< len(rs.rows) {
			if r := rs.rows[rs.sel]; r.kind == .Dir && r.path == path {
				return true
			}
			type(st, "j")
		}
		return false
	}
	dir_row :: proc(st: ^State, path: string) -> nav.Prr_Row {
		for r in st.app.prs.rs.rows {
			if r.kind == .Dir && r.path == path {
				return r
			}
		}
		return {}
	}
	mark :: proc(st: ^State, path: string) -> nav.Pr_Viewed {
		for f in st.app.prs.rs.files {
			if f.path == path {
				return f.viewed
			}
		}
		return .Unviewed
	}
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done})) {
		return
	}

	// Open the review (w asks, then fetches).
	cmd8(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.loaded && len(st.app.prs.rows) > 0})) {
		return
	}
	type(st, "w")
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.review.on})) {
		return
	}
	if !testing.expect(t, tick(st, idle), st.app.prs.rs.error) {
		return
	}
	cmd8(st)
	testing.expect_value(t, nav.key_context(&st.app), nav.Key_Context.PR_Review)
	rs := &st.app.prs.rs
	testing.expect_value(t, len(rs.files), 65)
	testing.expect_value(t, vfake_requests(&gh), 0) // opening wrote nothing

	// src/a, closed, with src/a/deep inside: one of three viewed. v marks the other two
	// only (also the one in the closed subfolder); src/ab is not in src/a.
	if !testing.expect(t, to_dir(st, "src/a/deep")) {
		return
	}
	type(st, "h")
	testing.expect(t, to_dir(st, "src/a"))
	type(st, "h")
	testing.expect(t, rs.closed["src/a"])
	row := dir_row(st, "src/a")
	testing.expect_value(t, row.total, 3)
	testing.expect_value(t, row.viewed, 1)
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "src/a/: marking 2 files viewed"), "message: %s", st.app.message)
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_marks(&gh, 0), "mark src/a/deep/three.rs, mark src/a/one.rs")
	testing.expect_value(t, vfake_requests(&gh), 1)
	row = dir_row(st, "src/a")
	testing.expect_value(t, row.viewed, 3)
	testing.expect_value(t, mark(st, "src/b.rs"), nav.Pr_Viewed.Unviewed)

	// All viewed: v clears all three; again: marks all three.
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "all 3 files viewed: marking them not viewed"), "message: %s", st.app.message)
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_marks(&gh, 2), "unmark src/a/deep/three.rs, unmark src/a/one.rs, unmark src/a/two.rs")
	testing.expect_value(t, dir_row(st, "src/a").viewed, 0)
	type(st, "v")
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, dir_row(st, "src/a").viewed, 3)
	testing.expect_value(t, mark(st, "src/ab/x.rs"), nav.Pr_Viewed.Viewed)

	// src: only src/b.rs is not viewed; only it is sent.
	n := vfake_marks_len(&gh)
	testing.expect(t, to_dir(st, "src"))
	type(st, "v")
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_marks(&gh, n), "mark src/b.rs")
	row = dir_row(st, "src")
	testing.expect_value(t, row.total, 5)
	testing.expect_value(t, row.viewed, 5)

	// Reading again writes nothing.
	reqs := vfake_requests(&gh)
	type(st, "r")
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_requests(&gh), reqs)

	// tests: 60 files, two requests. The second fails after GitHub did 3 of its 10:
	// 50 are counted, and GitHub's marks are read again (53).
	gh.fail_request, gh.fail_after = reqs + 2, 3
	testing.expect(t, to_dir(st, "tests"))
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "marking 60 files viewed"), "message: %s", st.app.message)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.write == nil}))
	testing.expectf(t, strings.contains(st.app.message, "50 of 60 files marked viewed, then:"), "message: %s", st.app.message)
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_requests(&gh), reqs + 2)
	testing.expect_value(t, dir_row(st, "tests").viewed, 53)
	testing.expect_value(t, mark(st, "tests/t53.rs"), nav.Pr_Viewed.Viewed)
	testing.expect_value(t, mark(st, "tests/t54.rs"), nav.Pr_Viewed.Unviewed)
	// v again: the 7 left, in one request.
	gh.fail_request = 0
	n = vfake_marks_len(&gh)
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "marking 7 files viewed on GitHub (53 of 60 viewed already)"), "message: %s", st.app.message)
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_requests(&gh), reqs + 3)
	testing.expect(t, strings.has_prefix(vfake_marks(&gh, n), "mark tests/t54.rs, "))
	testing.expect_value(t, dir_row(st, "tests").viewed, 60)
	viewed, total, changed := nav.prr_progress(&st.app)
	testing.expect_value(t, viewed, 65)
	testing.expect_value(t, total, 65)
	testing.expect_value(t, changed, 0)

	// The PR gets the next commit. GitHub keeps the marks of files it did not change,
	// dismisses src/a/one.rs's, and lists src/a/new.rs unviewed. Before the review moves,
	// folder marks are refused (they would be for content not read).
	if out, ok := sh(top, fmt.tprintf("git -C remote.git update-ref refs/pull/7/head %s", h2)); !testing.expectf(t, ok, "push: %s", out) {
		return
	}
	sync.mutex_lock(&gh.mu)
	gh.head = h2
	gh.state["src/a/one.rs"] = "DISMISSED"
	append(&gh.files, strings.clone("src/a/new.rs", h))
	sync.mutex_unlock(&gh.mu)
	fx.head = h2
	type(st, "r")
	testing.expect(t, tick(st, proc(st: ^State) -> bool {
		rs := &st.app.prs.rs
		return rs.read == nil && rs.loaded && rs.detail.head_oid != st.app.prs.review.pinned
	}))
	reqs = vfake_requests(&gh)
	testing.expect(t, to_dir(st, "src/a"))
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "newer than this review"), "message: %s", st.app.message)
	testing.expect_value(t, vfake_requests(&gh), reqs)
	testing.expect_value(t, mark(st, "src/a/one.rs"), nav.Pr_Viewed.Dismissed)

	// Move the review (asks): what is left to review is said; the unchanged files keep
	// their marks.
	asked_before := vasked
	run_global(st, .PR_Update, false)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {
		return st.app.prs.review.pinned == st.app.prs.rs.detail.head_oid && idle(st) && strings.contains(st.app.message, "changed since you viewed them")
	}), st.app.message) {
		return
	}
	testing.expect_value(t, vasked, asked_before + 1)
	testing.expect_value(t, st.app.prs.review.pinned, h2)
	testing.expectf(t, strings.contains(st.app.message, "1 changed since you viewed them (↻), 1 not viewed, 64 still viewed"), "message: %s", st.app.message)
	testing.expect_value(t, mark(st, "src/a/two.rs"), nav.Pr_Viewed.Viewed)
	testing.expect_value(t, mark(st, "src/a/deep/three.rs"), nav.Pr_Viewed.Viewed)
	testing.expect_value(t, mark(st, "src/a/one.rs"), nav.Pr_Viewed.Dismissed)
	testing.expect_value(t, mark(st, "src/a/new.rs"), nav.Pr_Viewed.Unviewed)
	row = dir_row(st, "src/a")
	testing.expect_value(t, row.total, 4)
	testing.expect_value(t, row.viewed, 2)
	testing.expect_value(t, row.changed, 1)
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		nav.focus_changes(&st.app)
		vprr_png(t, st, fmt.tprintf("%s/prr-folder-viewed.png", d))
	}

	// v on src/a now: only the changed and the new file.
	n = vfake_marks_len(&gh)
	testing.expect(t, to_dir(st, "src/a"))
	type(st, "v")
	testing.expect(t, tick(st, idle))
	testing.expect_value(t, vfake_marks(&gh, n), "mark src/a/new.rs, mark src/a/one.rs")
	testing.expect_value(t, dir_row(st, "src/a").viewed, 4)
	sync.mutex_lock(&gh.mu)
	for m in gh.marks {
		testing.expect(t, m != "unexpected mutation")
	}
	sync.mutex_unlock(&gh.mu)
}

@(private = "file")
vprr_png :: proc(t: ^testing.T, st: ^State, path: string) {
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
	st.layout = layout(&st.app, &st.r.gc, 1600, 900)
	offscreen_png(t, st, 1600, 900, path)
	delete(st.r.insts)
	st.r = saved
	st.layout = layout(&st.app, &st.r.gc, 1600, 900)
}
