package navcore

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:unicode/utf8"

// The PRs tab of the Git sidebar (beside Changes and History): the open pull requests
// of the folder's GitHub repository, the current branch's first, then the ones that
// ask the user for a review, then the others. Two rows per PR: its title, then its
// number, author, branches, and date.
//
// Enter shows the PR's overview in the reader: a read-only Markdown document (not a
// file on disk) with the title, state, author, branches, head commit, the description,
// and the conversation (PR comments and submitted reviews). Reading it asks GitHub only:
// nothing is fetched and no worktree is made. Text from GitHub is untrusted: control
// and direction characters are dropped, its headings sit below the overview's own, and
// an open code fence or HTML comment is closed where its part ends.
//
// w (or the palette's "review the PR's files") starts a review: the review worktree
// (pr_worktree.odin) is read first; a new one needs the user's yes (the app asks), then
// it is fetched and made off the UI thread, and the app opens it as its own project
// session (Prs_Review on that session's App). Leave, move to a newer head, and remove
// are the app's (app/review.odin), with the work here.
//
// The data comes from Prs_Source (the GitHub service). Every read and Git command runs
// on a worker thread; a result applies only to what it was for: a list to the read it
// belongs to (gen), an overview to the PR still selected.

// ---------------------------------------------------------------- data

// The field names follow the GitHub service's Pr_Summary and Pr_Detail.
Prs_Group :: enum u8 {
	Current_Branch,
	Review_Requested,
	Other,
}

Prs_Item :: struct {
	group:           Prs_Group,
	number:          int,
	title:           string,
	author:          string, // "" for a deleted account
	url:             string,
	state:           string, // OPEN, CLOSED, MERGED
	draft:           bool,
	updated_at:      string, // ISO 8601
	day:             Day, // updated_at's local calendar day, for the list (prs_take_list)
	head_ref:        string,
	head_oid:        string,
	base_ref:        string,
	base_oid:        string,
	cross_repo:      bool, // the head is in a fork
	head_repo:       string,
	review_decision: string, // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or ""
}

Prs_List :: struct {
	repo: string, // owner/name of the base repository
	gh:   Gh_Repo, // the same for the next reads (empty from a fixture)
	prs:  []Prs_Item, // grouped, the source's order in a group
	cut:  bool,
}

// One item of the overview conversation: a PR comment, or a submitted review.
Prs_Post :: struct {
	review:    bool,
	author:    string,
	body:      string, // Markdown
	at:        string, // ISO 8601
	state:     string, // a review's: APPROVED, CHANGES_REQUESTED, COMMENTED, DISMISSED
	commit:    string, // a review's commit
	inline:    int, // a review's inline comments (they are in the inline threads)
	minimized: bool,
}

Prs_Detail :: struct {
	using summary: Prs_Item,
	body:          string, // Markdown
	created_at:    string,
	additions:     int,
	deletions:     int,
	changed_files: int,
	conversation:  []Prs_Post, // oldest first
	threads:       int, // inline review threads (they show in the review)
	open_threads:  int, // of them, not resolved
	cut:           bool,
}

// Where PR data comes from: prs_github_source (prs_github.odin) in the app, a fixture in
// tests. The procedures run on a worker thread, get `data`, and allocate with
// `allocator` (the job's arena); the error text is shown as it is. `call` has the
// repository a list read (empty before), and the job's pid and stop flag (atomic), so
// the program it runs can be stopped. A nil procedure: no source.
Prs_Source :: struct {
	list:    proc(data: rawptr, call: Prs_Call, allocator: runtime.Allocator) -> (Prs_List, string),
	detail:  proc(data: rawptr, call: Prs_Call, number: int, allocator: runtime.Allocator) -> (Prs_Detail, string),
	data:    rawptr,
	// The GitHub service itself, for a review session's reads and writes (pr_review.odin):
	// gh (gh_exec nil), or a test's fake. A fixture source has none (gh false).
	gh:      bool,
	gh_exec: Gh_Exec,
	gh_data: rawptr,
}

Prs_Call :: struct {
	root: string,
	repo: Gh_Repo,
	pid:  ^i32,
	stop: ^bool,
}

PRS_NO_SOURCE :: "Pull requests need the GitHub service, which is not in this build yet."

// This session is a PR review (set by the app when it opens the review worktree).
Prs_Review :: struct {
	on:          bool,
	number:      int,
	title:       string, // owned, cleaned
	url:         string, // owned
	origin:      string, // owned: the project it was opened from
	main:        string, // owned: the main checkout
	path:        string, // owned: the review worktree (this session's folder)
	remote:      string, // owned
	pinned:      string, // owned: the PR head the worktree is at
	base:        string, // owned: the PR's base commit the diff starts from (its merge base)
	repo:        Gh_Repo, // owned: the PR's base repository ("" parts: gh finds it)
	remote_head: string, // owned: the head last seen on the remote; "" not known
}

// What the app does next for a review (prs_request_take). Strings are owned.
Prs_Ask :: enum u8 {
	None,
	Create, // ask, then prs_review_create
	Open, // open the review worktree as a session
	Move, // ask, then prs_review_move
	Remove, // ask, then close its session, then prs_review_remove
	Fetch_Base, // ask, then prs_review_fetch_base (pr_review.odin)
	Submit, // ask, then prr_submit_confirmed (pr_review.odin)
}

Prs_Request :: struct {
	kind:   Prs_Ask,
	number: int,
	title:  string,
	url:    string,
	main:   string,
	path:   string,
	remote: string,
	head:   string, // Create, Open: the pinned head; Move: the new head
	old:    string, // Move: the head now
	base:   string, // Create, Open, Move, Fetch_Base: the PR's base commit
	repo:   Gh_Repo, // Create, Open: the PR's base repository
	info:   string, // Submit: what is sent, for the question
	yes:    string, // Submit: the button
}

Prs_Row_Kind :: enum u8 {
	Header, // a group's title (not selectable)
	PR,
	Info, // the PR's number, author, branches, and date (not selectable)
}

Prs_Row :: struct {
	kind:  Prs_Row_Kind,
	group: Prs_Group,
	index: int, // into Prs.list.prs
}

@(private)
Prs_Job_Kind :: enum u8 {
	List,
	Detail,
	Plan, // read the review worktree's state (w)
	Create, // fetch and make it (after the yes)
	Head, // the PR head on the remote now
	Move,
	Check_Remove, // whether it can be removed
	Remove,
	Fetch_Base, // fetch the PR's base commit (after the yes)
}

@(private)
Prs_Job :: struct {
	kind:     Prs_Job_Kind,
	gen:      int,
	arena:    virtual.Arena, // inputs and results
	root:     string,
	number:   int,
	repo:     Gh_Repo, // Plan: the PR's base repository
	oid:      string, // Create, Move: the head; Head: the result
	base:     string, // Create, Move, Fetch_Base: the PR's base commit
	title:    string, // Create: for the Open request after it
	url:      string,
	asked:    bool, // Head: the user asked (say the result)
	source:   Prs_Source,
	gh:       Gh_Repo, // List, Detail: the repository the last list read (in arena)
	plan:     Review_Plan,
	list:     Prs_List,
	detail:   Prs_Detail,
	why:      string, // an error, or why a worktree is not clean
	pid:      i32, // atomic
	quit:     bool, // atomic
	done:     bool, // atomic
	worker:   ^thread.Thread,
	notify:   proc(),
}

Prs :: struct {
	source:   Prs_Source,
	arena:    virtual.Arena, // the list
	list:     Prs_List,
	loaded:   bool,
	error:    string, // owned: why there is no list
	rows:     [dynamic]Prs_Row,
	sel:      int,
	scroll:   int,
	view_rows: int,
	rows_rev: int,
	jobs:     [dynamic]^Prs_Job,
	gen:      int, // bumped by each list read: older ones are dropped
	reads:    int, // list reads started (tests and diagnostics)
	docs:     map[int]^Document, // the overviews read since the list, by number
	old_docs: [dynamic]^Document, // overviews replaced: tabs and jumps may still show them
	want:     int, // the overview to show when it is read (0: none)
	request:  Prs_Request,
	review:   Prs_Review,
	rs:       Prr, // a review session's files, threads, and boxes (pr_review.odin)
	busy:     string, // static: a review step running ("" none)
}

// ---------------------------------------------------------------- the tab

// Cmd-8: shows the PRs tab and gives it the keyboard; from it, hides the sidebar.
open_prs :: proc(app: ^App) {
	if !project_activate(app) {
		set_message(app, "open a folder to see its pull requests")
		return
	}
	if app.mode == .Changes && app.changes.tab == .PRs {
		hide_changes(app)
		return
	}
	app.changes.tab = .PRs
	focus_changes(app)
}

prs_shown :: proc(app: ^App) -> bool {
	return app.changes.shown && app.changes.tab == .PRs
}

// The PRs tab is shown: reads the list when it was never read.
@(private)
prs_wanted :: proc(app: ^App) {
	if app.prs.review.on {
		return // a review's tab is its files (pr_review.odin)
	}
	if !app.prs.loaded && !prs_reading(app) {
		prs_refresh(app)
	}
}

prs_reading :: proc(app: ^App) -> bool {
	for j in app.prs.jobs {
		if j.kind == .List && j.gen == app.prs.gen {
			return true
		}
	}
	return false
}

// Reads the list again; the overviews read so far are read again when opened.
prs_refresh :: proc(app: ^App) {
	p := &app.prs
	p.gen += 1
	p.reads += 1
	for _, d in p.docs {
		append(&p.old_docs, d)
	}
	clear(&p.docs)
	j := prs_job(app, .List)
	if j == nil {
		return
	}
	prs_job_start(app, j)
}

// ---------------------------------------------------------------- jobs

@(private)
prs_job :: proc(app: ^App, kind: Prs_Job_Kind, root := "") -> ^Prs_Job {
	j := new(Prs_Job)
	if virtual.arena_init_growing(&j.arena) != nil {
		free(j)
		set_message(app, "pull requests: out of memory")
		return nil
	}
	j.kind = kind
	j.gen = app.prs.gen
	j.root = strings.clone(root if len(root) > 0 else app.root, virtual.arena_allocator(&j.arena))
	j.source = app.prs.source
	r := app.prs.list.gh
	a := virtual.arena_allocator(&j.arena)
	j.gh = {strings.clone(r.host, a), strings.clone(r.owner, a), strings.clone(r.name, a), strings.clone(r.viewer, a)}
	j.notify = app.hl.notify
	return j
}

@(private)
prs_job_start :: proc(app: ^App, j: ^Prs_Job) {
	j.worker = thread.create_and_start_with_poly_data(j, prs_worker)
	if j.worker == nil {
		j.why = "cannot start a thread"
		sync.atomic_store(&j.done, true)
	}
	append(&app.prs.jobs, j)
}

@(private)
prs_job_free :: proc(j: ^Prs_Job) {
	if j.worker != nil {
		thread.join(j.worker)
		thread.destroy(j.worker)
	}
	virtual.arena_destroy(&j.arena)
	free(j)
}

@(private)
prs_worker :: proc(j: ^Prs_Job) {
	context.allocator = virtual.arena_allocator(&j.arena)
	defer {
		free_all(context.temp_allocator)
		sync.atomic_store(&j.done, true)
		if j.notify != nil {
			j.notify()
		}
	}
	switch j.kind {
	case .List:
		if j.source.list == nil {
			j.why = PRS_NO_SOURCE
			return
		}
		j.list, j.why = j.source.list(j.source.data, {j.root, j.gh, &j.pid, &j.quit}, context.allocator)
	case .Detail:
		if j.source.detail == nil {
			j.why = PRS_NO_SOURCE
			return
		}
		j.detail, j.why = j.source.detail(j.source.data, {j.root, j.gh, &j.pid, &j.quit}, j.number, context.allocator)
	case .Plan:
		j.plan = review_plan(j.root, j.number, j.repo)
	case .Check_Remove:
		j.plan = review_plan(j.root, j.number, {})
		if j.plan.at == .Ours {
			j.why = review_dirty(j.plan.path, true)
		}
	case .Create:
		j.why = review_create(j.plan, j.oid, j.base, &j.pid)
	case .Head:
		j.oid, j.why = review_remote_head(j.plan.main, j.plan.remote, j.number, &j.pid)
	case .Move:
		j.plan = review_plan(j.root, j.number, {})
		j.why = review_move(j.plan, j.oid, j.base, &j.pid)
	case .Remove:
		j.plan = review_plan(j.root, j.number, {})
		j.why = review_remove(j.plan, &j.pid)
	case .Fetch_Base:
		j.why = review_fetch_commit(j.plan.main, j.plan.remote, j.base, &j.pid)
		if len(j.why) == 0 {
			// The review's marker keeps the base, so the next session diffs from it.
			if m, ok := review_marker_read(j.plan.path); ok && m.number == j.number {
				m.base = j.base
				j.why = review_marker_write(j.plan.path, m)
			}
		}
	}
}

@(private)
plan_clone :: proc(p: Review_Plan, a: runtime.Allocator) -> Review_Plan {
	q := p
	q.main = strings.clone(p.main, a)
	q.path = strings.clone(p.path, a)
	q.remote = strings.clone(p.remote, a)
	q.head = strings.clone(p.head, a)
	q.pinned = strings.clone(p.pinned, a)
	q.base = strings.clone(p.base, a)
	q.repo_id = strings.clone(p.repo_id, a)
	q.why = strings.clone(p.why, a)
	return q
}

// Stops the jobs and frees the tab (app_destroy; before the highlighter stops).
prs_stop :: proc(app: ^App) {
	p := &app.prs
	for j in p.jobs {
		sync.atomic_store(&j.quit, true)
		if pid := sync.atomic_load(&j.pid); pid > 0 && !sync.atomic_load(&j.done) {
			posix.kill(posix.pid_t(pid), .SIGTERM)
		}
	}
	for j in p.jobs {
		prs_job_free(j)
	}
	delete(p.jobs)
	for _, d in p.docs {
		highlight_retire(&app.hl, d)
	}
	delete(p.docs)
	for d in p.old_docs {
		highlight_retire(&app.hl, d)
	}
	delete(p.old_docs)
	virtual.arena_destroy(&p.arena)
	delete(p.rows)
	delete(p.error)
	prs_request_free(&p.request)
	prs_review_clear(&p.review)
	prr_stop(app)
	p^ = {}
}

prs_review_clear :: proc(r: ^Prs_Review) {
	for s in ([]string{r.title, r.url, r.origin, r.main, r.path, r.remote, r.pinned, r.base, r.remote_head}) {
		delete(s)
	}
	gh_repo_free(&r.repo)
	r^ = {}
}

prs_request_free :: proc(r: ^Prs_Request) {
	for s in ([]string{r.title, r.url, r.main, r.path, r.remote, r.head, r.old, r.base, r.info, r.yes}) {
		delete(s)
	}
	gh_repo_free(&r.repo)
	r^ = {}
}

gh_repo_clone :: proc(r: Gh_Repo, allocator := context.allocator) -> Gh_Repo {
	return {strings.clone(r.host, allocator), strings.clone(r.owner, allocator), strings.clone(r.name, allocator), strings.clone(r.viewer, allocator)}
}

gh_repo_free :: proc(r: ^Gh_Repo) {
	delete(r.host)
	delete(r.owner)
	delete(r.name)
	delete(r.viewer)
	r^ = {}
}

// Whether `a` and `b` name the same repository: host (none: github.com), owner, and
// name, without ASCII case. An unknown one (no owner or name) is never the same.
gh_repo_same :: proc(a, b: Gh_Repo) -> bool {
	if len(a.owner) == 0 || len(a.name) == 0 || len(b.owner) == 0 || len(b.name) == 0 {
		return false
	}
	ah := a.host if len(a.host) > 0 else "github.com"
	bh := b.host if len(b.host) > 0 else "github.com"
	return strings.equal_fold(ah, bh) && strings.equal_fold(a.owner, b.owner) && strings.equal_fold(a.name, b.name)
}

// The overview of PR `number` of `repo` read in this session's PRs tab, or nil: only
// when the tab lists that repository (an overview is kept by number for the listed one).
prs_overview_for :: proc(app: ^App, repo: Gh_Repo, number: int) -> ^Document {
	if !app.prs.loaded || !gh_repo_same(prs_list_repo(app), repo) {
		return nil
	}
	return app.prs.docs[number] or_else nil
}

// The listed PRs' base repository: the GitHub service's, else owner/name of a fixture's
// list (no host: github.com).
prs_list_repo :: proc(app: ^App) -> Gh_Repo {
	l := app.prs.list
	if len(l.gh.owner) > 0 {
		return l.gh
	}
	owner, _, name := strings.partition(l.repo, "/")
	return {owner = owner, name = name}
}

// The request for the app, once; the caller frees it (prs_request_free).
prs_request_take :: proc(app: ^App) -> Prs_Request {
	r := app.prs.request
	app.prs.request = {}
	return r
}

@(private)
prs_ask :: proc(app: ^App, r: Prs_Request) {
	prs_request_free(&app.prs.request)
	app.prs.request = r
}

// Takes finished jobs. Returns true when the screen may change.
@(private)
prs_poll :: proc(app: ^App) -> bool {
	p := &app.prs
	changed := prr_poll(app)
	for i := 0; i < len(p.jobs); {
		j := p.jobs[i]
		if !sync.atomic_load(&j.done) {
			i += 1
			continue
		}
		ordered_remove(&p.jobs, i)
		thread.join(j.worker)
		thread.destroy(j.worker)
		j.worker = nil
		switch j.kind {
		case .List:
			prs_take_list(app, j)
		case .Detail:
			prs_take_detail(app, j)
		case .Plan:
			prs_take_plan(app, j)
		case .Create:
			prs_take_create(app, j)
		case .Head:
			prs_take_head(app, j)
		case .Move:
			prs_take_move(app, j)
		case .Check_Remove:
			prs_take_check_remove(app, j)
		case .Fetch_Base:
			p.busy = ""
			prr_take_fetch_base(app, j)
		case .Remove:
			p.busy = ""
			if len(j.why) > 0 {
				set_message(app, "PR #%d review worktree kept: %s", j.number, j.why)
			} else {
				set_message(app, "PR #%d: review worktree %s removed", j.number, j.plan.path)
			}
		}
		prs_job_free(j)
		changed = true
	}
	return changed
}

@(private)
prs_take_list :: proc(app: ^App, j: ^Prs_Job) {
	p := &app.prs
	if j.gen != p.gen {
		return
	}
	key := prs_sel_number(app)
	delete(p.error)
	p.error = ""
	p.loaded = true
	if len(j.why) > 0 {
		p.error = strings.clone(j.why)
		virtual.arena_destroy(&p.arena)
		p.list = {}
	} else {
		virtual.arena_destroy(&p.arena)
		p.arena = j.arena // the list's strings live in it
		j.arena = {}
		p.list = j.list
		// Grouped as the tab shows them, the source's order in a group.
		items := p.list.prs
		for &it in items {
			it.day = date_day(it.updated_at)
		}
		for k := 1; k < len(items); k += 1 {
			for m := k; m > 0 && items[m].group < items[m - 1].group; m -= 1 {
				items[m], items[m - 1] = items[m - 1], items[m]
			}
		}
	}
	prs_build_rows(app, key)
}

// ---------------------------------------------------------------- rows

// The number of the selected PR, or 0.
prs_sel_number :: proc(app: ^App) -> int {
	if it, ok := prs_selected(app); ok {
		return it.number
	}
	return 0
}

prs_selected :: proc(app: ^App) -> (Prs_Item, bool) {
	p := &app.prs
	if p.sel < 0 || p.sel >= len(p.rows) || p.rows[p.sel].kind == .Header {
		return {}, false
	}
	return p.list.prs[p.rows[p.sel].index], true
}

prs_find :: proc(app: ^App, number: int) -> (Prs_Item, bool) {
	for it in app.prs.list.prs {
		if it.number == number {
			return it, true
		}
	}
	return {}, false
}

@(private)
prs_build_rows :: proc(app: ^App, keep: int) {
	p := &app.prs
	p.rows_rev += 1
	clear(&p.rows)
	for it, i in p.list.prs {
		if i == 0 || p.list.prs[i - 1].group != it.group {
			append(&p.rows, Prs_Row{kind = .Header, group = it.group, index = i})
		}
		append(&p.rows, Prs_Row{kind = .PR, group = it.group, index = i}, Prs_Row{kind = .Info, group = it.group, index = i})
	}
	p.sel = 0
	for r, i in p.rows {
		if r.kind == .PR && p.list.prs[r.index].number == keep {
			p.sel = i
		}
	}
	prs_move(app, 0)
}

// Moves the selection by `delta` PRs and keeps it in view (a PR with its info row).
prs_move :: proc(app: ^App, delta: int) {
	p := &app.prs
	n := len(p.rows)
	if n == 0 {
		p.sel, p.scroll = 0, 0
		return
	}
	sel := clamp(p.sel, 0, n - 1)
	for p.rows[sel].kind != .PR && sel + 1 < n {
		sel += 1
	}
	for p.rows[sel].kind != .PR && sel > 0 {
		sel -= 1
	}
	step := 1 if delta >= 0 else -1
	for left := abs(delta); left > 0; {
		next := sel + step
		for next >= 0 && next < n && p.rows[next].kind != .PR {
			next += step
		}
		if next < 0 || next >= n {
			break
		}
		sel = next
		left -= 1
	}
	p.sel = sel
	rows := max(p.view_rows, 1)
	first := sel - 1 if sel > 0 && p.rows[sel - 1].kind == .Header else sel // its group's title too
	last := min(sel + 1, n - 1)
	if first < p.scroll {
		p.scroll = first
	} else if last >= p.scroll + rows {
		p.scroll = min(last - rows + 1, sel)
	}
	p.scroll = clamp(p.scroll, 0, max(n - rows, 0))
}

prs_scroll :: proc(app: ^App, delta: int) {
	if app.prs.review.on {
		prr_scroll(app, delta)
		return
	}
	p := &app.prs
	p.scroll = clamp(p.scroll + delta, 0, max(len(p.rows) - max(p.view_rows, 1), 0))
}

@(private)
prs_set_rows :: proc(app: ^App, rows: int) {
	if app.prs.review.on {
		prr_set_rows(app, rows)
		return
	}
	p := &app.prs
	if max(rows, 1) != p.view_rows {
		p.view_rows = max(rows, 1)
		prs_move(app, 0)
	}
}

// A click on PRs row `row`: the PR (its info row too) is selected and its overview shown.
prs_click :: proc(app: ^App, row: int) {
	if app.prs.review.on {
		prr_click(app, row)
		return
	}
	p := &app.prs
	if row < 0 || row >= len(p.rows) {
		return
	}
	focus_changes(app)
	if p.rows[row].kind == .Header {
		return
	}
	p.sel = row - 1 if p.rows[row].kind == .Info else row
	prs_move(app, 0)
	prs_open_overview(app)
}

@(private)
prs_event :: proc(app: ^App, ev: Event) {
	if app.prs.review.on {
		prr_event(app, ev)
		return
	}
	p := &app.prs
	page := max(p.view_rows / 2 - 1, 1)
	switch e in ev {
	case rune:
		app.message = ""
		switch e {
		case 'j':
			prs_move(app, 1)
		case 'k':
			prs_move(app, -1)
		case 'G':
			prs_move(app, len(p.rows))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case 'o', 'l':
			prs_open_overview(app)
		case 'w':
			prs_review_request(app, prs_sel_number(app))
		case 'r':
			prs_refresh(app)
			set_message(app, "pull requests: reading GitHub again…")
		case 'q':
			hide_changes(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			app.message = ""
			close_changes(app)
		case .Enter, .Right:
			prs_open_overview(app)
		case .Up:
			prs_move(app, -1)
		case .Down:
			prs_move(app, 1)
		case .Page_Up, .Ctrl_U:
			prs_move(app, -page)
		case .Page_Down, .Ctrl_D:
			prs_move(app, page)
		case .Ctrl_O:
			jump_back(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		case .Ctrl_I:
			jump_forward(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		}
	}
}

// ---------------------------------------------------------------- the overview

// Shows the selected PR's overview: at once when it was read, else when it is.
prs_open_overview :: proc(app: ^App) {
	p := &app.prs
	it, ok := prs_selected(app)
	if !ok {
		return
	}
	if d, has := p.docs[it.number]; has {
		prs_show_doc(app, d, it.number)
		return
	}
	p.want = it.number
	set_message(app, "PR #%d: reading the overview…", it.number)
	for j in p.jobs {
		if j.kind == .Detail && j.number == it.number && j.gen == p.gen {
			return
		}
	}
	j := prs_job(app, .Detail)
	if j == nil {
		return
	}
	j.number = it.number
	prs_job_start(app, j)
}

@(private)
prs_take_detail :: proc(app: ^App, j: ^Prs_Job) {
	p := &app.prs
	want := p.want == j.number
	if want {
		p.want = 0
	}
	if j.gen != p.gen {
		return
	}
	if len(j.why) > 0 {
		if want {
			set_message(app, "PR #%d: %s", j.number, prs_clean_line(j.why, context.temp_allocator))
		}
		return
	}
	d := prs_overview_doc(j.detail)
	highlight_request(&app.hl, d)
	if old, has := p.docs[j.number]; has {
		append(&p.old_docs, old)
	}
	p.docs[j.number] = d
	// Shown only when the user did not move on: the PRs tab has the keyboard and that
	// PR is still selected.
	if want && app.mode == .Changes && app.changes.tab == .PRs && prs_sel_number(app) == j.number {
		prs_show_doc(app, d, j.number)
	}
}

@(private)
prs_show_doc :: proc(app: ^App, d: ^Document, number: int) {
	if d != app.doc {
		push_jump(app)
		switch_doc(app, d, d.last if d.has_last else View_State{})
		ensure_visible(app, false)
	}
	highlight_prioritize(&app.hl, d)
	app.mode = .Normal
	set_message(app, "PR #%d overview (read-only). Review its files: w in the PRs tab (Cmd-8), or Cmd-P \"review\"", number)
}

// The PR whose overview `d` is, or 0.
prs_doc_number :: proc(app: ^App, d: ^Document) -> int {
	if d == nil || !d.git_view {
		return 0
	}
	known := false
	for _, x in app.prs.docs {
		known |= x == d
	}
	for x in app.prs.old_docs {
		known |= x == d
	}
	if !known || !strings.has_prefix(d.path, "PR #") || !strings.has_suffix(d.path, ".md") {
		return 0
	}
	n, _ := strconv.parse_int(d.path[len("PR #"):len(d.path) - len(".md")], 10)
	return n
}

// The overview document of a PR: Markdown, read-only, not a file on disk.
prs_overview_doc :: proc(d: Prs_Detail) -> ^Document {
	b := strings.builder_make()
	prs_overview_text(&b, d)
	doc := doc_from_bytes(fmt.aprintf("PR #%d.md", d.number), b.buf[:])
	doc.git_view = true
	doc.view_note = "a PR overview is read-only"
	doc.binary = false
	return doc
}

prs_overview_text :: proc(b: ^strings.Builder, d: Prs_Detail, in_review := false) {
	ta := context.temp_allocator
	fmt.sbprintf(b, "# %s (#%d)\n\n", prs_clean_line(d.title, ta), d.number)
	state := prs_state_name(d.summary)
	author := prs_clean_line(d.author, ta)
	fmt.sbprintf(b, "**%s** · by %s · `%s` → `%s`", state, fmt.tprintf("@%s", author) if len(author) > 0 else "a deleted account", prs_code(d.head_ref), prs_code(d.base_ref))
	if d.cross_repo {
		fmt.sbprintf(b, " (fork `%s`)", prs_code(d.head_repo) if len(d.head_repo) > 0 else "deleted")
	}
	strings.write_string(b, "\n\n")
	fmt.sbprintf(b, "- Head `%s` · %d %s, +%d −%d\n", prs_short(d.head_oid), d.changed_files, "file" if d.changed_files == 1 else "files", d.additions, d.deletions)
	fmt.sbprintf(b, "- Opened %s · updated %s\n", date_exact(d.created_at), date_exact(d.updated_at))
	prs_overview_reviews(b, d)
	if len(d.url) > 0 {
		fmt.sbprintf(b, "- <%s>\n", prs_clean_line(d.url, ta))
	}
	if in_review {
		strings.write_string(b, "\n> The files: the PRs tab (Cmd-8). Ctrl-Enter on a diff line comments; S there submits.\n> Comments stay in your pending review until you submit.\n\n")
	} else {
		strings.write_string(b, "\n> Review the files: **w** in the PRs tab (Cmd-8).\n> Nothing is fetched before you confirm.\n\n")
	}
	strings.write_string(b, "## Description\n\n")
	if len(strings.trim_space(d.body)) == 0 {
		strings.write_string(b, "_No description._\n\n")
	} else {
		prs_untrusted(b, d.body)
	}
	comments, reviews := 0, 0
	for post in d.conversation {
		if post.review {
			reviews += 1
		} else {
			comments += 1
		}
	}
	if len(d.conversation) == 0 {
		strings.write_string(b, "## Conversation\n\n_No comments or reviews yet._\n\n")
	} else {
		fmt.sbprintf(b, "## Conversation (%d %s, %d %s)\n\n", comments, "comment" if comments == 1 else "comments", reviews, "review" if reviews == 1 else "reviews")
	}
	for post in d.conversation {
		who := prs_clean_line(post.author, ta)
		if len(who) == 0 {
			who = "a deleted account"
		} else {
			who = fmt.tprintf("@%s", who)
		}
		what := "commented"
		if post.review {
			what = prs_review_verb(post.state)
		}
		fmt.sbprintf(b, "### %s %s%s · %s\n\n", who, what, prs_review_older(d, post), prs_date(post.at))
		switch {
		case post.minimized:
			strings.write_string(b, "_Hidden on GitHub._\n\n")
		case len(strings.trim_space(post.body)) == 0:
			if !post.review {
				strings.write_string(b, "_Empty._\n\n")
			} else if post.inline == 0 {
				strings.write_string(b, "_No comment._\n\n")
			}
		case:
			prs_untrusted(b, post.body)
		}
		if post.review && post.inline > 0 && !post.minimized {
			fmt.sbprintf(b, "_%d inline %s: with the files in the review._\n\n", post.inline, "comment" if post.inline == 1 else "comments")
		}
	}
	if d.threads > 0 && !in_review {
		fmt.sbprintf(b, "---\n\nInline review threads: %d (%d open), on lines of the files. They are not in the conversation count; they show with the files in the review.\n", d.threads, d.open_threads)
	}
	if d.cut {
		strings.write_string(b, "\nSome lists were longer than zdit reads; GitHub shows all of them.\n")
	}
}

// The review state, apart from the lifecycle (Draft, Open) above it: GitHub's decision
// for the whole PR, then each reviewer's latest approval or change request. As on
// GitHub, a later review that only comments does not replace it.
@(private)
prs_overview_reviews :: proc(b: ^strings.Builder, d: Prs_Detail) {
	latest := make([dynamic]Prs_Post, context.temp_allocator)
	outer: for post in d.conversation {
		if !post.review {
			continue
		}
		switch post.state {
		case "APPROVED", "CHANGES_REQUESTED", "DISMISSED":
		case:
			continue
		}
		for &l in latest {
			if l.author == post.author {
				l = post
				continue outer
			}
		}
		append(&latest, post)
	}
	dec := prs_decision_name(d.review_decision)
	if len(dec) == 0 && len(latest) == 0 {
		return
	}
	if len(dec) > 0 {
		fmt.sbprintf(b, "- Review decision (GitHub's, for the whole PR): %s", dec)
		if d.draft && d.state == "OPEN" {
			strings.write_string(b, "; the PR is still a draft")
		}
		strings.write_string(b, "\n")
	}
	strings.write_string(b, "- Latest reviews: ")
	if len(latest) == 0 {
		strings.write_string(b, "no approvals or change requests")
	}
	for l, i in latest {
		who := prs_clean_line(l.author, context.temp_allocator)
		fmt.sbprintf(b, "%s%s %s%s", " · " if i > 0 else "", fmt.tprintf("@%s", who) if len(who) > 0 else "a deleted account", prs_review_verb(l.state), prs_review_older(d, l))
	}
	strings.write_string(b, "\n")
}

@(private)
prs_review_verb :: proc(state: string) -> string {
	switch state {
	case "APPROVED":
		return "approved"
	case "CHANGES_REQUESTED":
		return "requested changes"
	case "DISMISSED":
		return "reviewed (dismissed)"
	}
	return "reviewed"
}

// " (on an older commit `abc1234`)" for an approval or change request that is not on the
// PR's head, or "".
@(private)
prs_review_older :: proc(d: Prs_Detail, post: Prs_Post) -> string {
	if !post.review || (post.state != "APPROVED" && post.state != "CHANGES_REQUESTED") {
		return ""
	}
	if !review_oid_ok(post.commit) || !review_oid_ok(d.head_oid) || post.commit == d.head_oid {
		return ""
	}
	return fmt.tprintf(" (on an older commit `%s`)", prs_short(post.commit))
}

@(private)
prs_state_name :: proc(it: Prs_Item) -> string {
	switch it.state {
	case "MERGED":
		return "Merged"
	case "CLOSED":
		return "Closed"
	}
	return "Draft" if it.draft else "Open"
}

@(private)
prs_decision_name :: proc(s: string) -> string {
	switch s {
	case "APPROVED":
		return "approved"
	case "CHANGES_REQUESTED":
		return "changes requested"
	case "REVIEW_REQUIRED":
		return "review required"
	}
	return ""
}

// YYYY-MM-DD of an ISO 8601 time.
prs_date :: proc(iso: string) -> string {
	if len(iso) >= 10 && iso[4] == '-' && iso[7] == '-' {
		return iso[:10]
	}
	return prs_clean_line(iso, context.temp_allocator)
}

prs_short :: proc(oid: string) -> string {
	return oid[:min(len(oid), 7)] if review_oid_ok(oid) else "unknown"
}

// A branch or repository name inside `...`: one line, no backtick.
@(private)
prs_code :: proc(s: string) -> string {
	t := prs_clean_line(s, context.temp_allocator)
	out, _ := strings.replace_all(t, "`", "'", context.temp_allocator)
	return out
}

// Whether `r` is shown from untrusted text: not a control character (but tab and
// newline) and not a direction or invisible format character.
@(private)
prs_rune_ok :: proc(r: rune) -> bool {
	switch r {
	case '\t', '\n':
		return true
	case 0 ..< 0x20, 0x7f ..= 0x9f:
		return false
	case 0x200b ..= 0x200f, 0x202a ..= 0x202e, 0x2060 ..= 0x2064, 0x2066 ..= 0x2069, 0xfeff, utf8.RUNE_ERROR:
		return false
	}
	return true
}

// `s` as one line of display text.
prs_clean_line :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(s), allocator)
	for r in s {
		switch {
		case r == '\n' || r == '\t':
			strings.write_byte(&b, ' ')
		case prs_rune_ok(r):
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b)
}

// Untrusted Markdown into the overview: no control or direction characters, no CR, its
// headings below the overview's (####), and a code fence or HTML comment it leaves open
// closed at its end.
prs_untrusted :: proc(b: ^strings.Builder, s: string) {
	fence := ""
	comment := false
	lines := strings.split_lines(strings.trim_right(s, "\r\n\t "), context.temp_allocator)
	for raw in lines {
		lb := strings.builder_make(context.temp_allocator)
		for r in raw {
			if prs_rune_ok(r) {
				strings.write_rune(&lb, r)
			}
		}
		line := strings.to_string(lb)
		t := strings.trim_left(line, " ")
		indent := len(line) - len(t)
		if len(fence) > 0 {
			if indent < 4 && strings.has_prefix(t, fence) && len(strings.trim(t, fence[:1])) == 0 {
				fence = ""
			}
		} else if indent < 4 && (strings.has_prefix(t, "```") || strings.has_prefix(t, "~~~")) {
			n := 0
			for n < len(t) && t[n] == t[0] {
				n += 1
			}
			fence = t[:n]
		} else if indent < 4 && !comment && strings.has_prefix(t, "#") {
			n := 0
			for n < len(t) && t[n] == '#' {
				n += 1
			}
			if n <= 6 && (n == len(t) || t[n] == ' ' || t[n] == '\t') {
				line = fmt.tprintf("%s%s", strings.repeat("#", max(4 - n, 0) + n, context.temp_allocator), t[n:])
			}
		}
		if len(fence) == 0 {
			opened := strings.last_index(line, "<!--")
			closed := strings.last_index(line, "-->")
			if opened >= 0 && opened > closed - 2 {
				comment = true
			} else if closed >= 0 {
				comment = false
			}
		}
		strings.write_string(b, line)
		strings.write_byte(b, '\n')
	}
	if comment {
		strings.write_string(b, "-->\n")
	}
	if len(fence) > 0 {
		fmt.sbprintf(b, "%s\n", fence)
	}
	strings.write_byte(b, '\n')
}

// ---------------------------------------------------------------- reviews

// w, or the palette: review PR `number` (0: the shown overview's, else the selected
// one) in its review worktree. Reads where it would be first; nothing is written here.
prs_review_request :: proc(app: ^App, number: int) {
	p := &app.prs
	n := number
	if n == 0 {
		n = prs_doc_number(app, app.doc)
	}
	if n == 0 && app.changes.tab == .PRs {
		n = prs_sel_number(app)
	}
	if p.review.on && (n == 0 || n == p.review.number) {
		set_message(app, "this is the review of PR #%d", p.review.number)
		return
	}
	it, ok := prs_find(app, n)
	if !ok {
		set_message(app, "review: select a pull request in the PRs tab (Cmd-8) first")
		return
	}
	if len(p.busy) > 0 {
		set_message(app, "review: %s; wait for it", p.busy)
		return
	}
	if !review_oid_ok(it.head_oid) {
		set_message(app, "PR #%d: GitHub gave no head commit; read the PRs again (r)", n)
		return
	}
	j := prs_job(app, .Plan)
	if j == nil {
		return
	}
	a := virtual.arena_allocator(&j.arena)
	j.number = n
	j.repo = gh_repo_clone(prs_list_repo(app), a)
	j.oid = strings.clone(it.head_oid, a)
	p.busy = "reading the review worktree"
	prs_job_start(app, j)
}

@(private)
prs_take_plan :: proc(app: ^App, j: ^Prs_Job) {
	p := &app.prs
	p.busy = ""
	it, ok := prs_find(app, j.number)
	if !ok {
		return // the list was read again without it
	}
	pl := j.plan
	r := Prs_Request {
		number = j.number,
		title  = prs_clean_line(it.title),
		url    = strings.clone(it.url),
		main   = strings.clone(pl.main),
		path   = strings.clone(pl.path),
		remote = strings.clone(pl.remote),
		repo   = gh_repo_clone(j.repo),
	}
	switch pl.at {
	case .Absent:
		if len(pl.remote) == 0 {
			set_message(app, "PR #%d: %s", j.number, pl.why)
			prs_request_free(&r)
			return
		}
		r.kind = .Create
		r.head = strings.clone(it.head_oid)
		r.base = strings.clone(it.base_oid if review_oid_ok(it.base_oid) else "")
	case .Ours:
		// Made before: opened as it is, at its own head; a newer head is offered there.
		r.kind = .Open
		r.head = strings.clone(pl.pinned)
		r.base = strings.clone(pl.base)
	case .Foreign, .Stale:
		set_message(app, "PR #%d: %s", j.number, pl.why)
		prs_request_free(&r)
		return
	}
	prs_ask(app, r)
}

// After the user's yes: fetches the PR and makes its review worktree (r: the Create
// request the app took).
prs_review_create :: proc(app: ^App, r: Prs_Request) {
	j := prs_job(app, .Create)
	if j == nil {
		return
	}
	a := virtual.arena_allocator(&j.arena)
	j.number = r.number
	j.oid = strings.clone(r.head, a)
	j.base = strings.clone(r.base, a)
	j.repo = gh_repo_clone(r.repo, a)
	repo_id := ""
	if len(r.repo.owner) > 0 && len(r.repo.name) > 0 {
		repo_id = strings.to_lower(fmt.tprintf("%s/%s/%s", r.repo.host if len(r.repo.host) > 0 else "github.com", r.repo.owner, r.repo.name), context.temp_allocator)
	}
	j.plan = plan_clone({number = r.number, main = r.main, path = r.path, remote = r.remote, at = .Absent, repo_id = repo_id}, a)
	j.title = strings.clone(r.title, a)
	j.url = strings.clone(r.url, a)
	app.prs.busy = "fetching the PR and making its worktree"
	set_message(app, "PR #%d: fetching %s from %s and making %s…", r.number, prs_short(r.head), r.remote, r.path)
	prs_job_start(app, j)
}

@(private)
prs_take_create :: proc(app: ^App, j: ^Prs_Job) {
	app.prs.busy = ""
	if len(j.why) > 0 {
		set_message(app, "PR #%d: no review worktree: %s", j.number, prs_clean_line(j.why, context.temp_allocator))
		return
	}
	prs_ask(app, {kind = .Open, number = j.number, title = strings.clone(j.title), url = strings.clone(j.url), main = strings.clone(j.plan.main), path = strings.clone(j.plan.path), remote = strings.clone(j.plan.remote), head = strings.clone(j.oid), base = strings.clone(j.base), repo = gh_repo_clone(j.repo)})
}

// Called by the app on the review session's App when it opens it.
prs_review_begin :: proc(app: ^App, r: Prs_Request, origin: string) {
	rv := &app.prs.review
	prs_review_clear(rv)
	rv^ = {
		on     = true,
		number = r.number,
		title  = strings.clone(r.title),
		url    = strings.clone(r.url),
		origin = strings.clone(origin),
		main   = strings.clone(r.main),
		path   = strings.clone(r.path),
		remote = strings.clone(r.remote),
		pinned = strings.clone(r.head),
		base   = strings.clone(r.base),
		repo   = gh_repo_clone(r.repo),
	}
	prs_review_check(app, false)
	prr_load(app)
}

// The name of this session for the title bar: "PR #12 review" for a review, else the
// folder's name.
prs_session_title :: proc(app: ^App) -> string {
	if app.prs.review.on {
		return fmt.tprintf("PR #%d review", app.prs.review.number)
	}
	return project_name(app.root)
}

// A review session starts on the PR's overview (`text`, from the project it was opened
// from; "" when it was not read there), as its own read-only document.
prs_review_show_overview :: proc(app: ^App, number: int, text: string) {
	if len(text) == 0 {
		return
	}
	old, has := app.prs.docs[number]
	if has && string(old.text) == text {
		if old != app.doc {
			push_jump(app)
			switch_doc(app, old, old.last if old.has_last else View_State{})
		}
		app.mode = .Normal
		return
	}
	d := doc_from_bytes(fmt.aprintf("PR #%d.md", number), transmute([]u8)strings.clone(text))
	d.git_view = true
	d.view_note = "a PR overview is read-only"
	d.binary = false
	highlight_request(&app.hl, d)
	if has {
		append(&app.prs.old_docs, old)
		tab_remap(app, old, d) // the overview's tab shows the new read
	}
	app.prs.docs[number] = d
	if app.doc != nil && app.doc != old {
		push_jump(app)
	}
	switch_doc(app, d, {})
	app.mode = .Normal
}

// Reads the PR head on the remote (git ls-remote; nothing is written). `asked`: the
// user asked, so a newer head is offered (a question) and the result said.
prs_review_check :: proc(app: ^App, asked: bool) {
	rv := &app.prs.review
	if !rv.on {
		set_message(app, "not a PR review: open one from the PRs tab (Cmd-8, w)")
		return
	}
	if len(app.prs.busy) > 0 {
		if asked {
			set_message(app, "review: %s; wait for it", app.prs.busy)
		}
		return
	}
	j := prs_job(app, .Head)
	if j == nil {
		return
	}
	a := virtual.arena_allocator(&j.arena)
	j.number = rv.number
	j.asked = asked
	j.plan = plan_clone({number = rv.number, main = rv.main, path = rv.path, remote = rv.remote}, a)
	if asked {
		app.prs.busy = "reading the PR head"
		set_message(app, "PR #%d: reading its head on %s…", rv.number, rv.remote)
	}
	prs_job_start(app, j)
}

@(private)
prs_take_head :: proc(app: ^App, j: ^Prs_Job) {
	rv := &app.prs.review
	if j.asked {
		app.prs.busy = ""
	}
	if !rv.on || rv.number != j.number {
		return
	}
	if len(j.why) > 0 {
		if j.asked {
			set_message(app, "PR #%d: %s", j.number, prs_clean_line(j.why, context.temp_allocator))
		}
		return
	}
	delete(rv.remote_head)
	rv.remote_head = strings.clone(j.oid)
	switch {
	case j.oid == rv.pinned:
		if j.asked {
			set_message(app, "PR #%d: up to date at %s", j.number, prs_short(j.oid))
		}
	case j.asked:
		prs_ask(app, {kind = .Move, number = rv.number, title = strings.clone(rv.title), main = strings.clone(rv.main), path = strings.clone(rv.path), remote = strings.clone(rv.remote), head = strings.clone(j.oid), old = strings.clone(rv.pinned), base = strings.clone(prr_base_github(app))})
	case:
		set_message(app, "PR #%d has a newer head %s on GitHub (this review: %s). Cmd-P \"newer head\" moves to it", j.number, prs_short(j.oid), prs_short(rv.pinned))
	}
}

// After the user's yes: moves this review's worktree to the new head.
prs_review_move :: proc(app: ^App, r: Prs_Request) {
	j := prs_job(app, .Move, r.path)
	if j == nil {
		return
	}
	j.number = r.number
	j.oid = strings.clone(r.head, virtual.arena_allocator(&j.arena))
	j.base = strings.clone(r.base, virtual.arena_allocator(&j.arena))
	app.prs.busy = "moving the review to the new head"
	set_message(app, "PR #%d: moving the review to %s…", r.number, prs_short(r.head))
	prs_job_start(app, j)
}

@(private)
prs_take_move :: proc(app: ^App, j: ^Prs_Job) {
	app.prs.busy = ""
	rv := &app.prs.review
	if len(j.why) > 0 {
		set_message(app, "PR #%d: the review stays at its head: %s", j.number, prs_clean_line(j.why, context.temp_allocator))
		return
	}
	if rv.on && rv.number == j.number {
		delete(rv.pinned)
		rv.pinned = strings.clone(j.oid)
		if review_oid_ok(j.base) {
			delete(rv.base)
			rv.base = strings.clone(j.base)
		}
		rs := &app.prs.rs
		delete(rs.base_ref)
		delete(rs.retarget)
		rs.base_ref, rs.retarget = "", ""
		prr_load(app) // the files and the drafts of the new head
	}
	set_message(app, "PR #%d: the review is at the new head %s", j.number, prs_short(j.oid))
}

// The palette's remove: whether PR `number`'s review worktree (0: this review's, else
// the selected PR's) can be removed; the app asks then.
prs_review_remove_check :: proc(app: ^App) {
	p := &app.prs
	n, root := p.review.number, p.review.main
	if !p.review.on {
		n, root = prs_sel_number(app) if app.changes.tab == .PRs else prs_doc_number(app, app.doc), app.root
	}
	if n == 0 {
		set_message(app, "remove: open the PR review, or select its PR in the PRs tab (Cmd-8)")
		return
	}
	if len(p.busy) > 0 {
		set_message(app, "review: %s; wait for it", p.busy)
		return
	}
	j := prs_job(app, .Check_Remove, root)
	if j == nil {
		return
	}
	j.number = n
	p.busy = "checking the review worktree"
	prs_job_start(app, j)
}

@(private)
prs_take_check_remove :: proc(app: ^App, j: ^Prs_Job) {
	app.prs.busy = ""
	pl := j.plan
	switch {
	case pl.at == .Absent:
		set_message(app, "PR #%d has no review worktree", j.number)
	case pl.at != .Ours:
		set_message(app, "PR #%d: %s", j.number, pl.why)
	case len(j.why) > 0:
		set_message(app, "PR #%d review worktree kept: it has files that removing would lose: %s", j.number, j.why)
	case:
		prs_ask(app, {kind = .Remove, number = j.number, main = strings.clone(pl.main), path = strings.clone(pl.path), head = strings.clone(pl.head)})
	}
}

// After the user's yes (and its session closed): removes the review worktree.
prs_review_remove :: proc(app: ^App, r: Prs_Request) {
	j := prs_job(app, .Remove, r.main)
	if j == nil {
		return
	}
	j.number = r.number
	app.prs.busy = "removing the review worktree"
	set_message(app, "PR #%d: removing %s…", r.number, r.path)
	prs_job_start(app, j)
}
