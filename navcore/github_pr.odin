package navcore

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"

// Pull requests of the folder's GitHub repository (github.odin runs gh): the list, one
// PR's overview, files, and review threads, and the review writes. The diff itself comes
// from local Git (merge-base to the pinned head), not from GitHub.
//
// Reads never write. A write happens only by an explicit request: set a file's viewed
// mark, save an inline comment or a reply, submit, or discard the pending review.
//
// GitHub keeps at most one pending (draft) review per user and PR. zdit finds the
// viewer's own one and adds to it; it creates one only when the first inline comment or
// reply is saved, on the commit the user reviews. A draft goes only to a pending review
// on that same commit: one on another commit is refused (Stale), because its line
// numbers belong to another diff. A retry of a save that had no clear answer
// (Pr_Comment_Request.retry) returns the saved draft instead of a second copy.
//
// The overview conversation (PR comments and submitted reviews) and the inline review
// threads are separate lists. Suggestions are not applied, and nothing is merged or
// pushed.

Pr_Side :: enum u8 {
	Right, // the head: added and context lines (GitHub's RIGHT)
	Left, // the base: deleted and context lines (GitHub's LEFT)
}

Pr_Viewed :: enum u8 {
	Unviewed,
	Viewed,
	Dismissed, // viewed, then changed by a later commit
}

Pr_Group :: enum u8 {
	Current_Branch, // the PR of the checked-out branch (gh's match, forks included)
	Review_Requested, // review requested from the viewer or a team of the viewer
	Other,
}

Pr_Event :: enum u8 {
	Comment,
	Approve,
	Request_Changes,
}

Pr_Summary :: struct {
	group:           Pr_Group,
	number:          int,
	id:              string, // the node id, for writes
	title:           string,
	author:          string, // "" for a deleted account
	url:             string,
	state:           string, // OPEN, CLOSED, MERGED
	draft:           bool,
	updated_at:      string, // ISO 8601
	head_ref:        string,
	head_oid:        string,
	base_ref:        string,
	base_oid:        string,
	cross_repo:      bool, // the head is in a fork
	head_repo:       string, // owner/name of the head repository; "" when the fork is deleted
	head_owner:      string,
	review_decision: string, // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or ""
}

Pr_List :: struct {
	repo: Gh_Repo,
	prs:  []Pr_Summary, // grouped: current branch, review requested, others; newest first in a group
	cut:  bool, // there are more open PRs than zdit reads
}

Pr_File :: struct {
	path:      string,
	change:    string, // ADDED, DELETED, MODIFIED, RENAMED, COPIED, CHANGED
	additions: int,
	deletions: int,
	viewed:    Pr_Viewed, // the viewer's mark on GitHub
}

Pr_Post_Kind :: enum u8 {
	Comment, // a PR (timeline) comment
	Review, // a submitted review, with or without a body
}

// One item of the overview conversation.
Pr_Post :: struct {
	kind:      Pr_Post_Kind,
	id:        string,
	author:    string,
	body:      string, // Markdown
	at:        string, // created (comment) or submitted (review), ISO 8601
	url:       string,
	state:     string, // a review's: APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED
	commit:    string, // a review's commit
	inline:    int, // a review's inline comments (they are in Pr_Detail.threads)
	mine:      bool,
	minimized: bool,
}

Pr_Comment :: struct {
	id:              string,
	author:          string,
	body:            string,
	at:              string,
	url:             string,
	review_id:       string,
	reply_to:        string, // "" for a thread's first comment
	commit:          string,
	original_commit: string, // the commit it was written on
	pending:         bool, // a draft of the viewer's pending review
	mine:            bool,
}

// One inline review thread. Lines are 1-based file lines on `side`; 0 is none.
Pr_Thread :: struct {
	id:                  string,
	path:                string,
	line:                int, // the last line at the PR head (0 when outdated, or a file comment)
	start_line:          int, // the first line of a range (0: one line)
	original_line:       int, // the same on the commit it was written on
	original_start_line: int,
	side:                Pr_Side,
	start_side:          Pr_Side,
	file_level:          bool, // on the whole file, not on lines
	resolved:            bool,
	outdated:            bool,
	resolved_by:         string,
	can_reply:           bool,
	can_resolve:         bool,
	can_unresolve:       bool,
	pending:             bool, // only drafts of the viewer's pending review
	comments:            []Pr_Comment, // oldest first
}

// The viewer's pending review; id "" when there is none.
Pr_Pending :: struct {
	id:       string,
	commit:   string, // the commit its comments are anchored on
	body:     string,
	comments: int,
}

Pr_Detail :: struct {
	using summary:         Pr_Summary,
	body:                  string, // Markdown
	created_at:            string,
	mine:                  bool, // the viewer opened it: GitHub takes only Comment reviews
	maintainer_can_modify: bool,
	additions:             int,
	deletions:             int,
	changed_files:         int,
	fetch_ref:             string, // refs/pull/<n>/head on the base repository, also for a fork
	files:                 []Pr_File,
	conversation:          []Pr_Post, // the overview: PR comments and submitted reviews, oldest first
	threads:               []Pr_Thread, // inline review threads, the viewer's drafts included
	pending:               Pr_Pending,
	cut:                   bool, // a list was longer than zdit reads
}

// Where an inline comment goes: lines of the file's diff at the reviewed commit. A range
// runs from start_line on start_side to line on side; start_line 0 is one line.
Pr_Anchor :: struct {
	path:       string,
	line:       int,
	side:       Pr_Side,
	start_line: int,
	start_side: Pr_Side,
}

Pr_Comment_Request :: struct {
	number: int,
	head:   string, // the commit the user reviews (the review worktree's pinned head)
	anchor: Pr_Anchor,
	body:   string,
	patch:  string, // the file's diff, merge-base to head, with 3 lines of context (git diff -U3)
	retry:  bool, // the last save of this draft had no clear answer: return it if it is there
}

Pr_Reply_Request :: struct {
	number:    int,
	head:      string,
	thread_id: string,
	reply_to:  string, // the id of the thread's first comment
	body:      string,
	retry:     bool, // as Pr_Comment_Request's
}

// A saved draft. thread_id is "" for a reply and for the first comment of a new review
// (read the PR again for it). duplicate: a retry found the draft already saved, nothing
// was added. head_moved: the PR has newer commits than the reviewed one.
Pr_Saved :: struct {
	review_id:      string,
	thread_id:      string, // "" for a reply
	comment_id:     string,
	review_created: bool,
	duplicate:      bool,
	head_moved:     bool,
}

Pr_Submit_Request :: struct {
	number:     int,
	head:       string,
	event:      Pr_Event,
	body:       string,
	pending_id: string, // the pending review the user saw ("" none): another one is Stale
}

Pr_Submitted :: struct {
	review_id: string,
	state:     string,
	url:       string,
}

// ---------------------------------------------------------------- queries

@(private = "file")
PR_SUMMARY_FIELDS :: `id number title url state isDraft updatedAt author{login} headRefName headRefOid baseRefName baseRefOid isCrossRepository headRepository{nameWithOwner} headRepositoryOwner{login} reviewDecision`

@(private = "file")
PR_LIST_QUERY :: `query($owner:String!,$name:String!,$after:String){repository(owner:$owner,name:$name){pullRequests(states:OPEN,first:100,after:$after,orderBy:{field:UPDATED_AT,direction:DESC}){pageInfo{hasNextPage endCursor} nodes{` + PR_SUMMARY_FIELDS + `}}}}`

@(private = "file")
PR_SEARCH_QUERY :: `query($q:String!,$after:String){search(query:$q,type:ISSUE,first:100,after:$after){pageInfo{hasNextPage endCursor} nodes{... on PullRequest{` + PR_SUMMARY_FIELDS + `}}}}`

@(private = "file")
PR_ONE_QUERY :: `query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){` + PR_SUMMARY_FIELDS + `}}}`

@(private = "file")
PR_FILE_FIELDS :: `path changeType additions deletions viewerViewedState`

@(private = "file")
PR_ISSUE_COMMENT_FIELDS :: `id body createdAt url author{login} viewerDidAuthor isMinimized`

@(private = "file")
PR_REVIEW_FIELDS :: `id state body submittedAt createdAt url author{login} viewerDidAuthor commit{oid} comments{totalCount}`

@(private = "file")
PR_REVIEW_COMMENT_FIELDS :: `id body createdAt url state author{login} viewerDidAuthor pullRequestReview{id} replyTo{id} commit{oid} originalCommit{oid}`

@(private = "file")
PR_THREAD_FIELDS :: `id path line originalLine startLine originalStartLine diffSide startDiffSide isResolved isOutdated subjectType resolvedBy{login} viewerCanReply viewerCanResolve viewerCanUnresolve comments(first:50){pageInfo{hasNextPage endCursor} nodes{` + PR_REVIEW_COMMENT_FIELDS + `}}`

@(private = "file")
PR_DRAFT_FIELDS :: `id path originalLine originalStartLine body replyTo{id}`

@(private = "file")
PR_PENDING_FIELDS :: `id viewerDidAuthor body commit{oid} comments(first:100){totalCount pageInfo{hasNextPage endCursor} nodes{` + PR_DRAFT_FIELDS + `}}`

@(private = "file")
PR_REVIEW_COMMENTS_QUERY :: `query($id:ID!,$after:String){node(id:$id){... on PullRequestReview{comments(first:100,after:$after){pageInfo{hasNextPage endCursor} nodes{` + PR_DRAFT_FIELDS + `}}}}}`

@(private = "file")
PR_DETAIL_QUERY :: `query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){` + PR_SUMMARY_FIELDS + ` body createdAt viewerDidAuthor maintainerCanModify additions deletions changedFiles ` +
	`files(first:100){pageInfo{hasNextPage endCursor} nodes{` + PR_FILE_FIELDS + `}} ` +
	`comments(first:100){pageInfo{hasNextPage endCursor} nodes{` + PR_ISSUE_COMMENT_FIELDS + `}} ` +
	`reviews(first:100){pageInfo{hasNextPage endCursor} nodes{` + PR_REVIEW_FIELDS + `}} ` +
	`reviewThreads(first:50){pageInfo{hasNextPage endCursor} nodes{` + PR_THREAD_FIELDS + `}} ` +
	`pending:reviews(states:PENDING,first:20){nodes{` + PR_PENDING_FIELDS + `}}}}}`

// The rest of one connection of a PR: field, page size, node fields. (Not a fmt format:
// fmt reads braces.)
@(private = "file")
pr_conn_query :: proc(field, first, fields: string, allocator: runtime.Allocator) -> string {
	return strings.concatenate({`query($owner:String!,$name:String!,$number:Int!,$after:String){repository(owner:$owner,name:$name){pullRequest(number:$number){`, field, `(first:`, first, `,after:$after){pageInfo{hasNextPage endCursor} nodes{`, fields, `}}}}}`}, allocator)
}

@(private = "file")
PR_THREAD_COMMENTS_QUERY :: `query($id:ID!,$after:String){node(id:$id){... on PullRequestReviewThread{comments(first:100,after:$after){pageInfo{hasNextPage endCursor} nodes{` + PR_REVIEW_COMMENT_FIELDS + `}}}}}`

@(private = "file")
PR_STATE_QUERY :: `query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){id headRefOid viewerDidAuthor pending:reviews(states:PENDING,first:20){nodes{` + PR_PENDING_FIELDS + `}}}}}`

@(private = "file")
PR_ADD_REVIEW :: `mutation($pr:ID!,$commit:GitObjectID,$event:PullRequestReviewEvent,$body:String){addPullRequestReview(input:{pullRequestId:$pr,commitOID:$commit,event:$event,body:$body}){pullRequestReview{id state url}}}`

// A new pending review with its first thread, in one request.
@(private = "file")
PR_ADD_REVIEW_WITH_THREAD :: `mutation($pr:ID!,$commit:GitObjectID!,$path:String!,$body:String!,$line:Int!,$side:DiffSide!,$startLine:Int,$startSide:DiffSide){addPullRequestReview(input:{pullRequestId:$pr,commitOID:$commit,threads:[{path:$path,body:$body,line:$line,side:$side,startLine:$startLine,startSide:$startSide}]}){pullRequestReview{id comments(first:1){nodes{id}}}}}`

@(private = "file")
PR_ADD_THREAD :: `mutation($review:ID!,$path:String!,$body:String!,$line:Int!,$side:DiffSide!,$startLine:Int,$startSide:DiffSide){addPullRequestReviewThread(input:{pullRequestReviewId:$review,path:$path,body:$body,line:$line,side:$side,startLine:$startLine,startSide:$startSide,subjectType:LINE}){thread{id comments(first:1){nodes{id}}}}}`

@(private = "file")
PR_ADD_REPLY :: `mutation($review:ID!,$thread:ID!,$body:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewId:$review,pullRequestReviewThreadId:$thread,body:$body}){comment{id}}}`

@(private = "file")
PR_SUBMIT :: `mutation($review:ID!,$event:PullRequestReviewEvent!,$body:String){submitPullRequestReview(input:{pullRequestReviewId:$review,event:$event,body:$body}){pullRequestReview{id state url}}}`

@(private = "file")
PR_DELETE_REVIEW :: `mutation($review:ID!){deletePullRequestReview(input:{pullRequestReviewId:$review}){pullRequestReview{id}}}`

@(private = "file")
PR_MARK_VIEWED :: `mutation($pr:ID!,$path:String!){markFileAsViewed(input:{pullRequestId:$pr,path:$path}){clientMutationId}}`

@(private = "file")
PR_UNMARK_VIEWED :: `mutation($pr:ID!,$path:String!){unmarkFileAsViewed(input:{pullRequestId:$pr,path:$path}){clientMutationId}}`

// ---------------------------------------------------------------- helpers

@(private = "file")
Scratch :: struct {
	arena: virtual.Arena,
	ok:    bool,
}

@(private = "file")
scratch_begin :: proc(s: ^Scratch) -> (runtime.Allocator, bool) {
	s.ok = virtual.arena_init_growing(&s.arena) == nil
	return virtual.arena_allocator(&s.arena), s.ok
}

@(private = "file")
scratch_end :: proc(s: ^Scratch) {
	if s.ok {
		virtual.arena_destroy(&s.arena)
	}
}

@(private = "file")
repo_vars :: proc(g: ^Gh, number: int, a: runtime.Allocator) -> []Gh_Var {
	vs := make([]Gh_Var, 3, a)
	vs[0], vs[1], vs[2] = {"owner", g.repo.owner}, {"name", g.repo.name}, {"number", number}
	return vs
}

@(private = "file")
oid_ok :: proc(s: string) -> bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

@(private = "file")
short_oid :: proc(s: string) -> string {
	return s[:min(len(s), 7)]
}

@(private = "file")
side_name :: proc(s: Pr_Side) -> string {
	return "LEFT" if s == .Left else "RIGHT"
}

@(private = "file")
event_name :: proc(e: Pr_Event) -> string {
	switch e {
	case .Approve:
		return "APPROVE"
	case .Request_Changes:
		return "REQUEST_CHANGES"
	case .Comment:
	}
	return "COMMENT"
}

@(private = "file")
login :: proc(v: json.Value, key: string) -> string {
	return jstr(jget(v, key), "login")
}

@(private = "file")
summary_parse :: proc(v: json.Value, group: Pr_Group, a: runtime.Allocator) -> Pr_Summary {
	return {
		group = group,
		number = int(jint(v, "number")),
		id = strings.clone(jstr(v, "id"), a),
		title = strings.clone(jstr(v, "title"), a),
		author = strings.clone(login(v, "author"), a),
		url = strings.clone(jstr(v, "url"), a),
		state = strings.clone(jstr(v, "state"), a),
		draft = jbool(v, "isDraft"),
		updated_at = strings.clone(jstr(v, "updatedAt"), a),
		head_ref = strings.clone(jstr(v, "headRefName"), a),
		head_oid = strings.clone(jstr(v, "headRefOid"), a),
		base_ref = strings.clone(jstr(v, "baseRefName"), a),
		base_oid = strings.clone(jstr(v, "baseRefOid"), a),
		cross_repo = jbool(v, "isCrossRepository"),
		head_repo = strings.clone(jstr(jget(v, "headRepository"), "nameWithOwner"), a),
		head_owner = strings.clone(login(v, "headRepositoryOwner"), a),
		review_decision = strings.clone(jstr(v, "reviewDecision"), a),
	}
}

// ---------------------------------------------------------------- the list

// The open PRs: the current branch's PR first (also when it is not open), then the ones
// whose review is requested from the viewer, then the others.
pr_list :: proc(g: ^Gh, allocator: runtime.Allocator) -> (list: Pr_List, err: Gh_Error) {
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		err = gh_error(.Api, "out of memory", allocator)
		return
	}
	if err = gh_repo_resolve(g, scratch, allocator); err.kind != .None {
		return
	}
	list.repo = g.repo
	current: int
	if current, err = pr_current_number(g, scratch, allocator); err.kind != .None {
		return
	}
	open := make([dynamic]json.Value, scratch)
	list.cut, err = gh_nodes(g, PR_LIST_QUERY, {{"owner", g.repo.owner}, {"name", g.repo.name}}, {"repository", "pullRequests"}, "", &open, scratch, allocator)
	if err.kind != .None {
		return
	}
	requested := make([dynamic]json.Value, scratch)
	q := fmt.aprintf("repo:%s/%s is:pr is:open review-requested:@me sort:updated-desc", g.repo.owner, g.repo.name, allocator = scratch)
	if _, err = gh_nodes(g, PR_SEARCH_QUERY, {{"q", q}}, {"search"}, "", &requested, scratch, allocator); err.kind != .None {
		return
	}
	prs := make([dynamic]Pr_Summary, allocator)
	seen := make(map[int]bool, 64, scratch)
	if current > 0 {
		found := false
		for v in open {
			if int(jint(v, "number")) == current {
				append(&prs, summary_parse(v, .Current_Branch, allocator))
				found = true
				break
			}
		}
		if !found {
			data, e := gh_graphql(g, PR_ONE_QUERY, repo_vars(g, current, scratch), scratch, allocator)
			if e.kind != .None && e.kind != .Not_Found {
				return list, e
			}
			if v := jpath(data, "repository", "pullRequest"); !jnull(v) {
				append(&prs, summary_parse(v, .Current_Branch, allocator))
				found = true
			}
		}
		if found {
			seen[current] = true
		}
	}
	for v in requested {
		n := int(jint(v, "number"))
		if n == 0 || n in seen {
			continue
		}
		seen[n] = true
		append(&prs, summary_parse(v, .Review_Requested, allocator))
	}
	for v in open {
		n := int(jint(v, "number"))
		if n in seen {
			continue
		}
		seen[n] = true
		append(&prs, summary_parse(v, .Other, allocator))
	}
	list.prs = prs[:]
	return
}

// The number of the checked-out branch's PR (0: none), as `gh pr view` finds it: by the
// branch's upstream and push remote, so a fork's branch with the same name as another
// one matches only its own PR, and a `gh pr checkout` branch matches its PR.
@(private = "file")
pr_current_number :: proc(g: ^Gh, scratch, allocator: runtime.Allocator) -> (int, Gh_Error) {
	r := gh_run(g, {"pr", "view", "--json", "number"}, "", scratch)
	if !r.started || r.exit_code != 0 {
		e := gh_reply_error(g, r, allocator)
		#partial switch e.kind {
		case .No_Gh, .Start, .Auth, .Scopes, .Sso, .Network, .Rate_Limit, .Stopped:
			return 0, e
		}
		return 0, {} // no PR for this branch, or no branch (a detached HEAD)
	}
	v, _ := json_line(r.stdout, scratch)
	return int(jint(v, "number")), {}
}

// ---------------------------------------------------------------- one PR

pr_detail :: proc(g: ^Gh, number: int, allocator: runtime.Allocator) -> (d: Pr_Detail, err: Gh_Error) {
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		err = gh_error(.Api, "out of memory", allocator)
		return
	}
	if err = gh_repo_resolve(g, scratch, allocator); err.kind != .None {
		return
	}
	data: json.Value
	if data, err = gh_graphql(g, PR_DETAIL_QUERY, repo_vars(g, number, scratch), scratch, allocator); err.kind != .None {
		return
	}
	pr := jpath(data, "repository", "pullRequest")
	if jnull(pr) {
		return d, gh_error(.Not_Found, fmt.tprintf("PR #%d is not on GitHub", number), allocator)
	}
	a := allocator
	d.summary = summary_parse(pr, .Other, a)
	d.body = strings.clone(jstr(pr, "body"), a)
	d.created_at = strings.clone(jstr(pr, "createdAt"), a)
	d.mine = jbool(pr, "viewerDidAuthor")
	d.maintainer_can_modify = jbool(pr, "maintainerCanModify")
	d.additions = int(jint(pr, "additions"))
	d.deletions = int(jint(pr, "deletions"))
	d.changed_files = int(jint(pr, "changedFiles"))
	d.fetch_ref = fmt.aprintf("refs/pull/%d/head", number, allocator = a)

	rest :: proc(g: ^Gh, pr: json.Value, field: string, page: string, fields: string, number: int, nodes: ^[dynamic]json.Value, scratch, allocator: runtime.Allocator) -> (cut: bool, err: Gh_Error) {
		conn := jget(pr, field)
		append(nodes, ..jarr(conn, "nodes")[:])
		info := jget(conn, "pageInfo")
		if !jbool(info, "hasNextPage") {
			return
		}
		q := pr_conn_query(field, page, fields, scratch)
		return gh_nodes(g, q, repo_vars(g, number, scratch), {"repository", "pullRequest", field}, jstr(info, "endCursor"), nodes, scratch, allocator)
	}
	files := make([dynamic]json.Value, scratch)
	comments := make([dynamic]json.Value, scratch)
	reviews := make([dynamic]json.Value, scratch)
	threads := make([dynamic]json.Value, scratch)
	cut: bool
	if cut, err = rest(g, pr, "files", "100", PR_FILE_FIELDS, number, &files, scratch, allocator); err.kind != .None {
		return
	}
	d.cut ||= cut
	if cut, err = rest(g, pr, "comments", "100", PR_ISSUE_COMMENT_FIELDS, number, &comments, scratch, allocator); err.kind != .None {
		return
	}
	d.cut ||= cut
	if cut, err = rest(g, pr, "reviews", "100", PR_REVIEW_FIELDS, number, &reviews, scratch, allocator); err.kind != .None {
		return
	}
	d.cut ||= cut
	if cut, err = rest(g, pr, "reviewThreads", "50", PR_THREAD_FIELDS, number, &threads, scratch, allocator); err.kind != .None {
		return
	}
	d.cut ||= cut

	fs := make([]Pr_File, len(files), a)
	for v, i in files {
		viewed := Pr_Viewed.Unviewed
		switch jstr(v, "viewerViewedState") {
		case "VIEWED":
			viewed = .Viewed
		case "DISMISSED":
			viewed = .Dismissed
		}
		fs[i] = {
			path      = strings.clone(jstr(v, "path"), a),
			change    = strings.clone(jstr(v, "changeType"), a),
			additions = int(jint(v, "additions")),
			deletions = int(jint(v, "deletions")),
			viewed    = viewed,
		}
	}
	d.files = fs

	posts := make([dynamic]Pr_Post, 0, len(comments) + len(reviews), a)
	for v in comments {
		append(&posts, Pr_Post{
			kind = .Comment,
			id = strings.clone(jstr(v, "id"), a),
			author = strings.clone(login(v, "author"), a),
			body = strings.clone(jstr(v, "body"), a),
			at = strings.clone(jstr(v, "createdAt"), a),
			url = strings.clone(jstr(v, "url"), a),
			mine = jbool(v, "viewerDidAuthor"),
			minimized = jbool(v, "isMinimized"),
		})
	}
	for v in reviews {
		state := jstr(v, "state")
		if state == "PENDING" {
			continue // the viewer's draft: d.pending and its threads
		}
		at := jstr(v, "submittedAt")
		if len(at) == 0 {
			at = jstr(v, "createdAt")
		}
		append(&posts, Pr_Post{
			kind = .Review,
			id = strings.clone(jstr(v, "id"), a),
			author = strings.clone(login(v, "author"), a),
			body = strings.clone(jstr(v, "body"), a),
			at = strings.clone(at, a),
			url = strings.clone(jstr(v, "url"), a),
			state = strings.clone(state, a),
			commit = strings.clone(jstr(jget(v, "commit"), "oid"), a),
			inline = int(jint(jget(v, "comments"), "totalCount")),
			mine = jbool(v, "viewerDidAuthor"),
		})
	}
	slice.stable_sort_by(posts[:], proc(x, y: Pr_Post) -> bool {return x.at < y.at})
	d.conversation = posts[:]

	ts := make([]Pr_Thread, len(threads), a)
	for v, i in threads {
		cs := make([dynamic]json.Value, scratch)
		conn := jget(v, "comments")
		append(&cs, ..jarr(conn, "nodes")[:])
		if info := jget(conn, "pageInfo"); jbool(info, "hasNextPage") {
			if cut, err = gh_nodes(g, PR_THREAD_COMMENTS_QUERY, {{"id", jstr(v, "id")}}, {"node", "comments"}, jstr(info, "endCursor"), &cs, scratch, allocator); err.kind != .None {
				return
			}
			d.cut ||= cut
		}
		ts[i] = thread_parse(v, cs[:], a)
	}
	d.threads = ts
	d.pending = pending_parse(jget(pr, "pending"), a)
	return
}

@(private = "file")
thread_parse :: proc(v: json.Value, comments: []json.Value, a: runtime.Allocator) -> Pr_Thread {
	side := Pr_Side.Left if jstr(v, "diffSide") == "LEFT" else Pr_Side.Right
	start_side := side
	switch jstr(v, "startDiffSide") {
	case "LEFT":
		start_side = .Left
	case "RIGHT":
		start_side = .Right
	}
	t := Pr_Thread {
		id                  = strings.clone(jstr(v, "id"), a),
		path                = strings.clone(jstr(v, "path"), a),
		line                = int(jint(v, "line")),
		start_line          = int(jint(v, "startLine")),
		original_line       = int(jint(v, "originalLine")),
		original_start_line = int(jint(v, "originalStartLine")),
		side                = side,
		start_side          = start_side,
		file_level          = jstr(v, "subjectType") == "FILE",
		resolved            = jbool(v, "isResolved"),
		outdated            = jbool(v, "isOutdated"),
		resolved_by         = strings.clone(login(v, "resolvedBy"), a),
		can_reply           = jbool(v, "viewerCanReply"),
		can_resolve         = jbool(v, "viewerCanResolve"),
		can_unresolve       = jbool(v, "viewerCanUnresolve"),
		pending             = len(comments) > 0,
	}
	cs := make([]Pr_Comment, len(comments), a)
	for c, i in comments {
		pending := jstr(c, "state") == "PENDING"
		t.pending &&= pending
		cs[i] = {
			id              = strings.clone(jstr(c, "id"), a),
			author          = strings.clone(login(c, "author"), a),
			body            = strings.clone(jstr(c, "body"), a),
			at              = strings.clone(jstr(c, "createdAt"), a),
			url             = strings.clone(jstr(c, "url"), a),
			review_id       = strings.clone(jstr(jget(c, "pullRequestReview"), "id"), a),
			reply_to        = strings.clone(jstr(jget(c, "replyTo"), "id"), a),
			commit          = strings.clone(jstr(jget(c, "commit"), "oid"), a),
			original_commit = strings.clone(jstr(jget(c, "originalCommit"), "oid"), a),
			pending         = pending,
			mine            = jbool(c, "viewerDidAuthor"),
		}
	}
	t.comments = cs
	return t
}

// The viewer's own one of the PENDING reviews (GitHub shows only the viewer's anyway).
@(private = "file")
pending_node :: proc(conn: json.Value) -> json.Value {
	for v in jarr(conn, "nodes") {
		if jbool(v, "viewerDidAuthor") {
			return v
		}
	}
	return nil
}

@(private = "file")
pending_parse :: proc(conn: json.Value, a: runtime.Allocator) -> Pr_Pending {
	v := pending_node(conn)
	if jnull(v) {
		return {}
	}
	return {
		id = strings.clone(jstr(v, "id"), a),
		commit = strings.clone(jstr(jget(v, "commit"), "oid"), a),
		body = strings.clone(jstr(v, "body"), a),
		comments = int(jint(jget(v, "comments"), "totalCount")),
	}
}

// The viewer's pending review on PR `number` (id "" when there is none). A read only.
pr_pending :: proc(g: ^Gh, number: int, allocator: runtime.Allocator) -> (p: Pr_Pending, err: Gh_Error) {
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		err = gh_error(.Api, "out of memory", allocator)
		return
	}
	st: Pr_State
	if st, err = pr_state(g, number, scratch, allocator); err.kind != .None {
		return
	}
	return pending_parse(st.pending_conn, allocator), {}
}

// ---------------------------------------------------------------- writes

@(private = "file")
Pr_State :: struct {
	pr_id:        string,
	head:         string,
	mine:         bool,
	pending_conn: json.Value,
	pending:      json.Value, // the viewer's pending review node, or nil
}

// What a write needs to know first, read fresh: the PR's id and head, and the viewer's
// pending review. In `scratch`.
@(private = "file")
pr_state :: proc(g: ^Gh, number: int, scratch, allocator: runtime.Allocator) -> (st: Pr_State, err: Gh_Error) {
	if err = gh_repo_resolve(g, scratch, allocator); err.kind != .None {
		return
	}
	data: json.Value
	if data, err = gh_graphql(g, PR_STATE_QUERY, repo_vars(g, number, scratch), scratch, allocator); err.kind != .None {
		return
	}
	pr := jpath(data, "repository", "pullRequest")
	if jnull(pr) {
		return st, gh_error(.Not_Found, fmt.tprintf("PR #%d is not on GitHub", number), allocator)
	}
	st.pr_id = jstr(pr, "id")
	st.head = jstr(pr, "headRefOid")
	st.mine = jbool(pr, "viewerDidAuthor")
	st.pending_conn = jget(pr, "pending")
	st.pending = pending_node(st.pending_conn)
	return
}

// A draft goes to the viewer's pending review only when it is on `head`: one on another
// commit is Stale, because its line numbers belong to another diff.
@(private = "file")
pending_on :: proc(st: Pr_State, head: string, allocator: runtime.Allocator) -> Gh_Error {
	if st.pending == nil {
		return {}
	}
	if commit := jstr(jget(st.pending, "commit"), "oid"); commit != head {
		return {.Stale, fmt.aprintf("Your pending review of this PR is on commit %s, and you review %s. Submit or discard it first, or review %s.", short_oid(commit), short_oid(head), short_oid(commit), allocator = allocator)}
	}
	return {}
}

// All drafts of the pending review (a retry looks for its draft among them).
@(private = "file")
pending_drafts :: proc(g: ^Gh, pending: json.Value, nodes: ^[dynamic]json.Value, scratch, allocator: runtime.Allocator) -> Gh_Error {
	conn := jget(pending, "comments")
	append(nodes, ..jarr(conn, "nodes")[:])
	info := jget(conn, "pageInfo")
	if !jbool(info, "hasNextPage") {
		return {}
	}
	_, err := gh_nodes(g, PR_REVIEW_COMMENTS_QUERY, {{"id", jstr(pending, "id")}}, {"node", "comments"}, jstr(info, "endCursor"), nodes, scratch, allocator)
	return err
}

@(private = "file")
draft_check :: proc(number: int, head, body: string, allocator: runtime.Allocator) -> Gh_Error {
	switch {
	case number <= 0:
		return gh_error(.Refused, "no PR number", allocator)
	case !oid_ok(head):
		return gh_error(.Refused, "the reviewed commit is not a full commit id", allocator)
	case len(strings.trim_space(body)) == 0:
		return gh_error(.Refused, "the comment is empty", allocator)
	}
	return {}
}

// Saves an inline comment on lines of the reviewed commit's diff as a draft of the
// viewer's pending review. Without one, the review and its first thread are made in one
// request, so a refused comment leaves no empty review. Lines outside the diff's hunks
// are refused before anything is sent.
pr_add_comment :: proc(g: ^Gh, req: Pr_Comment_Request, allocator: runtime.Allocator) -> (saved: Pr_Saved, err: Gh_Error) {
	if err = draft_check(req.number, req.head, req.body, allocator); err.kind != .None {
		return
	}
	a := req.anchor
	if a.start_line == a.line && a.start_side == a.side {
		a.start_line = 0
	}
	if ok, why := pr_anchor_check(req.patch, a); !ok {
		return saved, gh_error(.Refused, why, allocator)
	}
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		return saved, gh_error(.Api, "out of memory", allocator)
	}
	st: Pr_State
	if st, err = pr_state(g, req.number, scratch, allocator); err.kind != .None {
		return
	}
	saved.head_moved = st.head != req.head
	if err = pending_on(st, req.head, allocator); err.kind != .None {
		return
	}
	if req.retry && st.pending != nil {
		drafts := make([dynamic]json.Value, scratch)
		if err = pending_drafts(g, st.pending, &drafts, scratch, allocator); err.kind != .None {
			return
		}
		for c in drafts {
			if jnull(jget(c, "replyTo")) && jstr(c, "path") == a.path && int(jint(c, "originalLine")) == a.line && int(jint(c, "originalStartLine")) == a.start_line && jstr(c, "body") == req.body {
				saved.review_id = strings.clone(jstr(st.pending, "id"), allocator)
				saved.comment_id = strings.clone(jstr(c, "id"), allocator)
				saved.duplicate = true
				return
			}
		}
	}
	vars := make([dynamic]Gh_Var, scratch)
	append(&vars, Gh_Var{"path", a.path}, Gh_Var{"body", req.body}, Gh_Var{"line", a.line}, Gh_Var{"side", side_name(a.side)})
	if a.start_line > 0 {
		append(&vars, Gh_Var{"startLine", a.start_line}, Gh_Var{"startSide", side_name(a.start_side)})
	}
	data: json.Value
	if st.pending != nil {
		saved.review_id = strings.clone(jstr(st.pending, "id"), allocator)
		append(&vars, Gh_Var{"review", saved.review_id})
		if data, err = gh_graphql(g, PR_ADD_THREAD, vars[:], scratch, allocator); err.kind != .None {
			return
		}
		t := jpath(data, "addPullRequestReviewThread", "thread")
		saved.thread_id = strings.clone(jstr(t, "id"), allocator)
		if cs := jarr(jget(t, "comments"), "nodes"); len(cs) > 0 {
			saved.comment_id = strings.clone(jstr(cs[0], "id"), allocator)
		}
	} else {
		append(&vars, Gh_Var{"pr", st.pr_id}, Gh_Var{"commit", req.head})
		if data, err = gh_graphql(g, PR_ADD_REVIEW_WITH_THREAD, vars[:], scratch, allocator); err.kind != .None {
			return
		}
		r := jpath(data, "addPullRequestReview", "pullRequestReview")
		saved.review_id = strings.clone(jstr(r, "id"), allocator)
		saved.review_created = true
		if cs := jarr(jget(r, "comments"), "nodes"); len(cs) > 0 {
			saved.comment_id = strings.clone(jstr(cs[0], "id"), allocator)
		}
	}
	if len(saved.review_id) == 0 || len(saved.comment_id) == 0 {
		return saved, gh_error(.Bad_Reply, "GitHub did not return the new comment: read the PR again before saving it again", allocator)
	}
	return
}

// Saves a reply to an inline thread as a draft of the viewer's pending review (created on
// the reviewed commit when there is none).
pr_reply :: proc(g: ^Gh, req: Pr_Reply_Request, allocator: runtime.Allocator) -> (saved: Pr_Saved, err: Gh_Error) {
	if err = draft_check(req.number, req.head, req.body, allocator); err.kind != .None {
		return
	}
	if len(req.thread_id) == 0 || len(req.reply_to) == 0 {
		return saved, gh_error(.Refused, "no thread to reply to", allocator)
	}
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		return saved, gh_error(.Api, "out of memory", allocator)
	}
	st: Pr_State
	if st, err = pr_state(g, req.number, scratch, allocator); err.kind != .None {
		return
	}
	saved.head_moved = st.head != req.head
	if err = pending_on(st, req.head, allocator); err.kind != .None {
		return
	}
	if req.retry && st.pending != nil {
		drafts := make([dynamic]json.Value, scratch)
		if err = pending_drafts(g, st.pending, &drafts, scratch, allocator); err.kind != .None {
			return
		}
		for c in drafts {
			if jstr(jget(c, "replyTo"), "id") == req.reply_to && jstr(c, "body") == req.body {
				saved.review_id = strings.clone(jstr(st.pending, "id"), allocator)
				saved.comment_id = strings.clone(jstr(c, "id"), allocator)
				saved.duplicate = true
				return
			}
		}
	}
	data: json.Value
	if st.pending != nil {
		saved.review_id = strings.clone(jstr(st.pending, "id"), allocator)
	} else {
		if data, err = gh_graphql(g, PR_ADD_REVIEW, {{"pr", st.pr_id}, {"commit", req.head}}, scratch, allocator); err.kind != .None {
			return
		}
		saved.review_id = strings.clone(jstr(jpath(data, "addPullRequestReview", "pullRequestReview"), "id"), allocator)
		if len(saved.review_id) == 0 {
			return saved, gh_error(.Bad_Reply, "GitHub did not return the new pending review", allocator)
		}
		saved.review_created = true
	}
	if data, err = gh_graphql(g, PR_ADD_REPLY, {{"review", saved.review_id}, {"thread", req.thread_id}, {"body", req.body}}, scratch, allocator); err.kind != .None {
		if saved.review_created {
			err.message = fmt.aprintf("%s (a pending review was created; the next save uses it)", err.message, allocator = allocator)
		}
		return
	}
	saved.comment_id = strings.clone(jstr(jpath(data, "addPullRequestReviewThreadReply", "comment"), "id"), allocator)
	if len(saved.comment_id) == 0 {
		return saved, gh_error(.Bad_Reply, "GitHub did not return the new reply: read the PR again before saving it again", allocator)
	}
	return
}

// Submits the review: the viewer's pending review when there is one, else a new review
// with no inline comments on `head`. Comment and Request changes without drafts need a
// body; GitHub takes no Approve or Request changes on the viewer's own PR. Approve is
// refused (Stale) when the PR head moved past `head`.
pr_submit :: proc(g: ^Gh, req: Pr_Submit_Request, allocator: runtime.Allocator) -> (done: Pr_Submitted, err: Gh_Error) {
	if req.number <= 0 || !oid_ok(req.head) {
		return done, gh_error(.Refused, "no PR or reviewed commit", allocator)
	}
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		err = gh_error(.Api, "out of memory", allocator)
		return
	}
	st: Pr_State
	if st, err = pr_state(g, req.number, scratch, allocator); err.kind != .None {
		return
	}
	pending_id := jstr(st.pending, "id")
	if pending_id != req.pending_id {
		return done, gh_error(.Stale, "Your pending review changed since it was read (on GitHub or in another window). Read the PR again, then submit.", allocator)
	}
	if st.mine && req.event != .Comment {
		return done, gh_error(.Refused, "GitHub does not take Approve or Request changes on your own PR. Submit as Comment.", allocator)
	}
	if req.event == .Approve && st.head != req.head {
		return done, gh_error(.Stale, fmt.tprintf("The PR has newer commits (%s) than the reviewed %s: an approval would cover code you did not read. Review the new head, then approve.", short_oid(st.head), short_oid(req.head)), allocator)
	}
	empty := len(strings.trim_space(req.body)) == 0
	drafts := int(jint(jget(st.pending, "comments"), "totalCount"))
	if empty && req.event != .Approve && drafts == 0 {
		return done, gh_error(.Refused, "Write a review summary: a Comment or Request changes review without inline comments needs one.", allocator)
	}
	vars := make([dynamic]Gh_Var, scratch)
	append(&vars, Gh_Var{"event", event_name(req.event)})
	if !empty {
		append(&vars, Gh_Var{"body", req.body})
	}
	data: json.Value
	r: json.Value
	if st.pending != nil {
		append(&vars, Gh_Var{"review", pending_id})
		if data, err = gh_graphql(g, PR_SUBMIT, vars[:], scratch, allocator); err.kind != .None {
			return
		}
		r = jpath(data, "submitPullRequestReview", "pullRequestReview")
	} else {
		append(&vars, Gh_Var{"pr", st.pr_id}, Gh_Var{"commit", req.head})
		if data, err = gh_graphql(g, PR_ADD_REVIEW, vars[:], scratch, allocator); err.kind != .None {
			return
		}
		r = jpath(data, "addPullRequestReview", "pullRequestReview")
	}
	if jnull(r) {
		return done, gh_error(.Bad_Reply, "GitHub did not return the review", allocator)
	}
	done.review_id = strings.clone(jstr(r, "id"), allocator)
	done.state = strings.clone(jstr(r, "state"), allocator)
	done.url = strings.clone(jstr(r, "url"), allocator)
	return
}

// Deletes the viewer's pending review and its drafts. `pending_id` is the one the user
// saw: another one (or none) is Stale, and nothing is deleted.
pr_discard_pending :: proc(g: ^Gh, number: int, pending_id: string, allocator: runtime.Allocator) -> (err: Gh_Error) {
	if len(pending_id) == 0 {
		return gh_error(.Refused, "there is no pending review to discard", allocator)
	}
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		err = gh_error(.Api, "out of memory", allocator)
		return
	}
	st: Pr_State
	if st, err = pr_state(g, number, scratch, allocator); err.kind != .None {
		return
	}
	if jstr(st.pending, "id") != pending_id {
		return gh_error(.Stale, "Your pending review changed since it was read. Read the PR again.", allocator)
	}
	_, err = gh_graphql(g, PR_DELETE_REVIEW, {{"review", pending_id}}, scratch, allocator)
	return
}

// Sets or clears the viewer's viewed mark of one file on GitHub. With `number` and
// `head`: only while the PR head is `head` (the mark is for the file at the head; a
// newer head has content the user did not see).
pr_set_viewed :: proc(g: ^Gh, pr_id, path: string, viewed: bool, allocator: runtime.Allocator, number := 0, head := "") -> (err: Gh_Error) {
	if len(pr_id) == 0 || len(path) == 0 {
		return gh_error(.Refused, "no PR or file", allocator)
	}
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		err = gh_error(.Api, "out of memory", allocator)
		return
	}
	if err = gh_repo_resolve(g, scratch, allocator); err.kind != .None {
		return
	}
	if number > 0 && len(head) > 0 {
		st: Pr_State
		if st, err = pr_state(g, number, scratch, allocator); err.kind != .None {
			return
		}
		if st.head != head {
			return gh_error(.Stale, fmt.tprintf("The PR has newer commits (%s) than the reviewed %s: the viewed mark would be for content you did not read.", short_oid(st.head), short_oid(head)), allocator)
		}
	}
	_, err = gh_graphql(g, PR_MARK_VIEWED if viewed else PR_UNMARK_VIEWED, {{"pr", pr_id}, {"path", path}}, scratch, allocator)
	return
}

// Files per request of pr_set_viewed_paths: one GraphQL request with this many aliased
// mutations (GitHub runs them one after another). A request with mutations costs the
// same in GitHub's secondary rate limit, whatever their number.
PR_VIEWED_BATCH :: 50

// What pr_set_viewed_paths did: GitHub confirmed paths[:sent], also when it stopped
// with an error (the batch that failed may be partly done: read the PR again).
Pr_Viewed_Done :: struct {
	sent: int,
}

// Sets or clears the viewer's viewed mark of many files (a folder's) on PR `number`,
// PR_VIEWED_BATCH files per request. Before each request, the PR head is read again: a
// head other than `head`, or another PR id, stops it (Stale) with the batches before
// it kept. Paths go as variables, never into the query text.
pr_set_viewed_paths :: proc(g: ^Gh, pr_id: string, paths: []string, viewed: bool, number: int, head: string, allocator: runtime.Allocator) -> (done: Pr_Viewed_Done, err: Gh_Error) {
	if len(pr_id) == 0 || len(paths) == 0 || number <= 0 || !review_oid_ok(head) {
		return done, gh_error(.Refused, "no PR, files, or reviewed commit", allocator)
	}
	for p in paths {
		if len(p) == 0 {
			return done, gh_error(.Refused, "a file without a path", allocator)
		}
	}
	sc: Scratch
	scratch, sok := scratch_begin(&sc)
	defer scratch_end(&sc)
	if !sok {
		return done, gh_error(.Api, "out of memory", allocator)
	}
	if err = gh_repo_resolve(g, scratch, allocator); err.kind != .None {
		return
	}
	name := "markFileAsViewed" if viewed else "unmarkFileAsViewed"
	for done.sent < len(paths) {
		if gh_stopped(g) {
			return done, gh_error(.Stopped, "stopped", allocator)
		}
		st: Pr_State
		if st, err = pr_state(g, number, scratch, allocator); err.kind != .None {
			return
		}
		if st.pr_id != pr_id {
			return done, gh_error(.Stale, "GitHub sent another PR than the one read; read it again", allocator)
		}
		if st.head != head {
			return done, gh_error(.Stale, fmt.tprintf("The PR has newer commits (%s) than the reviewed %s: the viewed marks would be for content you did not read.", short_oid(st.head), short_oid(head)), allocator)
		}
		batch := paths[done.sent:min(done.sent + PR_VIEWED_BATCH, len(paths))]
		q := strings.builder_make(scratch)
		strings.write_string(&q, "mutation($pr:ID!")
		vars := make([dynamic]Gh_Var, 0, len(batch) + 1, scratch)
		append(&vars, Gh_Var{"pr", pr_id})
		for p, i in batch {
			fmt.sbprintf(&q, ",$p%d:String!", i)
			append(&vars, Gh_Var{fmt.aprintf("p%d", i, allocator = scratch), p})
		}
		strings.write_string(&q, "){")
		for _, i in batch {
			fmt.sbprintf(&q, "f%d:%s(input:{{pullRequestId:$pr,path:$p%d}}){{clientMutationId}} ", i, name, i)
		}
		strings.write_string(&q, "}")
		data: json.Value
		if data, err = gh_graphql(g, strings.to_string(q), vars[:], scratch, allocator); err.kind != .None {
			return
		}
		for _, i in batch {
			if _, ok := jget(data, fmt.tprintf("f%d", i)).(json.Object); !ok {
				return done, gh_error(.Bad_Reply, "GitHub's reply does not confirm every file", allocator)
			}
		}
		done.sent += len(batch)
	}
	return
}

// ---------------------------------------------------------------- anchors

// Whether GitHub takes a comment at `a` on the diff `patch` (one file's unified diff):
// only lines inside its hunks can have comments. On the right side these are added and
// context lines (new line numbers), on the left deleted and context lines (old line
// numbers). A range must be in one hunk and start before it ends. `why` says what is
// wrong.
pr_anchor_check :: proc(patch: string, a: Pr_Anchor) -> (ok: bool, why: string) {
	if len(a.path) == 0 {
		return false, "no file"
	}
	if a.line <= 0 || a.start_line < 0 {
		return false, "no line"
	}
	end_hunk, end_at := anchor_find(patch, a.line, a.side)
	if end_hunk < 0 {
		return false, fmt.tprintf("line %d (%s) is not in the diff: GitHub takes comments only on lines in the diff's hunks", a.line, "base" if a.side == .Left else "head")
	}
	if a.start_line == 0 {
		return true, ""
	}
	start_hunk, start_at := anchor_find(patch, a.start_line, a.start_side)
	switch {
	case start_hunk < 0:
		return false, fmt.tprintf("line %d (%s) is not in the diff: GitHub takes comments only on lines in the diff's hunks", a.start_line, "base" if a.start_side == .Left else "head")
	case start_hunk != end_hunk:
		return false, "a range of lines must be in one hunk of the diff"
	case start_at > end_at:
		return false, "the range starts after it ends"
	}
	return true, ""
}

// The hunk (0-based; -1 none) with line `n` on `side`, and its row in the patch.
@(private = "file")
anchor_find :: proc(patch: string, n: int, side: Pr_Side) -> (hunk, row: int) {
	hunk = -1
	old_n, new_n := 0, 0
	in_hunk := false
	text := patch
	r := 0
	for line in strings.split_lines_iterator(&text) {
		r += 1
		if strings.has_prefix(line, "@@ ") {
			hunk += 1
			old_n, new_n, in_hunk = hunk_starts(line)
			continue
		}
		if !in_hunk || len(line) == 0 {
			continue
		}
		switch line[0] {
		case ' ':
			if side == .Left && old_n == n || side == .Right && new_n == n {
				return hunk, r
			}
			old_n += 1
			new_n += 1
		case '-':
			if side == .Left && old_n == n {
				return hunk, r
			}
			old_n += 1
		case '+':
			if side == .Right && new_n == n {
				return hunk, r
			}
			new_n += 1
		case '\\':
		// "\ No newline at end of file"
		case:
			in_hunk = false // the next file's header
		}
	}
	return -1, 0
}

// "@@ -12,3 +12,4 @@ ...": the first old and new line numbers.
@(private = "file")
hunk_starts :: proc(line: string) -> (old_n, new_n: int, ok: bool) {
	fields := strings.fields(line, context.temp_allocator)
	if len(fields) < 3 || !strings.has_prefix(fields[1], "-") || !strings.has_prefix(fields[2], "+") {
		return 0, 0, false
	}
	num :: proc(s: string) -> (int, bool) {
		n, _, _ := strings.partition(s[1:], ",")
		return strconv.parse_int(n, 10)
	}
	o, ook := num(fields[1])
	n, nok := num(fields[2])
	return o, n, ook && nok
}

// ---------------------------------------------------------------- jobs

// One request for a worker thread. Its strings are copied into the job.
Pr_List_Request :: struct {}

Pr_Detail_Request :: struct {
	number: int,
}

Pr_Viewed_Request :: struct {
	pr_id:  string,
	path:   string,
	viewed: bool,
	number: int, // with head: refused (Stale) when the PR head is not `head`
	head:   string,
}

// A folder's files: pr_set_viewed_paths.
Pr_Viewed_Paths_Request :: struct {
	pr_id:  string,
	paths:  []string,
	viewed: bool,
	number: int,
	head:   string,
}

Pr_Discard_Request :: struct {
	number:     int,
	pending_id: string,
}

Pr_Request :: union {
	Pr_List_Request,
	Pr_Detail_Request,
	Pr_Viewed_Request,
	Pr_Viewed_Paths_Request,
	Pr_Comment_Request,
	Pr_Reply_Request,
	Pr_Submit_Request,
	Pr_Discard_Request,
}

// nil for a viewed mark or a discard that worked. Pr_Viewed_Done stays with an error.
Pr_Result :: union {
	Pr_List,
	Pr_Detail,
	Pr_Viewed_Done,
	Pr_Saved,
	Pr_Submitted,
}

// A request running on its own thread. The caller checks pr_job_done (each tick, after
// notify), reads result or err, and frees it with pr_job_free. `gen` is the caller's: a
// result for an older generation (another PR, a closed view) should be dropped. Run one
// write of a PR at a time: two saves at once can both make a pending review or a draft.
Pr_Job :: struct {
	gen:    int,
	req:    Pr_Request, // in arena
	gh:     Gh, // dir and repo in arena
	result: Pr_Result, // in arena
	err:    Gh_Error, // in arena
	arena:  virtual.Arena,
	pid:    i32, // atomic: the running gh
	stop:   bool, // atomic
	done:   bool, // atomic
	notify: proc(),
	worker: ^thread.Thread,
}

// Starts `req` in `dir` (the project's folder). `repo`, when known (a list's), saves gh
// calls. `exec` and `data` replace gh, for tests.
pr_job_start :: proc(dir: string, repo: Gh_Repo, req: Pr_Request, gen: int, notify: proc(), exec: Gh_Exec = nil, data: rawptr = nil) -> ^Pr_Job {
	j := new(Pr_Job, runtime.heap_allocator())
	j.gen, j.notify = gen, notify
	if virtual.arena_init_growing(&j.arena) != nil {
		j.err = {.Api, "out of memory"}
		sync.atomic_store(&j.done, true)
		return j
	}
	a := virtual.arena_allocator(&j.arena)
	j.gh = {
		dir = strings.clone(dir, a),
		repo = {strings.clone(repo.host, a), strings.clone(repo.owner, a), strings.clone(repo.name, a), strings.clone(repo.viewer, a)},
		exec = exec,
		data = data,
		pid = &j.pid,
		stop = &j.stop,
	}
	switch r in req {
	case Pr_List_Request, Pr_Detail_Request:
		j.req = r
	case Pr_Viewed_Request:
		j.req = Pr_Viewed_Request{strings.clone(r.pr_id, a), strings.clone(r.path, a), r.viewed, r.number, strings.clone(r.head, a)}
	case Pr_Viewed_Paths_Request:
		paths := make([]string, len(r.paths), a)
		for p, i in r.paths {
			paths[i] = strings.clone(p, a)
		}
		j.req = Pr_Viewed_Paths_Request{strings.clone(r.pr_id, a), paths, r.viewed, r.number, strings.clone(r.head, a)}
	case Pr_Comment_Request:
		c := r
		c.head, c.body, c.patch = strings.clone(r.head, a), strings.clone(r.body, a), strings.clone(r.patch, a)
		c.anchor.path = strings.clone(r.anchor.path, a)
		j.req = c
	case Pr_Reply_Request:
		j.req = Pr_Reply_Request{r.number, strings.clone(r.head, a), strings.clone(r.thread_id, a), strings.clone(r.reply_to, a), strings.clone(r.body, a), r.retry}
	case Pr_Submit_Request:
		j.req = Pr_Submit_Request{r.number, strings.clone(r.head, a), r.event, strings.clone(r.body, a), strings.clone(r.pending_id, a)}
	case Pr_Discard_Request:
		j.req = Pr_Discard_Request{r.number, strings.clone(r.pending_id, a)}
	}
	j.worker = thread.create_and_start_with_poly_data(j, pr_job_run)
	return j
}

@(private = "file")
pr_job_run :: proc(j: ^Pr_Job) {
	context.allocator = runtime.heap_allocator()
	defer {
		sync.atomic_store(&j.done, true)
		if j.notify != nil {
			j.notify()
		}
	}
	a := virtual.arena_allocator(&j.arena)
	g := &j.gh
	switch r in j.req {
	case Pr_List_Request:
		j.result, j.err = pr_list(g, a)
	case Pr_Detail_Request:
		j.result, j.err = pr_detail(g, r.number, a)
	case Pr_Viewed_Request:
		j.err = pr_set_viewed(g, r.pr_id, r.path, r.viewed, a, r.number, r.head)
	case Pr_Viewed_Paths_Request:
		j.result, j.err = pr_set_viewed_paths(g, r.pr_id, r.paths, r.viewed, r.number, r.head, a)
	case Pr_Comment_Request:
		j.result, j.err = pr_add_comment(g, r, a)
	case Pr_Reply_Request:
		j.result, j.err = pr_reply(g, r, a)
	case Pr_Submit_Request:
		j.result, j.err = pr_submit(g, r, a)
	case Pr_Discard_Request:
		j.err = pr_discard_pending(g, r.number, r.pending_id, a)
	}
	if _, partial := j.result.(Pr_Viewed_Done); j.err.kind != .None && !partial {
		j.result = nil
	}
}

pr_job_done :: proc(j: ^Pr_Job) -> bool {
	return sync.atomic_load(&j.done)
}

// Stops the request: the running gh gets SIGTERM, and no later request is sent. It is
// best effort: a write that GitHub already received, or that starts at that moment, is
// not undone, so read the PR again after stopping a write.
pr_job_stop :: proc(j: ^Pr_Job) {
	sync.atomic_store(&j.stop, true)
	if pid := sync.atomic_load(&j.pid); pid > 0 && !sync.atomic_load(&j.done) {
		posix.kill(posix.pid_t(pid), .SIGTERM)
	}
}

// Waits for the thread and frees the job with its result.
pr_job_free :: proc(j: ^Pr_Job) {
	if j.worker != nil {
		thread.join(j.worker)
		thread.destroy(j.worker)
	}
	virtual.arena_destroy(&j.arena)
	free(j, runtime.heap_allocator())
}
