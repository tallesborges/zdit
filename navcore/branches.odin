package navcore

import "core:fmt"
import "core:io"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:unicode/utf8"

// The Branches tab of the Git sidebar (beside Changes, History, and PRs): the worktrees
// of the folder's repository, then its local branches, one row each: the name and a few
// short marks (current, local changes, PR review, missing); a branch also its tip
// commit's age (dates.odin). The selected item's details (path, branch or detached
// commit, status; a branch's tip, exact commit time, subject, and where it is checked
// out) show in the status bar (branches_describe). A worktree has no date of its own.
//
// Enter on a worktree reads it again (the list can be old), then shows it as its own
// project session in this window at its top folder (or the project already here in
// that worktree, a subfolder project too; the shown project keeps
// its tabs, edits, and shell). A worktree that zdit made for a PR review (its marker at
// its PR's path, the marker's remote still pointing at its repository) resumes that
// review at its own pinned head. A missing or bare worktree is not opened, nor a review
// that cannot resume (it says why). Enter on a branch
// shows its commits in History, read from Git objects (nothing is checked out); w opens
// the worktree that has it checked out. / filters both parts by name and path.
//
// Read-only: git runs with --no-optional-locks and hooks off, and nothing here creates,
// removes, checks out, prunes, or fetches. Every read runs on a worker thread; a result
// applies only to the read it belongs to (gen), and a worktree's status only to the same
// worktree of that read. A status that was not read is shown as not known, never clean.
// While the tab is not shown, no read starts: a change only marks the list or this
// worktree's status old, and showing the tab reads what is old once.

BRANCHES_STATUS_JOBS :: 2 // worktree status reads at a time

Branches_Status :: enum u8 {
	Unknown, // not read (yet)
	Reading,
	Clean,
	Changes, // changed, staged, or untracked files
	Failed,
}

Branches_Worktree :: struct {
	path:       string,
	head:       string, // its HEAD commit ("" or zeros: no commits)
	branch:     string, // the checked-out branch's short name; "" when detached
	detached:   bool,
	bare:       bool,
	locked:     bool,
	missing:    bool, // listed by Git, but its folder is gone
	current:    bool, // this project's folder is in it
	review:     int, // a PR review worktree zdit made (its marker at its PR's path): its PR number, else 0
	review_why: string, // a review worktree that cannot be resumed here: why (static or job arena)
	marker:     Review_Marker, // review > 0: its repo is set (from its remote for an older marker)
	status:     Branches_Status,
	restat:     bool, // a file changed while its status was read: read it again
}

Branches_Branch :: struct {
	name:     string, // refs/heads/<name>
	oid:      string,
	short:    string,
	upstream: string,
	track:    string, // "ahead 1, behind 2", "gone", or ""
	date:     string, // the tip's committer date, RFC 3339 (the list's order)
	day:      Day, // its local calendar day
	subject:  string,
	worktree: int, // the worktree that has it checked out (index), or -1
}

Branches_Section :: enum u8 {
	Worktrees,
	Branches,
}

Branches_Row_Kind :: enum u8 {
	Header, // a section's title (not selectable)
	Worktree,
	Branch,
}

Branches_Row :: struct {
	kind:    Branches_Row_Kind,
	section: Branches_Section,
	index:   int, // into worktrees or branches
}

// What the app does next: show `dir` as a project of this window: a worktree's own
// folder, or a project of this window already in that worktree (branches_session). Owned.
Branches_Open :: struct {
	dir:  string,
	note: string,
}

@(private)
Branches_Job_Kind :: enum u8 {
	List,
	Status,
	Open, // read one worktree again before it is opened
}

@(private)
Branches_Job :: struct {
	kind:      Branches_Job_Kind,
	gen:       int,
	arena:     virtual.Arena, // inputs and results
	root:      string,
	index:     int, // Status: the worktree
	path:      string, // Status, Open: its folder
	main:      string, // Open: the main worktree
	seq:       int, // Open: which Enter it is for (Branches.opening)
	want_branch: string, // Open: the branch w was pressed on ("" a worktree row)
	want_review: int, // Open: the PR review number the list showed (0 none)
	roots:     []string, // Open: the projects of this window when Enter was pressed
	session:   string, // Open: the one of them in that worktree (branches_session), or ""
	worktrees: [dynamic]Branches_Worktree,
	branches:  [dynamic]Branches_Branch,
	prefix:    string, // List: the project's folder in its worktree ("sub/" or "")
	why:       string,
	status:    Branches_Status,
	pid:       i32, // atomic
	quit:      bool, // atomic
	done:      bool, // atomic
	worker:    ^thread.Thread,
	notify:    proc(),
}

Branches :: struct {
	arena:     virtual.Arena, // the list
	worktrees: []Branches_Worktree,
	branches:  []Branches_Branch,
	prefix:    string,
	loaded:    bool,
	error:     string, // owned: why there is no list
	rows:      [dynamic]Branches_Row,
	sel:       int,
	scroll:    int,
	view_rows: int,
	rows_rev:  int,
	jobs:      [dynamic]^Branches_Job,
	gen:       int, // bumped by each list read: older ones are dropped
	list_gen:  int, // the read the list shown came from: a status read applies to it only
	opening:   int, // the Open read the last Enter or w asked for (its seq); 0 none
	open_seq:  int,
	reads:     int, // list reads started (tests and diagnostics)
	stat_reads: int, // worktree status reads started (tests and diagnostics)
	dirty:     bool, // HEAD, refs, or the index changed since the last read
	q:         Side_Query, // the filter (/): kind .Filter or .None; kept while the tab is hidden
	open:      Branches_Open,
}

// ---------------------------------------------------------------- the tab

// Cmd-7: shows the Branches tab and gives it the keyboard; from it, hides the sidebar.
open_branches :: proc(app: ^App) {
	if !project_activate(app) {
		set_message(app, "open a folder to see its worktrees and branches")
		return
	}
	if app.mode == .Changes && app.changes.tab == .Branches {
		hide_changes(app)
		return
	}
	app.changes.tab = .Branches
	focus_changes(app)
}

branches_shown :: proc(app: ^App) -> bool {
	return app.changes.shown && app.changes.tab == .Branches
}

// The tab is shown: reads the list when it was never read or is old.
@(private)
branches_wanted :: proc(app: ^App) {
	b := &app.branches
	if !b.loaded && !branches_reading(app) || b.dirty && !branches_reading(app) {
		branches_refresh(app)
	}
}

branches_reading :: proc(app: ^App) -> bool {
	for j in app.branches.jobs {
		if j.kind == .List && j.gen == app.branches.gen {
			return true
		}
	}
	return false
}

branches_refresh :: proc(app: ^App) {
	b := &app.branches
	b.gen += 1
	b.reads += 1
	b.dirty = false
	j := branches_job(app, .List)
	if j == nil {
		return
	}
	branches_job_start(app, j)
}

// ---------------------------------------------------------------- jobs

@(private)
branches_job :: proc(app: ^App, kind: Branches_Job_Kind) -> ^Branches_Job {
	j := new(Branches_Job)
	if virtual.arena_init_growing(&j.arena) != nil {
		free(j)
		set_message(app, "branches: out of memory")
		return nil
	}
	j.kind = kind
	j.gen = app.branches.gen
	j.root = strings.clone(app.root, virtual.arena_allocator(&j.arena))
	j.notify = app.hl.notify
	return j
}

@(private)
branches_job_start :: proc(app: ^App, j: ^Branches_Job) {
	j.worker = thread.create_and_start_with_poly_data(j, branches_worker)
	if j.worker == nil {
		j.why = "cannot start a thread"
		sync.atomic_store(&j.done, true)
	}
	append(&app.branches.jobs, j)
}

@(private)
branches_job_free :: proc(j: ^Branches_Job) {
	if j.worker != nil {
		thread.join(j.worker)
		thread.destroy(j.worker)
	}
	virtual.arena_destroy(&j.arena)
	free(j)
}

@(private)
branches_worker :: proc(j: ^Branches_Job) {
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
		branches_read_list(j)
	case .Status:
		j.status = branches_read_status(j)
	case .Open:
		branches_read_open(j)
	}
}

// Runs git in `dir` (j.root when ""), read-only: no optional locks, hooks off, and no
// object fetched (a partial clone's missing object fails the read). Its pid is published
// while it runs, so the job can be stopped. Returns stdout, or on failure a short reason.
@(private = "file")
branches_git :: proc(j: ^Branches_Job, args: []string, dir := "") -> (out: string, why: string, ok: bool) {
	if sync.atomic_load(&j.quit) {
		return "", "stopped", false
	}
	cmd := make([dynamic]string, 0, len(args) + 10, context.temp_allocator)
	append(&cmd, "git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "protocol.allow=never", "-c", "core.quotepath=off")
	append(&cmd, ..args)
	state, sout, _, err := process_exec({working_dir = dir if len(dir) > 0 else j.root, command = cmd[:], env = branches_env()}, context.temp_allocator, &j.pid)
	sync.atomic_store(&j.pid, 0)
	if err != nil || !state.exited || state.exit_code != 0 {
		return "", fmt.aprintf("git %s failed", args[0]), false
	}
	return strings.clone(string(sout)), "", true
}

// This process's environment with lazy fetches and prompts off (temp allocator).
@(private = "file")
branches_env :: proc() -> []string {
	env, _ := os.environ(context.temp_allocator)
	out := make([dynamic]string, 0, len(env) + 2, context.temp_allocator)
	append(&out, ..env)
	append(&out, "GIT_NO_LAZY_FETCH=1", "GIT_TERMINAL_PROMPT=0")
	return out[:]
}

// The work tree j.root is in (its real path) and the project's folder in it (j.prefix).
@(private = "file")
branches_where :: proc(j: ^Branches_Job) -> (real_top: string, ok: bool) {
	where_: string
	where_, _, ok = branches_git(j, {"rev-parse", "--show-toplevel", "--show-prefix"})
	if !ok {
		return
	}
	lines := strings.split_lines(where_, context.temp_allocator)
	if len(lines) > 1 {
		j.prefix = strings.clone(lines[1])
	}
	return branches_real(lines[0] if len(lines) > 0 else ""), true
}

// The worktrees git lists for j.root (the job can stop the read).
@(private = "file")
branches_worktrees :: proc(j: ^Branches_Job) -> (list: [dynamic]Worktree_Entry, why: string, ok: bool) {
	list, why, ok = review_worktrees(j.root, &j.pid)
	sync.atomic_store(&j.pid, 0)
	return
}

// A listed worktree as the tab shows it: whether its folder is there, whether it is
// this project's, the folder Enter opens (the project's subfolder there when it is a
// folder inside it, not a link out of it), and its review marker.
@(private = "file")
branches_worktree_of :: proc(j: ^Branches_Job, main: string, e: Worktree_Entry, real_top: string) -> Branches_Worktree {
	w := Branches_Worktree {
		path     = e.path,
		head     = e.head,
		detached = e.detached,
		bare     = e.bare,
		locked   = e.locked,
	}
	if strings.has_prefix(e.branch, "refs/heads/") {
		w.branch = e.branch[len("refs/heads/"):]
	}
	if e.bare {
		return w
	}
	w.missing = e.prunable || !os.is_dir(e.path)
	if w.missing {
		return w
	}
	w.current = branches_real(e.path) == real_top
	branches_review(j, main, &w)
	return w
}

// Open: worktree j.path read again (a list can be old): it is still a worktree of this
// repository, its folder is there and is that worktree (its own top folder and common
// Git folder are this repository's), and it is what was selected (j.want_branch,
// j.want_review). Else j.why says what changed.
@(private)
branches_read_open :: proc(j: ^Branches_Job) {
	real_top, ok := branches_where(j)
	if !ok {
		j.why = CHANGES_NOT_GIT
		return
	}
	common, _, cok := branches_git(j, {"rev-parse", "--path-format=absolute", "--git-common-dir"})
	list, why, lok := branches_worktrees(j)
	if !lok || !cok {
		j.why = why if !lok else "git rev-parse failed"
		return
	}
	j.main = list[0].path
	for e in list {
		if e.path != j.path {
			continue
		}
		w := branches_worktree_of(j, j.main, e, real_top)
		if !w.missing && !w.bare {
			// The folder is that worktree, not something else put there.
			there, _, tok := branches_git(j, {"rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir"}, w.path)
			lines := strings.split_lines(strings.trim_space(there), context.temp_allocator)
			if !tok || len(lines) < 2 || branches_real(lines[0]) != branches_real(w.path) || branches_real(lines[1]) != branches_real(strings.trim_space(common)) {
				j.why = fmt.aprintf("%s is not that worktree now (another folder is there); zdit does not open it", w.path)
				return
			}
		}
		switch {
		case w.missing || w.bare:
			append(&j.worktrees, w) // said as such
		case len(j.want_branch) > 0 && w.branch != j.want_branch:
			j.why = fmt.aprintf("%s does not have %s checked out now; r reads the list again", project_name(w.path), j.want_branch)
		case w.review != j.want_review:
			j.why = fmt.aprintf("%s changed since the list was read (its PR review marker); r reads the list again", project_name(w.path))
		case:
			append(&j.worktrees, w)
			j.session = branches_session(w.path, list[:], j.roots, j.prefix)
		}
		return
	}
	j.why = fmt.aprintf("%s is not a worktree of this repository now; r reads the list again", j.path)
}

// The project of this window (`roots`) that worktree `path` holds: the one at its folder;
// else one in a subfolder of it, not inside another worktree nested in it (`list`), the
// one at the same subfolder as this project (`prefix`) first; else "". Paths compare by
// their real paths, so a project opened through a link is found.
@(private)
branches_session :: proc(path: string, list: []Worktree_Entry, roots: []string, prefix: string) -> string {
	context.allocator = context.temp_allocator
	real := branches_real(path)
	same := fmt.tprintf("%s/%s", real, strings.trim_right(prefix, "/"))
	best, score := "", 0
	for root in roots {
		r := branches_real(root)
		s := 0
		switch {
		case r == real:
			s = 3
		case r == same:
			s = 2
		case strings.has_prefix(r, fmt.tprintf("%s/", real)):
			s = 1
		}
		if s == 0 || s <= score {
			continue
		}
		if s < 3 {
			// A subfolder inside a nested worktree is that worktree's project.
			nested := false
			for e in list {
				o := branches_real(e.path)
				if !e.bare && len(o) > len(real) && (r == o || strings.has_prefix(r, fmt.tprintf("%s/", o))) {
					nested = true
				}
			}
			if nested {
				continue
			}
		}
		best, score = root, s
	}
	return best
}

// The worktrees (git worktree list), the project's place in them, review markers, and
// the local branches (git for-each-ref), newest commit first.
@(private)
branches_read_list :: proc(j: ^Branches_Job) {
	real_top, ok := branches_where(j)
	if !ok {
		j.why = CHANGES_NOT_GIT
		return
	}
	list, why, lok := branches_worktrees(j)
	if !lok {
		j.why = why
		return
	}
	for e in list {
		if sync.atomic_load(&j.quit) {
			return
		}
		append(&j.worktrees, branches_worktree_of(j, list[0].path, e, real_top))
	}
	out: string
	out, j.why, ok = branches_git(j, {"for-each-ref", "--sort=-committerdate", "--format=%(refname)%1f%(objectname)%1f%(objectname:short)%1f%(upstream:short)%1f%(upstream:track,nobracket)%1f%(committerdate:iso-strict)%1f%(contents:subject)%00", "refs/heads/"})
	if !ok {
		return
	}
	current := -1
	rest := out
	for len(rest) > 0 {
		rec: string
		if i := strings.index_byte(rest, 0); i >= 0 {
			rec, rest = rest[:i], rest[i + 1:]
		} else {
			rec, rest = rest, ""
		}
		rec = strings.trim_left(rec, "\n")
		f := strings.split_n(rec, "\x1f", 7, context.temp_allocator)
		if len(f) < 7 || !strings.has_prefix(f[0], "refs/heads/") {
			continue
		}
		br := Branches_Branch {
			name     = f[0][len("refs/heads/"):],
			oid      = f[1],
			short    = f[2],
			upstream = f[3],
			track    = f[4],
			date     = f[5],
			day      = date_day(f[5]),
			subject  = f[6],
			worktree = -1,
		}
		for w, k in j.worktrees {
			if !w.bare && w.branch == br.name {
				br.worktree = k
				if w.current {
					current = len(j.branches)
				}
			}
		}
		append(&j.branches, br)
	}
	if current > 0 {
		// This worktree's branch first.
		br := j.branches[current]
		copy(j.branches[1:current + 1], j.branches[0:current])
		j.branches[0] = br
	}
}

// Whether worktree `w` is a PR review worktree zdit made: its marker reads and it is at
// that PR's review path. Its repository must be known for the review to resume: the
// marker's, when the first URL of its named remote still points at it (review_plan
// accepts the marker's repository; this checks it without GitHub), else, for an older
// marker without one, the GitHub-style repository a network URL of that remote names.
// Otherwise review_why says why it does not resume here; it is not opened as an
// ordinary folder either, so the review is not lost.
@(private = "file")
branches_review :: proc(j: ^Branches_Job, main: string, w: ^Branches_Worktree) {
	m, ok := review_marker_read(w.path, &j.pid)
	sync.atomic_store(&j.pid, 0)
	if !ok || w.path != review_path(main, m.number) {
		return
	}
	w.review, w.marker = m.number, m
	url := ""
	if urls, _, uok := branches_git(j, {"config", "--get-all", fmt.tprintf("remote.%s.url", m.remote)}, main); uok && len(m.remote) > 0 {
		url = strings.trim_space(strings.split_lines(strings.trim_space(urls), context.temp_allocator)[0])
	}
	if len(url) == 0 {
		w.review_why = fmt.aprintf("its remote %q is not configured here", m.remote)
		return
	}
	if len(m.repo) == 0 {
		// An older marker: the repository a network URL of its remote names.
		parts := strings.split(remote_repo(url), "/", context.temp_allocator)
		network := strings.contains(url, "://") && !strings.has_prefix(url, "file:") || !strings.has_prefix(url, "/") && strings.index_byte(url, ':') > 0
		if !network || len(parts) != 3 || len(parts[0]) == 0 || len(parts[1]) == 0 || len(parts[2]) == 0 {
			w.review_why = fmt.aprintf("it was made by an older zdit and its remote %s names no GitHub repository", m.remote)
			return
		}
		w.marker.repo = strings.to_lower(fmt.tprintf("%s/%s/%s", parts[0], parts[1], parts[2]))
		return
	}
	parts := strings.split(m.repo, "/", context.temp_allocator)
	if len(parts) != 3 || len(parts[0]) == 0 || len(parts[1]) == 0 || len(parts[2]) == 0 {
		w.review_why = "its marker names no repository"
		return
	}
	line := fmt.tprintf("%s\t%s (fetch)\n", m.remote, url)
	if gh_remote_for(line, {host = parts[0], owner = parts[1], name = parts[2]}) != m.remote {
		w.review_why = fmt.aprintf("its remote %s does not point at %s now", m.remote, m.repo)
	}
}

// The path with its symbolic links resolved, else the path.
@(private = "file")
branches_real :: proc(path: string) -> string {
	if len(path) == 0 {
		return ""
	}
	buf: [1025]u8
	if r := realpath(strings.clone_to_cstring(path, context.temp_allocator), &buf[0]); r != nil {
		return strings.clone(string(r))
	}
	return path
}

// Whether the worktree at j.path has local changes: git status stops at its first line.
@(private)
branches_read_status :: proc(j: ^Branches_Job) -> Branches_Status {
	if sync.atomic_load(&j.quit) {
		return .Unknown
	}
	// Submodules count (their changes too); no fsmonitor program runs.
	cmd := []string{"git", "--no-optional-locks", "-c", "core.quotepath=off", "-c", "core.fsmonitor=false", "status", "--porcelain", "-z", "--untracked-files=normal", "--ignore-submodules=none"}
	rd, wr, perr := os.pipe()
	if perr != nil {
		return .Failed
	}
	defer os.close(rd)
	process, serr := process_start({working_dir = j.path, command = cmd, stdout = wr})
	os.close(wr)
	if serr != nil {
		return .Failed
	}
	sync.atomic_store(&j.pid, i32(process.pid))
	if sync.atomic_load(&j.quit) {
		_ = os.process_kill(process)
	}
	chunk: [256]u8
	n, rerr := os.read(rd, chunk[:])
	changed := n > 0
	read_ok := changed || rerr == nil || rerr == io.Error.EOF
	if changed {
		_ = os.process_kill(process) // the first line says it
	}
	state, werr := os.process_wait(process)
	sync.atomic_store(&j.pid, 0)
	switch {
	case sync.atomic_load(&j.quit):
		return .Unknown
	case changed:
		return .Changes
	case read_ok && werr == nil && state.exited && state.exit_code == 0:
		return .Clean
	}
	return .Failed
}

// Stops the jobs and frees the tab (app_destroy).
branches_stop :: proc(app: ^App) {
	b := &app.branches
	for j in b.jobs {
		sync.atomic_store(&j.quit, true)
		if pid := sync.atomic_load(&j.pid); pid > 0 && !sync.atomic_load(&j.done) {
			posix.kill(posix.pid_t(pid), .SIGTERM)
		}
	}
	for j in b.jobs {
		branches_job_free(j)
	}
	delete(b.jobs)
	virtual.arena_destroy(&b.arena)
	delete(b.rows)
	delete(b.error)
	side_query_destroy(&b.q)
	branches_open_free(&b.open)
	b^ = {}
}

branches_open_free :: proc(o: ^Branches_Open) {
	delete(o.dir)
	delete(o.note)
	o^ = {}
}

// The folder the app shows next, once; the caller frees it (branches_open_free).
branches_open_take :: proc(app: ^App) -> Branches_Open {
	o := app.branches.open
	app.branches.open = {}
	return o
}

// Takes finished jobs; while the tab is shown, starts a read when the list is old, and
// the status reads that wait. Returns true when the screen may change.
@(private)
branches_poll :: proc(app: ^App) -> bool {
	b := &app.branches
	changed := false
	for i := 0; i < len(b.jobs); {
		j := b.jobs[i]
		if !sync.atomic_load(&j.done) {
			i += 1
			continue
		}
		ordered_remove(&b.jobs, i)
		if j.worker != nil {
			thread.join(j.worker)
			thread.destroy(j.worker)
			j.worker = nil
		}
		switch j.kind {
		case .List:
			branches_take_list(app, j)
		case .Status:
			if j.gen == b.list_gen && j.index < len(b.worktrees) && b.worktrees[j.index].path == j.path {
				w := &b.worktrees[j.index]
				w.status = .Unknown if w.restat else j.status
				w.restat = false
				b.rows_rev += 1
			}
		case .Open:
			branches_take_open(app, j)
		}
		branches_job_free(j)
		changed = true
	}
	if b.dirty && branches_shown(app) && !branches_reading(app) {
		branches_refresh(app)
	}
	branches_status_tick(app)
	return changed
}

@(private)
branches_take_list :: proc(app: ^App, j: ^Branches_Job) {
	b := &app.branches
	if j.gen != b.gen {
		return // an older read: a newer one runs
	}
	key := branches_sel_key(app)
	b.loaded = true
	b.list_gen = j.gen
	delete(b.error)
	b.error = ""
	virtual.arena_destroy(&b.arena)
	b.arena = {}
	b.worktrees, b.branches, b.prefix = nil, nil, ""
	if len(j.why) > 0 && len(j.worktrees) == 0 {
		b.error = strings.clone(j.why)
	} else {
		if len(j.why) > 0 {
			b.error = strings.clone(j.why) // the branches could not be read
		}
		b.arena = j.arena // the list's strings live in it
		j.arena = {}
		b.worktrees, b.branches, b.prefix = j.worktrees[:], j.branches[:], j.prefix
	}
	branches_build_rows(app, key)
	if len(key.name) == 0 {
		// First read: this worktree selected.
		for r, i in b.rows {
			if r.kind == .Worktree && b.worktrees[r.index].current {
				b.sel = i
			}
		}
		branches_move(app, 0)
	}
}

// Whether this worktree's status is known or being read (a file event must make it old).
@(private)
branches_status_shown :: proc(app: ^App) -> bool {
	for w in app.branches.worktrees {
		if w.current && w.status != .Unknown && !w.restat {
			return true
		}
	}
	return false
}

// A file of this project changed: this worktree's status is read again (the others'
// change outside this window; r reads them).
@(private)
branches_status_stale :: proc(app: ^App) {
	for &w in app.branches.worktrees {
		if w.current && w.status == .Reading {
			w.restat = true
		} else if w.current {
			w.status = .Unknown
		}
	}
}

// Starts the status reads that wait, BRANCHES_STATUS_JOBS at a time, in list order,
// while the tab is shown; not while a list read runs (its list is read again).
@(private)
branches_status_tick :: proc(app: ^App) {
	b := &app.branches
	if !branches_shown(app) || branches_reading(app) {
		return
	}
	running := 0
	for j in b.jobs {
		running += 1 if j.kind == .Status else 0
	}
	for &w, i in b.worktrees {
		if running >= BRANCHES_STATUS_JOBS {
			return
		}
		if w.status != .Unknown || w.missing || w.bare {
			continue
		}
		j := branches_job(app, .Status)
		if j == nil {
			return
		}
		j.gen = b.list_gen
		j.index = i
		j.path = strings.clone(w.path, virtual.arena_allocator(&j.arena))
		w.status = .Reading
		b.stat_reads += 1
		branches_job_start(app, j)
		running += 1
	}
}

// ---------------------------------------------------------------- rows

@(private)
Branches_Key :: struct {
	section: Branches_Section,
	name:    string, // a worktree's path, a branch's name (temp allocator)
}

@(private)
branches_sel_key :: proc(app: ^App) -> Branches_Key {
	b := &app.branches
	if b.sel < 0 || b.sel >= len(b.rows) {
		return {}
	}
	r := b.rows[b.sel]
	#partial switch r.kind {
	case .Worktree:
		return {.Worktrees, strings.clone(b.worktrees[r.index].path, context.temp_allocator)}
	case .Branch:
		return {.Branches, strings.clone(b.branches[r.index].name, context.temp_allocator)}
	}
	return {}
}

// Whether the filter keeps a worktree: its path (the folder name too), its branch, or
// its review's "PR #N".
@(private)
branches_worktree_match :: proc(b: ^Branches, w: Branches_Worktree) -> bool {
	needle := string(b.q.lower[:])
	if b.q.kind != .Filter || len(needle) == 0 {
		return true
	}
	return contains_fold(w.path, needle) || contains_fold(w.branch, needle) || w.review > 0 && contains_fold(fmt.tprintf("PR #%d", w.review), needle)
}

// Whether the filter keeps a branch: its name, or the path of the worktree that has it.
@(private)
branches_branch_match :: proc(b: ^Branches, br: Branches_Branch) -> bool {
	needle := string(b.q.lower[:])
	if b.q.kind != .Filter || len(needle) == 0 {
		return true
	}
	return contains_fold(br.name, needle) || br.worktree >= 0 && contains_fold(b.worktrees[br.worktree].path, needle)
}

// Rebuilds the rows; the selection stays on the item of `key` when it is listed.
@(private)
branches_build_rows :: proc(app: ^App, key: Branches_Key) {
	b := &app.branches
	b.rows_rev += 1
	clear(&b.rows)
	head := len(b.rows)
	for w, i in b.worktrees {
		if branches_worktree_match(b, w) {
			if len(b.rows) == head {
				append(&b.rows, Branches_Row{kind = .Header, section = .Worktrees})
			}
			append(&b.rows, Branches_Row{.Worktree, .Worktrees, i})
		}
	}
	head = len(b.rows)
	for br, i in b.branches {
		if branches_branch_match(b, br) {
			if len(b.rows) == head {
				append(&b.rows, Branches_Row{kind = .Header, section = .Branches})
			}
			append(&b.rows, Branches_Row{.Branch, .Branches, i})
		}
	}
	old := b.sel
	b.sel = -1
	if len(key.name) > 0 {
		for r, i in b.rows {
			if r.kind == .Worktree && key.section == .Worktrees && b.worktrees[r.index].path == key.name || r.kind == .Branch && key.section == .Branches && b.branches[r.index].name == key.name {
				b.sel = i
			}
		}
	}
	if b.sel < 0 {
		b.sel = min(old, max(len(b.rows) - 1, 0))
	}
	branches_move(app, 0)
}

@(private)
branches_selectable :: proc(r: Branches_Row) -> bool {
	return r.kind == .Worktree || r.kind == .Branch
}

// Moves the selection by `delta` items and keeps it in view (the first of a section with
// its title).
branches_move :: proc(app: ^App, delta: int) {
	b := &app.branches
	n := len(b.rows)
	if n == 0 {
		b.sel, b.scroll = 0, 0
		return
	}
	sel := clamp(b.sel, 0, n - 1)
	for !branches_selectable(b.rows[sel]) && sel + 1 < n {
		sel += 1
	}
	for !branches_selectable(b.rows[sel]) && sel > 0 {
		sel -= 1
	}
	step := 1 if delta >= 0 else -1
	for left := abs(delta); left > 0; {
		next := sel + step
		for next >= 0 && next < n && !branches_selectable(b.rows[next]) {
			next += step
		}
		if next < 0 || next >= n {
			break
		}
		sel = next
		left -= 1
	}
	b.sel = sel
	rows := max(b.view_rows, 1)
	first := sel - 1 if sel > 0 && b.rows[sel - 1].kind == .Header else sel
	if first < b.scroll {
		b.scroll = first
	} else if sel >= b.scroll + rows {
		b.scroll = sel - rows + 1
	}
	b.scroll = clamp(b.scroll, 0, max(n - rows, 0))
}

branches_scroll :: proc(app: ^App, delta: int) {
	b := &app.branches
	b.scroll = clamp(b.scroll + delta, 0, max(len(b.rows) - max(b.view_rows, 1), 0))
}

@(private)
branches_set_rows :: proc(app: ^App, rows: int) {
	b := &app.branches
	if max(rows, 1) != b.view_rows {
		b.view_rows = max(rows, 1)
		branches_move(app, 0)
	}
}

// Selects branch `name` (History's b comes back to it); false when it is not listed.
@(private)
branches_select_branch :: proc(app: ^App, name: string) -> bool {
	b := &app.branches
	for r, i in b.rows {
		if r.kind == .Branch && b.branches[r.index].name == name {
			b.sel = i
			branches_move(app, 0)
			return true
		}
	}
	return false
}

// A click on Branches row `row`: the item is selected and opened as Enter does.
branches_click :: proc(app: ^App, row: int) {
	b := &app.branches
	if row < 0 || row >= len(b.rows) {
		return
	}
	focus_changes(app)
	b.q.typing = false
	if b.rows[row].kind == .Header {
		return
	}
	b.sel = row
	branches_move(app, 0)
	branches_activate(app)
}

// Whether worktree `w` has a project of this window: its folder, or a folder in it (the
// tag; Enter checks nested worktrees and links: branches_session).
branches_worktree_open :: proc(app: ^App, w: Branches_Worktree) -> bool {
	for root in app.projects.window {
		if root == w.path || strings.has_prefix(root, fmt.tprintf("%s/", w.path)) {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------- actions

// What the selected row is, for the help (Key_Target): o, l, Enter, Right, and w do
// what branches_activate and branches_open_selected_worktree do with it, in the order
// branches_open_checked checks a worktree.
branches_key_target :: proc(app: ^App) -> Key_Target {
	b := &app.branches
	if b.sel < 0 || b.sel >= len(b.rows) || !branches_selectable(b.rows[b.sel]) {
		return .Nothing_Selected
	}
	r := b.rows[b.sel]
	wt := r.index
	if r.kind == .Branch {
		wt = b.branches[r.index].worktree
		if wt < 0 || wt >= len(b.worktrees) {
			return .Branch
		}
	}
	w := b.worktrees[wt]
	on_branch := r.kind == .Branch
	switch {
	case w.bare && !on_branch:
		return .Worktree_Bare
	case w.missing:
		return .Branch_Missing if on_branch else .Worktree_Missing
	case w.current:
		return .Branch_Here if on_branch else .Worktree_Here
	case w.review > 0 && len(w.review_why) > 0:
		return .Branch_Review_Elsewhere if on_branch else .Worktree_Review_Elsewhere
	case w.review > 0:
		return .Branch_Review if on_branch else .Worktree_Review
	}
	return .Branch_Worktree if on_branch else .Worktree
}

// Enter, o, l, or a click: a worktree is shown here; a branch's commits in History.
branches_activate :: proc(app: ^App) {
	b := &app.branches
	if b.sel < 0 || b.sel >= len(b.rows) {
		return
	}
	r := b.rows[b.sel]
	b.opening = 0 // a worktree asked for before opens no more
	#partial switch r.kind {
	case .Worktree:
		branches_open_worktree(app, r.index)
	case .Branch:
		br := b.branches[r.index]
		where_ := b.worktrees[br.worktree].path if br.worktree >= 0 else ""
		history_show_branch(app, br.name, where_)
	}
}

// w: the worktree of the selected row (a branch: the one that has it checked out).
branches_open_selected_worktree :: proc(app: ^App) {
	b := &app.branches
	if b.sel < 0 || b.sel >= len(b.rows) {
		return
	}
	r := b.rows[b.sel]
	b.opening = 0 // a worktree asked for before opens no more
	#partial switch r.kind {
	case .Worktree:
		branches_open_worktree(app, r.index)
	case .Branch:
		br := b.branches[r.index]
		if br.worktree < 0 {
			set_message(app, "branch %s is not checked out in a worktree; Enter shows its commits", br.name)
			return
		}
		branches_open_worktree(app, br.worktree, br.name)
	}
}

// Enter or w on worktree `i`: a missing, bare, or current one is not opened (as listed);
// another is read again on a worker first (branches_read_open), and opened as it is
// then (branches_take_open), only when it is still what was listed: the same review
// marker, and with `branch` (w on a branch) that branch checked out. Only the last
// Enter or w opens (Branches.opening).
@(private)
branches_open_worktree :: proc(app: ^App, i: int, branch := "") {
	b := &app.branches
	b.opening = 0
	if i < 0 || i >= len(b.worktrees) {
		return
	}
	w := b.worktrees[i]
	if w.bare || w.missing || w.current {
		branches_open_checked(app, w, "")
		return
	}
	j := branches_job(app, .Open)
	if j == nil {
		return
	}
	a := virtual.arena_allocator(&j.arena)
	j.path = strings.clone(w.path, a)
	j.want_branch = strings.clone(branch, a)
	j.want_review = w.review
	roots := make([]string, len(app.projects.window), a)
	for root, k in app.projects.window {
		roots[k] = strings.clone(root, a)
	}
	j.roots = roots
	b.open_seq += 1
	j.seq = b.open_seq
	b.opening = j.seq
	set_message(app, "%s: reading the worktree…", project_name(w.path))
	branches_job_start(app, j)
}

@(private)
branches_take_open :: proc(app: ^App, j: ^Branches_Job) {
	b := &app.branches
	if j.seq != b.opening {
		return // another action came since
	}
	b.opening = 0
	if len(j.worktrees) == 0 {
		set_message(app, "%s", j.why)
		return
	}
	w := j.worktrees[0]
	// The list follows what the read found.
	for &x in b.worktrees {
		if x.path == w.path && x.missing != w.missing {
			x.missing = w.missing
			b.rows_rev += 1
		}
	}
	branches_open_checked(app, w, j.main, j.session)
}

// Opens worktree `w` as read just now (`main`: the main worktree): an ordinary folder at
// its own top folder, or `session`, the project of this window already in it (the app
// does it: Branches.open); a PR review worktree zdit made through the review's own open
// path, at its pinned head.
@(private)
branches_open_checked :: proc(app: ^App, w: Branches_Worktree, main: string, session := "") {
	b := &app.branches
	name := project_name(w.path)
	switch {
	case w.bare:
		set_message(app, "%s is a bare repository: no files to open", name)
	case w.missing:
		set_message(app, "%s: Git lists this worktree, but its folder is gone; zdit does not open or prune it (git worktree prune clears it)", w.path)
	case w.current:
		set_message(app, "this project is in %s already", name)
	case w.review > 0 && len(w.review_why) > 0:
		set_message(app, "%s is the PR #%d review, but %s: open it from the PRs tab (Cmd-8, w)", name, w.review, w.review_why)
	case w.review > 0:
		m := w.marker
		parts := strings.split(m.repo, "/", context.temp_allocator)
		repo := Gh_Repo{host = parts[0], owner = parts[1], name = parts[2]}
		// The PR's title and address when the PRs tab lists it for the same repository;
		// else the review opens without them and reads GitHub itself.
		title, url: string
		if it, ok := prs_find(app, w.review); ok && app.prs.loaded && gh_repo_same(prs_list_repo(app), repo) {
			title, url = it.title, it.url
		}
		prs_ask(app, {kind = .Open, number = w.review, title = prs_clean_line(title), url = strings.clone(url), main = strings.clone(main), path = strings.clone(w.path), remote = strings.clone(m.remote), head = strings.clone(m.head), base = strings.clone(m.base), repo = gh_repo_clone(repo)})
	case:
		what := fmt.tprintf("branch %s", w.branch) if len(w.branch) > 0 else fmt.tprintf("detached at %s", prs_short(w.head))
		branches_open_free(&b.open)
		b.open = {dir = strings.clone(session if len(session) > 0 else w.path), note = fmt.aprintf("worktree %s (%s): Cmd-Shift-O switches projects, Cmd-7 lists the worktrees", name, what)}
	}
}

// ---------------------------------------------------------------- details

// A key's move: the item it reaches is described in the status bar.
@(private)
branches_move_describe :: proc(app: ^App, delta: int) {
	branches_move(app, delta)
	branches_describe(app)
}

// What the list's one row leaves out, for the selected item, in the status bar: a
// worktree's path, branch or detached commit, review, and status; a branch's tip, date,
// subject, upstream, and the worktree that has it checked out.
branches_describe :: proc(app: ^App) {
	b := &app.branches
	if b.sel < 0 || b.sel >= len(b.rows) {
		return
	}
	r := b.rows[b.sel]
	#partial switch r.kind {
	case .Worktree:
		w := b.worktrees[r.index]
		what: string
		switch {
		case w.bare:
			what = "bare repository"
		case len(w.branch) > 0:
			what = fmt.tprintf("branch %s", w.branch)
		case review_oid_ok(w.head):
			what = fmt.tprintf("detached at %s", prs_short(w.head))
		case:
			what = "no commits"
		}
		state: string
		switch {
		case w.missing:
			state = "folder gone; not opened or pruned"
		case w.bare:
		case w.status == .Changes:
			state = "local changes"
		case w.status == .Clean:
			state = "no local changes"
		case w.status == .Failed:
			state = "status not read (git failed)"
		case:
			state = "status not read yet"
		}
		review := ""
		if w.review > 0 {
			review = fmt.tprintf(" · PR #%d review%s", w.review, " (cannot resume here)" if len(w.review_why) > 0 else "")
		}
		set_message(app, "%s · %s%s%s%s · %s", branches_worktree_label(b, r.index), what, review, " · " if len(state) > 0 else "", state, project_display(w.path))
	case .Branch:
		br := b.branches[r.index]
		where_ := ""
		if br.worktree >= 0 {
			where_ = fmt.tprintf(" · in %s", project_display(b.worktrees[br.worktree].path))
		}
		up := ""
		if len(br.upstream) > 0 {
			up = fmt.tprintf(" · %s%s%s", br.upstream, " " if len(br.track) > 0 else "", br.track)
		}
		when_ := date_exact(br.date)
		if ago := date_relative(br.day, date_today(app)); len(ago) > 0 {
			when_ = fmt.tprintf("%s (%s)", when_, ago)
		}
		set_message(app, "%s %s · committed %s · %s%s%s", br.name, br.short, when_, br.subject, up, where_)
	}
}

// A worktree's name in the list: its folder's, with the folder above it when another
// listed worktree has the same name.
branches_worktree_label :: proc(b: ^Branches, i: int) -> string {
	w := b.worktrees[i]
	name := project_name(w.path)
	for x, k in b.worktrees {
		if k != i && project_name(x.path) == name {
			parent := strings.trim_right(w.path, "/")
			parent = parent[:max(strings.last_index_byte(parent, '/'), 0)]
			return fmt.tprintf("%s (%s)", name, project_name(parent))
		}
	}
	return name
}

// ---------------------------------------------------------------- keys

@(private)
branches_event :: proc(app: ^App, ev: Event) {
	b := &app.branches
	if b.q.kind == .Filter && b.q.typing {
		branches_filter_input(app, ev)
		return
	}
	filtering := b.q.kind == .Filter
	page := max(b.view_rows / 2 - 1, 1)
	switch e in ev {
	case rune:
		app.message = ""
		switch e {
		case 'j':
			branches_move_describe(app, 1)
		case 'k':
			branches_move_describe(app, -1)
		case 'G':
			branches_move_describe(app, len(b.rows))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case 'o', 'l':
			branches_activate(app)
		case 'w':
			branches_open_selected_worktree(app)
		case 'r':
			branches_refresh(app)
			set_message(app, "branches: reading Git again…")
		case '/':
			branches_filter_start(app)
		case 'q':
			if !filtering {
				hide_changes(app)
			}
		}
	case Key:
		#partial switch e {
		case .Escape:
			app.message = ""
			if filtering {
				branches_filter_cancel(app)
			} else {
				close_changes(app)
			}
		case .Enter, .Right:
			branches_activate(app)
		case .Up:
			branches_move_describe(app, -1)
		case .Down:
			branches_move_describe(app, 1)
		case .Page_Up, .Ctrl_U:
			branches_move_describe(app, -page)
		case .Page_Down, .Ctrl_D:
			branches_move_describe(app, page)
		case .Ctrl_O:
			if !filtering {
				jump_back(app)
				if app.doc != nil {
					app.mode = .Normal
				}
			}
		case .Ctrl_I:
			if !filtering {
				jump_forward(app)
				if app.doc != nil {
					app.mode = .Normal
				}
			}
		}
	}
}

// / : the filter's text gets the keyboard (kept text is edited).
@(private)
branches_filter_start :: proc(app: ^App) {
	b := &app.branches
	b.q.kind = .Filter
	b.q.typing = true
	set_message(app, "filter: type a name or path; Enter ends the typing, Esc: all worktrees and branches")
}

@(private)
branches_filter_cancel :: proc(app: ^App) {
	b := &app.branches
	key := branches_sel_key(app)
	clear(&b.q.text)
	clear(&b.q.lower)
	b.q.kind = .None
	b.q.typing = false
	branches_build_rows(app, key)
	set_message(app, "filter off: all worktrees and branches")
}

// How many items the filter keeps.
branches_matches :: proc(app: ^App) -> int {
	n := 0
	for r in app.branches.rows {
		n += 1 if branches_selectable(r) else 0
	}
	return n
}

@(private)
branches_filter_input :: proc(app: ^App, ev: Event) {
	b := &app.branches
	switch e in ev {
	case rune:
		if e >= 32 && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&b.q.text, ..buf[:n])
			branches_filter_changed(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			branches_filter_cancel(app)
		case .Backspace:
			if len(b.q.text) == 0 {
				branches_filter_cancel(app)
			} else {
				pop_rune(&b.q.text)
				branches_filter_changed(app)
			}
		case .Enter:
			text := string(b.q.text[:])
			switch {
			case len(text) == 0:
				branches_filter_cancel(app)
			case branches_matches(app) == 0:
				set_message(app, "filter %q: no match; change the text, or Esc", text)
			case:
				b.q.typing = false
				set_message(app, "filter %q: j / k move, Enter opens, / edits, Esc: all", text)
			}
		case .Down, .Ctrl_N:
			branches_move(app, 1)
		case .Up, .Ctrl_P:
			branches_move(app, -1)
		}
	}
}

@(private)
branches_filter_changed :: proc(app: ^App) {
	b := &app.branches
	clear(&b.q.lower)
	for c in b.q.text {
		append(&b.q.lower, lower_byte(c))
	}
	key := branches_sel_key(app)
	branches_build_rows(app, key)
	// The selection stays on a kept item; else the first one.
	if b.sel < len(b.rows) && !branches_selectable(b.rows[b.sel]) || len(key.name) > 0 && branches_sel_key(app).name != key.name {
		b.sel, b.scroll = 0, 0
		branches_move(app, 0)
	}
	n := branches_matches(app)
	text := string(b.q.text[:])
	switch {
	case len(text) == 0:
		set_message(app, "filter: type a name or path")
	case n == 0:
		set_message(app, "filter %q: no worktree or branch has it", text)
	case:
		set_message(app, "filter %q: %d", text, n)
	}
}

// The filter's label and count for the sidebar's last row (side_query_info).
@(private)
branches_query_info :: proc(app: ^App) -> (label, info: string, ok: bool) {
	q := &app.branches.q
	if q.kind != .Filter {
		return
	}
	text := string(q.text[:])
	label = fmt.tprintf("filter %q", text)
	n := branches_matches(app)
	switch {
	case len(text) == 0:
		info = "type"
	case n == 0:
		info = "no match"
	case:
		info = fmt.tprintf("%d", n)
	}
	return label, info, true
}
