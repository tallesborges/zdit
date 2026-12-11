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

// The review of a PR through the real keys, with a scratch Git repository (a bare
// "remote" behind a github.com URL, url.<x>.insteadOf) and a fake gh that keeps the PR's
// state: opening the review reads only; the files tree has GitHub's viewed marks; a
// file's diff shows its threads (an outdated one at the top); a comment outside the
// diff's hunks is refused; a comment box keeps its text over Esc and saves as a draft of
// the pending review on the pinned head; one change goes at a time; a newer PR head
// refuses viewed marks and Approve; a submit asks first (No sends nothing); a repository
// whose remote is not the PR's is refused before anything is asked or fetched.
// ZDIT_PREVIEW_DIR: the files with a diff and its threads, Split, the comment box, and
// the submit box.

@(private = "file")
Fake_Gh :: struct {
	mu:        sync.Mutex,
	head:      string, // the PR head GitHub reports
	pinned:    string, // the head the review is at (the drafts' commit)
	base:      string,
	calls:     [dynamic]string, // the GraphQL documents' first words (heap)
	mutations: [dynamic]string, // the mutation names, with their key variables (heap)
	viewed:    map[string]bool, // heap keys
	pending:   bool, // a pending review (RP1) with `drafts`
	drafts:    [dynamic]Fake_Draft,
	hold:      bool, // atomic: a mutation waits while it is set
	held:      bool, // atomic: a mutation is waiting
}

@(private = "file")
Fake_Draft :: struct {
	path: string, // heap
	line: string, // heap
	body: string, // heap, as JSON writes it
}

@(private = "file")
fake_gh_exec :: proc(g: ^nav.Gh, args: []string, input: string, allocator: runtime.Allocator) -> nav.Gh_Reply {
	f := (^Fake_Gh)(g.data)
	if len(args) >= 2 && args[0] == "repo" && args[1] == "view" {
		return {started = true, stdout = strings.clone(`{"nameWithOwner":"example/widgets","url":"https://github.com/example/widgets"}`, allocator)}
	}
	if strings.contains(input, "mutation") {
		for sync.atomic_load(&f.hold) {
			sync.atomic_store(&f.held, true)
			time.sleep(time.Millisecond)
		}
		sync.atomic_store(&f.held, false)
	}
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	q := input
	reply := ""
	switch {
	case strings.contains(q, "viewer{login}"):
		reply = `{"data":{"viewer":{"login":"me"}}}`
	case strings.contains(q, "markFileAsViewed") || strings.contains(q, "unmarkFileAsViewed"):
		on := !strings.contains(q, "unmarkFileAsViewed")
		path := fake_var(q, "path")
		if _, has := f.viewed[path]; !has {
			f.viewed[strings.clone(path)] = on
		} else {
			f.viewed[path] = on
		}
		append(&f.mutations, fmt.aprintf("%s %s", "markFileAsViewed" if on else "unmarkFileAsViewed", path))
		reply = `{"data":{"markFileAsViewed":{"clientMutationId":null}}}`
	case strings.contains(q, "addPullRequestReview(input"):
		append(&f.mutations, fmt.aprintf("addPullRequestReview %s line=%s side=%s commit=%s", fake_var(q, "path"), fake_num(q, "line"), fake_var(q, "side"), fake_var(q, "commit")))
		f.pending = true
		append(&f.drafts, Fake_Draft{strings.clone(fake_var(q, "path")), strings.clone(fake_num(q, "line")), strings.clone(fake_var(q, "body"))})
		reply = `{"data":{"addPullRequestReview":{"pullRequestReview":{"id":"RP1","comments":{"nodes":[{"id":"C9"}]}}}}}`
	case strings.contains(q, "addPullRequestReviewThread(input"):
		append(&f.mutations, fmt.aprintf("addPullRequestReviewThread %s line=%s review=%s", fake_var(q, "path"), fake_num(q, "line"), fake_var(q, "review")))
		append(&f.drafts, Fake_Draft{strings.clone(fake_var(q, "path")), strings.clone(fake_num(q, "line")), strings.clone(fake_var(q, "body"))})
		reply = `{"data":{"addPullRequestReviewThread":{"thread":{"id":"T10","comments":{"nodes":[{"id":"C10"}]}}}}}`
	case strings.contains(q, "submitPullRequestReview"):
		append(&f.mutations, fmt.aprintf("submitPullRequestReview %s %s", fake_var(q, "review"), fake_var(q, "event")))
		f.pending = false
		reply = `{"data":{"submitPullRequestReview":{"pullRequestReview":{"id":"RP1","state":"APPROVED","url":"https://github.com/example/widgets/pull/7#review"}}}}`
	case strings.contains(q, "mutation"):
		append(&f.mutations, strings.clone("unexpected mutation"))
		return {started = true, exit_code = 1, stderr = strings.clone("fake: unexpected mutation", allocator)}
	case strings.contains(q, "reviewThreads(first:50)"):
		append(&f.calls, strings.clone("detail"))
		reply = fake_detail(f)
	case strings.contains(q, "pending:reviews"):
		append(&f.calls, strings.clone("state"))
		reply = fake_fill(f, `{"data":{"repository":{"pullRequest":{"id":"PR_7","headRefOid":"@HEAD@","viewerDidAuthor":false,"pending":{"nodes":[@PENDING@]}}}}}`)
	case:
		return {started = true, exit_code = 1, stderr = strings.clone("fake: unexpected call", allocator)}
	}
	return {started = true, stdout = strings.clone(reply, allocator)}
}

// The string value of variable `name` in a request body (enough for these tests).
@(private = "file")
fake_var :: proc(body, name: string) -> string {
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
fake_num :: proc(body, name: string) -> string {
	key := fmt.tprintf(`"%s":`, name)
	i := strings.index(body, key)
	if i < 0 {
		return ""
	}
	rest := body[i + len(key):]
	end := 0
	for end < len(rest) && rest[end] >= '0' && rest[end] <= '9' {
		end += 1
	}
	return rest[:end]
}

@(private = "file")
fake_fill :: proc(f: ^Fake_Gh, tmpl: string) -> string {
	pending := ""
	if f.pending {
		nodes := make([dynamic]string, context.temp_allocator)
		for d, i in f.drafts {
			append(&nodes, strings.concatenate({`{"id":"C`, fmt.tprint(9 + i), `","path":"`, d.path, `","originalLine":`, d.line, `,"originalStartLine":null,"body":"`, d.body, `","replyTo":null}`}, context.temp_allocator))
		}
		pending = strings.concatenate({`{"id":"RP1","viewerDidAuthor":true,"body":"","commit":{"oid":"@PINNED@"},"comments":{"totalCount":`, fmt.tprint(len(f.drafts)), `,"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[`, strings.join(nodes[:], ",", context.temp_allocator), `]}}`}, context.temp_allocator)
	}
	s, _ := strings.replace_all(tmpl, "@PENDING@", pending, context.temp_allocator)
	s, _ = strings.replace_all(s, "@HEAD@", f.head, context.temp_allocator)
	s, _ = strings.replace_all(s, "@BASE@", f.base, context.temp_allocator)
	s, _ = strings.replace_all(s, "@PINNED@", f.pinned, context.temp_allocator)
	return s
}

@(private = "file")
fake_detail :: proc(f: ^Fake_Gh) -> string {
	files := make([dynamic]string, context.temp_allocator)
	for path in ([]string{"docs/readme.md", "parser.rs", "src/cache.rs"}) {
		state := "VIEWED" if f.viewed[path] else "UNVIEWED"
		append(&files, strings.concatenate({`{"path":"`, path, `","changeType":"MODIFIED","additions":2,"deletions":1,"viewerViewedState":"`, state, `"}`}, context.temp_allocator))
	}
	threads := make([dynamic]string, context.temp_allocator)
	append(&threads, fake_fill(f, `{"id":"T1","path":"parser.rs","line":14,"originalLine":14,"startLine":null,"originalStartLine":null,"diffSide":"RIGHT","startDiffSide":null,"isResolved":false,"isOutdated":false,"subjectType":"LINE","resolvedBy":null,"viewerCanReply":true,"viewerCanResolve":true,"viewerCanUnresolve":false,"comments":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"C1","body":"Why read the file twice here?\nThe cache keeps the tree.","createdAt":"2026-12-02T08:00:00Z","url":"u","state":"SUBMITTED","author":{"login":"bob"},"viewerDidAuthor":false,"pullRequestReview":{"id":"R1"},"replyTo":null,"commit":{"oid":"@HEAD@"},"originalCommit":{"oid":"@PINNED@"}}]}}`))
	append(&threads, `{"id":"T2","path":"parser.rs","line":null,"originalLine":3,"startLine":null,"originalStartLine":null,"diffSide":"RIGHT","startDiffSide":null,"isResolved":true,"isOutdated":true,"subjectType":"LINE","resolvedBy":{"login":"alice"},"viewerCanReply":true,"viewerCanResolve":false,"viewerCanUnresolve":true,"comments":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"C2","body":"Typo in the old name.","createdAt":"2026-12-01T08:00:00Z","url":"u","state":"SUBMITTED","author":{"login":"carol"},"viewerDidAuthor":false,"pullRequestReview":{"id":"R0"},"replyTo":null,"commit":null,"originalCommit":{"oid":"2222222222222222222222222222222222222222"}}]}}`)
	if f.pending {
		for d, i in f.drafts {
			n := fmt.tprint(9 + i)
			append(&threads, fake_fill(f, strings.concatenate({`{"id":"T`, n, `","path":"`, d.path, `","line":`, d.line, `,"originalLine":`, d.line, `,"startLine":null,"originalStartLine":null,"diffSide":"RIGHT","startDiffSide":null,"isResolved":false,"isOutdated":false,"subjectType":"LINE","resolvedBy":null,"viewerCanReply":true,"viewerCanResolve":true,"viewerCanUnresolve":false,"comments":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"C`, n, `","body":"`, d.body, `","createdAt":"2026-12-11T08:00:00Z","url":"u","state":"PENDING","author":{"login":"me"},"viewerDidAuthor":true,"pullRequestReview":{"id":"RP1"},"replyTo":null,"commit":{"oid":"@PINNED@"},"originalCommit":{"oid":"@PINNED@"}}]}}`}, context.temp_allocator)))
		}
	}
	tmpl := `{"data":{"repository":{"pullRequest":{"id":"PR_7","number":7,"title":"Cache the parser","url":"https://github.com/example/widgets/pull/7","state":"OPEN","isDraft":false,"updatedAt":"2026-12-03T10:00:00Z","author":{"login":"alice"},"headRefName":"cache","headRefOid":"@HEAD@","baseRefName":"main","baseRefOid":"@BASE@","isCrossRepository":false,"headRepository":{"nameWithOwner":"example/widgets"},"headRepositoryOwner":{"login":"example"},"reviewDecision":"REVIEW_REQUIRED","body":"Parses each file once.","createdAt":"2026-12-01T09:00:00Z","viewerDidAuthor":false,"maintainerCanModify":true,"additions":6,"deletions":3,"changedFiles":3,` +
		`"files":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[@FILES@]},` +
		`"comments":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[{"id":"IC1","body":"Does this keep the cache when the file changes?","createdAt":"2026-12-02T07:00:00Z","url":"u","author":{"login":"bob"},"viewerDidAuthor":false,"isMinimized":false}]},` +
		`"reviews":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[]},` +
		`"reviewThreads":{"pageInfo":{"hasNextPage":false,"endCursor":null},"nodes":[@THREADS@]},` +
		`"pending":{"nodes":[@PENDING@]}}}}}`
	s, _ := strings.replace_all(tmpl, "@FILES@", strings.join(files[:], ",", context.temp_allocator), context.temp_allocator)
	s, _ = strings.replace_all(s, "@THREADS@", strings.join(threads[:], ",", context.temp_allocator), context.temp_allocator)
	return fake_fill(f, s)
}

@(private = "file")
fake_mutations :: proc(f: ^Fake_Gh) -> []string {
	sync.mutex_lock(&f.mu)
	defer sync.mutex_unlock(&f.mu)
	out := make([]string, len(f.mutations), context.temp_allocator)
	for m, i in f.mutations {
		out[i] = strings.clone(m, context.temp_allocator)
	}
	return out
}

@(private = "file")
fake_free :: proc(f: ^Fake_Gh) {
	for s in f.calls {
		delete(s)
	}
	delete(f.calls)
	for s in f.mutations {
		delete(s)
	}
	delete(f.mutations)
	for k in f.viewed {
		delete(k)
	}
	delete(f.viewed)
	for d in f.drafts {
		delete(d.path)
		delete(d.line)
		delete(d.body)
	}
	delete(f.drafts)
}

@(private = "file")
Pr_Fixture :: struct {
	head: string,
	base: string,
	repo: string,
}

@(private = "file")
pr_source :: proc(f: ^Pr_Fixture, gh: ^Fake_Gh) -> nav.Prs_Source {
	return {
		data = f,
		gh = true,
		gh_exec = fake_gh_exec,
		gh_data = gh,
		list = proc(data: rawptr, call: nav.Prs_Call, a: runtime.Allocator) -> (nav.Prs_List, string) {
			f := (^Pr_Fixture)(data)
			prs := make([]nav.Prs_Item, 1, a)
			prs[0] = {group = .Review_Requested, number = 7, title = "Cache the parser", author = "alice", state = "OPEN", review_decision = "REVIEW_REQUIRED", updated_at = "2026-12-03T10:00:00Z", head_ref = "cache", base_ref = "main", head_oid = f.head, base_oid = f.base}
			return {repo = f.repo, prs = prs}, ""
		},
		detail = proc(data: rawptr, call: nav.Prs_Call, number: int, a: runtime.Allocator) -> (nav.Prs_Detail, string) {
			f := (^Pr_Fixture)(data)
			posts := make([]nav.Prs_Post, 1, a)
			posts[0] = {author = "bob", body = "Does this keep the cache when the file changes?", at = "2026-12-02T07:00:00Z"}
			return {summary = {number = number, title = "Cache the parser", author = "alice", state = "OPEN", head_ref = "cache", base_ref = "main", head_oid = f.head, base_oid = f.base}, body = "Parses each file once.", conversation = posts, changed_files = 3, threads = 2, open_threads = 1}, ""
		},
	}
}

@(thread_local, private = "file")
asked: [dynamic]string

@(thread_local, private = "file")
answer: bool

@(test)
test_pr_review_flow :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	top, derr := os.make_directory_temp(tmp, "zdit-app-prr-*", context.allocator)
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
	// parser.rs: 20 lines; the PR changes lines 14 and 15 (lines 1-10 are outside the
	// diff's hunks). The base moves on after the PR branched: its commit is only on the
	// remote, so the review fetches it.
	if out, ok := sh(top, `set -e
git init -q --bare -b main remote.git
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
for i in $(seq 1 20); do echo "line $i" >> parser.rs; done
mkdir -p docs src
printf 'readme\n' > docs/readme.md
printf 'lib\n' > src/lib.rs
git add -A
git commit -q -m base
git remote add origin https://github.com/example/widgets.git
git config url."$(cd .. && pwd)/remote.git".insteadOf https://github.com/example/widgets.git
git push -q origin main
git checkout -q -b cache
sed -i.bak -e 's/^line 14$/cached 14/' -e 's/^line 15$/cached 15/' parser.rs && rm parser.rs.bak
printf 'readme two\n' > docs/readme.md
printf 'fn cache() {}\n' > src/cache.rs
git add -A
git commit -q -m cache
git push -q origin cache:refs/pull/7/head
git checkout -q main
git branch -q -D cache
cd ..
git clone -q remote.git other
cd other
git config user.email t@example.com
git config user.name T
printf 'more\n' > src/lib.rs
git commit -q -am 'base two'
git push -q origin HEAD:main`); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	wtop, _ := sh(fmt.tprintf("%s/work", top), "git rev-parse --show-toplevel")
	work := strings.clone(strings.trim_space(wtop), context.temp_allocator)
	head_out, _ := sh(top, "git -C remote.git rev-parse refs/pull/7/head")
	base_out, _ := sh(top, "git -C remote.git rev-parse refs/heads/main")
	head := strings.clone(strings.trim_space(head_out), context.temp_allocator)
	base := strings.clone(strings.trim_space(base_out), context.temp_allocator)
	before, _ := sh(work, "git for-each-ref --format='%(refname) %(objectname)'; git status --porcelain")
	gh := Fake_Gh{head = head, pinned = head, base = base}
	gh.viewed = make(map[string]bool)
	gh.viewed[strings.clone("docs/readme.md")] = true
	defer fake_free(&gh)
	f := Pr_Fixture{head = head, base = base, repo = "other/widgets"}
	review_path := fmt.tprintf("%s-worktrees/pr-7", work)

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
	asked = make([dynamic]string, context.temp_allocator)
	st.ask = proc(title, info, yes: string) -> bool {
		append(&asked, strings.clone(title, context.temp_allocator))
		return answer
	}
	nav.app_init(&st.app, work)
	nav.projects_init(&st.app, fmt.tprintf("%s/recent", top))
	st.app.prs.source = pr_source(&f, &gh)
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
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	esc :: proc(st: ^State) {handle_key(st, key_event("\x1b", "\x1b", 53, {}))}
	enter :: proc(st: ^State) {handle_key(st, key_event("\r", "\r", 36, {}))}
	ctrl_enter :: proc(st: ^State) {handle_key(st, key_event("\r", "\r", 36, {.Control}))}
	tab :: proc(st: ^State) {handle_key(st, key_event("\t", "\t", 48, {}))}
	cmd8 :: proc(st: ^State) {handle_key(st, key_event("8", "8", 28, {.Command}))}
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.files_done})) {
		return
	}
	origin := st.sess

	// A list whose repository no remote of the checkout points at: w is refused before
	// any question or fetch (no fallback to origin).
	cmd8(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.loaded && len(st.app.prs.rows) > 0})) {
		return
	}
	type(st, "w")
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(st.app.prs.busy) == 0 && strings.contains(st.app.message, "no Git remote")}), st.app.message)
	testing.expect_value(t, len(asked), 0)
	testing.expect(t, !os.exists(review_path))

	// The right repository: the overview reads GitHub only; w asks, then fetches the
	// PR head and its base commit and opens the review. Nothing is written to GitHub.
	f.repo = "example/widgets"
	type(st, "r")
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.loaded && !nav.prs_reading(&st.app) && len(st.app.prs.rows) > 0}))
	enter(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return nav.prs_doc_number(&st.app, st.app.doc) == 7}))
	testing.expect(t, !os.exists(review_path), "the overview made a worktree")
	cmd8(st)
	if st.app.mode != .Changes {
		cmd8(st)
	}
	answer = true
	type(st, "w")
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.review.on})) {
		return
	}
	testing.expect_value(t, asked[0], "Fetch PR #7 and open it for review?")
	review := st.sess
	testing.expect(t, review != origin)
	testing.expect_value(t, review.app.prs.review.base, base)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.loaded && st.app.prs.rs.files_loaded}), st.app.prs.rs.error) {
		return
	}
	testing.expect_value(t, len(fake_mutations(&gh)), 0) // entering wrote nothing

	// Cmd-8: the files as a tree, with GitHub's viewed marks.
	cmd8(st)
	testing.expect_value(t, nav.key_context(&st.app), nav.Key_Context.PR_Review)
	rs := &st.app.prs.rs
	paths := make([dynamic]string, context.temp_allocator)
	for row in rs.rows {
		#partial switch row.kind {
		case .Dir:
			append(&paths, fmt.tprintf("%s/", row.path))
		case .File:
			append(&paths, rs.files[row.file].path)
		}
	}
	testing.expect_value(t, strings.join(paths[:], " ", context.temp_allocator), "docs/ docs/readme.md parser.rs src/ src/cache.rs")
	viewed, total, _ := nav.prr_progress(&st.app)
	testing.expect_value(t, viewed, 1)
	testing.expect_value(t, total, 3)

	// The first row: the overview, read again with the review's threads.
	type(st, "gg")
	enter(st)
	testing.expectf(t, strings.contains(string(st.app.doc.text), "## Review threads (2)"), "overview: %s", string(st.app.doc.text))
	testing.expect(t, strings.contains(string(st.app.doc.text), "`parser.rs:14` · open · @bob"))
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		prr_png(t, st, fmt.tprintf("%s/prr-overview.png", d))
	}
	cmd8(st)

	// parser.rs: its diff, with bob's thread under line 14 and the outdated one on top.
	for rs.rows[rs.sel].kind != .File || rs.files[rs.rows[rs.sel].file].path != "parser.rs" {
		type(st, "j")
	}
	enter(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {
		v := nav.diff_view_shown(&st.app)
		return v != nil && v.loaded && len(v.comments) == 2
	})) {
		return
	}
	v := nav.diff_view_shown(&st.app)
	text := string(st.app.doc.text)
	testing.expectf(t, strings.contains(text, "outdated: written on 2222222"), "no outdated thread: %s", text)
	testing.expect(t, strings.index(text, "outdated") < strings.index(text, "cached 14"))
	testing.expect(t, strings.index(text, "Why read the file twice") > strings.index(text, "cached 14"))
	testing.expect(t, strings.index(text, "Why read the file twice") < strings.index(text, "cached 15"))
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		nav.focus_changes(&st.app)
		prr_png(t, st, fmt.tprintf("%s/prr-files-diff.png", d))
		st.app.mode = .Normal
		type(st, "ds")
		prr_png(t, st, fmt.tprintf("%s/prr-split.png", d))
		type(st, "ds")
	}
	st.app.mode = .Normal

	// Line 1 is outside the diff's hunks (an expanded gap): no comment box there.
	gap := -1
	for row, i in v.rows {
		if row.kind == .Gap {
			gap = i
		}
	}
	if testing.expect(t, gap >= 0) {
		line_to(st, gap)
		enter(st)
		line_to(st, gap)
		ctrl_enter(st)
		testing.expectf(t, strings.contains(st.app.message, "not in the diff"), "message: %s", st.app.message)
		testing.expect_value(t, rs.compose.kind, nav.Prr_Box.None)
	}

	// Line 15 (head): the box. Esc keeps the text; Ctrl-Enter there brings it back.
	line15 := -1
	for row, i in v.rows {
		if row.kind == .Added && row.new_line == 14 {
			line15 = i
		}
	}
	if !testing.expect(t, line15 >= 0) {
		return
	}
	line_to(st, line15)
	ctrl_enter(st)
	testing.expect_value(t, nav.key_context(&st.app), nav.Key_Context.PR_Compose)
	type(st, "Please add a test.")
	esc(st)
	testing.expect(t, !rs.compose.open)
	testing.expect_value(t, nav.prr_unsent(&st.app), 1)
	line_to(st, line15)
	ctrl_enter(st)
	testing.expect_value(t, string(rs.compose.text[:]), "Please add a test.")
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		prr_png(t, st, fmt.tprintf("%s/prr-comment-box.png", d))
	}
	// Leaving the review keeps the box's text; nothing is sent.
	run_global(st, .PR_Leave, false)
	testing.expect(t, st.sess == origin)
	// Closing the review would drop it: asked first; No keeps the review open.
	answer = false
	testing.expect(t, !project_close(st, review_path))
	testing.expect_value(t, asked[len(asked) - 1], "Close pr-7 and drop 1 unsent review box?")
	answer = true
	session_activate(st, review)
	testing.expect_value(t, string(st.app.prs.rs.compose.text[:]), "Please add a test.")
	testing.expect_value(t, len(fake_mutations(&gh)), 0)
	rs = &st.app.prs.rs
	if nav.diff_view_shown(&st.app) == nil || !rs.compose.open {
		testing.expect(t, false, "the review lost its diff or box")
		return
	}

	// Ctrl-Enter: saved as a draft on the pinned head, on line 15 of the head side.
	ctrl_enter(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.compose.kind == .None && st.app.prs.rs.write == nil})) {
		return
	}
	muts := fake_mutations(&gh)
	testing.expect_value(t, len(muts), 1)
	testing.expect_value(t, muts[0], fmt.tprintf("addPullRequestReview parser.rs line=15 side=RIGHT commit=%s", head))
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.loaded && st.app.prs.rs.read == nil && st.app.prs.rs.detail.pending.comments == 1}))
	testing.expect_value(t, nav.prr_unsent(&st.app), 0)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return strings.contains(string(st.app.doc.text), "your draft")}))

	// Esc while GitHub holds a save: stopped, but GitHub got it. The box stays with a
	// retry, and Ctrl-Enter finds the saved draft instead of saving a second copy.
	v = nav.diff_view_shown(&st.app)
	line14 := -1
	for row, i in v.rows {
		if row.kind == .Added && row.new_line == 13 {
			line14 = i
		}
	}
	line_to(st, line14)
	ctrl_enter(st)
	type(st, "Second note.")
	sync.atomic_store(&gh.hold, true)
	ctrl_enter(st)
	testing.expect(t, rs.compose.saving)
	start := time.tick_now()
	for !sync.atomic_load(&gh.held) && time.duration_seconds(time.tick_since(start)) < 10 {
		time.sleep(time.Millisecond)
	}
	type(st, "x") // no typing while it saves
	esc(st)
	testing.expect(t, rs.compose.open, "Esc closed the box while it saved")
	sync.atomic_store(&gh.hold, false)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.write == nil && !st.app.prs.rs.compose.saving}))
	testing.expect(t, rs.compose.retry)
	testing.expect_value(t, string(rs.compose.text[:]), "Second note.")
	testing.expect_value(t, len(fake_mutations(&gh)), 2)
	ctrl_enter(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.compose.kind == .None && st.app.prs.rs.write == nil})) {
		return
	}
	testing.expectf(t, strings.contains(st.app.message, "no second copy"), "message: %s", st.app.message)
	testing.expect_value(t, len(fake_mutations(&gh)), 2)

	// v twice while GitHub holds the first: the second waits its turn (refused).
	cmd8(st)
	for rs.rows[rs.sel].kind != .File || rs.files[rs.rows[rs.sel].file].path != "src/cache.rs" {
		type(st, "j")
	}
	sync.atomic_store(&gh.hold, true)
	type(st, "v")
	type(st, "k")
	type(st, "k")
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "another change"), "message: %s", st.app.message)
	sync.atomic_store(&gh.hold, false)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.write == nil}))
	muts = fake_mutations(&gh)
	testing.expect_value(t, len(muts), 3)
	testing.expect_value(t, muts[2], "markFileAsViewed src/cache.rs")
	viewed, _, _ = nav.prr_progress(&st.app)
	testing.expect_value(t, viewed, 2)

	// GitHub's head moves on: the viewed mark and Approve are refused, nothing is asked.
	gh.head = "3333333333333333333333333333333333333333"
	type(st, "r")
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.loaded && st.app.prs.rs.read == nil && st.app.prs.rs.detail.head_oid != st.app.prs.review.pinned}))
	type(st, "v")
	testing.expectf(t, strings.contains(st.app.message, "newer than this review"), "message: %s", st.app.message)
	type(st, "S")
	testing.expect_value(t, nav.key_context(&st.app), nav.Key_Context.PR_Compose)
	tab(st)
	testing.expect_value(t, rs.compose.event, nav.Pr_Event.Approve)
	n_asked := len(asked)
	ctrl_enter(st)
	testing.expectf(t, strings.contains(rs.compose.error, "newer commits"), "error: %s", rs.compose.error)
	testing.expect_value(t, len(asked), n_asked)
	esc(st)

	// Back at the reviewed head: Approve asks; No sends nothing, Yes submits the
	// pending review it read.
	gh.head = head
	nav.focus_changes(&st.app)
	type(st, "r")
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.loaded && st.app.prs.rs.read == nil && st.app.prs.rs.detail.head_oid == st.app.prs.review.pinned}))
	type(st, "S")
	type(st, "Thanks!")
	testing.expect_value(t, rs.compose.event, nav.Pr_Event.Approve) // the box kept its choice
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		prr_png(t, st, fmt.tprintf("%s/prr-submit-box.png", d))
	}
	answer = false
	ctrl_enter(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(asked) == 3}))
	testing.expect_value(t, asked[2], "Submit your review of PR #7 as Approve?")
	testing.expect_value(t, len(fake_mutations(&gh)), 3)
	testing.expect_value(t, string(rs.compose.text[:]), "Thanks!")
	// A key between Ctrl-Enter and the question (Tab: Request changes): the yes is for
	// what the question showed, which is not the box any more. Nothing is sent.
	answer = true
	ctrl_enter(st)
	tab(st)
	testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(asked) == 4}))
	testing.expect_value(t, asked[3], "Submit your review of PR #7 as Approve?")
	testing.expectf(t, strings.contains(rs.compose.error, "changed after the question"), "error: %s", rs.compose.error)
	testing.expect_value(t, len(fake_mutations(&gh)), 3)
	tab(st)
	tab(st)
	testing.expect_value(t, rs.compose.event, nav.Pr_Event.Approve)
	ctrl_enter(st)
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return st.app.prs.rs.compose.kind == .None && st.app.prs.rs.write == nil})) {
		return
	}
	muts = fake_mutations(&gh)
	testing.expect_value(t, len(muts), 4)
	testing.expect_value(t, muts[3], "submitPullRequestReview RP1 APPROVE")

	// The user's checkout: no branch, ref, or file changed.
	after, _ := sh(work, "git for-each-ref --format='%(refname) %(objectname)'; git status --porcelain")
	testing.expect_value(t, after, before)
}

// The cursor to the reader's line `line`.
@(private = "file")
line_to :: proc(st: ^State, line: int) {
	app := &st.app
	app.mode = .Normal
	app.view.cursor = nav.line_start(app.doc, line)
	nav.ensure_visible(app, true)
}

@(private = "file")
prr_png :: proc(t: ^testing.T, st: ^State, path: string) {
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
