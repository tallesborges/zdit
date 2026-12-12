package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// The History tab of the Git sidebar (beside Changes): the commits reachable from HEAD,
// newest first, unpushed ones too, read with `git log` in pages of HISTORY_PAGE (a
// "Load more" row reads the next page). No branch graph. Each commit is two rows: its
// subject, then its short hash, age (dates.odin), and author. Opening a commit lists the files it
// changed with +added −removed lines (read when first opened); opening a file shows
// that commit's change of it in the diff view (diff_view.odin: Inline or Split, from Git
// objects, read-only), read when first opened. A commit is compared with its first
// parent (a merge too: the note row says so), a root commit with nothing.
//
// Each commit's size shows on its info row: how many files it changed and the lines
// added and removed, the same list its files come from when it is opened (first parent,
// this folder only). They are read in the background for the commits on screen only,
// once the list has not moved for HISTORY_STATS_SETTLE, at most HISTORY_STATS_JOBS git
// processes at a time, and kept by hash with the files, so opening the commit after
// that needs no git.
//
// "Only mine" (m) keeps the commits whose author email is the local user.email; with
// no user.email set it stays off and says so. HEAD, refs, and index changes read the
// list again (while the tab is shown, else when it is shown next); a commit's files and
// diffs never change, so they are kept. Read-only: git runs with --no-optional-locks
// and nothing here stages, checks out, or writes the index.

HISTORY_PAGE :: 200
HISTORY_STATS_SETTLE :: 150 * time.Millisecond
HISTORY_STATS_JOBS :: 2 // file lists read at a time for the sizes
MAX_HISTORY_OUT :: 16 * 1024 * 1024 // bytes of a log page or a file list

Sidebar_Tab :: enum u8 {
	Changes,
	History,
	PRs, // prs.odin
	Branches, // branches.odin
}

History_Commit :: struct {
	hash, short: string,
	parent:      string, // the first parent; "" for a root commit
	parents:     int,
	author:      string,
	email:       string,
	date:        string, // author date, RFC 3339 in the author's zone (git %aI)
	day:         Day, // its local calendar day, for the list
	subject:     string,
}

Commit_File :: struct {
	status:   u8, // 'A', 'M', 'D', 'R', 'C', 'T' (type), 'U'
	path:     string, // relative to the opened folder; the new path of a rename
	old_path: string, // rename or copy source, else ""
	added:    int,
	removed:  int,
	binary:   bool,
}

Commit_Files :: struct {
	arena: virtual.Arena, // owns files and their paths
	files: []Commit_File,
	error: string, // static text
	stats: Commit_Stats, // summed when read
}

// A commit's size: its files (binary ones too) and the lines of its text files.
Commit_Stats :: struct {
	files:    int,
	added:    int,
	removed:  int,
	binaries: int,
	cut:      bool, // the list was cut: more files than counted
}

History_Row_Kind :: enum u8 {
	Commit,
	Info, // the commit's hash, age, and author (not selectable)
	Note, // a line about the opened commit (not selectable)
	File,
	More, // load the next page
	Branch, // first row while a branch is shown: which one; Enter goes back to Branches
}

History_Note :: enum u8 {
	Reading,
	Merge, // compared with the first parent
	Root,
	Empty,
	Error,
}

History_Row :: struct {
	kind:   History_Row_Kind,
	note:   History_Note,
	commit: int, // index into History.commits (More: -1)
	file:   int, // File: index into its Commit_Files.files
}

@(private)
History_Job_Kind :: enum u8 {
	Log,
	Files,
	Filter, // a filter's search (sidebar_query.odin)
}

@(private)
History_Job :: struct {
	kind:     History_Job_Kind,
	root:     string,
	gen:      int, // Log: History.gen when it started
	skip:     int, // Log: commits before this page
	limit:    int, // Log: commits asked for (one more than shown, to know if more follow)
	key:      string, // Files: the hash
	args:     [dynamic]string, // the main git command, without the "git ..." start
	mine:     string, // Log: the email the list is limited to, or ""
	// Results (heap allocator).
	out:      []u8,
	cut:      bool,
	ok:       bool,
	email:    string, // Log: user.email
	prefix:   string, // Log: the opened folder in the repository ("sub/"), or ""
	no_head:  bool, // Log: a Git work tree without commits
	ref:      string, // Log: the branch read (owned), or "" for HEAD
	ref_gone: bool, // Log: the read failed and the branch is not there
	done:     bool, // atomic
	quit:     bool, // atomic
	mutex:    sync.Mutex,
	process:  os.Process, // guarded by mutex while running
	running:  bool,
	worker:   ^thread.Thread,
	notify:   proc(),
	// Filter (sidebar_query.odin): gen is History.fgen, key the lowercase text, limit
	// the matches wanted. The worker owns pending and scanned; found, nfound, and full
	// are guarded by mutex (the main thread takes found as it grows).
	pending:  [dynamic]u8,
	scanned:  int,
	found:    [dynamic]u8,
	nfound:   int,
	full:     bool,
}

History :: struct {
	arena:       virtual.Arena, // the commits' strings
	arena_ok:    bool,
	commits:     [dynamic]History_Commit,
	loaded:      bool, // a list was read
	more:        bool, // the last page was full: Load more
	error:       string, // static text: why there is no list
	no_commits:  bool,
	email:       string, // owned: user.email, "" when not set
	prefix:      string, // owned: the opened folder in the repository
	only_mine:   bool,
	mine:        string, // owned: the email the shown list is limited to ("" = all authors)
	files:       map[string]^Commit_Files, // by hash (owned keys)
	open:        map[string]bool, // opened commits by hash (owned keys)
	rows:        [dynamic]History_Row,
	sel:         int,
	scroll:      int,
	view_rows:   int,
	rows_rev:    int,
	jobs:        [dynamic]^History_Job,
	gen:         int, // bumped by each full read: older list reads are dropped
	dirty:       bool, // HEAD, refs, or the index changed since the last read
	refreshes:   int, // full reads started (tests and diagnostics)
	q:           Side_Query, // f and / (sidebar_query.odin)
	saved:       History_Saved, // the full list while a filter shows its matches
	fgen:        int, // bumped by each filter search: older ones are dropped
	fscanned:    int, // commits a filter's searches went through (the next page skips them)
	// The sizes (history_stats_tick): which commits were on screen, since when, and
	// whether some of them still need their files read.
	stats_sig:   u64,
	stats_since: time.Tick,
	stats_due:   bool,
	stats_reads: int, // file lists started for the sizes (tests and diagnostics)
	// A local branch shown instead of HEAD (Branches tab, Enter): its full ref and short
	// name, and the worktree that has it checked out ("" none). All owned; "" for HEAD.
	ref:         string,
	ref_name:    string,
	ref_where:   string,
}

// Why a branch's list is empty: its ref is gone (deleted or renamed since).
HISTORY_REF_GONE :: "the branch is not here now (deleted or renamed)"
HISTORY_REF_FAILED :: "git log failed for this branch (a missing object is not fetched); r reads again"

// ---------------------------------------------------------------- the tab

// Cmd-9: shows the History tab and gives it the keyboard; from it, hides the sidebar.
open_history :: proc(app: ^App) {
	if !project_activate(app) {
		set_message(app, "open a folder to see its Git history")
		return
	}
	if app.mode == .Changes && app.changes.tab == .History {
		hide_changes(app)
		return
	}
	app.changes.tab = .History
	focus_changes(app)
}

// Tab in the sidebar, or a click on a tab: shows that tab; the sidebar keeps the
// keyboard.
sidebar_show_tab :: proc(app: ^App, tab: Sidebar_Tab) {
	app.changes.tab = tab
	switch tab {
	case .History:
		history_wanted(app)
	case .PRs:
		prs_wanted(app)
	case .Branches:
		branches_wanted(app)
	case .Changes:
		if app.changes.dirty {
			changes_refresh(app)
		}
	}
}

// The History tab is shown: reads the list when it was never read or is old.
@(private)
history_wanted :: proc(app: ^App) {
	h := &app.history
	if !h.loaded && !history_reading(app) || h.dirty {
		history_refresh(app)
	}
}

history_shown :: proc(app: ^App) -> bool {
	return app.changes.shown && app.changes.tab == .History
}

// Whether the list is being read.
history_reading :: proc(app: ^App) -> bool {
	for j in app.history.jobs {
		if j.kind == .Log && j.gen == app.history.gen {
			return true
		}
	}
	return false
}

// Whether the next page is being read.
history_reading_more :: proc(app: ^App) -> bool {
	if app.history.saved.on {
		for j in app.history.jobs {
			if j.kind == .Filter && j.gen == app.history.fgen && j.skip > 0 {
				return true
			}
		}
		return false
	}
	for j in app.history.jobs {
		if j.kind == .Log && j.gen == app.history.gen && j.skip > 0 {
			return true
		}
	}
	return false
}

// Reads the list again from the top: as many commits as are shown (at least a page).
history_refresh :: proc(app: ^App) {
	h := &app.history
	if h.saved.on {
		// A filter: its search starts again; the full list is read when it comes back.
		h.dirty = false
		h.refreshes += 1
		h.saved.dirty = true
		history_filter_stop(app)
		history_clear_list(h)
		history_start_filter(app, 0)
		history_rebuild(app)
		return
	}
	h.dirty = false
	h.gen += 1
	h.refreshes += 1
	n := max(HISTORY_PAGE, len(h.commits))
	history_start_log(app, 0, n)
}

@(private)
history_start_log :: proc(app: ^App, skip, n: int) {
	h := &app.history
	job := history_job(app, .Log)
	job.gen = h.gen
	job.skip = skip
	job.limit = n + 1
	// Only mine needs the email first; a list read with "Only mine" uses the email
	// known now (the job reads it again for next time).
	if h.only_mine && len(h.email) > 0 {
		job.mine = strings.clone(h.email)
	}
	job_args(job, "log", "--no-color", "-z", "--format=%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%aI%x1f%s", fmt.tprintf("-n%d", job.limit), fmt.tprintf("--skip=%d", skip))
	if len(job.mine) > 0 {
		job_args(job, "-i", "-F", fmt.tprintf("--author=<%s>", job.mine))
	}
	job.ref = strings.clone(h.ref)
	job_args(job, history_rev(h), "--")
	history_job_start(app, job)
}

// The commit the list starts from: HEAD, or the branch shown.
@(private)
history_rev :: proc(h: ^History) -> string {
	return h.ref if len(h.ref) > 0 else "HEAD"
}

// Enter on a branch in the Branches tab: History shows the commits of local branch
// `name` (refs/heads/<name>) instead of HEAD's, read from Git objects; nothing is checked
// out, and HEAD, the index, and the files stay. `where_`: the worktree that has it
// checked out, or "". A filter of the other list ends. b, or Enter on the first row,
// goes back to Branches and HEAD's history.
history_show_branch :: proc(app: ^App, name, where_: string) {
	h := &app.history
	full := fmt.tprintf("refs/heads/%s", name)
	side_query_cancel(app, .History, false)
	if h.ref != full {
		delete(h.ref)
		delete(h.ref_name)
		h.ref = strings.clone(full)
		h.ref_name = strings.clone(name)
		history_reset_list(app)
	}
	delete(h.ref_where)
	h.ref_where = strings.clone(where_)
	app.changes.tab = .History
	focus_changes(app)
	h.sel = 0
	history_move(app, 0)
	set_message(app, "branch %s: its commits, read-only (Enter: a commit's files; b: back to Branches)", name)
}

// b in History, or Enter on its first row: back to the Branches tab. A branch shown
// goes (History reads HEAD's commits again when shown) and stays selected there.
history_back_to_branches :: proc(app: ^App) {
	h := &app.history
	name := strings.clone(h.ref_name, context.temp_allocator)
	if len(h.ref) > 0 {
		delete(h.ref)
		delete(h.ref_name)
		delete(h.ref_where)
		h.ref, h.ref_name, h.ref_where = "", "", ""
		side_query_cancel(app, .History, false)
		history_reset_list(app)
	}
	sidebar_show_tab(app, .Branches)
	focus_changes(app)
	if len(name) > 0 {
		branches_select_branch(app, name)
		set_message(app, "History shows HEAD's commits again")
	}
}

// The list goes: a read that runs is dropped, and the next one starts from the top.
@(private)
history_reset_list :: proc(app: ^App) {
	h := &app.history
	h.gen += 1
	history_clear_list(h)
	h.loaded = false
	h.error = ""
	h.no_commits = false
	h.sel, h.scroll = 0, 0
	history_build_rows(app, {})
}

// m: only the commits of user.email, or again all of them.
history_toggle_mine :: proc(app: ^App) {
	h := &app.history
	if !h.loaded {
		set_message(app, "only mine: reading the history…")
		return
	}
	if !h.only_mine && len(h.email) == 0 {
		set_message(app, "only mine: no user.email in the Git config (git config user.email you@example.com)")
		return
	}
	h.only_mine = !h.only_mine
	history_refresh(app)
	if h.only_mine {
		set_message(app, "history: only commits by %s", h.email)
	} else {
		set_message(app, "history: all authors")
	}
}

// ---------------------------------------------------------------- jobs

@(private)
history_job :: proc(app: ^App, kind: History_Job_Kind) -> ^History_Job {
	job := new(History_Job)
	job.kind = kind
	job.root = strings.clone(app.root)
	job.notify = app.hl.notify
	return job
}

@(private)
history_job_start :: proc(app: ^App, job: ^History_Job) {
	job.worker = thread.create_and_start_with_poly_data(job, history_worker)
	if job.worker == nil {
		job.ok = false
		sync.atomic_store(&job.done, true)
	}
	append(&app.history.jobs, job)
}

@(private)
history_job_free :: proc(job: ^History_Job) {
	if job.worker != nil {
		thread.join(job.worker)
		thread.destroy(job.worker)
	}
	for a in job.args {
		delete(a)
	}
	delete(job.args)
	delete(job.out, runtime.heap_allocator())
	delete(job.email, runtime.heap_allocator())
	delete(job.prefix, runtime.heap_allocator())
	delete(job.mine)
	delete(job.ref)
	delete(job.key)
	delete(job.root)
	delete(job.pending)
	delete(job.found)
	free(job)
}

@(private)
history_worker :: proc(job: ^History_Job) {
	context.allocator = runtime.heap_allocator()
	defer {
		sync.atomic_store(&job.done, true)
		if job.notify != nil {
			job.notify()
		}
	}
	defer free_all(context.temp_allocator)
	if job.kind == .Filter {
		history_filter_scan(job)
		return
	}
	job.out, job.cut, job.ok = history_git(job, job.args[:], MAX_HISTORY_OUT)
	if job.kind != .Log {
		return
	}
	if email, _, ok := history_git(job, {"config", "--get", "user.email"}, 4096); ok {
		job.email = strings.clone(strings.trim_space(string(email)))
		delete(email)
	}
	if prefix, _, ok := history_git(job, {"rev-parse", "--show-prefix"}, 4096); ok {
		job.prefix = strings.clone(strings.trim_right(string(prefix), "\n"))
		delete(prefix)
		// In a work tree, a failed log is a branch without commits.
		job.no_head = !job.ok
	}
	if !job.ok && len(job.ref) > 0 {
		// Gone only when Git can list the refs and this one is not among them.
		if refs, _, listed := history_git(job, {"for-each-ref", "--format=%(refname)", job.ref}, 1024 * 1024); listed {
			job.ref_gone = true
			for line in strings.split_lines(string(refs), context.temp_allocator) {
				if line == job.ref {
					job.ref_gone = false
				}
			}
			delete(refs)
		}
	}
}

// Runs git with `args` in job.root; stdout (heap allocator), at most `limit` bytes:
// cut is true when it was longer. Stderr is discarded. Stops early when the job quits.
@(private)
history_git :: proc(job: ^History_Job, args: []string, limit: int) -> (out: []u8, cut: bool, ok: bool) {
	Sink :: struct {
		buf:   [dynamic]u8,
		limit: int,
		cut:   bool,
	}
	sink := Sink{buf = make([dynamic]u8, 0, 64 * 1024), limit = limit}
	stopped: bool
	stopped, ok = history_git_stream(job, args, &sink, proc(data: rawptr, chunk: []u8) -> bool {
		s := (^Sink)(data)
		if len(s.buf) + len(chunk) > s.limit {
			append(&s.buf, ..chunk[:s.limit - len(s.buf)])
			s.cut = true
			return true
		}
		append(&s.buf, ..chunk)
		return false
	})
	if !ok {
		delete(sink.buf)
		return nil, false, false
	}
	_ = stopped
	return sink.buf[:], sink.cut, true
}

// Runs git with `args` in job.root and hands stdout to `sink` chunk by chunk; when the
// sink returns true, git is stopped (stopped: true; not a failure). Stderr is
// discarded. Stops early when the job quits.
@(private)
history_git_stream :: proc(job: ^History_Job, args: []string, data: rawptr, sink: proc(data: rawptr, chunk: []u8) -> bool) -> (stopped: bool, ok: bool) {
	if sync.atomic_load(&job.quit) {
		return false, false
	}
	cmd := make([dynamic]string, 0, len(args) + 8)
	defer delete(cmd)
	// Read-only also in a partial clone: a missing object fails the read instead of
	// being fetched (as pr_diff.odin reads).
	append(&cmd, "git", "--no-optional-locks", "--literal-pathspecs", "-c", "protocol.allow=never", "-c", "core.quotepath=off", "-c", "diff.autoRefreshIndex=false", "-c", "log.showSignature=false")
	append(&cmd, ..args)
	env, _ := os.environ(context.temp_allocator)
	envs := make([dynamic]string, 0, len(env) + 2, context.temp_allocator)
	append(&envs, ..env)
	append(&envs, "GIT_NO_LAZY_FETCH=1", "GIT_TERMINAL_PROMPT=0")
	rd, wr, perr := os.pipe()
	if perr != nil {
		return false, false
	}
	defer os.close(rd)
	process, serr := process_start({working_dir = job.root, command = cmd[:], env = envs[:], stdout = wr})
	os.close(wr)
	if serr != nil {
		return false, false
	}
	sync.mutex_lock(&job.mutex)
	job.process, job.running = process, true
	if sync.atomic_load(&job.quit) {
		_ = os.process_kill(process) // history_stop ran before the process was published
	}
	sync.mutex_unlock(&job.mutex)
	chunk: [64 * 1024]u8
	for {
		n, rerr := os.read(rd, chunk[:])
		if n > 0 && sink(data, chunk[:n]) {
			stopped = true
			break
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	sync.mutex_lock(&job.mutex)
	job.running = false
	if stopped {
		_ = os.process_kill(process)
	}
	sync.mutex_unlock(&job.mutex)
	state, werr := os.process_wait(process)
	if werr != nil || (!stopped && (!state.exited || state.exit_code != 0)) {
		return false, false
	}
	return stopped, !sync.atomic_load(&job.quit)
}

history_stop :: proc(h: ^History) {
	for job in h.jobs {
		sync.atomic_store(&job.quit, true)
		sync.mutex_lock(&job.mutex)
		if job.running {
			_ = os.process_kill(job.process)
		}
		sync.mutex_unlock(&job.mutex)
	}
	for job in h.jobs {
		history_job_free(job)
	}
	delete(h.jobs)
	if h.arena_ok {
		virtual.arena_destroy(&h.arena)
	}
	delete(h.commits)
	if h.saved.on {
		if h.saved.arena_ok {
			virtual.arena_destroy(&h.saved.arena)
		}
		delete(h.saved.commits)
	}
	side_query_destroy(&h.q)
	for k, f in h.files {
		delete(k)
		virtual.arena_destroy(&f.arena)
		free(f)
	}
	delete(h.files)
	for k in h.open {
		delete(k)
	}
	delete(h.open)
	delete(h.rows)
	delete(h.email)
	delete(h.prefix)
	delete(h.mine)
	delete(h.ref)
	delete(h.ref_name)
	delete(h.ref_where)
	h^ = {}
}

// Takes finished reads; starts a read when the list is old and the tab is shown.
// Returns true when the screen may change.
@(private)
history_poll :: proc(app: ^App) -> bool {
	h := &app.history
	changed := false
	for i := 0; i < len(h.jobs); {
		job := h.jobs[i]
		if !sync.atomic_load(&job.done) {
			if job.kind == .Filter && history_take_found(app, job) {
				history_rebuild(app) // matches as they come
				changed = true
			}
			i += 1
			continue
		}
		ordered_remove(&h.jobs, i)
		thread.join(job.worker)
		thread.destroy(job.worker)
		job.worker = nil
		switch job.kind {
		case .Log:
			history_take_log(app, job)
		case .Files:
			history_take_files(app, job)
		case .Filter:
			history_take_found(app, job)
			if job.gen == h.fgen && h.saved.on {
				h.more = job.full
				h.fscanned = job.skip + job.scanned
				if !job.ok {
					set_message(app, "filter: git log failed")
				}
				history_rebuild(app)
			}
		}
		history_job_free(job)
		changed = true
	}
	if h.dirty && history_shown(app) && !history_reading(app) {
		history_refresh(app)
	}
	history_stats_tick(app)
	return changed
}

@(private)
history_take_log :: proc(app: ^App, job: ^History_Job) {
	h := &app.history
	if job.gen != h.gen || h.saved.on {
		return // an older read: a newer one runs (or a filter shows its matches)
	}
	delete(h.email)
	h.email = strings.clone(job.email)
	delete(h.prefix)
	h.prefix = strings.clone(job.prefix)
	if job.skip == 0 {
		key := history_sel_key(app)
		defer delete(key.hash)
		defer delete(key.path)
		first := !h.loaded
		if h.arena_ok {
			virtual.arena_destroy(&h.arena)
		}
		h.arena = {}
		h.arena_ok = virtual.arena_init_growing(&h.arena) == nil
		clear(&h.commits)
		h.loaded = true
		h.more = false
		h.error = ""
		h.no_commits = false
		delete(h.mine)
		h.mine = strings.clone(job.mine)
		switch {
		case !job.ok && job.ref_gone:
			h.error = HISTORY_REF_GONE
		case !job.ok && len(h.ref) > 0:
			h.error = HISTORY_REF_FAILED
		case !job.ok && job.no_head:
			h.no_commits = true
		case !job.ok:
			h.error = CHANGES_NOT_GIT
		case h.only_mine && len(job.mine) == 0:
			h.only_mine = false // user.email went away
		}
		if job.ok && h.arena_ok {
			history_parse_log(h, string(job.out), job.limit)
		}
		history_build_rows(app, key)
		if first && len(h.ref) > 0 && len(h.rows) > 1 {
			h.sel = 1 // a branch shown: its newest commit
			history_move(app, 0)
		}
		return
	}
	if job.ok && h.arena_ok {
		history_parse_log(h, string(job.out), job.limit)
	} else {
		h.more = false
		set_message(app, "history: git log failed")
	}
	history_rebuild(app)
}

// Appends the commits of a `git log -z` page; more is true when it had `limit` of them
// (one more than kept).
@(private)
history_parse_log :: proc(h: ^History, out: string, limit: int) {
	if h.commits.allocator.procedure == nil {
		h.commits = make([dynamic]History_Commit) // not in the arena: it is replaced on refresh
	}
	context.allocator = virtual.arena_allocator(&h.arena)
	rest := out
	n := 0
	h.more = false
	for len(rest) > 0 {
		rec: string
		if i := strings.index_byte(rest, 0); i >= 0 {
			rec, rest = rest[:i], rest[i + 1:]
		} else {
			rec, rest = rest, ""
		}
		rec = strings.trim_left(rec, "\n")
		if len(rec) == 0 {
			continue
		}
		n += 1
		if n >= limit {
			h.more = true
			break
		}
		f := strings.split_n(rec, "\x1f", 7, context.temp_allocator)
		if len(f) < 7 {
			continue
		}
		parents := strings.fields(f[2], context.temp_allocator)
		c := History_Commit {
			hash    = strings.clone(f[0]),
			short   = strings.clone(f[1]),
			parents = len(parents),
			author  = strings.clone(f[3]),
			email   = strings.clone(f[4]),
			date    = strings.clone(f[5]),
			day     = date_day(f[5]),
			subject = strings.clone(f[6]),
		}
		if len(parents) > 0 {
			c.parent = strings.clone(parents[0])
		}
		append(&h.commits, c)
	}
}

// Next page: the Load more row.
@(private)
history_load_more :: proc(app: ^App) {
	h := &app.history
	if h.saved.on {
		history_filter_more(app)
		return
	}
	if !h.more || history_reading_more(app) {
		return
	}
	history_start_log(app, len(h.commits), HISTORY_PAGE)
	h.rows_rev += 1 // the row's text changes
	set_message(app, "history: reading %d more commits…", HISTORY_PAGE)
}

// ---------------------------------------------------------------- a commit's files

@(private)
history_files_wanted :: proc(app: ^App, c: History_Commit) {
	h := &app.history
	if c.hash in h.files {
		return
	}
	for j in h.jobs {
		if j.kind == .Files && j.key == c.hash {
			return
		}
	}
	job := history_job(app, .Files)
	job.key = strings.clone(c.hash)
	job_args(job, "diff-tree", "-r", "-M", "--relative", "--no-commit-id", "--raw", "--numstat", "-z")
	if len(c.parent) > 0 {
		job_args(job, c.parent, c.hash)
	} else {
		job_args(job, "--root", c.hash)
	}
	history_job_start(app, job)
}

// ---------------------------------------------------------------- sizes

// The size of commit `i` of the list, when its files were read; ok is false before that
// and when git failed.
history_commit_stats :: proc(app: ^App, i: int) -> (s: Commit_Stats, ok: bool) {
	h := &app.history
	if i < 0 || i >= len(h.commits) {
		return
	}
	cf, has := h.files[h.commits[i].hash]
	if !has || (len(cf.error) > 0 && !cf.stats.cut) {
		return
	}
	return cf.stats, true
}

// The commits on screen: their rows from the scroll position on (temp allocator).
@(private)
history_visible_commits :: proc(app: ^App) -> []int {
	h := &app.history
	out := make([dynamic]int, context.temp_allocator)
	end := min(h.scroll + max(h.view_rows, 1), len(h.rows))
	for i in h.scroll ..< end {
		row := h.rows[i]
		if (row.kind == .Commit || row.kind == .Info) && (len(out) == 0 || out[len(out) - 1] != row.commit) {
			append(&out, row.commit)
		}
	}
	return out[:]
}

@(private)
history_files_jobs :: proc(h: ^History) -> int {
	n := 0
	for j in h.jobs {
		n += 1 if j.kind == .Files else 0
	}
	return n
}

// Called by history_poll: when the commits on screen have not changed for
// HISTORY_STATS_SETTLE, reads the files of those that have none yet, newest first, at
// most HISTORY_STATS_JOBS at a time (a finished read wakes the poll for the next).
@(private)
history_stats_tick :: proc(app: ^App) {
	h := &app.history
	if !history_shown(app) || !h.loaded {
		return
	}
	visible := history_visible_commits(app)
	sig: u64 = 14695981039346656037
	for i in visible {
		for b in transmute([]u8)h.commits[i].hash {
			sig = (sig ~ u64(b)) * 1099511628211
		}
	}
	if sig != h.stats_sig {
		h.stats_sig = sig
		h.stats_since = time.tick_now()
		h.stats_due = len(visible) > 0
		return
	}
	if !h.stats_due || time.tick_since(h.stats_since) < HISTORY_STATS_SETTLE {
		return
	}
	running := history_files_jobs(h)
	outer: for i in visible {
		c := h.commits[i]
		if c.hash in h.files {
			continue
		}
		for j in h.jobs {
			if j.kind == .Files && j.key == c.hash {
				continue outer
			}
		}
		if running >= HISTORY_STATS_JOBS {
			return // still due: the next finished read starts more
		}
		history_files_wanted(app, c)
		h.stats_reads += 1
		running += 1
	}
	h.stats_due = false
}

// How long the event loop may sleep before the sizes of the commits on screen are due;
// ok is false when nothing waits for time (a running read wakes the loop itself).
history_stats_wait :: proc(app: ^App) -> (wait: time.Duration, ok: bool) {
	h := &app.history
	if !h.stats_due || !history_shown(app) {
		return 0, false
	}
	left := HISTORY_STATS_SETTLE - time.tick_since(h.stats_since)
	if left <= 0 {
		return 0, false
	}
	return left, true
}

// Appends owned copies of `args` to the job's git command.
@(private)
job_args :: proc(job: ^History_Job, args: ..string) {
	for a in args {
		append(&job.args, strings.clone(a))
	}
}

@(private)
history_take_files :: proc(app: ^App, job: ^History_Job) {
	h := &app.history
	if job.key in h.files {
		return
	}
	cf := new(Commit_Files)
	// Small blocks: most lists are short, and one is kept per commit seen.
	if virtual.arena_init_growing(&cf.arena, 16 * 1024) != nil {
		free(cf)
		return
	}
	switch {
	case !job.ok:
		cf.error = "git diff-tree failed"
	case:
		cf.files = parse_commit_files(&cf.arena, string(job.out))
		if job.cut {
			cf.error = "too many files: the list is cut"
		}
		cf.stats.cut = job.cut
		cf.stats.files = len(cf.files)
		for f in cf.files {
			if f.binary {
				cf.stats.binaries += 1
			}
			cf.stats.added += f.added
			cf.stats.removed += f.removed
		}
	}
	h.files[strings.clone(job.key)] = cf
	// A list scrolled away from the selection (the wheel) keeps its place: a size read
	// for the commits on screen must not move it.
	scroll := h.scroll
	shown := h.sel >= h.scroll && h.sel < h.scroll + max(h.view_rows, 1)
	history_rebuild(app)
	if !shown {
		h.scroll = clamp(scroll, 0, max(len(h.rows) - max(h.view_rows, 1), 0))
	}
}

// Parses `git diff-tree -z --raw --numstat`: the raw entries (status and paths), then
// the numstat entries in the same order (counts; "-" for binary files).
parse_commit_files :: proc(arena: ^virtual.Arena, out: string) -> []Commit_File {
	context.allocator = virtual.arena_allocator(arena)
	files := make([dynamic]Commit_File)
	toks := strings.split(out, "\x00", context.temp_allocator)
	i := 0
	for i < len(toks) && strings.has_prefix(toks[i], ":") {
		meta := toks[i]
		sp := strings.last_index_byte(meta, ' ')
		status := meta[sp + 1] if sp >= 0 && sp + 1 < len(meta) else 'M'
		f := Commit_File{status = status}
		if (status == 'R' || status == 'C') && i + 2 < len(toks) {
			f.old_path = strings.clone(toks[i + 1])
			f.path = strings.clone(toks[i + 2])
			i += 3
		} else if i + 1 < len(toks) {
			f.path = strings.clone(toks[i + 1])
			i += 2
		} else {
			break
		}
		append(&files, f)
	}
	for k := 0; k < len(files) && i < len(toks); k += 1 {
		t := toks[i]
		parts := strings.split_n(t, "\t", 3, context.temp_allocator)
		if len(parts) < 3 {
			break
		}
		f := &files[k]
		if parts[0] == "-" {
			f.binary = true
		} else {
			f.added, _ = strconv.parse_int(parts[0], 10)
			f.removed, _ = strconv.parse_int(parts[1], 10)
		}
		// A rename's numstat entry has its two paths in the next tokens.
		i += 3 if len(parts[2]) == 0 else 1
	}
	return files[:]
}

// ---------------------------------------------------------------- a file's diff

// Shows the diff of the selected file row in the diff view.
@(private)
history_open_file :: proc(app: ^App) {
	h := &app.history
	if h.sel >= len(h.rows) || h.rows[h.sel].kind != .File {
		return
	}
	row := h.rows[h.sel]
	history_show_commit_file(app, h.commits[row.commit], row.file)
}

// Shows file `i` of commit `c` (its files read) in the diff view (diff_view.odin),
// Inline or Split: the commit's side against its first parent's (a root commit:
// nothing), both read from Git objects, so edits on disk or in the index never show in
// it. Read on a worker when first shown; a commit never changes, so the view is kept.
// Lines under the title say which commit, who, the parent, and the keys for the
// commit's other files.
history_show_commit_file :: proc(app: ^App, c: History_Commit, i: int) {
	v, f, _, ok := history_commit_view(app, c, i)
	if !ok {
		return
	}
	if !changes_peek_take(app, v) {
		changes_peek_end(app, true, keep_diff = v)
		if !v.loaded || len(v.data.error) > 0 {
			diff_view_read(app, v)
		}
		diff_view_show_doc(app, v)
	}
	if v.loaded {
		set_message(app, "%s: commit %s, read-only (d s: Inline or Split; ] f [ f: its other files)", f.path, c.short)
	} else {
		set_message(app, "%s %s: reading the diff…", c.short, f.path)
	}
}

// The diff view of file `i` of commit `c` (its files read), made (`made`) when it has
// none; ok is false when the commit's files have no file `i`.
@(private)
history_commit_view :: proc(app: ^App, c: History_Commit, i: int) -> (v: ^Diff_View, f: Commit_File, made, ok: bool) {
	cf, has := app.history.files[c.hash]
	if !has || i < 0 || i >= len(cf.files) {
		return
	}
	f = cf.files[i]
	src := Diff_Source{commit = true, base = c.parent, head = c.hash, path = f.path, old_path = f.old_path}
	key := diff_view_key(src)
	defer delete(key)
	found: bool
	if v, found = app.diff.views[key]; !found {
		v = diff_view_new(app, key, fmt.tprintf("%s @%s", f.path, c.short), fmt.tprintf("commit %s", c.short), src)
		history_diff_header(v, c, f, i, len(cf.files), cf.stats.cut)
		diff_view_rebuild(app, v, false)
		made = true
	}
	return v, f, made, true
}

// The lines under a commit diff's title: the commit, its author and parent, and the
// file's place among the commit's files with the keys that matter here.
@(private)
history_diff_header :: proc(v: ^Diff_View, c: History_Commit, f: Commit_File, i, n: int, cut: bool) {
	short_parent := c.parent[:min(len(c.parent), len(c.short))]
	vs: string
	switch {
	case c.parents == 0:
		vs = "a root commit: compared with nothing"
	case c.parents > 1:
		vs = fmt.tprintf("a merge: compared with its first parent %s", short_parent)
	case:
		vs = fmt.tprintf("compared with its parent %s", short_parent)
	}
	what: string
	switch f.status {
	case 'A':
		what = "added"
	case 'D':
		what = "deleted"
	case 'R':
		what = fmt.tprintf("renamed from %s", f.old_path)
	case 'C':
		what = fmt.tprintf("copied from %s", f.old_path)
	case 'T':
		what = "type changed"
	case:
		what = "modified"
	}
	count := fmt.tprintf("file %d of %d%s", i + 1, n, "+" if cut else "")
	append(&v.header, fmt.aprintf("%s %s", c.short, c.subject))
	append(&v.header, fmt.aprintf("%s <%s>, %s · %s", c.author, c.email, date_exact(c.date), vs))
	append(&v.header, fmt.aprintf("%s, %s · ] f / [ f: next / previous file · Enter on a line: the file here, which may differ", count, what))
}

// ] f, [ f in a commit's diff: the commit's next or previous file (it wraps); History's
// selection follows when the file is listed. Returns false when the diff shown is not
// a commit's.
history_diff_file_step :: proc(app: ^App, fwd: bool) -> bool {
	v := diff_view_shown(app)
	if v == nil || !v.src.commit {
		return false
	}
	h := &app.history
	cf, has := h.files[v.src.head]
	c, found := history_commit_by_hash(h, v.src.head)
	if !has || !found || len(cf.files) == 0 {
		set_message(app, "] f: commit %s is not in the History list now (Cmd-9)", v.src.head[:min(len(v.src.head), 7)])
		return true
	}
	at := -1
	for f, k in cf.files {
		if f.path == v.src.path {
			at = k
		}
	}
	next := 0
	if at >= 0 {
		next = (at + (1 if fwd else -1) + len(cf.files)) % len(cf.files)
	} else if !fwd {
		next = len(cf.files) - 1
	}
	for row, k in h.rows {
		if row.kind == .File && h.commits[row.commit].hash == c.hash && row.file == next {
			h.sel = k
			history_move(app, 0)
		}
	}
	history_show_commit_file(app, c, next)
	return true
}

// The listed commit with hash `hash` (also in the full list a filter keeps aside).
@(private)
history_commit_by_hash :: proc(h: ^History, hash: string) -> (c: History_Commit, ok: bool) {
	for cm in h.commits {
		if cm.hash == hash {
			return cm, true
		}
	}
	if h.saved.on {
		for cm in h.saved.commits {
			if cm.hash == hash {
				return cm, true
			}
		}
	}
	return
}

// Enter on a code row of a commit's diff: the file of the same path in the opened
// folder, at the row's line on the commit's side (a removed line: where it was). The
// file here is today's, not the commit's: the message says so when its text (with
// unsaved edits) is not the commit's, and nothing opens for a file the commit deleted
// or one that is not here now (moved or deleted since).
@(private)
commit_diff_open_file :: proc(app: ^App, v: ^Diff_View, line: int) {
	short := v.src.head[:min(len(v.src.head), 7)]
	switch {
	case !v.loaded || v.data.pr == nil:
		set_message(app, "reading the diff…")
		return
	case len(v.data.error) > 0:
		set_message(app, "%s", v.data.error)
		return
	case v.data.pr.status == .Deleted:
		set_message(app, "%s: deleted by commit %s; no file to open", v.src.path, short)
		return
	}
	full := join_path(app.root, v.src.path)
	defer delete(full)
	if !os.exists(full) {
		set_message(app, "%s: not in the working tree now (moved or deleted after commit %s)", v.src.path, short)
		return
	}
	target, removed := diff_new_target(v, line)
	commit_text := v.data.new.text if v.data.new != nil else nil
	if !open_path(app, strings.clone(v.src.path, context.temp_allocator)) {
		return
	}
	d := app.doc
	same := bytes.equal(d.text, commit_text)
	app.view.cursor = first_non_blank(d, clamp(target, 0, line_count(d) - 1))
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	app.mode = .Normal
	note := ""
	switch {
	case !same:
		note = fmt.tprintf(" (near: the file here differs from commit %s)", short)
	case removed:
		note = " (a removed line: where it was)"
	}
	set_message(app, "%s:%d%s", v.src.path, target + 1, note)
}

// ---------------------------------------------------------------- rows

@(private)
History_Key :: struct {
	kind: History_Row_Kind,
	hash: string, // owned by the caller (heap)
	path: string,
}

@(private)
history_sel_key :: proc(app: ^App) -> History_Key {
	h := &app.history
	if h.sel >= len(h.rows) {
		return {}
	}
	row := h.rows[h.sel]
	k := History_Key{kind = row.kind}
	if row.commit >= 0 && row.commit < len(h.commits) {
		c := h.commits[row.commit]
		k.hash = strings.clone(c.hash)
		if row.kind == .File {
			k.path = strings.clone(h.files[c.hash].files[row.file].path)
		}
	}
	return k
}

// Rebuilds the rows, keeping the selection on its commit or file.
@(private)
history_rebuild :: proc(app: ^App) {
	key := history_sel_key(app)
	history_build_rows(app, key)
	delete(key.hash)
	delete(key.path)
}

// Rebuilds the rows; the selection stays on the same commit or file when listed.
@(private)
history_build_rows :: proc(app: ^App, key: History_Key) {
	h := &app.history
	h.rows_rev += 1
	clear(&h.rows)
	if len(h.ref) > 0 {
		append(&h.rows, History_Row{kind = .Branch, commit = -1})
	}
	for c, i in h.commits {
		append(&h.rows, History_Row{kind = .Commit, commit = i}, History_Row{kind = .Info, commit = i})
		if !h.open[c.hash] {
			continue
		}
		cf, has := h.files[c.hash]
		if !has {
			append(&h.rows, History_Row{kind = .Note, note = .Reading, commit = i})
			history_files_wanted(app, c)
			continue
		}
		if c.parents > 1 {
			append(&h.rows, History_Row{kind = .Note, note = .Merge, commit = i})
		} else if c.parents == 0 {
			append(&h.rows, History_Row{kind = .Note, note = .Root, commit = i})
		}
		for _, k in cf.files {
			append(&h.rows, History_Row{kind = .File, commit = i, file = k})
		}
		if len(cf.error) > 0 {
			append(&h.rows, History_Row{kind = .Note, note = .Error, commit = i})
		} else if len(cf.files) == 0 {
			append(&h.rows, History_Row{kind = .Note, note = .Empty, commit = i})
		}
	}
	if h.more {
		append(&h.rows, History_Row{kind = .More, commit = -1})
	}
	old := h.sel
	h.sel = 0
	found := false
	if len(key.hash) > 0 {
		commit_row := -1
		for row, i in h.rows {
			if row.commit < 0 || h.commits[row.commit].hash != key.hash {
				continue
			}
			if row.kind == .Commit {
				commit_row = i
			}
			if row.kind == key.kind && (row.kind != .File || h.files[key.hash].files[row.file].path == key.path) {
				h.sel = i
				found = true
				break
			}
		}
		if !found && commit_row >= 0 {
			h.sel, found = commit_row, true
		}
	} else if key.kind == .More {
		h.sel, found = max(len(h.rows) - 1, 0), true
	} else if key.kind == .Branch && len(h.ref) > 0 {
		h.sel, found = 0, true
	}
	if !found {
		h.sel = min(old, max(len(h.rows) - 1, 0))
	}
	history_move(app, 0)
}

@(private)
history_selectable :: proc(row: History_Row) -> bool {
	return row.kind == .Commit || row.kind == .File || row.kind == .More || row.kind == .Branch
}

// Moves the selection by `delta` rows, over the info and note rows, and keeps it in
// view (a commit with its info row).
history_move :: proc(app: ^App, delta: int) {
	h := &app.history
	n := len(h.rows)
	if n == 0 {
		h.sel, h.scroll = 0, 0
		return
	}
	step := 1 if delta >= 0 else -1
	sel := clamp(h.sel, 0, n - 1)
	// Row by row: `delta` selectable rows (a page or G stop at the ends).
	for left := abs(delta); left > 0; {
		next := sel + step
		for next >= 0 && next < n && !history_selectable(h.rows[next]) {
			next += step
		}
		if next < 0 || next >= n {
			break
		}
		sel = next
		left -= 1
	}
	for !history_selectable(h.rows[sel]) {
		// Not on a selectable row (after a rebuild): the nearest one above, else below.
		up := sel - 1
		for up >= 0 && !history_selectable(h.rows[up]) {
			up -= 1
		}
		if up >= 0 {
			sel = up
			break
		}
		down := sel + 1
		for down < n && !history_selectable(h.rows[down]) {
			down += 1
		}
		if down >= n {
			break
		}
		sel = down
	}
	h.sel = sel
	rows := max(h.view_rows, 1)
	last := sel + 1 if h.rows[sel].kind == .Commit && sel + 1 < n else sel // the info row too
	if sel < h.scroll {
		h.scroll = sel
	} else if last >= h.scroll + rows {
		h.scroll = min(last - rows + 1, sel)
	}
	h.scroll = clamp(h.scroll, 0, max(n - rows, 0))
}

// Scrolls the list by `delta` rows (mouse wheel). The selection stays.
history_scroll :: proc(app: ^App, delta: int) {
	h := &app.history
	h.scroll = clamp(h.scroll + delta, 0, max(len(h.rows) - max(h.view_rows, 1), 0))
}

@(private)
history_set_open :: proc(app: ^App, open: bool) -> bool {
	h := &app.history
	if h.sel >= len(h.rows) || h.rows[h.sel].kind != .Commit {
		return false
	}
	c := h.commits[h.rows[h.sel].commit]
	if h.open[c.hash] == open {
		return false
	}
	if open {
		h.open[strings.clone(c.hash)] = true
	} else if k, ok := delete_key(&h.open, c.hash); ok {
		delete(k)
	}
	history_rebuild(app)
	return true
}

// Enter, o, or a click: a commit opens or closes; a file shows its diff; Load more reads
// the next page.
history_activate :: proc(app: ^App) {
	h := &app.history
	if h.sel >= len(h.rows) {
		return
	}
	#partial switch h.rows[h.sel].kind {
	case .Commit:
		c := h.commits[h.rows[h.sel].commit]
		history_set_open(app, !h.open[c.hash])
	case .File:
		history_open_file(app)
	case .More:
		history_load_more(app)
	case .Branch:
		history_back_to_branches(app)
	}
}

// l, Right: opens a commit; on an open one goes to its first file; on a file shows its
// diff; on Load more reads it.
@(private)
history_right :: proc(app: ^App) {
	h := &app.history
	if h.sel >= len(h.rows) {
		return
	}
	#partial switch h.rows[h.sel].kind {
	case .Commit:
		if !history_set_open(app, true) {
			if h.sel + 2 < len(h.rows) && h.rows[h.sel + 2].kind != .Commit {
				history_move(app, 1)
			}
		}
	case .File:
		history_open_file(app)
	case .More:
		history_load_more(app)
	}
}

// h, Left: closes an open commit; on a file goes to its commit.
@(private)
history_left :: proc(app: ^App) {
	h := &app.history
	if h.sel >= len(h.rows) {
		return
	}
	row := h.rows[h.sel]
	if row.kind == .File {
		for i := h.sel - 1; i >= 0; i -= 1 {
			if h.rows[i].kind == .Commit {
				h.sel = i
				history_move(app, 0)
				return
			}
		}
	}
	history_set_open(app, false)
}

// A click on History row `row`; `on_mark`: on a commit's open/close mark.
history_click :: proc(app: ^App, row: int, on_mark: bool) {
	h := &app.history
	if row < 0 || row >= len(h.rows) {
		return
	}
	focus_changes(app)
	h.q.typing = false
	r := h.rows[row]
	if r.kind == .Info || r.kind == .Note {
		// The commit's second line, or a note under it: the commit.
		for i := row; i >= 0; i -= 1 {
			if h.rows[i].kind == .Commit {
				h.sel = i
				break
			}
		}
		history_move(app, 0)
		if r.kind == .Info && !on_mark {
			history_activate(app)
		}
		return
	}
	h.sel = row
	history_move(app, 0)
	history_activate(app)
}

@(private)
history_event :: proc(app: ^App, ev: Event) {
	h := &app.history
	page := max(h.view_rows - 1, 1)
	switch e in ev {
	case rune:
		app.message = ""
		switch e {
		case 'j':
			history_move(app, 1)
		case 'k':
			history_move(app, -1)
		case 'G':
			history_move(app, len(h.rows))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case 'l':
			history_right(app)
		case 'h':
			history_left(app)
		case 'o':
			history_activate(app)
		case 'm':
			history_toggle_mine(app)
		case 'b':
			history_back_to_branches(app)
		case 'f':
			side_query_start(app, .Find)
		case '/':
			side_query_start(app, .Filter)
		case 'r':
			history_refresh(app)
			set_message(app, "history: reading Git again…")
		case 'q':
			hide_changes(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			app.message = ""
			close_changes(app)
		case .Enter:
			history_activate(app)
		case .Right:
			history_right(app)
		case .Left:
			history_left(app)
		case .Up:
			history_move(app, -1)
		case .Down:
			history_move(app, 1)
		case .Page_Up, .Ctrl_U:
			history_move(app, -page)
		case .Page_Down, .Ctrl_D:
			history_move(app, page)
		case .Ctrl_O:
			changes_peek_commit(app) // the diff shown: Ctrl-O goes back from it
			jump_back(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		case .Ctrl_I:
			changes_peek_commit(app)
			jump_forward(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		}
	}
}

// Rows that fit below the sidebar title (set with the Changes rows).
@(private)
history_set_rows :: proc(app: ^App, rows: int) {
	h := &app.history
	if max(rows, 1) != h.view_rows {
		h.view_rows = max(rows, 1)
		history_move(app, 0)
	}
}

// What a note row says.
history_note_text :: proc(app: ^App, row: History_Row) -> string {
	h := &app.history
	c := h.commits[row.commit]
	switch row.note {
	case .Reading:
		return "reading the files…"
	case .Merge:
		return fmt.tprintf("merge: vs its first parent %s", c.parent[:min(len(c.parent), len(c.short))])
	case .Root:
		return "root commit: compared with nothing"
	case .Empty:
		return "no file changes in this folder" if len(h.prefix) > 0 else "no file changes"
	case .Error:
		if cf, ok := h.files[c.hash]; ok {
			return cf.error
		}
	}
	return ""
}

// The file of a File row.
history_row_file :: proc(app: ^App, row: History_Row) -> Commit_File {
	h := &app.history
	return h.files[h.commits[row.commit].hash].files[row.file]
}
