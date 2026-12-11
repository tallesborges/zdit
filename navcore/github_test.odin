package navcore

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The GitHub PR service (github.odin, github_pr.odin) with a fake gh: each call takes
// the next scripted reply and is recorded, so a test checks the exact requests (their
// variables, pages, and that reads and refused writes send no mutation). No test runs
// gh or reaches GitHub.

@(private = "file")
Fake_Call :: struct {
	args:  []string,
	input: string,
}

@(private = "file")
Fake :: struct {
	replies: []Gh_Reply,
	next:    int,
	calls:   [dynamic]Fake_Call,
}

@(private = "file")
fake_exec :: proc(g: ^Gh, args: []string, input: string, allocator: runtime.Allocator) -> Gh_Reply {
	f := (^Fake)(g.data)
	a := f.calls.allocator
	cargs := make([]string, len(args), a)
	for s, i in args {
		cargs[i] = strings.clone(s, a)
	}
	append(&f.calls, Fake_Call{cargs, strings.clone(input, a)})
	if f.next >= len(f.replies) {
		return {started = true, exit_code = 1, stderr = "fake: unexpected call"}
	}
	f.next += 1
	return f.replies[f.next - 1]
}

@(private = "file")
ok_reply :: proc(stdout: string) -> Gh_Reply {
	return {started = true, stdout = stdout}
}

@(private = "file")
fail_reply :: proc(code: int, stderr: string, stdout := "") -> Gh_Reply {
	return {started = true, exit_code = code, stdout = stdout, stderr = stderr}
}

@(private = "file")
HEAD :: "1111111111111111111111111111111111111111"
@(private = "file")
OLD_HEAD :: "2222222222222222222222222222222222222222"

@(private = "file")
REPO :: Gh_Repo{"github.example", "acme", "widget", "me"}

// A Gh with the fake; repo known unless `resolve`.
@(private = "file")
fake_gh :: proc(f: ^Fake, replies: ..Gh_Reply, resolve := false) -> Gh {
	f.replies = slice.clone(replies)
	f.calls = make([dynamic]Fake_Call)
	g := Gh{dir = "/nowhere", exec = fake_exec, data = f}
	if !resolve {
		g.repo = REPO
	}
	return g
}

@(private = "file")
test_arena :: proc(arena: ^virtual.Arena) -> runtime.Allocator {
	_ = virtual.arena_init_growing(arena)
	return virtual.arena_allocator(arena)
}

// The request's variables.
@(private = "file")
call_vars :: proc(c: Fake_Call) -> json.Value {
	v, _ := json_line(c.input)
	return jget(v, "variables")
}

@(private = "file")
call_query :: proc(c: Fake_Call) -> string {
	v, _ := json_line(c.input)
	return jstr(v, "query")
}

@(private = "file")
mutations :: proc(f: ^Fake) -> (names: [dynamic]string) {
	for c in f.calls {
		q := call_query(c)
		if strings.has_prefix(q, "mutation") {
			open := strings.index_byte(q, '{')
			paren := strings.index_byte(q[open:], '(')
			append(&names, q[open + 1:open + paren])
		}
	}
	return
}

@(private = "file")
pr_node :: proc(n: int, extra := "") -> string {
	return fmt.aprintf(`{{"id":"PR_%d","number":%d,"title":"t%d","url":"u","state":"OPEN","isDraft":false,"updatedAt":"2026-01-%02dT00:00:00Z","author":{{"login":"a"}},"headRefName":"h%d","headRefOid":"%s","baseRefName":"main","baseRefOid":"b","isCrossRepository":false,"headRepository":{{"nameWithOwner":"acme/widget"}},"headRepositoryOwner":{{"login":"acme"}},"reviewDecision":null%s}}`, n, n, n, n % 28 + 1, n, HEAD, extra)
}

@(private = "file")
page :: proc(path_open, path_close: string, has_next: bool, cursor: string, nodes: ..string) -> Gh_Reply {
	return ok_reply(fmt.aprintf(`{{"data":%s{{"pageInfo":{{"hasNextPage":%v,"endCursor":"%s"}},"nodes":[%s]}}%s}}`, path_open, has_next, cursor, strings.join(nodes, ","), path_close))
}

@(private = "file")
list_page :: proc(has_next: bool, cursor: string, nodes: ..string) -> Gh_Reply {
	return page(`{"repository":{"pullRequests":`, `}}`, has_next, cursor, ..nodes)
}

@(private = "file")
search_page :: proc(has_next: bool, cursor: string, nodes: ..string) -> Gh_Reply {
	return page(`{"search":`, `}`, has_next, cursor, ..nodes)
}

@(test)
gh_list_groups_pages_and_forks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	fork := pr_node(3, `,"x":1`)
	fork, _ = strings.replace(fork, `"isCrossRepository":false,"headRepository":{"nameWithOwner":"acme/widget"},"headRepositoryOwner":{"login":"acme"}`, `"isCrossRepository":true,"headRepository":null,"headRepositoryOwner":{"login":"someone"}`, 1)
	f: Fake
	g := fake_gh(&f,
		ok_reply(`{"nameWithOwner":"acme/widget","url":"https://github.example/acme/widget"}`),
		ok_reply(`{"data":{"viewer":{"login":"me"}}}`),
		ok_reply(`{"number":7}`),
		list_page(true, "c1", pr_node(9), pr_node(7), pr_node(5)),
		list_page(false, "c2", fork),
		search_page(false, "s1", pr_node(5)),
		resolve = true,
	)
	list, err := pr_list(&g, context.allocator)
	testing.expect_value(t, err.kind, Gh_Error_Kind.None)
	testing.expect_value(t, list.repo.host, "github.example")
	testing.expect_value(t, list.repo.viewer, "me")
	nums: [dynamic]int
	for p in list.prs {
		append(&nums, p.number)
	}
	testing.expectf(t, slice.equal(nums[:], []int{7, 5, 9, 3}), "order %v", nums)
	testing.expect_value(t, list.prs[0].group, Pr_Group.Current_Branch)
	testing.expect_value(t, list.prs[1].group, Pr_Group.Review_Requested)
	testing.expect_value(t, list.prs[2].group, Pr_Group.Other)
	testing.expect(t, list.prs[3].cross_repo)
	testing.expect_value(t, list.prs[3].head_repo, "")
	testing.expect_value(t, list.prs[3].head_owner, "someone")

	testing.expect_value(t, len(f.calls), 6)
	testing.expect(t, slice.equal(f.calls[0].args, []string{"repo", "view", "--json", "nameWithOwner,url"}))
	testing.expect(t, slice.equal(f.calls[2].args, []string{"pr", "view", "--json", "number"}))
	for c in f.calls[3:] {
		testing.expect(t, slice.equal(c.args, []string{"api", "graphql", "--hostname", "github.example"}))
	}
	v1, v2 := call_vars(f.calls[3]), call_vars(f.calls[4])
	testing.expect_value(t, jstr(v1, "owner"), "acme")
	testing.expect_value(t, jstr(v1, "name"), "widget")
	_, after_null := jget(v1, "after").(json.Null)
	testing.expect(t, after_null)
	testing.expect_value(t, jstr(v2, "after"), "c1")
	testing.expect(t, strings.contains(jstr(call_vars(f.calls[5]), "q"), "repo:acme/widget is:pr is:open review-requested:@me"))
	testing.expect_value(t, len(mutations(&f)), 0)
}

@(test)
gh_list_current_branch :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	{
		// The branch's PR is merged: read by number, still first.
		merged, _ := strings.replace(pr_node(12), `"state":"OPEN"`, `"state":"MERGED"`, 1)
		f: Fake
		g := fake_gh(&f, ok_reply(`{"number":12}`), list_page(false, "", pr_node(9)), search_page(false, ""), ok_reply(fmt.tprintf(`{{"data":{{"repository":{{"pullRequest":%s}}}}}}`, merged)))
		list, err := pr_list(&g, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, len(list.prs), 2)
		testing.expect_value(t, list.prs[0].number, 12)
		testing.expect_value(t, list.prs[0].state, "MERGED")
		testing.expect_value(t, list.prs[0].group, Pr_Group.Current_Branch)
		testing.expect_value(t, jint(call_vars(f.calls[3]), "number"), 12)
	}
	{
		// No PR for the branch (or a detached HEAD): no group, no error.
		f: Fake
		g := fake_gh(&f, fail_reply(1, `no pull requests found for branch "work"`), list_page(false, "", pr_node(9)), search_page(false, ""))
		list, err := pr_list(&g, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, len(list.prs), 1)
		testing.expect_value(t, list.prs[0].group, Pr_Group.Other)
		testing.expect_value(t, len(f.calls), 3)
	}
	{
		// A login error while finding it stops the list.
		f: Fake
		g := fake_gh(&f, fail_reply(1, "HTTP 401: Bad credentials (https://api.github.com/graphql)"))
		_, err := pr_list(&g, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Auth)
		testing.expect_value(t, len(f.calls), 1)
	}
}

@(test)
gh_errors_say_what_to_do :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	Case :: struct {
		reply:   Gh_Reply,
		kind:    Gh_Error_Kind,
		message: string,
	}
	cases := []Case {
		{{}, .No_Gh, "brew install gh"},
		{fail_reply(4, "To get started with GitHub CLI, please run:  gh auth login\nAlternatively, populate the GH_TOKEN environment variable"), .Auth, "gh auth login --hostname github.example"},
		{fail_reply(1, "gh: HTTP 401: Bad credentials"), .Auth, "gh auth login --hostname github.example"},
		{fail_reply(1, "gh: x", `{"errors":[{"type":"INSUFFICIENT_SCOPES","message":"Your token has not been granted the required scopes"}]}`), .Scopes, "gh auth refresh --hostname github.example --scopes repo"},
		{fail_reply(1, "gh: Resource protected by organization SAML enforcement."), .Sso, "authorize it for SSO"},
		{fail_reply(1, "error connecting to github.example"), .Network, "Cannot reach github.example"},
		{fail_reply(1, "gh: Could not resolve", `{"data":{"repository":{"pullRequest":null}},"errors":[{"type":"NOT_FOUND","message":"Could not resolve to a PullRequest with the number of 4."}]}`), .Not_Found, "number of 4"},
		{fail_reply(1, "gh: API rate limit exceeded for user"), .Rate_Limit, "rate limit"},
		{ok_reply("not json"), .Bad_Reply, "cannot read"},
	}
	for c in cases {
		f: Fake
		g := fake_gh(&f, c.reply)
		_, err := pr_detail(&g, 4, context.allocator)
		testing.expectf(t, err.kind == c.kind, "%v: kind %v, want %v", c.message, err.kind, c.kind)
		testing.expectf(t, strings.contains(err.message, c.message), "message %q, want %q", err.message, c.message)
		testing.expect_value(t, len(f.calls), 1) // nothing after the error
	}
	{
		// gh repo view in a folder without a GitHub remote.
		f: Fake
		g := fake_gh(&f, fail_reply(1, "no git remotes found"), resolve = true)
		_, err := pr_list(&g, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.No_Repo)
		testing.expect(t, strings.contains(err.message, "gh repo set-default"))
	}
	{
		// A page that names itself as the next one: stop, not loop.
		f: Fake
		g := fake_gh(&f, ok_reply(`{"number":0}`), list_page(true, "c1", pr_node(1)), list_page(true, "c1", pr_node(2)))
		_, err := pr_list(&g, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Bad_Reply)
		testing.expect_value(t, len(f.calls), 3)
	}
}

@(private = "file")
REVIEW_COMMENT :: `{{"id":"%s","body":"%s","createdAt":"%s","url":"u","state":"%s","author":{{"login":"%s"}},"viewerDidAuthor":%v,"pullRequestReview":{{"id":"%s"}},"replyTo":%s,"commit":{{"oid":"c"}},"originalCommit":{{"oid":"o"}}}}`

@(private = "file")
review_comment :: proc(id, body, at, state, author: string, mine: bool, review: string, reply_to := "") -> string {
	rt := "null" if len(reply_to) == 0 else fmt.tprintf(`{{"id":"%s"}}`, reply_to)
	return fmt.aprintf(REVIEW_COMMENT, id, body, at, state, author, mine, review, rt)
}

@(private = "file")
PENDING_NODE :: `{{"id":"%s","viewerDidAuthor":true,"body":"","commit":{{"oid":"%s"}},"comments":{{"totalCount":%d,"nodes":[%s]}}}}`

@(private = "file")
pending_node_json :: proc(id, commit: string, comments: ..string) -> string {
	return fmt.aprintf(PENDING_NODE, id, commit, len(comments), strings.join(comments, ","))
}

@(test)
gh_detail_overview_threads_files :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	t1 := fmt.aprintf(`{{"id":"T1","path":"a.odin","line":12,"originalLine":10,"startLine":null,"originalStartLine":null,"diffSide":"RIGHT","startDiffSide":null,"isResolved":false,"isOutdated":false,"subjectType":"LINE","resolvedBy":null,"viewerCanReply":true,"viewerCanResolve":true,"viewerCanUnresolve":false,"comments":{{"pageInfo":{{"hasNextPage":true,"endCursor":"tc1"}},"nodes":[%s]}}}}`, review_comment("C1", "first", "2026-01-02T00:00:00Z", "SUBMITTED", "bob", false, "R1"))
	t2 := fmt.aprintf(`{{"id":"T2","path":"b.odin","line":null,"originalLine":7,"startLine":null,"originalStartLine":5,"diffSide":"LEFT","startDiffSide":"LEFT","isResolved":true,"isOutdated":true,"subjectType":"LINE","resolvedBy":{{"login":"carol"}},"viewerCanReply":true,"viewerCanResolve":false,"viewerCanUnresolve":true,"comments":{{"pageInfo":{{"hasNextPage":false,"endCursor":"x"}},"nodes":[%s]}}}}`, review_comment("C9", "draft", "2026-01-05T00:00:00Z", "PENDING", "me", true, "RP"))
	detail := fmt.aprintf(`{{"data":{{"repository":{{"pullRequest":%s}}}}}}`, pr_node(4, fmt.tprintf(`,"body":"PR text","createdAt":"2026-01-01T00:00:00Z","viewerDidAuthor":false,"maintainerCanModify":true,"additions":5,"deletions":2,"changedFiles":3,` +
		`"files":{{"pageInfo":{{"hasNextPage":true,"endCursor":"f1"}},"nodes":[{{"path":"a.odin","changeType":"MODIFIED","additions":4,"deletions":1,"viewerViewedState":"VIEWED"}},{{"path":"b.odin","changeType":"DELETED","additions":0,"deletions":1,"viewerViewedState":"DISMISSED"}}]}},` +
		`"comments":{{"pageInfo":{{"hasNextPage":false,"endCursor":"x"}},"nodes":[{{"id":"IC2","body":"later","createdAt":"2026-01-04T00:00:00Z","url":"u","author":null,"viewerDidAuthor":false,"isMinimized":true}},{{"id":"IC1","body":"hello","createdAt":"2026-01-02T00:00:00Z","url":"u","author":{{"login":"bob"}},"viewerDidAuthor":false,"isMinimized":false}}]}},` +
		`"reviews":{{"pageInfo":{{"hasNextPage":false,"endCursor":"x"}},"nodes":[{{"id":"R1","state":"APPROVED","body":"","submittedAt":"2026-01-03T00:00:00Z","createdAt":"2026-01-03T00:00:00Z","url":"u","author":{{"login":"bob"}},"viewerDidAuthor":false,"commit":{{"oid":"%s"}},"comments":{{"totalCount":2}}}},{{"id":"RP","state":"PENDING","body":"","submittedAt":null,"createdAt":"2026-01-05T00:00:00Z","url":"u","author":{{"login":"me"}},"viewerDidAuthor":true,"commit":{{"oid":"%s"}}}}]}},` +
		`"reviewThreads":{{"pageInfo":{{"hasNextPage":false,"endCursor":"x"}},"nodes":[%s,%s]}},` +
		`"pending":{{"nodes":[%s]}}`, HEAD, HEAD, t1, t2, pending_node_json("RP", HEAD, `{"id":"C9","path":"b.odin","line":null,"startLine":null,"body":"draft","replyTo":null}`))))
	f: Fake
	g := fake_gh(&f,
		ok_reply(detail),
		page(`{"repository":{"pullRequest":{"files":`, `}}}`, false, "f2", `{"path":"c.odin","changeType":"ADDED","additions":1,"deletions":0,"viewerViewedState":"UNVIEWED"}`),
		page(`{"node":{"comments":`, `}}`, false, "tc2", review_comment("C2", "reply", "2026-01-06T00:00:00Z", "SUBMITTED", "me", true, "R2", "C1")),
	)
	d, err := pr_detail(&g, 4, context.allocator)
	testing.expect_value(t, err.kind, Gh_Error_Kind.None)
	testing.expect_value(t, d.number, 4)
	testing.expect_value(t, d.body, "PR text")
	testing.expect_value(t, d.fetch_ref, "refs/pull/4/head")
	testing.expect_value(t, d.head_oid, HEAD)
	testing.expect(t, !d.cut)

	testing.expect_value(t, len(d.files), 3)
	testing.expect_value(t, d.files[0].viewed, Pr_Viewed.Viewed)
	testing.expect_value(t, d.files[1].viewed, Pr_Viewed.Dismissed)
	testing.expect_value(t, d.files[2].path, "c.odin")
	testing.expect_value(t, d.files[2].viewed, Pr_Viewed.Unviewed)

	// The overview: comments and submitted reviews by time; the pending review is not in it.
	testing.expect_value(t, len(d.conversation), 3)
	testing.expect_value(t, d.conversation[0].id, "IC1")
	testing.expect_value(t, d.conversation[1].id, "R1")
	testing.expect_value(t, d.conversation[1].kind, Pr_Post_Kind.Review)
	testing.expect_value(t, d.conversation[1].state, "APPROVED")
	testing.expect_value(t, d.conversation[1].body, "") // an approval without a comment is kept
	testing.expect_value(t, d.conversation[1].inline, 2)
	testing.expect_value(t, d.conversation[2].author, "")
	testing.expect(t, d.conversation[2].minimized)

	// Inline threads: separate, with all their comments.
	testing.expect_value(t, len(d.threads), 2)
	a, b := d.threads[0], d.threads[1]
	testing.expect_value(t, a.line, 12)
	testing.expect_value(t, a.side, Pr_Side.Right)
	testing.expect_value(t, a.start_side, Pr_Side.Right)
	testing.expect_value(t, len(a.comments), 2)
	testing.expect_value(t, a.comments[1].reply_to, "C1")
	testing.expect(t, !a.pending)
	testing.expect_value(t, b.line, 0)
	testing.expect_value(t, b.original_start_line, 5)
	testing.expect_value(t, b.side, Pr_Side.Left)
	testing.expect(t, b.outdated && b.resolved && b.pending)
	testing.expect_value(t, b.resolved_by, "carol")

	testing.expect_value(t, d.pending.id, "RP")
	testing.expect_value(t, d.pending.commit, HEAD)
	testing.expect_value(t, d.pending.comments, 1)

	testing.expect_value(t, len(f.calls), 3)
	testing.expect_value(t, jint(call_vars(f.calls[0]), "number"), 4)
	testing.expect(t, strings.contains(call_query(f.calls[1]), "files(first:100,after:$after)"))
	testing.expect_value(t, jstr(call_vars(f.calls[1]), "after"), "f1")
	testing.expect_value(t, jstr(call_vars(f.calls[2]), "id"), "T1")
	testing.expect_value(t, jstr(call_vars(f.calls[2]), "after"), "tc1")
	testing.expect_value(t, len(mutations(&f)), 0)
}

@(private = "file")
state_reply :: proc(mine: bool, head: string, pending := "") -> Gh_Reply {
	return ok_reply(fmt.aprintf(`{{"data":{{"repository":{{"pullRequest":{{"id":"PR_4","headRefOid":"%s","viewerDidAuthor":%v,"pending":{{"nodes":[%s]}}}}}}}}}}`, head, mine, pending))
}

// One file's diff: lines 1-4 of the base, 1-5 of the head in one hunk, then a second hunk.
@(private = "file")
PATCH :: `diff --git a/a.odin b/a.odin
index 1..2 100644
--- a/a.odin
+++ b/a.odin
@@ -1,4 +1,5 @@ proc
 one
-two
+TWO
+two and a half
 three
 four
@@ -20,2 +21,3 @@
 twenty
+new
 twenty-one
\ No newline at end of file
`

@(test)
gh_anchor_only_diff_lines :: proc(t: ^testing.T) {
	Case :: struct {
		a:  Pr_Anchor,
		ok: bool,
	}
	cases := []Case {
		{{path = "a.odin", line = 2, side = .Right}, true}, // added
		{{path = "a.odin", line = 1, side = .Right}, true}, // context
		{{path = "a.odin", line = 1, side = .Left}, true}, // context, base side
		{{path = "a.odin", line = 2, side = .Left}, true}, // deleted
		{{path = "a.odin", line = 6, side = .Right}, false}, // after the hunk
		{{path = "a.odin", line = 5, side = .Left}, false},
		{{path = "a.odin", line = 22, side = .Right}, true},
		{{path = "a.odin", line = 10, side = .Right}, false}, // between hunks
		{{path = "a.odin", line = 4, side = .Right, start_line = 2, start_side = .Right}, true},
		{{path = "a.odin", line = 3, side = .Right, start_line = 2, start_side = .Left}, true}, // deleted to added
		{{path = "a.odin", line = 21, side = .Right, start_line = 2, start_side = .Right}, false}, // two hunks
		{{path = "a.odin", line = 2, side = .Right, start_line = 4, start_side = .Right}, false}, // backwards
		{{path = "a.odin", line = 0, side = .Right}, false},
		{{line = 2, side = .Right}, false},
	}
	for c, i in cases {
		ok, why := pr_anchor_check(PATCH, c.a)
		testing.expectf(t, ok == c.ok, "case %d: %v (%s)", i, ok, why)
	}
	ok, _ := pr_anchor_check("Binary files a/x and b/x differ\n", {path = "x", line = 1})
	testing.expect(t, !ok)
}

@(test)
gh_comment_creates_pending_review_once :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	req := Pr_Comment_Request {
		number = 4,
		head   = HEAD,
		anchor = {path = "a.odin", line = 3, side = .Right, start_line = 2, start_side = .Left},
		body   = "Why \"two\"?\nSee below.",
		patch  = PATCH,
	}
	thread_added := ok_reply(`{"data":{"addPullRequestReviewThread":{"thread":{"id":"TN","comments":{"nodes":[{"id":"CN"}]}}}}}`)
	{
		// No pending review: the review and its first thread in one request, on the
		// reviewed commit, with no event (so it stays pending).
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), ok_reply(`{"data":{"addPullRequestReview":{"pullRequestReview":{"id":"RN","comments":{"nodes":[{"id":"CN"}]}}}}}`))
		saved, err := pr_add_comment(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect(t, saved.review_created && !saved.duplicate && !saved.head_moved)
		testing.expect_value(t, saved.review_id, "RN")
		testing.expect_value(t, saved.comment_id, "CN")
		testing.expect(t, slice.equal(mutations(&f)[:], []string{"addPullRequestReview"}))
		testing.expect(t, strings.contains(call_query(f.calls[1]), "threads:[{"))
		v := call_vars(f.calls[1])
		testing.expect_value(t, jstr(v, "pr"), "PR_4")
		testing.expect_value(t, jstr(v, "commit"), HEAD)
		testing.expect(t, jget(v, "event") == nil)
		testing.expect_value(t, jstr(v, "path"), "a.odin")
		testing.expect_value(t, jstr(v, "body"), req.body)
		testing.expect_value(t, jint(v, "line"), 3)
		testing.expect_value(t, jstr(v, "side"), "RIGHT")
		testing.expect_value(t, jint(v, "startLine"), 2)
		testing.expect_value(t, jstr(v, "startSide"), "LEFT")
	}
	{
		// The viewer's pending review on the same commit: resumed, not a second one. The
		// PR has moved on since: said, still anchored on the reviewed commit.
		f: Fake
		g := fake_gh(&f, state_reply(false, OLD_HEAD, pending_node_json("RP", HEAD)), thread_added)
		one := req
		one.anchor = {path = "a.odin", line = 2, side = .Right, start_line = 2, start_side = .Right} // a range of one line
		saved, err := pr_add_comment(&g, one, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect(t, !saved.review_created && saved.head_moved)
		testing.expect_value(t, saved.review_id, "RP")
		testing.expect_value(t, saved.thread_id, "TN")
		testing.expect(t, slice.equal(mutations(&f)[:], []string{"addPullRequestReviewThread"}))
		v := call_vars(f.calls[1])
		testing.expect_value(t, jstr(v, "review"), "RP")
		testing.expect(t, jget(v, "startLine") == nil && jget(v, "startSide") == nil)
	}
	dup := fmt.aprintf(`{{"id":"CD","path":"a.odin","originalLine":3,"originalStartLine":2,"body":%s,"replyTo":null}}`, jq(req.body))
	{
		// A retry of a save whose reply was lost: the saved draft, no copy.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", HEAD, dup)))
		again := req
		again.retry = true
		saved, err := pr_add_comment(&g, again, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect(t, saved.duplicate)
		testing.expect_value(t, saved.comment_id, "CD")
		testing.expect_value(t, len(f.calls), 1)
	}
	{
		// The retry finds its draft on the second page of drafts.
		f: Fake
		pending := fmt.aprintf(`{{"id":"RP","viewerDidAuthor":true,"body":"","commit":{{"oid":"%s"}},"comments":{{"totalCount":101,"pageInfo":{{"hasNextPage":true,"endCursor":"d1"}},"nodes":[]}}}}`, HEAD)
		g := fake_gh(&f, state_reply(false, HEAD, pending), page(`{"node":{"comments":`, `}}`, false, "d2", dup))
		again := req
		again.retry = true
		saved, err := pr_add_comment(&g, again, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect(t, saved.duplicate)
		testing.expect_value(t, jstr(call_vars(f.calls[1]), "id"), "RP")
		testing.expect_value(t, jstr(call_vars(f.calls[1]), "after"), "d1")
		testing.expect_value(t, len(mutations(&f)), 0)
	}
	{
		// Not a retry: the same text on the same lines is a new comment (the user wrote it
		// twice, or on the other side).
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", HEAD, dup)), thread_added)
		saved, err := pr_add_comment(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect(t, !saved.duplicate)
		testing.expect(t, slice.equal(mutations(&f)[:], []string{"addPullRequestReviewThread"}))
	}
	{
		// A pending review on another commit: refused, nothing written.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", OLD_HEAD)))
		_, err := pr_add_comment(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Stale)
		testing.expect(t, strings.contains(err.message, "2222222"))
		testing.expect_value(t, len(mutations(&f)), 0)
	}
	{
		// Refused before any request: outside the diff, an empty body, a short head.
		bad := []Pr_Comment_Request {
			{number = 4, head = HEAD, anchor = {path = "a.odin", line = 10, side = .Right}, body = "x", patch = PATCH},
			{number = 4, head = HEAD, anchor = {path = "a.odin", line = 2, side = .Right}, body = "  \n", patch = PATCH},
			{number = 4, head = "1111111", anchor = {path = "a.odin", line = 2, side = .Right}, body = "x", patch = PATCH},
		}
		for r in bad {
			f: Fake
			g := fake_gh(&f)
			_, err := pr_add_comment(&g, r, context.allocator)
			testing.expect_value(t, err.kind, Gh_Error_Kind.Refused)
			testing.expect_value(t, len(f.calls), 0)
		}
	}
	{
		// GitHub refuses the first comment: its review is refused with it.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), fail_reply(1, "gh: x", `{"errors":[{"message":"pull_request_review_thread.line must be part of the diff"}]}`))
		_, err := pr_add_comment(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Api)
		testing.expect(t, strings.contains(err.message, "must be part of the diff"))
		testing.expect_value(t, len(mutations(&f)), 1)
	}
	{
		// A reply without the new comment is not a save.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", HEAD)), ok_reply(`{"data":{"addPullRequestReviewThread":{"thread":null}}}`))
		_, err := pr_add_comment(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Bad_Reply)
	}
}

@(test)
gh_reply_goes_to_the_pending_review :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	req := Pr_Reply_Request{number = 4, head = HEAD, thread_id = "T1", reply_to = "C1", body = "+1"}
	replied := ok_reply(`{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"CR"}}}}`)
	{
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), ok_reply(`{"data":{"addPullRequestReview":{"pullRequestReview":{"id":"RN"}}}}`), replied)
		saved, err := pr_reply(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, saved.comment_id, "CR")
		testing.expect(t, saved.review_created)
		testing.expect(t, slice.equal(mutations(&f)[:], []string{"addPullRequestReview", "addPullRequestReviewThreadReply"}))
		testing.expect(t, jget(call_vars(f.calls[1]), "event") == nil)
		v := call_vars(f.calls[2])
		testing.expect_value(t, jstr(v, "review"), "RN")
		testing.expect_value(t, jstr(v, "thread"), "T1")
	}
	{
		// A retry: the same text in another thread is not its draft; in this thread it is.
		again := req
		again.retry = true
		other := `{"id":"CO","path":"a.odin","originalLine":1,"originalStartLine":null,"body":"+1","replyTo":{"id":"C7"}}`
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", HEAD, other)), replied)
		saved, err := pr_reply(&g, again, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect(t, !saved.duplicate)
		same := `{"id":"CS","path":"a.odin","originalLine":1,"originalStartLine":null,"body":"+1","replyTo":{"id":"C1"}}`
		f2: Fake
		g2 := fake_gh(&f2, state_reply(false, HEAD, pending_node_json("RP", HEAD, same)))
		saved, err = pr_reply(&g2, again, context.allocator)
		testing.expect(t, saved.duplicate && err.kind == .None)
		testing.expect_value(t, len(f2.calls), 1)
	}
	{
		// No comment in GitHub's answer: not saved.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", HEAD)), ok_reply(`{"data":{"addPullRequestReviewThreadReply":{"comment":null}}}`))
		_, err := pr_reply(&g, req, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Bad_Reply)
	}
}

@(test)
gh_submit_review :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	submitted := ok_reply(`{"data":{"submitPullRequestReview":{"pullRequestReview":{"id":"RP","state":"CHANGES_REQUESTED","url":"u"}}}}`)
	added := ok_reply(`{"data":{"addPullRequestReview":{"pullRequestReview":{"id":"RN","state":"APPROVED","url":"u"}}}}`)
	{
		// The pending review with its drafts.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD, pending_node_json("RP", HEAD, `{"id":"C"}`)), submitted)
		done, err := pr_submit(&g, {number = 4, head = HEAD, event = .Request_Changes, body = "Please fix", pending_id = "RP"}, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, done.state, "CHANGES_REQUESTED")
		testing.expect(t, slice.equal(mutations(&f)[:], []string{"submitPullRequestReview"}))
		v := call_vars(f.calls[1])
		testing.expect_value(t, jstr(v, "review"), "RP")
		testing.expect_value(t, jstr(v, "event"), "REQUEST_CHANGES")
		testing.expect_value(t, jstr(v, "body"), "Please fix")
	}
	{
		// No draft: Approve with no body is a new review on the reviewed commit.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), added)
		done, err := pr_submit(&g, {number = 4, head = HEAD, event = .Approve}, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, done.review_id, "RN")
		testing.expect(t, slice.equal(mutations(&f)[:], []string{"addPullRequestReview"}))
		v := call_vars(f.calls[1])
		testing.expect_value(t, jstr(v, "event"), "APPROVE")
		testing.expect_value(t, jstr(v, "commit"), HEAD)
		testing.expect(t, jget(v, "body") == nil)
	}
	refused := []struct {
		state: Gh_Reply,
		req:   Pr_Submit_Request,
		kind:  Gh_Error_Kind,
	} {
		// Comment without a body or drafts.
		{state_reply(false, HEAD), {number = 4, head = HEAD, event = .Comment, body = " "}, .Refused},
		// Approve on the viewer's own PR.
		{state_reply(true, HEAD), {number = 4, head = HEAD, event = .Approve}, .Refused},
		// A pending review the user did not see (made in another window).
		{state_reply(false, HEAD, pending_node_json("RX", HEAD)), {number = 4, head = HEAD, event = .Approve}, .Stale},
		// Approve after the PR moved past the reviewed commit: not for unread code.
		{state_reply(false, OLD_HEAD), {number = 4, head = HEAD, event = .Approve}, .Stale},
		// The seen pending review is gone (submitted elsewhere).
		{state_reply(false, HEAD), {number = 4, head = HEAD, event = .Approve, pending_id = "RP"}, .Stale},
	}
	for r, i in refused {
		f: Fake
		g := fake_gh(&f, r.state)
		_, err := pr_submit(&g, r.req, context.allocator)
		testing.expectf(t, err.kind == r.kind, "case %d: %v", i, err.kind)
		testing.expect_value(t, len(f.calls), 1)
		testing.expect_value(t, len(mutations(&f)), 0)
	}
}

@(test)
gh_viewed_marks_and_discard :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	f: Fake
	g := fake_gh(&f, ok_reply(`{"data":{"markFileAsViewed":{"clientMutationId":null}}}`), ok_reply(`{"data":{"unmarkFileAsViewed":{"clientMutationId":null}}}`))
	testing.expect_value(t, pr_set_viewed(&g, "PR_4", "a.odin", true, context.allocator).kind, Gh_Error_Kind.None)
	testing.expect_value(t, pr_set_viewed(&g, "PR_4", "a.odin", false, context.allocator).kind, Gh_Error_Kind.None)
	testing.expect(t, slice.equal(mutations(&f)[:], []string{"markFileAsViewed", "unmarkFileAsViewed"}))
	testing.expect_value(t, jstr(call_vars(f.calls[0]), "path"), "a.odin")
	testing.expect_value(t, jstr(call_vars(f.calls[0]), "pr"), "PR_4")

	{
		f2: Fake
		g2 := fake_gh(&f2, state_reply(false, HEAD, pending_node_json("RP", HEAD)), ok_reply(`{"data":{"deletePullRequestReview":{"pullRequestReview":{"id":"RP"}}}}`))
		testing.expect_value(t, pr_discard_pending(&g2, 4, "RP", context.allocator).kind, Gh_Error_Kind.None)
		testing.expect(t, slice.equal(mutations(&f2)[:], []string{"deletePullRequestReview"}))
	}
	{
		f2: Fake
		g2 := fake_gh(&f2, state_reply(false, HEAD, pending_node_json("RX", HEAD)))
		testing.expect_value(t, pr_discard_pending(&g2, 4, "RP", context.allocator).kind, Gh_Error_Kind.Stale)
		testing.expect_value(t, len(mutations(&f2)), 0)
	}
	{
		f2: Fake
		g2 := fake_gh(&f2, state_reply(false, HEAD, pending_node_json("RP", HEAD, `{"id":"C"}`)))
		p, err := pr_pending(&g2, 4, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, p.id, "RP")
		testing.expect_value(t, p.comments, 1)
		testing.expect_value(t, len(mutations(&f2)), 0)
	}
}

@(test)
gh_job_runs_on_a_thread :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	f: Fake
	_ = fake_gh(&f, list_page(false, "", pr_node(9)), search_page(false, ""))
	f.replies = slice.concatenate([][]Gh_Reply{{ok_reply(`{"number":0}`)}, f.replies})
	@(static) notified: bool
	notified = false
	dir := strings.clone("/nowhere")
	j := pr_job_start(dir, REPO, Pr_List_Request{}, 3, proc() {sync.atomic_store(&notified, true)}, fake_exec, &f)
	defer pr_job_free(j)
	delete(dir) // the job keeps its own copy
	deadline := time.tick_now()
	for !pr_job_done(j) && time.tick_since(deadline) < 10 * time.Second {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, pr_job_done(j))
	testing.expect(t, sync.atomic_load(&notified))
	testing.expect_value(t, j.gen, 3)
	testing.expect_value(t, j.err.kind, Gh_Error_Kind.None)
	list, ok := j.result.(Pr_List)
	testing.expect(t, ok)
	testing.expect_value(t, len(list.prs), 1)
	testing.expect_value(t, j.gh.dir, "/nowhere")
}

@(test)
gh_remote_for_the_base_repository :: proc(t: ^testing.T) {
	remotes := `fork	git@github.example:someone/widget.git (fetch)
fork	git@github.example:someone/widget.git (push)
mirror	https://github.example/acme/widget-mirror (fetch)
up	ssh://git@github.example:22/Acme/Widget.git (fetch)
up	ssh://git@github.example:22/Acme/Widget.git (push)
`
	testing.expect_value(t, gh_remote_for(remotes, REPO), "up")
	testing.expect_value(t, gh_remote_for("origin\thttps://github.example/acme/widget/ (fetch)\n", REPO), "origin")
	testing.expect_value(t, gh_remote_for("origin\thttps://user@github.example/acme/widget.git (fetch)\n", REPO), "origin")
	testing.expect_value(t, gh_remote_for("origin\tgit@github.com:acme/widget.git (fetch)\n", REPO), "") // another host
	testing.expect_value(t, gh_remote_for(remotes[:strings.index(remotes, "up")], REPO), "")
}

// A folder's viewed marks: PR_VIEWED_BATCH files per request, each after a fresh read
// of the PR head; paths only as variables; a head that moves between batches, or a
// failed batch, stops with the batches before it counted.
@(test)
gh_viewed_paths_in_batches :: proc(t: ^testing.T) {
	arena: virtual.Arena
	context.allocator = test_arena(&arena)
	defer virtual.arena_destroy(&arena)
	paths := make([]string, PR_VIEWED_BATCH + 7)
	for &p, i in paths {
		p = fmt.aprintf("dir/f%02d.odin", i)
	}
	paths[3] = `dir/we"ird } $p0 \ name.odin`
	ok_batch :: proc(n: int) -> Gh_Reply {
		parts := make([dynamic]string)
		for i in 0 ..< n {
			append(&parts, fmt.aprintf(`"f%d":{{"clientMutationId":null}}`, i))
		}
		return ok_reply(fmt.aprintf(`{{"data":{{%s}}}}`, strings.join(parts[:], ",")))
	}
	{
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), ok_batch(PR_VIEWED_BATCH), state_reply(false, HEAD), ok_batch(7))
		done, err := pr_set_viewed_paths(&g, "PR_4", paths, true, 4, HEAD, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, done.sent, len(paths))
		testing.expect_value(t, len(f.calls), 4)
		q := call_query(f.calls[1])
		testing.expect_value(t, strings.count(q, "markFileAsViewed("), PR_VIEWED_BATCH)
		testing.expect(t, !strings.contains(q, "dir/"), "a path in the query text")
		testing.expect_value(t, jstr(call_vars(f.calls[1]), "p3"), paths[3])
		testing.expect_value(t, jstr(call_vars(f.calls[1]), "pr"), "PR_4")
		testing.expect_value(t, jstr(call_vars(f.calls[3]), "p6"), paths[len(paths) - 1])
		testing.expect_value(t, strings.count(call_query(f.calls[3]), "markFileAsViewed("), 7)
	}
	{
		// Clearing: the unmark mutation.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), ok_batch(2))
		done, err := pr_set_viewed_paths(&g, "PR_4", paths[:2], false, 4, HEAD, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.None)
		testing.expect_value(t, done.sent, 2)
		testing.expect_value(t, strings.count(call_query(f.calls[1]), "unmarkFileAsViewed("), 2)
	}
	{
		// The head moves after the first batch: the second is not sent.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), ok_batch(PR_VIEWED_BATCH), state_reply(false, OLD_HEAD))
		done, err := pr_set_viewed_paths(&g, "PR_4", paths, true, 4, HEAD, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Stale)
		testing.expect_value(t, done.sent, PR_VIEWED_BATCH)
		testing.expect_value(t, len(mutations(&f)), 1)
	}
	{
		// The second batch fails (GitHub did part of it): the first one counts.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD), ok_batch(PR_VIEWED_BATCH), state_reply(false, HEAD), fail_reply(1, "", `{"data":{"f0":{"clientMutationId":null},"f1":null},"errors":[{"message":"Something went wrong"}]}`))
		done, err := pr_set_viewed_paths(&g, "PR_4", paths, true, 4, HEAD, context.allocator)
		testing.expect(t, err.kind != .None)
		testing.expect_value(t, done.sent, PR_VIEWED_BATCH)
	}
	{
		// Another PR id, no head, or no files: nothing is sent.
		f: Fake
		g := fake_gh(&f, state_reply(false, HEAD))
		_, err := pr_set_viewed_paths(&g, "PR_9", paths, true, 4, HEAD, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Stale)
		testing.expect_value(t, len(mutations(&f)), 0)
		f2: Fake
		g2 := fake_gh(&f2)
		_, err = pr_set_viewed_paths(&g2, "PR_4", paths, true, 4, "", context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Refused)
		_, err = pr_set_viewed_paths(&g2, "PR_4", nil, true, 4, HEAD, context.allocator)
		testing.expect_value(t, err.kind, Gh_Error_Kind.Refused)
		testing.expect_value(t, len(f2.calls), 0)
	}
}
