package navcore

import "base:runtime"
import "core:hash"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// Git changes (the right sidebar, changes_pane.odin): staged hunks (index vs HEAD),
// unstaged hunks (working tree vs index), and untracked files, from `git diff -U0` and
// `git ls-files`. Read-only: git runs with --no-optional-locks and without index
// refresh, so it never writes the index. A background thread runs git; the sidebar
// shows the last result until the next one is complete. While the sidebar is shown it
// refreshes when files or the Git index change.
//
// Jumps go to the working tree. Unstaged hunks have working-tree line numbers. Staged
// hunks have index line numbers; they are moved past the unstaged hunks of the same file,
// and a staged hunk inside an unstaged hunk goes to that hunk (`exact` is false).

Change_Section :: enum u8 {
	Staged, // index vs HEAD
	Unstaged, // working tree vs index
	Untracked, // not in Git and not ignored
}

Change_Status :: enum u8 {
	Modified,
	Added,
	Deleted,
	Renamed,
	Copied,
	Conflict,
	Untracked,
}

Change_File :: struct {
	section:    Change_Section,
	status:     Change_Status,
	path:       string, // relative to the root; the new path of a rename
	old_path:   string, // source of a rename or copy, else ""
	binary:     bool,
	mode:       bool, // the file mode changed
	exists:     bool, // a file in the working tree, so it can be opened
	also:       bool, // the same path has changes in the other diff section
	added:      int, // lines
	removed:    int,
	first_hunk: int, // index into Changes_Result.hunks
	hunks:      int,
}

Change_Hunk :: struct {
	file:                 int,
	old_start, old_count: int,
	new_start, new_count: int, // new side of the diff: the index for staged hunks
	line:                 int, // 1-based working-tree line to jump to
	span:                 int, // working-tree lines from `line` that hold the added text (marked)
	exact:                bool, // false: a staged hunk under unstaged edits; `line` is near it
	text:                 string, // first added line, else first removed line
	removed_only:         bool, // no added lines: `text` is a removed line
	body:                 string, // the hunk's diff lines, with their '-' / '+' marks (inline_diff.odin)
	body_cut:             bool, // `body` stops early: the hunk was over MAX_HUNK_BODY, or the result over MAX_BODY_BYTES
}

Changes_Result :: struct {
	arena:       virtual.Arena, // owns every string and array below
	files:       [dynamic]Change_File,
	hunks:       [dynamic]Change_Hunk,
	files_in:    [Change_Section]int,
	hunks_in:    [Change_Section]int,
	error:       string,
	truncated:   bool, // stopped at a limit; some changes are not listed
	took_ms:     f64,
	body_bytes:  int, // bytes kept in hunk bodies
	head:        Git_Head, // what is checked out where the project is
}

// The checkout of the project's worktree, read with the changes (changes_collect): its
// HEAD file, so no Git command more. ok is false outside Git, or when HEAD names no
// branch file (a reftable repository).
Git_Head :: struct {
	branch:   string, // the checked-out branch's short name; "" when detached
	oid:      string, // detached: the commit
	worktree: string, // a linked worktree: its folder's name; "" for the main one
	git_dir:  string, // the worktree's Git folder, where HEAD is (absolute); "" outside Git
	ok:       bool,
}

MAX_CHANGE_FILES :: 5000
MAX_CHANGE_HUNKS :: 20_000
MAX_DIFF_BYTES :: 64 * 1024 * 1024
MAX_HUNK_TEXT :: 300
MAX_HUNK_BODY :: 64 * 1024 // bytes of one hunk's lines kept for the inline diff
MAX_BODY_BYTES :: 32 * 1024 * 1024 // and of all hunks of one result

CHANGES_NOT_GIT :: "not a Git repository (or git failed): no changes to show"

Change_Row_Kind :: enum u8 {
	Header, // section title, not selectable
	Folder,
	File,
	Hunk,
}

Change_Row :: struct {
	kind:    Change_Row_Kind,
	section: Change_Section,
	index:   int, // file or hunk index (a folder: its first file)
	depth:   int, // nesting under the section title
	path:    string, // folder or file path (a slice of the result's file path)
	label:   string, // what the row shows: the compact folder path, or the file name
	open:    bool, // a folder shows its contents; a file shows its hunks
}

// Lines of the last hunk jumped to, marked in the gutter while that document is shown.
// It keeps which hunk that was (`keys`), so each Git read that is taken checks it
// (change_mark_reconcile): the mark moves with its hunk, and goes when the hunk is gone
// (committed, staged, or reverted), also when the file itself did not change.
Change_Mark :: struct {
	doc:     ^Document,
	first:   int, // 0-based lines, inclusive
	last:    int,
	removed: bool, // lines were removed before `first`
	keys:    [2]Change_Key, // the hunks of the stop (a ]c stop: unstaged and staged)
	n_keys:  int,
	gen:     int, // Changes.result_gen of the read the mark was made from
}

// A hunk as Git described it, without its place: the section, its line counts, and a
// hash of its diff lines. Another hunk that only sits at the same lines is not it.
Change_Key :: struct {
	section:   Change_Section,
	old_count: int,
	new_count: int,
	body:      u64,
}

@(private)
Changes_Job :: struct {
	root:    string,
	result:  ^Changes_Result,
	done:    bool, // atomic
	quit:    bool, // atomic
	gen:     int, // Changes.refreshes when it started
	started: time.Tick,
	mutex:   sync.Mutex,
	git:     [4]Git_Run, // guarded by mutex
	worker:  ^thread.Thread,
	notify:  proc(),
}

Changes :: struct {
	result:    ^Changes_Result, // shown; nil until the first refresh is done
	job:       ^Changes_Job, // running refresh
	again:     bool, // refresh once more when `job` is done
	dirty:     bool, // files or the Git index changed since the last refresh
	shown:     bool, // the right sidebar is visible
	tab:       Sidebar_Tab, // Changes, History (history.odin), or PRs (prs.odin)
	cols:      int, // width in cells set by dragging the left edge (both tabs); 0: automatic
	rows:      [dynamic]Change_Row,
	sel:       int,
	scroll:    int,
	view_rows: int, // rows that fit in the sidebar, set by the UI
	rows_rev:  int, // bumped when the rows are rebuilt (a click must hit the rows drawn)
	by_path:   map[string]Path_Change, // the changed paths of `result` (keys in its arena)
	by_folder: map[string]Change_Kind, // the folders above them: the strongest change below (keys in its arena)
	toggled:   map[string]bool, // folders the user closed, files the user opened (owned keys)
	ret:       Mode, // where the focus was before the sidebar got it
	refreshes: int, // refreshes started (tests and diagnostics)
	result_gen: int, // `refreshes` when the refresh that made `result` started
	result_started: time.Tick, // when the refresh that made `result` started
	mark:      Change_Mark,
	peek:      Changes_Peek, // a hunk shown from the sidebar (changes_peek.odin)
	q:         Side_Query, // f and / (sidebar_query.odin)
	auto_arm:  bool, // a folder was opened: its first Git read shows the sidebar when it has changes (changes_auto_show_arm)
	auto_fit:  bool, // shown by that read, not yet laid out: the layout hides it again when it would cover the code
}

// True while git runs for the sidebar.
changes_loading :: proc(app: ^App) -> bool {
	return app.changes.job != nil
}

// Starts reading the Git changes in the background (once more later if a read runs).
changes_refresh :: proc(app: ^App) {
	c := &app.changes
	c.dirty = false
	if c.job != nil {
		c.again = true
		return
	}
	c.again = false
	c.refreshes += 1
	job := new(Changes_Job)
	job.root = strings.clone(app.root)
	job.gen = c.refreshes
	job.started = time.tick_now()
	job.notify = app.hl.notify
	job.result = new(Changes_Result)
	if virtual.arena_init_growing(&job.result.arena) != nil {
		job.result.error = "out of memory"
		sync.atomic_store(&job.done, true)
	} else {
		job.worker = thread.create_and_start_with_poly_data(job, changes_worker)
	}
	c.job = job
}

// Takes a finished refresh, and starts one when files changed while the sidebar is
// shown. Returns true when its content changed.
@(private)
changes_poll :: proc(app: ^App) -> bool {
	c := &app.changes
	git_changed := sync.atomic_exchange(&app.watcher.git_changed, false)
	head_changed := sync.atomic_exchange(&app.head_watch.changed, false)
	if git_changed || head_changed {
		c.dirty = true
		app.history.dirty = true // HEAD or a branch may have moved
		app.branches.dirty = true
		inline_invalidate(app) // staged and unstaged hunks may differ now
	}
	changed := false
	if c.job != nil && sync.atomic_load(&c.job.done) {
		job := c.job
		c.job = nil
		if job.worker != nil {
			thread.join(job.worker)
			thread.destroy(job.worker)
		}
		old := c.result
		c.result = job.result
		c.result_gen = job.gen
		c.result_started = job.started
		changes_build_rows(app, old)
		changes_index_paths(c)
		changes_result_destroy(old)
		changes_watch_head(app)
		delete(job.root)
		free(job)
		changed = true
		changes_auto_show(app)
		change_mark_reconcile(app)
		inline_after_read(app)
		diff_views_after_changes(app)
		if c.again && changes_wanted(app) {
			changes_refresh(app)
		}
	}
	// Hidden, the changes stay fresh once ]c used them (review.odin) or a file was
	// opened (its gutter marks, gutter.odin).
	if c.dirty && changes_wanted(app) {
		changes_refresh(app)
	}
	return changed
}

// Watches the worktree's HEAD file when the folder's watcher does not see it as
// .git/HEAD: a linked worktree, or a project at a subfolder (Head_Watch). A change of
// HEAD alone (git switch -c on the same commit) then reads the changes again, and with
// them the checkout (Git_Head).
@(private)
changes_watch_head :: proc(app: ^App) {
	dir := ""
	if r := app.changes.result; r != nil && app.watch_started && !app.lone && len(app.watcher.prefix) > 0 {
		if g := r.head.git_dir; len(g) > 0 && g != strings.concatenate({app.watcher.prefix, ".git"}, context.temp_allocator) {
			dir = g
		}
	}
	started := dir != app.head_watch.dir && len(dir) > 0
	head_watch_set(&app.head_watch, dir, app.hl.notify)
	if started {
		// HEAD may have changed while git ran, before the watch began: one file read.
		r := app.changes.result
		now := read_git_head(dir, "", "", context.temp_allocator)
		if now.ok != r.head.ok || now.branch != r.head.branch || now.oid != r.head.oid {
			sync.atomic_store(&app.head_watch.changed, true)
		}
	}
}

// Whether the Git changes must be kept fresh: the sidebar is shown, ]c used them, a file
// of the folder is shown (its gutter marks), or the folder tree is (its status colors).
@(private)
changes_wanted :: proc(app: ^App) -> bool {
	c := &app.changes
	if c.shown || app.review.follow {
		return true
	}
	if !app.gutter.follow {
		return false
	}
	return app.doc != nil && !app.doc.git_view || app.tree_shown
}

@(private)
changes_result_destroy :: proc(r: ^Changes_Result) {
	if r == nil {
		return
	}
	virtual.arena_destroy(&r.arena)
	free(r)
}

changes_stop :: proc(c: ^Changes) {
	if job := c.job; job != nil {
		sync.atomic_store(&job.quit, true)
		sync.mutex_lock(&job.mutex)
		for g in job.git {
			if g.running {
				_ = os.process_kill(g.process)
			}
		}
		sync.mutex_unlock(&job.mutex)
		if job.worker != nil {
			thread.join(job.worker)
			thread.destroy(job.worker)
		}
		changes_result_destroy(job.result)
		delete(job.root)
		free(job)
		c.job = nil
	}
	changes_result_destroy(c.result)
	c.result = nil
	delete(c.rows)
	delete(c.by_path)
	delete(c.by_folder)
	for k in c.toggled {
		delete(k)
	}
	delete(c.toggled)
	side_query_destroy(&c.q)
}

// Whether a file row can be opened in the working tree.
change_file_openable :: proc(f: Change_File) -> bool {
	return f.exists && f.status != .Deleted
}

// Opens the selected hunk at its working-tree line (a file opens at its first hunk, or
// at the top). Ctrl-O returns to where it was opened. A hunk shown from the sidebar
// (changes_peek.odin) ends first, so the jump starts from where the reader was.
@(private)
changes_open_row :: proc(app: ^App) {
	file, hunk, section, ok := changes_row_target(app)
	if !ok {
		return
	}
	changes_peek_end(app, true, keep = file.path)
	if app.doc != nil && app.doc.path == file.path {
		if app.doc.stale {
			reload_doc(app, app.doc)
		}
		push_jump(app)
	} else if !open_path(app, file.path) {
		return // open_path set the message
	}
	app.mode = .Normal
	change_place(app, app.doc, file, hunk, section)
}

// d: the selected file's diff view (diff_view.odin), at the selected hunk. Deleted and
// binary files open too: the view says what it can show.
@(private)
changes_open_diff :: proc(app: ^App) {
	c := &app.changes
	r := c.result
	if r == nil || c.sel >= len(c.rows) || c.rows[c.sel].kind == .Header || c.rows[c.sel].kind == .Folder {
		set_message(app, "d: select a file or a hunk to see its diff")
		return
	}
	row := c.rows[c.sel]
	hunk: ^Change_Hunk
	file: Change_File
	if row.kind == .Hunk {
		hunk = &r.hunks[row.index]
		file = r.files[hunk.file]
	} else {
		file = r.files[row.index]
		if file.hunks > 0 {
			hunk = &r.hunks[file.first_hunk]
		}
	}
	if row.kind == .File && file.status != .Conflict {
		if v, _ := diff_view_change(app, file); changes_peek_take(app, v) {
			return // its whole diff was shown from the sidebar: it stays, with the keyboard
		}
	}
	changes_peek_end(app, true)
	diff_view_open_change(app, file, hunk)
}

// The file and hunk of the selected row (a file row: its first hunk, or none); ok is
// false for a title or folder, and for a file that cannot be opened (with a message).
@(private)
changes_row_target :: proc(app: ^App) -> (file: Change_File, hunk: ^Change_Hunk, section: Change_Section, ok: bool) {
	c := &app.changes
	r := c.result
	if r == nil || c.sel >= len(c.rows) {
		return
	}
	row := c.rows[c.sel]
	if row.kind == .Header || row.kind == .Folder {
		return
	}
	section = row.section
	if row.kind == .Hunk {
		hunk = &r.hunks[row.index]
		file = r.files[hunk.file]
	} else {
		file = r.files[row.index]
		if file.hunks > 0 {
			hunk = &r.hunks[file.first_hunk]
		}
	}
	if !change_file_openable(file) {
		full := strings.concatenate({app.root, "/", file.path}, context.temp_allocator)
		switch {
		case file.status == .Deleted && file.exists:
			set_message(app, "%s: removed from Git in the index; the file on disk is untracked", file.path)
		case os.is_dir(full):
			set_message(app, "%s: a folder or submodule, nothing to open", file.path)
		case:
			set_message(app, "%s: deleted, nothing to open", file.path)
		}
		return
	}
	return file, hunk, section, true
}

// Puts the reader's cursor on `hunk` in `d` (the file's top without one), marks its
// lines, and says what it is.
@(private)
change_place :: proc(app: ^App, d: ^Document, file: Change_File, hunk: ^Change_Hunk, section: Change_Section) {
	c := &app.changes
	line := hunk.line if hunk != nil else 1
	app.view.cursor = 0 if d.binary else first_non_blank(d, clamp(line - 1, 0, line_count(d) - 1))
	app.view.want_col = visual_col(d, app.view.cursor)
	inline_follow(app, d, line)
	ensure_visible(app, true)
	c.mark = {}
	first := line_of(d, app.view.cursor)
	if hunk != nil && !d.binary {
		last := clamp(first + hunk.span - 1, first, line_count(d) - 1)
		c.mark = {doc = d, first = first, last = last, removed = hunk.new_count == 0, gen = c.result_gen}
		c.mark.keys[0] = change_key(section, hunk^)
		c.mark.n_keys = 1
	}
	what := "staged" if section == .Staged else "unstaged" if section == .Unstaged else "untracked"
	switch {
	case d.binary:
		set_message(app, "%s: %s binary file", file.path, what)
	case hunk == nil:
		set_message(app, "%s: %s file", file.path, what)
	case !hunk.exact:
		set_message(app, "%s:%d: %s hunk, near line (unstaged edits moved it)", file.path, first + 1, what)
	case hunk.new_count == 0:
		// A removal is anchored on the line before it, or on line 1 when it was at the top.
		side := "above" if hunk.new_start == 0 else "below"
		set_message(app, "%s:%d: %s hunk, %d %s removed %s", file.path, first + 1, what, hunk.old_count, "line" if hunk.old_count == 1 else "lines", side)
	case:
		set_message(app, "%s:%d: %s hunk, +%d -%d", file.path, first + 1, what, hunk.new_count, hunk.old_count)
	}
}

@(private)
change_key :: proc(section: Change_Section, h: Change_Hunk) -> Change_Key {
	hs := hash.fnv64a(transmute([]u8)h.body)
	hs = hash.fnv64a(transmute([]u8)h.text, hs)
	return {section, h.old_count, h.new_count, hs}
}

// The key of an untracked file: it is one hunk, the whole file.
@(private)
change_key_untracked :: proc() -> Change_Key {
	return {section = .Untracked}
}

// A Git read was taken: the mark follows its hunk to its new line, or goes when no hunk
// of the read is that hunk. Kept as it is when the read cannot tell: it failed, it was
// cut at a limit, or it is older than the mark.
@(private)
change_mark_reconcile :: proc(app: ^App) {
	c := &app.changes
	m := &c.mark
	r := c.result
	if m.doc == nil || r == nil || c.result_gen < m.gen || len(r.error) > 0 {
		return
	}
	d := m.doc
	best_line, best_span, best_removed, found := 0, 0, false, false
	best_exact := true
	for f in r.files {
		if f.path != d.path || f.status == .Deleted {
			continue
		}
		for k in m.keys[:m.n_keys] {
			if k.section != f.section {
				continue
			}
			if f.section == .Untracked {
				if !found {
					best_line, best_span, best_removed, best_exact, found = 1, max(f.added, 1), false, true, true
				}
				continue
			}
			for h in r.hunks[f.first_hunk:][:f.hunks] {
				if change_key(f.section, h) != k {
					continue
				}
				// Two equal hunks in one file: the one nearest the old mark.
				if !found || abs(h.line - (m.first + 1)) < abs(best_line - (m.first + 1)) {
					best_line, best_span, best_removed, best_exact, found = h.line, max(h.span, 1), h.new_count == 0, h.exact, true
				}
			}
		}
	}
	if !found {
		if !r.truncated {
			c.mark = {}
		}
		return
	}
	n := line_count(d)
	first := clamp(best_line - 1, 0, n - 1)
	last := first if !best_exact else clamp(first + best_span - 1, first, n - 1)
	m.first, m.last, m.removed = first, last, best_removed
	m.gen = c.result_gen
}

// The gutter mark for `d`, if the last changes jump was into it.
change_mark_for :: proc(app: ^App, d: ^Document) -> (first, last: int, removed, ok: bool) {
	m := app.changes.mark
	if m.doc == nil || m.doc != d || d != app.doc {
		return
	}
	return m.first, m.last, m.removed, true
}

// ---------------------------------------------------------------- worker

@(private)
changes_worker :: proc(job: ^Changes_Job) {
	context.allocator = runtime.heap_allocator()
	changes_collect(job, job.root, job.result)
	sync.atomic_store(&job.done, true)
	if job.notify != nil {
		job.notify()
	}
}

@(private)
DIFF_ARGS :: []string{"--no-color", "--no-ext-diff", "--no-textconv", "-U0", "--inter-hunk-context=0", "-M", "--relative", "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short"}

// Runs git in `root` and parses its output into `r` (allocated in r.arena).
@(private)
changes_collect :: proc(job: ^Changes_Job, root: string, r: ^Changes_Result) {
	t0 := time.tick_now()
	defer r.took_ms = time.duration_milliseconds(time.tick_since(t0))
	arena := virtual.arena_allocator(&r.arena)
	r.files = make([dynamic]Change_File, arena)
	r.hunks = make([dynamic]Change_Hunk, arena)
	// Read-only: --no-optional-locks alone does not stop `git diff` from rewriting the
	// index to refresh file stat data; diff.autoRefreshIndex=false does.
	base := []string{"git", "--no-optional-locks", "-c", "core.quotepath=off", "-c", "diff.autoRefreshIndex=false"}
	cmds: [4][dynamic]string
	for &c in cmds {
		c = make([dynamic]string, context.temp_allocator)
		append(&c, ..base)
	}
	append(&cmds[0], "diff", "--cached")
	append(&cmds[0], ..DIFF_ARGS)
	append(&cmds[1], "diff")
	append(&cmds[1], ..DIFF_ARGS)
	append(&cmds[2], "ls-files", "-z", "--others", "--exclude-standard")
	append(&cmds[3], "rev-parse", "--show-prefix", "--path-format=absolute", "--git-dir", "--git-common-dir", "--show-toplevel")
	// Started together: starting git took about 100 ms each on macOS (the /usr/bin/git shim).
	for &c, i in cmds {
		git_start(job, i, root, c[:])
	}
	outs: [4][]u8
	oks, cuts: [4]bool
	for i in 0 ..< 4 {
		outs[i], cuts[i], oks[i] = git_finish(job, i, 0 if i == 2 else '\n')
	}
	defer for o in outs {
		delete(o, runtime.heap_allocator())
	}
	if !oks[0] {
		r.error = CHANGES_NOT_GIT if !sync.atomic_load(&job.quit) else ""
		return
	}
	if !oks[1] {
		r.error = "git diff failed"
		return
	}
	staged, unstaged, others := outs[0], outs[1], outs[2]
	// The opened folder inside the repository ("sub/"): conflict diffs name paths from the top.
	where_ := strings.split(string(outs[3]), "\n", context.temp_allocator) if oks[3] else nil
	prefix := where_[0] if len(where_) > 0 else ""
	r.truncated = cuts[0] || cuts[1] || cuts[2]

	context.allocator = arena
	if len(where_) >= 4 {
		r.head = read_git_head(where_[1], where_[2], where_[3])
	}
	parse_diff(r, .Staged, string(staged), prefix)
	parse_diff(r, .Unstaged, string(unstaged), prefix)
	if !oks[2] {
		r.error = "git ls-files failed: untracked files are not listed"
	} else {
		for p in strings.split(string(others), "\x00", context.temp_allocator) {
			if len(p) == 0 {
				continue
			}
			if len(r.files) >= MAX_CHANGE_FILES {
				r.truncated = true
				break
			}
			append(&r.files, Change_File{section = .Untracked, status = .Untracked, path = strings.clone(p), first_hunk = len(r.hunks)})
		}
	}
	changes_finish(r, root)
}

// The checkout from the HEAD file of `git_dir` (copied with context.allocator); a
// worktree is linked when its Git folder is not the common one.
@(private)
read_git_head :: proc(git_dir, common_dir, top: string, allocator := context.allocator) -> (h: Git_Head) {
	context.allocator = allocator
	h.git_dir = strings.clone(git_dir)
	data, err := os.read_entire_file(join_path(git_dir, "HEAD"), context.temp_allocator)
	if err != nil {
		return
	}
	s := strings.trim_space(string(data))
	if strings.has_prefix(s, "ref: refs/heads/") {
		ref := s[len("ref: refs/heads/"):]
		if ref == ".invalid" {
			return // reftable: HEAD lives in the tables
		}
		h.branch = strings.clone(ref)
	} else if review_oid_ok(s) {
		h.oid = strings.clone(s)
	} else {
		return
	}
	if git_dir != common_dir {
		h.worktree = strings.clone(project_name(top))
	}
	h.ok = true
	return
}

// What the project has checked out, from the last changes read (Git_Head); ok is false
// before it, outside Git, or when it could not be read.
git_head :: proc(app: ^App) -> Git_Head {
	if r := app.changes.result; r != nil {
		return r.head
	}
	return {}
}

// Sets the jump lines, `exists`, `also`, and the per-section counts.
@(private)
changes_finish :: proc(r: ^Changes_Result, root: string) {
	for &f in r.files {
		r.files_in[f.section] += 1
		r.hunks_in[f.section] += f.hunks if f.status != .Deleted else 0
		full := join_path(root, f.path)
		f.exists = os.exists(full) && !os.is_dir(full)
	}
	for &f in r.files {
		if f.section == .Untracked {
			continue
		}
		other := find_change_file(r, .Unstaged if f.section == .Staged else .Staged, f.path)
		f.also = other != nil
		for &h in r.hunks[f.first_hunk:][:f.hunks] {
			// A removal is anchored on the line before it (git's new_start), or line 1.
			h.line = max(h.new_start, 1)
			h.span = max(h.new_count, 1)
			h.exact = true
			if f.section != .Staged {
				continue
			}
			if r.truncated {
				// The unstaged diff may be incomplete: the working-tree line is a guess.
				h.exact = false
				h.span = 1
			} else if other != nil {
				unstaged := r.hunks[other.first_hunk:][:other.hunks]
				h.line, h.exact = index_to_worktree(h.line, unstaged)
				// Mark the whole range only when it is still in one piece in the working tree.
				end, end_exact := index_to_worktree(h.new_start + h.new_count - 1, unstaged)
				if !h.exact || !end_exact || end - h.line != h.new_count - 1 {
					h.span = 1
				}
			}
		}
	}
}

@(private)
find_change_file :: proc(r: ^Changes_Result, section: Change_Section, path: string) -> ^Change_File {
	for &f in r.files {
		if f.section == section && f.path == path {
			return &f
		}
	}
	return nil
}

// Maps a 1-based index line to the working tree through the file's unstaged hunks
// (sorted, with index lines on their old side and working-tree lines on their new side).
// A line inside an unstaged hunk goes to the start of that hunk, and `exact` is false.
index_to_worktree :: proc(line: int, unstaged: []Change_Hunk) -> (wt: int, exact: bool) {
	shift := 0
	for u in unstaged {
		if u.old_count == 0 {
			// Lines inserted after index line u.old_start.
			if u.old_start < line {
				shift += u.new_count
				continue
			}
			break
		}
		if u.old_start + u.old_count <= line {
			shift += u.new_count - u.old_count
			continue
		}
		if u.old_start <= line {
			return max(u.new_start, 1), false
		}
		break
	}
	return max(line + shift, 1), true
}

@(private)
Git_Run :: struct {
	process: os.Process,
	pipe:    ^os.File, // read end of its stdout
	started: bool,
	running: bool, // started and not yet waited for
}

// Starts `cmd` in `root` as job.git[i], with stdout to a pipe. Stderr is discarded.
@(private)
git_start :: proc(job: ^Changes_Job, i: int, root: string, cmd: []string) {
	if sync.atomic_load(&job.quit) {
		return
	}
	rd, wr, perr := os.pipe()
	if perr != nil {
		return
	}
	process, serr := process_start({working_dir = root, command = cmd, stdout = wr})
	os.close(wr)
	if serr != nil {
		os.close(rd)
		return
	}
	sync.mutex_lock(&job.mutex)
	job.git[i] = {process, rd, true, true}
	if sync.atomic_load(&job.quit) {
		_ = os.process_kill(process) // changes_stop ran before the process was published
	}
	sync.mutex_unlock(&job.mutex)
}

// Reads the stdout of job.git[i] (heap allocator) and waits for it. `cut` is true when
// the output was longer than MAX_DIFF_BYTES and was cut after the last `sep`.
@(private)
git_finish :: proc(job: ^Changes_Job, i: int, sep: u8) -> (out: []u8, cut: bool, ok: bool) {
	g := job.git[i]
	if !g.started {
		return nil, false, false
	}
	defer os.close(g.pipe)
	buf := make([dynamic]u8, 0, 64 * 1024, runtime.heap_allocator())
	chunk: [64 * 1024]u8
	for {
		n, rerr := os.read(g.pipe, chunk[:])
		if n > 0 {
			if len(buf) + n > MAX_DIFF_BYTES {
				cut = true
				break
			}
			append(&buf, ..chunk[:n])
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	sync.mutex_lock(&job.mutex)
	job.git[i].running = false
	if cut {
		_ = os.process_kill(g.process)
	}
	sync.mutex_unlock(&job.mutex)
	state, werr := os.process_wait(g.process)
	if werr != nil || (!cut && (!state.exited || state.exit_code != 0)) {
		delete(buf)
		return nil, false, false
	}
	if cut {
		// Drop the last, partial entry.
		j := strings.last_index_byte(string(buf[:]), sep)
		resize(&buf, j + 1)
	}
	return buf[:], cut, true
}

// ---------------------------------------------------------------- diff parser

// Parses `git diff -U0 --relative` output into `r`, with combined diffs and "* Unmerged
// path" lines of conflicted files (unstaged section only). Combined diffs name paths
// from the top of the repository; `prefix` is the opened folder's path in it ("sub/").
// Allocates with context.allocator.
parse_diff :: proc(r: ^Changes_Result, section: Change_Section, text: string, prefix := "") {
	cur := -1 // file index
	in_hunk := false
	parents := 1
	hunk := -1
	cc := false // the current file is a combined diff
	body_from := -1 // offset in `text` of the current hunk's first line
	defer if body_from >= 0 {
		hunk_body_set(r, &r.hunks[hunk], text[body_from:])
	}
	rest := text
	for len(rest) > 0 {
		at := len(text) - len(rest)
		line: string
		if i := strings.index_byte(rest, '\n'); i >= 0 {
			line, rest = rest[:i], rest[i + 1:]
		} else {
			line, rest = rest, ""
		}
		// Body lines start with a mark (+, -, space, or a backslash); these lines end a hunk.
		if body_from >= 0 && (strings.has_prefix(line, "@@") || strings.has_prefix(line, "diff --") || strings.has_prefix(line, "* Unmerged path ")) {
			hunk_body_set(r, &r.hunks[hunk], text[body_from:at])
			body_from = -1
		}
		if strings.has_prefix(line, "* Unmerged path ") {
			// A conflict without a combined diff (for example modify/delete). In the staged
			// diff every conflict has this line; the unstaged section lists them once.
			cur = -1
			in_hunk = false
			p := unquote_path(line[len("* Unmerged path "):])
			if section == .Unstaged && find_change_file(r, section, p) == nil {
				if len(r.files) >= MAX_CHANGE_FILES {
					r.truncated = true
					return
				}
				append(&r.files, Change_File{section = section, status = .Conflict, path = p, first_hunk = len(r.hunks)})
			}
			continue
		}
		is_git := strings.has_prefix(line, "diff --git ")
		is_cc := strings.has_prefix(line, "diff --cc ") || strings.has_prefix(line, "diff --combined ")
		if is_git || is_cc {
			if len(r.files) >= MAX_CHANGE_FILES {
				r.truncated = true
				return
			}
			f := Change_File{section = section, first_hunk = len(r.hunks)}
			if is_git {
				_, b := parse_git_header_paths(line[len("diff --git "):])
				f.path = strings.clone(strip_prefix_slash(b, "b/"))
				parents = 1
			} else {
				p := line[strings.index_byte(line[5:], ' ') + 6:]
				f.path = strings.clone(strip_prefix_slash(unquote_path(p), prefix))
				f.status = .Conflict
				parents = 2
			}
			cc = is_cc
			append(&r.files, f)
			cur = len(r.files) - 1
			in_hunk = false
			hunk = -1
			continue
		}
		if cur < 0 {
			continue // "* Unmerged path" lines and anything before the first file
		}
		f := &r.files[cur]
		if strings.has_prefix(line, "@@") {
			os_, oc, ns, nc, n_at, ok := parse_hunk_header(line)
			if !ok {
				continue
			}
			if len(r.hunks) >= MAX_CHANGE_HUNKS {
				r.truncated = true
				return
			}
			parents = n_at - 1
			append(&r.hunks, Change_Hunk{file = cur, old_start = os_, old_count = oc, new_start = ns, new_count = nc, removed_only = true})
			hunk = len(r.hunks) - 1
			f.hunks += 1
			in_hunk = true
			body_from = len(text) - len(rest)
			continue
		}
		if in_hunk {
			if len(line) < parents || line[0] == '\\' {
				continue
			}
			marks := line[:parents]
			body := strings.trim_right(line[parents:], "\r")
			h := &r.hunks[hunk]
			if strings.contains_rune(marks, '+') {
				f.added += 1
				if h.removed_only {
					h.text = clip_text(body)
					h.removed_only = false
				}
			} else if strings.contains_rune(marks, '-') {
				f.removed += 1
				if h.removed_only && len(h.text) == 0 {
					h.text = clip_text(body)
				}
			}
			continue
		}
		// Extended header lines, before the first hunk of the file.
		switch {
		case strings.has_prefix(line, "new file mode"):
			f.status = .Added
		case strings.has_prefix(line, "deleted file mode"):
			f.status = .Deleted
		case strings.has_prefix(line, "old mode "):
			f.mode = true
		case strings.has_prefix(line, "rename from "):
			f.status = .Renamed
			f.old_path = unquote_path(line[len("rename from "):])
		case strings.has_prefix(line, "rename to "):
			f.path = unquote_path(line[len("rename to "):])
		case strings.has_prefix(line, "copy from "):
			f.status = .Copied
			f.old_path = unquote_path(line[len("copy from "):])
		case strings.has_prefix(line, "copy to "):
			f.path = unquote_path(line[len("copy to "):])
		case strings.has_prefix(line, "Binary files "):
			f.binary = true
		case strings.has_prefix(line, "+++ "):
			p := strings.trim_right(line[4:], "\t")
			if p != "/dev/null" {
				q := strip_prefix_slash(unquote_path(p), "b/")
				f.path = strings.clone(strip_prefix_slash(q, prefix) if cc else q)
			}
		}
	}
}

// Keeps the lines of a hunk (allocated with context.allocator), within MAX_HUNK_BODY
// and what is left of MAX_BODY_BYTES; a cut body ends after its last whole line.
@(private)
hunk_body_set :: proc(r: ^Changes_Result, h: ^Change_Hunk, body: string) {
	keep := min(len(body), MAX_HUNK_BODY, max(MAX_BODY_BYTES - r.body_bytes, 0))
	if keep < len(body) {
		h.body_cut = true
		keep = strings.last_index_byte(body[:keep], '\n') + 1
	}
	h.body = strings.clone(body[:keep])
	r.body_bytes += keep
}

@(private)
clip_text :: proc(s: string) -> string {
	if len(s) <= MAX_HUNK_TEXT {
		return strings.clone(s)
	}
	n := MAX_HUNK_TEXT
	for n > 0 && s[n] & 0xC0 == 0x80 {
		n -= 1 // not inside a UTF-8 sequence
	}
	return strings.clone(s[:n])
}

@(private)
strip_prefix_slash :: proc(s, prefix: string) -> string {
	return s[len(prefix):] if strings.has_prefix(s, prefix) else s
}

// "@@ -a[,b] +c[,d] @@" or a combined "@@@ -a,b -c,d +e,f @@@". Returns the first old
// range, the new range, and the number of '@' (parents + 1).
parse_hunk_header :: proc(line: string) -> (old_start, old_count, new_start, new_count, n_at: int, ok: bool) {
	for n_at < len(line) && line[n_at] == '@' {
		n_at += 1
	}
	if n_at < 2 {
		return
	}
	end := strings.index(line[n_at:], line[:n_at])
	if end < 0 {
		return
	}
	got_old, got_new := false, false
	for tok in strings.split(strings.trim_space(line[n_at:][:end]), " ", context.temp_allocator) {
		if len(tok) < 2 {
			continue
		}
		start, count, rok := parse_range(tok[1:])
		if !rok {
			return
		}
		if tok[0] == '-' && !got_old {
			old_start, old_count, got_old = start, count, true
		} else if tok[0] == '+' {
			new_start, new_count, got_new = start, count, true
		}
	}
	ok = got_old && got_new
	return
}

@(private)
parse_range :: proc(s: string) -> (start, count: int, ok: bool) {
	if i := strings.index_byte(s, ','); i >= 0 {
		a, ok1 := strconv.parse_int(s[:i], 10)
		b, ok2 := strconv.parse_int(s[i + 1:], 10)
		return a, b, ok1 && ok2
	}
	a, ok1 := strconv.parse_int(s, 10)
	return a, 1, ok1
}

// Paths of a "diff --git" header (after "diff --git "), with their "a/" and "b/".
// Used when no "+++", "rename to", or "copy to" line names the file (binary files and
// mode-only changes); then both paths are the same.
parse_git_header_paths :: proc(s: string) -> (a, b: string) {
	if strings.has_prefix(s, "\"") {
		qa, n := unquote_c(s)
		a = qa
		rest := strings.trim_left(s[n:], " ")
		b = rest
		if strings.has_prefix(rest, "\"") {
			b, _ = unquote_c(rest)
		}
		return
	}
	if i := strings.index(s, " \"b/"); i >= 0 {
		qb, _ := unquote_c(s[i + 1:])
		return s[:i], qb
	}
	// "a/P b/P": the same path twice.
	if lp := (len(s) - 5) / 2; len(s) >= 5 && (len(s) - 5) % 2 == 0 && strings.has_prefix(s, "a/") && s[2 + lp:][:3] == " b/" && s[2:][:lp] == s[5 + lp:] {
		return s[:2 + lp], s[3 + lp:]
	}
	if i := strings.last_index(s, " b/"); i >= 0 {
		return s[:i], s[i + 1:]
	}
	return s, s
}

// A path from a diff line: C-quoted when it starts with '"'.
@(private)
unquote_path :: proc(s: string) -> string {
	if strings.has_prefix(s, "\"") {
		q, _ := unquote_c(s)
		return q
	}
	return strings.clone(s)
}

// Decodes a C-quoted string as Git writes it ("a\tb\303\251"). Returns the text and the
// byte count used, including both quotes.
unquote_c :: proc(s: string) -> (text: string, used: int) {
	b := strings.builder_make()
	i := 1
	for i < len(s) {
		ch := s[i]
		if ch == '"' {
			return strings.to_string(b), i + 1
		}
		if ch != '\\' || i + 1 >= len(s) {
			strings.write_byte(&b, ch)
			i += 1
			continue
		}
		e := s[i + 1]
		i += 2
		switch e {
		case 'n':
			strings.write_byte(&b, '\n')
		case 't':
			strings.write_byte(&b, '\t')
		case 'r':
			strings.write_byte(&b, '\r')
		case 'a':
			strings.write_byte(&b, 7)
		case 'b':
			strings.write_byte(&b, 8)
		case 'f':
			strings.write_byte(&b, 12)
		case 'v':
			strings.write_byte(&b, 11)
		case '0' ..= '7':
			v := int(e - '0')
			for k := 0; k < 2 && i < len(s) && s[i] >= '0' && s[i] <= '7'; k += 1 {
				v = v * 8 + int(s[i] - '0')
				i += 1
			}
			strings.write_byte(&b, u8(v))
		case:
			strings.write_byte(&b, e)
		}
	}
	return strings.to_string(b), len(s)
}
