package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:unicode/utf8"

// The review of a PR review session (prs.odin's Prs_Review): its PRs tab lists the PR's
// changed files as a folder tree, with the viewer's viewed marks from GitHub, the inline
// threads per file, and the viewer's own pending review. A file opens in the diff view
// (pr_diff.odin): merge base of the pinned base and head → the pinned head, read from Git
// objects, Inline or Split (d s). Its threads show under their lines; a thread written
// on another version of the file (outdated) shows at the top of the diff.
//
// Reading never writes: opening the review reads the PR from GitHub and the diff from
// Git. A write happens only on an explicit key, one at a time:
//   - v (the files) or d v (a diff): the file's viewed mark on GitHub; v on a folder:
//     the marks of all its files (prr_toggle_viewed_dir);
//   - Ctrl-Enter on a diff line (or a v / V selection): the comment box; Ctrl-Enter in it
//     saves the comment as a draft of the viewer's pending review (GitHub shows it to no
//     one else until the review is submitted). On a thread: a reply, saved the same way;
//   - S (the files): the submit box; Tab picks Comment, Approve, or Request changes, and
//     Ctrl-Enter asks first (the app), then submits.
// A draft's lines are checked against the pinned diff (pr_anchor_check) before it is
// sent, and the GitHub service checks that the pending review is on the pinned head.
// Approve is refused when GitHub's PR head is newer than the reviewed one. A box's text
// stays when it is closed (Esc), when a save fails, and while the session is left; an
// unclear save (no answer, stopped) is sent again as a retry that finds the saved draft
// instead of making a second one. Nothing here discards a pending review, applies a
// suggestion, merges, or pushes.

Prr_Row_Kind :: enum u8 {
	Overview, // the PR's description and conversation
	Submit, // the submit box
	Note, // why there are no files (not selectable)
	Dir,
	File,
}

Prr_Row :: struct {
	kind:  Prr_Row_Kind,
	depth: int,
	file:  int, // File: index into Prr.files
	path:  string, // Dir: its path (a slice of a file's path)
	// Dir: its changed files (all depths, also in closed folders), of them viewed, and
	// changed since viewed (GitHub's DISMISSED).
	total, viewed, changed: int,
}

Prr_File :: struct {
	path:      string,
	old_path:  string, // a rename's path at the merge base
	status:    Pr_Diff_Status,
	additions: int,
	deletions: int,
	viewed:    Pr_Viewed,
	on_github: bool, // GitHub lists it (its viewed mark can be set)
	threads:   int, // inline threads, drafts included
	open:      int, // of them, not resolved
	drafts:    int, // the viewer's pending comments
}

Prr_Write :: enum u8 {
	None,
	Viewed,
	Comment,
	Reply,
	Submit,
}

Prr_Box :: enum u8 {
	None,
	Comment,
	Reply,
	Submit,
}

// The comment, reply, or submit box. Its strings are owned (heap).
Prr_Compose :: struct {
	kind:      Prr_Box,
	open:      bool, // shown, with the keyboard; closed, its text waits in Prr.drafts
	text:      [dynamic]u8,
	cur:       int,
	key:       string, // the drafts key: where it goes
	label:     string, // where it goes, for the box
	anchor:    Pr_Anchor,
	view:      string, // Comment: the diff view's key (its patch is the anchor's diff)
	thread_id: string, // Reply
	reply_to:  string,
	event:     Pr_Event, // Submit
	error:     string,
	retry:     bool, // the last save had no clear answer
	saving:    bool,
}

@(private)
Prr_Files_Job :: struct {
	root, base, head: string, // heap
	gen:        int,
	arena:      virtual.Arena,
	files:      [dynamic]Pr_Diff_File, // in arena
	merge_base: string, // in arena
	err:        string, // static
	done:       bool, // atomic
	worker:     ^thread.Thread,
	notify:     proc(),
}

Prr :: struct {
	read:         ^Pr_Job, // the PR being read
	detail_job:   ^Pr_Job, // owns detail
	detail:       Pr_Detail,
	loaded:       bool,
	error:        string, // owned: why the PR was not read
	reads:        int,
	gen:          int,
	stale:        [dynamic]^Pr_Job, // stopped reads, freed when they end
	files_job:    ^Prr_Files_Job,
	files_arena:  virtual.Arena,
	files:        [dynamic]Prr_File, // by path
	files_loaded: bool,
	files_error:  string, // static
	files_base:   string, // owned: the base the files were read for
	files_head:   string, // owned: the head the files were read for
	marks_head:   string, // owned: the pinned head whose files and marks were last read together
	rows:         [dynamic]Prr_Row,
	rows_rev:     int,
	sel:          int,
	sel_kind:     Prr_Row_Kind, // the selection, kept across reads of the files
	sel_path:     string, // owned
	scroll:       int,
	view_rows:    int,
	closed:       map[string]bool, // closed folders (owned keys)
	write:        ^Pr_Job,
	write_kind:   Prr_Write,
	write_path:   string, // owned: Viewed's file, or its folder ("dir/")
	write_paths:  [dynamic]string, // owned: the files the Viewed write is for
	write_viewed: bool,
	drafts:       map[string]string, // unsent box texts by where they go (owned)
	unclear:      map[string]bool, // of them, the ones whose last save had no clear answer (owned keys)
	compose:      Prr_Compose,
	asked:        Prr_Asked, // what the last submit question showed
	submit_unclear: bool, // a submit had no clear answer: check GitHub before another
	base_ref:     string, // owned: the PR's base branch when its files were first read
	retarget:     string, // owned: "" or how the base branch changed since (old → new)
}

// The submission a submit question showed: only that is sent after the yes.
Prr_Asked :: struct {
	on:      bool,
	event:   Pr_Event,
	body:    string, // owned
	pending: string, // owned: the pending review's id then
	head:    string, // owned
}

// One block of a thread in a diff view (diff_view.odin's comments): its lines, where it
// goes (line 0: at the top), and what a reply needs. Strings owned (heap).
Diff_Comment :: struct {
	side:      Diff_Side,
	line:      int, // 1-based line on `side`; 0: at the top (outdated, or on the file)
	lines:     []string,
	thread_id: string,
	reply_to:  string,
	can_reply: bool,
}

// ---------------------------------------------------------------- reading

// The PR's base commit the diff starts from: the review's (its marker), else GitHub's.
// (Moving to a newer head takes GitHub's: prr_base_github.)
prr_base_now :: proc(app: ^App) -> string {
	rv := &app.prs.review
	if review_oid_ok(rv.base) {
		return rv.base
	}
	if app.prs.rs.loaded && review_oid_ok(app.prs.rs.detail.base_oid) {
		return app.prs.rs.detail.base_oid
	}
	return ""
}

// GitHub's base commit of the PR when it is read, else the review's.
prr_base_github :: proc(app: ^App) -> string {
	if app.prs.rs.loaded && review_oid_ok(app.prs.rs.detail.base_oid) {
		return app.prs.rs.detail.base_oid
	}
	return app.prs.review.base
}

// Reads the PR (GitHub) and its changed files (Git) again. Reads only.
prr_load :: proc(app: ^App) {
	p := &app.prs
	rs := &p.rs
	if !p.review.on {
		return
	}
	rs.gen += 1
	rs.reads += 1
	if rs.read != nil {
		pr_job_stop(rs.read)
		append(&rs.stale, rs.read)
		rs.read = nil
	}
	if !p.source.gh {
		delete(rs.error)
		rs.error = strings.clone(PRS_NO_SOURCE)
	} else {
		rs.read = pr_job_start(app.root, p.review.repo, Pr_Detail_Request{p.review.number}, rs.gen, app.hl.notify, p.source.gh_exec, p.source.gh_data)
	}
	prr_files_start(app)
	prr_build_rows(app)
}

@(private)
prr_files_start :: proc(app: ^App) {
	rs := &app.prs.rs
	if rs.files_job != nil {
		return // prr_poll starts it again for the new generation
	}
	base := prr_base_now(app)
	if !review_oid_ok(base) {
		rs.files_error = "Reading the PR's base commit from GitHub…" if rs.read != nil else "GitHub gave no base commit for this PR."
		return
	}
	j := new(Prr_Files_Job)
	j.root = strings.clone(app.root)
	j.base = strings.clone(base)
	j.head = strings.clone(app.prs.review.pinned)
	j.gen = rs.gen
	j.notify = app.hl.notify
	j.worker = thread.create_and_start_with_poly_data(j, proc(j: ^Prr_Files_Job) {
		defer {
			sync.atomic_store(&j.done, true)
			if j.notify != nil {
				j.notify()
			}
		}
		if virtual.arena_init_growing(&j.arena) != nil {
			j.err = "out of memory"
			return
		}
		files, mb, err := pr_diff_files(j.root, j.base, j.head, virtual.arena_allocator(&j.arena))
		j.files, j.merge_base, j.err = files, mb, err
	})
	if j.worker == nil {
		j.err = "cannot start a thread"
		sync.atomic_store(&j.done, true)
	}
	rs.files_job = j
}

@(private)
prr_files_job_free :: proc(j: ^Prr_Files_Job) {
	if j.worker != nil {
		thread.join(j.worker)
		thread.destroy(j.worker)
	}
	virtual.arena_destroy(&j.arena)
	delete(j.root)
	delete(j.base)
	delete(j.head)
	free(j)
}

// Takes finished reads and writes. Returns true when the screen may change.
@(private)
prr_poll :: proc(app: ^App) -> bool {
	rs := &app.prs.rs
	changed := false
	for i := 0; i < len(rs.stale); {
		if pr_job_done(rs.stale[i]) {
			pr_job_free(rs.stale[i])
			ordered_remove(&rs.stale, i)
		} else {
			i += 1
		}
	}
	if j := rs.read; j != nil && pr_job_done(j) {
		rs.read = nil
		changed = true
		if j.gen != rs.gen {
			pr_job_free(j)
		} else if j.err.kind != .None {
			delete(rs.error)
			rs.error = strings.clone(j.err.message if len(j.err.message) > 0 else fmt.tprintf("GitHub: %v", j.err.kind))
			pr_job_free(j)
		} else if d, ok := j.result.(Pr_Detail); ok {
			delete(rs.error)
			rs.error = ""
			if rs.detail_job != nil {
				pr_job_free(rs.detail_job)
			}
			rs.detail_job = j
			rs.detail = d
			rs.loaded = true
			prr_detail_check(app)
			if rs.files_job == nil && !rs.files_loaded {
				prr_files_start(app)
			}
			prr_merge(app)
			prr_views_comments(app)
		} else {
			pr_job_free(j)
		}
		prr_build_rows(app)
	}
	if j := rs.files_job; j != nil && sync.atomic_load(&j.done) {
		rs.files_job = nil
		changed = true
		if j.gen == rs.gen {
			virtual.arena_destroy(&rs.files_arena)
			rs.files_arena = {}
			rs.files = {}
			rs.files_loaded = len(j.err) == 0
			rs.files_error = j.err
			delete(rs.files_base)
			rs.files_base = strings.clone(j.base)
			delete(rs.files_head)
			rs.files_head = strings.clone(j.head)
			if len(j.err) == 0 {
				rs.files_arena = j.arena
				j.arena = {}
				a := virtual.arena_allocator(&rs.files_arena)
				rs.files = make([dynamic]Prr_File, 0, len(j.files), a)
				for f in j.files {
					append(&rs.files, Prr_File{path = f.path, old_path = f.old_path, status = f.status})
				}
				slice.sort_by(rs.files[:], proc(x, y: Prr_File) -> bool {return x.path < y.path})
				prr_merge(app)
			}
			prr_build_rows(app)
			prr_files_job_free(j)
		} else {
			prr_files_job_free(j)
			prr_files_start(app) // the read of the newer generation
		}
	}
	if j := rs.write; j != nil && pr_job_done(j) {
		rs.write = nil
		changed = true
		prr_take_write(app, j)
		pr_job_free(j)
	}
	if changed {
		prr_marks_note(app)
	}
	return changed
}

// After the review moves to a newer head, once GitHub's marks and the files of that head
// are both read: what is left to review. GitHub keeps the mark of a file the new commits
// did not change, and dismisses (↻) the mark of one they changed; a new file has none.
@(private)
prr_marks_note :: proc(app: ^App) {
	rs := &app.prs.rs
	rv := &app.prs.review
	if !rs.loaded || !rs.files_loaded || rs.read != nil || rs.files_job != nil || rs.files_head != rv.pinned || rs.marks_head == rv.pinned {
		return
	}
	if len(rs.marks_head) == 0 {
		rs.marks_head = strings.clone(rv.pinned) // the first head: nothing to compare
		return
	}
	if rs.detail.head_oid != rv.pinned {
		return // GitHub's marks are of another head
	}
	delete(rs.marks_head)
	rs.marks_head = strings.clone(rv.pinned)
	kept, again, unviewed := 0, 0, 0
	for f in rs.files {
		switch f.viewed {
		case .Viewed:
			kept += 1
		case .Dismissed:
			again += 1
		case .Unviewed:
			unviewed += 1
		}
	}
	set_message(app, "PR #%d @%s: %d changed since you viewed them (↻), %d not viewed, %d still viewed (GitHub keeps the mark of a file the new commits did not change)", rv.number, prs_short(rv.pinned), again, unviewed, kept)
}

// GitHub's PR against the review: the same PR, and whether its head moved on.
@(private)
prr_detail_check :: proc(app: ^App) {
	rs := &app.prs.rs
	rv := &app.prs.review
	if rs.detail.number != rv.number {
		delete(rs.error)
		rs.error = fmt.aprintf("GitHub sent PR #%d for the review of #%d", rs.detail.number, rv.number)
		rs.loaded = false
		return
	}
	if len(rs.base_ref) == 0 {
		rs.base_ref = strings.clone(rs.detail.base_ref)
	} else if rs.base_ref != rs.detail.base_ref {
		delete(rs.retarget)
		rs.retarget = fmt.aprintf("the PR's base branch changed from %s to %s, so its diff on GitHub is not the one here: F fetches the new base and reads the files again", prs_clean_line(rs.base_ref, context.temp_allocator), prs_clean_line(rs.detail.base_ref, context.temp_allocator))
	}
	if review_oid_ok(rs.detail.head_oid) {
		// GitHub's answer is the newest one: the badge and Approve follow it.
		delete(rv.remote_head)
		rv.remote_head = strings.clone(rs.detail.head_oid)
	}
}

// GitHub's file list (viewed marks, counts) and threads into the files read from Git.
@(private)
prr_merge :: proc(app: ^App) {
	rs := &app.prs.rs
	if !rs.loaded {
		return
	}
	for &f in rs.files {
		f.on_github, f.viewed, f.additions, f.deletions = false, .Unviewed, 0, 0
		f.threads, f.open, f.drafts = 0, 0, 0
		for g in rs.detail.files {
			if g.path == f.path {
				f.on_github, f.viewed, f.additions, f.deletions = true, g.viewed, g.additions, g.deletions
			}
		}
		for t in rs.detail.threads {
			if t.path != f.path {
				continue
			}
			f.threads += 1
			f.open += 0 if t.resolved else 1
			for c in t.comments {
				f.drafts += 1 if c.pending else 0
			}
		}
	}
}

// ---------------------------------------------------------------- rows

// Whether `path` is inside folder `dir` (by whole path components: "a/b" holds "a/b/c",
// not "a/bc").
prr_under :: proc(path, dir: string) -> bool {
	return len(path) > len(dir) && path[len(dir)] == '/' && strings.has_prefix(path, dir)
}

@(private)
prr_hidden :: proc(rs: ^Prr, path: string) -> bool {
	for i := 0; i < len(path); i += 1 {
		if path[i] == '/' && rs.closed[path[:i]] {
			return true
		}
	}
	return false
}

@(private)
prr_build_rows :: proc(app: ^App) {
	rs := &app.prs.rs
	// The selection by kind and path (heap: the files' arena may be new now).
	keep := Prr_Row{kind = rs.sel_kind}
	keep_ok := len(rs.rows) > 0
	keep_path := strings.clone(rs.sel_path, context.temp_allocator)
	rs.rows_rev += 1
	clear(&rs.rows)
	append(&rs.rows, Prr_Row{kind = .Overview}, Prr_Row{kind = .Submit})
	if !rs.files_loaded {
		append(&rs.rows, Prr_Row{kind = .Note})
	} else if len(rs.files) == 0 {
		append(&rs.rows, Prr_Row{kind = .Note})
	}
	prev := ""
	for f, i in rs.files {
		slash := strings.last_index_byte(f.path, '/')
		dir := f.path[:slash] if slash > 0 else ""
		common := 0
		for k := 0; k <= min(len(prev), len(dir)); k += 1 {
			if (k == len(prev) || prev[k] == '/') && (k == len(dir) || dir[k] == '/') && prev[:k] == dir[:k] {
				common = k
			}
		}
		for k := common + 1; k <= len(dir); k += 1 {
			if k == len(dir) || dir[k] == '/' {
				sub := dir[:k]
				if !prr_hidden(rs, sub) {
					row := Prr_Row{kind = .Dir, depth = strings.count(sub, "/"), path = sub}
					for g in rs.files[i:] {
						if !prr_under(g.path, sub) {
							break // sorted by path: a folder's files are together
						}
						row.total += 1
						row.viewed += 1 if g.viewed == .Viewed else 0
						row.changed += 1 if g.viewed == .Dismissed else 0
					}
					append(&rs.rows, row)
				}
			}
		}
		if !prr_hidden(rs, f.path) {
			append(&rs.rows, Prr_Row{kind = .File, depth = strings.count(f.path, "/"), file = i, path = f.path})
		}
		prev = dir
	}
	rs.sel = 0
	if keep_ok {
		for r, i in rs.rows {
			if r.kind == keep.kind && (r.kind == .Overview || r.kind == .Submit || r.path == keep_path) {
				rs.sel = i
			}
		}
	}
	prr_move(app, 0)
}

@(private)
prr_selectable :: proc(r: Prr_Row) -> bool {
	return r.kind != .Note
}

prr_move :: proc(app: ^App, delta: int) {
	rs := &app.prs.rs
	n := len(rs.rows)
	if n == 0 {
		rs.sel, rs.scroll = 0, 0
		return
	}
	sel := clamp(rs.sel, 0, n - 1)
	step := 1 if delta >= 0 else -1
	for left := abs(delta); left > 0; {
		next := sel + step
		for next >= 0 && next < n && !prr_selectable(rs.rows[next]) {
			next += step
		}
		if next < 0 || next >= n {
			break
		}
		sel = next
		left -= 1
	}
	for !prr_selectable(rs.rows[sel]) && sel > 0 {
		sel -= 1
	}
	rs.sel = sel
	rs.sel_kind = rs.rows[sel].kind
	delete(rs.sel_path)
	rs.sel_path = strings.clone(rs.rows[sel].path)
	rows := max(rs.view_rows, 1)
	if sel < rs.scroll {
		rs.scroll = sel
	} else if sel >= rs.scroll + rows {
		rs.scroll = sel - rows + 1
	}
	rs.scroll = clamp(rs.scroll, 0, max(n - rows, 0))
}

prr_scroll :: proc(app: ^App, delta: int) {
	rs := &app.prs.rs
	rs.scroll = clamp(rs.scroll + delta, 0, max(len(rs.rows) - max(rs.view_rows, 1), 0))
}

@(private)
prr_set_rows :: proc(app: ^App, rows: int) {
	rs := &app.prs.rs
	if max(rows, 1) != rs.view_rows {
		rs.view_rows = max(rows, 1)
		prr_move(app, 0)
	}
}

prr_click :: proc(app: ^App, row: int) {
	rs := &app.prs.rs
	if row < 0 || row >= len(rs.rows) || !prr_selectable(rs.rows[row]) {
		return
	}
	focus_changes(app)
	rs.sel = row
	prr_move(app, 0)
	prr_open_row(app)
}

// The viewed files and all files, for the tab's title, and the files changed since
// they were viewed (GitHub's DISMISSED, not counted as viewed).
prr_progress :: proc(app: ^App) -> (viewed, total, changed: int) {
	for f in app.prs.rs.files {
		viewed += 1 if f.viewed == .Viewed else 0
		changed += 1 if f.viewed == .Dismissed else 0
	}
	return viewed, len(app.prs.rs.files), changed
}

// What the files' list says instead of files (the Note row).
prr_note :: proc(app: ^App) -> string {
	rs := &app.prs.rs
	switch {
	case rs.files_job != nil:
		return "Reading the changed files from Git…"
	case len(rs.files_error) > 0 && strings.contains(rs.files_error, "base commit"):
		return fmt.tprintf("%s F fetches it (asks first).", rs.files_error)
	case len(rs.files_error) > 0:
		return rs.files_error
	case rs.files_loaded && len(rs.files) == 0:
		return "No changed files between the merge base and the head."
	}
	return ""
}

// ---------------------------------------------------------------- keys

@(private)
prr_event :: proc(app: ^App, ev: Event) {
	rs := &app.prs.rs
	page := max(rs.view_rows / 2 - 1, 1)
	switch e in ev {
	case rune:
		app.message = ""
		switch e {
		case 'j':
			prr_move(app, 1)
		case 'k':
			prr_move(app, -1)
		case 'G':
			prr_move(app, len(rs.rows))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case 'o', 'l':
			prr_open_row(app)
		case 'h':
			prr_close_row(app)
		case 'v':
			if f, ok := prr_selected_file(app); ok {
				prr_toggle_viewed(app, f.path)
			} else if rs.sel >= 0 && rs.sel < len(rs.rows) && rs.rows[rs.sel].kind == .Dir {
				prr_toggle_viewed_dir(app, rs.rows[rs.sel].path)
			} else {
				set_message(app, "v: select a file or a folder to mark it viewed")
			}
		case 'S':
			prr_submit_open(app)
		case 'r':
			prr_load(app)
			set_message(app, "PR #%d: reading GitHub and Git again…", app.prs.review.number)
		case 'F':
			prr_fetch_base_request(app)
		case 'q':
			hide_changes(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			app.message = ""
			close_changes(app)
		case .Enter, .Right:
			prr_open_row(app)
		case .Left:
			prr_close_row(app)
		case .Up:
			prr_move(app, -1)
		case .Down:
			prr_move(app, 1)
		case .Page_Up, .Ctrl_U:
			prr_move(app, -page)
		case .Page_Down, .Ctrl_D:
			prr_move(app, page)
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

prr_selected_file :: proc(app: ^App) -> (Prr_File, bool) {
	rs := &app.prs.rs
	if rs.sel < 0 || rs.sel >= len(rs.rows) || rs.rows[rs.sel].kind != .File {
		return {}, false
	}
	return rs.files[rs.rows[rs.sel].file], true
}

// h: closes the folder, else goes to the folder above.
@(private)
prr_close_row :: proc(app: ^App) {
	rs := &app.prs.rs
	if rs.sel < 0 || rs.sel >= len(rs.rows) {
		return
	}
	row := rs.rows[rs.sel]
	if row.kind == .Dir && !rs.closed[row.path] {
		rs.closed[strings.clone(row.path)] = true
		prr_build_rows(app)
		return
	}
	if row.kind != .Dir && row.kind != .File {
		return
	}
	slash := strings.last_index_byte(row.path, '/')
	if slash <= 0 {
		return
	}
	parent := row.path[:slash]
	for r, i in rs.rows {
		if r.kind == .Dir && r.path == parent {
			rs.sel = i
			prr_move(app, 0)
		}
	}
}

// Enter: the overview, the submit box, a folder opened or closed, or a file's diff.
prr_open_row :: proc(app: ^App) {
	rs := &app.prs.rs
	if rs.sel < 0 || rs.sel >= len(rs.rows) {
		return
	}
	row := rs.rows[rs.sel]
	switch row.kind {
	case .Note:
	case .Overview:
		prr_show_overview(app)
	case .Submit:
		prr_submit_open(app)
	case .Dir:
		if rs.closed[row.path] {
			for k in rs.closed {
				if k == row.path {
					delete_key(&rs.closed, k)
					delete(k)
					break
				}
			}
		} else {
			rs.closed[strings.clone(row.path)] = true
		}
		prr_build_rows(app)
	case .File:
		prr_open_file(app, row.file)
	}
}

// The overview of the review's PR: its own read when there is one, else the one the
// session started on.
prr_show_overview :: proc(app: ^App) {
	p := &app.prs
	rs := &p.rs
	n := p.review.number
	if rs.loaded {
		b := strings.builder_make()
		prs_overview_text(&b, prs_detail_of(rs.detail, context.temp_allocator), true)
		prr_threads_text(&b, rs)
		prs_review_show_overview(app, n, strings.to_string(b))
		strings.builder_destroy(&b)
	} else if d, has := p.docs[n]; has {
		if d != app.doc {
			push_jump(app)
			switch_doc(app, d, d.last if d.has_last else View_State{})
		}
		app.mode = .Normal
	} else {
		set_message(app, "PR #%d: reading the PR from GitHub…", n)
		return
	}
	set_message(app, "PR #%d overview (read-only). Its files: Cmd-8", n)
}

// The inline threads in the overview, by file.
@(private)
prr_threads_text :: proc(b: ^strings.Builder, rs: ^Prr) {
	if len(rs.detail.threads) == 0 {
		return
	}
	ta := context.temp_allocator
	fmt.sbprintf(b, "## Review threads (%d)\n\n", len(rs.detail.threads))
	for t in rs.detail.threads {
		where_ := fmt.tprintf("`%s`", prs_code(t.path))
		if t.line > 0 {
			where_ = fmt.tprintf("`%s:%d`", prs_code(t.path), t.line)
		}
		state := "resolved" if t.resolved else "open"
		if t.outdated {
			state = fmt.tprintf("%s, outdated", state)
		}
		if t.pending {
			state = "your draft, not sent"
		}
		first := ""
		who := ""
		if len(t.comments) > 0 {
			c := t.comments[0]
			who = prs_clean_line(c.author, ta)
			body := strings.trim_space(c.body)
			if nl := strings.index_byte(body, '\n'); nl >= 0 {
				body = body[:nl]
			}
			first = prs_clean_line(body, ta)
			if utf8.rune_count(first) > 100 {
				first = fmt.tprintf("%s…", first[:utf8_prefix(first, 100)])
			}
		}
		fmt.sbprintf(b, "- %s · %s · @%s: %s (%d %s)\n", where_, state, who, first, len(t.comments), "comment" if len(t.comments) == 1 else "comments")
	}
	strings.write_string(b, "\n")
}

// Bytes of the first `n` characters of `s`.
@(private)
utf8_prefix :: proc(s: string, n: int) -> int {
	k := 0
	for _, i in s {
		if k == n {
			return i
		}
		k += 1
	}
	return len(s)
}

// Opens file `i`'s diff (merge base → the pinned head) with its threads.
prr_open_file :: proc(app: ^App, i: int) {
	rs := &app.prs.rs
	rv := &app.prs.review
	if i < 0 || i >= len(rs.files) {
		return
	}
	f := rs.files[i]
	v := pr_diff_open(app, {base = rs.files_base, head = rv.pinned, path = f.path, old_path = f.old_path})
	if v == nil {
		return
	}
	prr_view_comments(app, v)
	if v.loaded {
		set_message(app, "%s · PR #%d @%s · Ctrl-Enter comments · d v viewed · ] f next file", f.path, rv.number, prs_short(rv.pinned))
	}
}

// ] f, [ f in a diff: the next or previous changed file of the review.
prr_file_step :: proc(app: ^App, fwd: bool) {
	rs := &app.prs.rs
	if !app.prs.review.on {
		set_message(app, "] f: not a PR review (the PRs tab, Cmd-8, w opens one)")
		return
	}
	if len(rs.files) == 0 {
		set_message(app, "PR #%d: no changed files read yet", app.prs.review.number)
		return
	}
	at := -1
	if v := diff_view_shown(app); v != nil && v.src.pr {
		for f, i in rs.files {
			if f.path == v.src.path {
				at = i
			}
		}
	}
	next := 0
	if at >= 0 {
		next = (at + (1 if fwd else -1) + len(rs.files)) % len(rs.files)
	} else if !fwd {
		next = len(rs.files) - 1
	}
	for r, k in rs.rows {
		if r.kind == .File && r.file == next {
			rs.sel = k
			prr_move(app, 0)
		}
	}
	prr_open_file(app, next)
}

// ---------------------------------------------------------------- threads in diffs

@(private)
diff_comments_free :: proc(v: ^Diff_View) {
	for c in v.comments {
		for l in c.lines {
			delete(l)
		}
		delete(c.lines)
		delete(c.thread_id)
		delete(c.reply_to)
	}
	clear(&v.comments)
}

// The PR's threads of the shown file into a PR diff view of the review's head.
@(private)
prr_view_comments :: proc(app: ^App, v: ^Diff_View) {
	rs := &app.prs.rs
	rv := &app.prs.review
	diff_comments_free(v)
	if rs.loaded && v.src.pr && v.src.head == rv.pinned {
		head_same := rs.detail.head_oid == rv.pinned
		for t in rs.detail.threads {
			if t.path != v.src.path {
				continue
			}
			c := Diff_Comment {
				side      = .Old if t.side == .Left else .New,
				thread_id = strings.clone(t.id),
				can_reply = t.can_reply,
			}
			if len(t.comments) > 0 {
				c.reply_to = strings.clone(t.comments[0].id)
			}
			written_here := len(t.comments) > 0 && t.comments[0].original_commit == rv.pinned
			where_ := ""
			switch {
			case t.file_level:
				where_ = "on the file"
			case head_same && !t.outdated && t.line > 0:
				c.line = t.line
			case written_here && t.original_line > 0:
				c.line = t.original_line
			case:
				where_ = fmt.tprintf("outdated: written on %s, line %d", prs_short(t.comments[0].original_commit if len(t.comments) > 0 else ""), t.original_line)
			}
			c.lines = prr_thread_lines(t, where_)
			append(&v.comments, c)
		}
	}
	diff_view_rebuild(app, v, true)
}

// After a read of the PR: the threads of every open diff of the review.
@(private)
prr_views_comments :: proc(app: ^App) {
	for _, v in app.diff.views {
		if v.src.pr {
			prr_view_comments(app, v)
		}
	}
}

PRR_BODY_LINES :: 12 // lines of one comment shown in a diff; more are counted

// A thread as lines of the diff (heap).
@(private)
prr_thread_lines :: proc(t: Pr_Thread, where_: string) -> []string {
	ta := context.temp_allocator
	lines := make([dynamic]string)
	state := "resolved" if t.resolved else "open"
	if len(t.resolved_by) > 0 && t.resolved {
		state = fmt.tprintf("resolved by @%s", prs_clean_line(t.resolved_by, ta))
	}
	if t.pending {
		state = "your draft (pending review: only you see it until you submit)"
	}
	head := fmt.tprintf("┃ %s", state)
	if len(where_) > 0 {
		head = fmt.tprintf("%s · %s", head, where_)
	}
	if t.can_reply {
		head = fmt.tprintf("%s · Ctrl-Enter replies", head)
	}
	append(&lines, strings.clone(head))
	for c, k in t.comments {
		who := prs_clean_line(c.author, ta)
		mark := " · draft" if c.pending else ""
		append(&lines, fmt.aprintf("┃ %s@%s · %s%s", "↳ " if k > 0 else "", who if len(who) > 0 else "deleted account", prs_date(c.at), mark))
		body := strings.split_lines(strings.trim_right(c.body, "\r\n\t "), ta)
		for l, n in body {
			if n == PRR_BODY_LINES {
				append(&lines, fmt.aprintf("┃     … %d more lines (the overview has all of it)", len(body) - n))
				break
			}
			append(&lines, fmt.aprintf("┃     %s", prs_clean_line(l, ta)))
		}
	}
	return lines[:]
}

// ---------------------------------------------------------------- viewed

// v, d v: the file's viewed mark on GitHub, set or cleared (one write at a time).
prr_toggle_viewed :: proc(app: ^App, path: string) {
	rs := &app.prs.rs
	rv := &app.prs.review
	idx := -1
	for f, i in rs.files {
		if f.path == path {
			idx = i
		}
	}
	if prr_viewed_refused(app) {
		return
	}
	if idx < 0 || !rs.files[idx].on_github {
		set_message(app, "viewed: GitHub does not list %s in this PR", path)
		return
	}
	f := rs.files[idx]
	want := f.viewed != .Viewed
	rs.write = pr_job_start(app.root, rv.repo, Pr_Viewed_Request{pr_id = rs.detail.id, path = f.path, viewed = want, number = rv.number, head = rv.pinned}, rs.gen, app.hl.notify, app.prs.source.gh_exec, app.prs.source.gh_data)
	prr_write_viewed(rs, f.path, {f.path}, want)
	set_message(app, "%s: marking it %s on GitHub…", f.path, "viewed" if want else "not viewed")
}

// Why a viewed mark cannot be sent now (said), or false.
@(private)
prr_viewed_refused :: proc(app: ^App) -> bool {
	rs := &app.prs.rs
	rv := &app.prs.review
	switch {
	case !rv.on:
		set_message(app, "d v: not a PR review (the PRs tab, Cmd-8, w opens one)")
	case !app.prs.source.gh:
		set_message(app, "viewed: %s", PRS_NO_SOURCE)
	case !rs.loaded:
		set_message(app, "viewed: the PR is not read from GitHub yet (r reads it)")
	case rs.detail.head_oid != rv.pinned:
		set_message(app, "viewed: GitHub's PR head %s is newer than this review (%s); the mark would be for files you did not read. Move the review first (Cmd-P \"newer head\")", prs_short(rs.detail.head_oid), prs_short(rv.pinned))
	case len(rs.retarget) > 0:
		set_message(app, "viewed: %s", rs.retarget)
	case rs.write != nil:
		set_message(app, "viewed: another change is being sent to GitHub; wait for it")
	case:
		return false
	}
	return true
}

@(private)
prr_write_viewed :: proc(rs: ^Prr, label: string, paths: []string, want: bool) {
	rs.write_kind = .Viewed
	delete(rs.write_path)
	rs.write_path = strings.clone(label)
	for p in rs.write_paths {
		delete(p)
	}
	clear(&rs.write_paths)
	for p in paths {
		append(&rs.write_paths, strings.clone(p))
	}
	rs.write_viewed = want
}

// v on a folder: all its changed files (every depth, also in closed folders). When one
// of them is not viewed (or changed since viewed), the ones not viewed are marked
// viewed; when all are viewed, all are marked not viewed. Files GitHub does not list are
// left out. One request per PR_VIEWED_BATCH files.
prr_toggle_viewed_dir :: proc(app: ^App, dir: string) {
	rs := &app.prs.rs
	rv := &app.prs.review
	if prr_viewed_refused(app) {
		return
	}
	listed, viewed, missing := 0, 0, 0
	for f in rs.files {
		if !prr_under(f.path, dir) {
			continue
		}
		if !f.on_github {
			missing += 1
			continue
		}
		listed += 1
		viewed += 1 if f.viewed == .Viewed else 0
	}
	if listed == 0 {
		set_message(app, "viewed: GitHub lists no file of %s/ in this PR", dir)
		return
	}
	want := viewed < listed
	paths := make([dynamic]string, context.temp_allocator)
	for f in rs.files {
		if prr_under(f.path, dir) && f.on_github && (f.viewed != .Viewed) == want {
			append(&paths, f.path)
		}
	}
	rs.write = pr_job_start(app.root, rv.repo, Pr_Viewed_Paths_Request{pr_id = rs.detail.id, paths = paths[:], viewed = want, number = rv.number, head = rv.pinned}, rs.gen, app.hl.notify, app.prs.source.gh_exec, app.prs.source.gh_data)
	label := fmt.tprintf("%s/", dir)
	prr_write_viewed(rs, label, paths[:], want)
	skipped := fmt.tprintf("; %d not listed by GitHub, left as they are", missing) if missing > 0 else ""
	if want {
		set_message(app, "%s: marking %d %s viewed on GitHub (%d of %d viewed already%s)…", label, len(paths), "file" if len(paths) == 1 else "files", viewed, listed, skipped)
	} else {
		set_message(app, "%s: all %d %s viewed: marking %s not viewed on GitHub%s…", label, len(paths), "file" if len(paths) == 1 else "files", "it" if len(paths) == 1 else "them", skipped)
	}
}

// d v in a diff: its file.
prr_toggle_viewed_shown :: proc(app: ^App) {
	v := diff_view_shown(app)
	if v == nil || !v.src.pr || !app.prs.review.on {
		set_message(app, "d v: in a PR review's diff, marks the file viewed")
		return
	}
	if v.src.head != app.prs.review.pinned {
		set_message(app, "d v: this diff is of %s, the review is at %s now: open the file again", prs_short(v.src.head), prs_short(app.prs.review.pinned))
		return
	}
	prr_toggle_viewed(app, v.src.path)
}

// ---------------------------------------------------------------- the box

// Unsent box texts (the open box's too).
prr_unsent :: proc(app: ^App) -> int {
	rs := &app.prs.rs
	n := len(rs.drafts)
	if c := &rs.compose; c.kind != .None && len(strings.trim_space(string(c.text[:]))) > 0 {
		if _, kept := rs.drafts[c.key]; !kept {
			n += 1
		}
	}
	return n
}

@(private)
prr_compose_stash :: proc(rs: ^Prr) {
	c := &rs.compose
	if c.kind == .None {
		return
	}
	text := strings.trim_space(string(c.text[:]))
	prr_draft_forget(rs, c.key)
	if len(text) > 0 {
		rs.drafts[strings.clone(c.key)] = strings.clone(string(c.text[:]))
	}
	if c.retry {
		// Kept even without text: the next save of this place looks for it first.
		rs.unclear[strings.clone(c.key)] = true
	}
}

@(private)
prr_asked_clear :: proc(a: ^Prr_Asked) {
	delete(a.body)
	delete(a.pending)
	delete(a.head)
	a^ = {}
}

@(private)
prr_draft_forget :: proc(rs: ^Prr, key: string) {
	if _, has := rs.drafts[key]; has {
		k, v := delete_key(&rs.drafts, key)
		delete(k)
		delete(v)
	}
	if _, has := rs.unclear[key]; has {
		k, _ := delete_key(&rs.unclear, key)
		delete(k)
	}
}

@(private)
prr_compose_clear :: proc(c: ^Prr_Compose) {
	for s in ([]string{c.key, c.label, c.anchor.path, c.view, c.thread_id, c.reply_to, c.error}) {
		delete(s)
	}
	delete(c.text)
	c^ = {}
}

// Opens the box for `key`, with its unsent text when there is one.
@(private)
prr_compose_begin :: proc(app: ^App, kind: Prr_Box, key, label: string) -> ^Prr_Compose {
	rs := &app.prs.rs
	c := &rs.compose
	if c.kind != .None && c.key == key {
		c.open = true
		if !c.saving {
			prr_compose_error(c, "") // checked again on the next Ctrl-Enter
		}
		app.mode = .Normal
		return c
	}
	if c.saving {
		set_message(app, "the last box is being saved to GitHub; wait for it")
		return nil
	}
	prr_compose_stash(rs)
	prr_compose_clear(c)
	c.kind = kind
	c.open = true
	c.key = strings.clone(key)
	c.label = strings.clone(label)
	if text, has := rs.drafts[key]; has {
		append(&c.text, ..transmute([]u8)text)
		c.cur = len(c.text)
	}
	c.retry = rs.unclear[key]
	app.mode = .Normal
	visual_cancel(app)
	return c
}

// Ctrl-Enter in the reader: in a PR diff of this review, the comment box for the line (or
// the v / V selection's lines), or a reply on a thread. Returns false when the reader is
// not a PR diff (the inline assistant then).
prr_compose_from_diff :: proc(app: ^App) -> bool {
	v := diff_view_shown(app)
	if v == nil || !v.src.pr {
		return false
	}
	rv := &app.prs.review
	switch {
	case !rv.on:
		set_message(app, "comments: open the PR's review first (the PRs tab, Cmd-8, w)")
		return true
	case v.src.head != rv.pinned:
		set_message(app, "this diff is of %s, the review is at %s now: open the file again", prs_short(v.src.head), prs_short(rv.pinned))
		return true
	case !v.loaded || v.data.pr == nil || len(v.data.error) > 0:
		set_message(app, "comments: the diff is not read")
		return true
	}
	d := app.doc
	lo := line_of(d, app.view.cursor)
	hi := lo
	if s, e, ok := visual_range(app); ok {
		lo, hi = line_of(d, s), line_of(d, max(e - 1, s))
	}
	row := diff_row_at(v, hi)
	if row.kind == .Comment && row.note >= 0 && row.note < len(v.comments) {
		cm := v.comments[row.note]
		if !cm.can_reply || len(cm.reply_to) == 0 {
			set_message(app, "GitHub takes no reply from you on this thread")
			return true
		}
		label := "reply to the thread"
		if cm.line > 0 {
			label = fmt.tprintf("reply on %s:%d", v.src.path, cm.line)
		}
		c := prr_compose_begin(app, .Reply, fmt.tprintf("reply\x00%s", cm.thread_id), label)
		if c != nil && len(c.thread_id) == 0 {
			c.thread_id = strings.clone(cm.thread_id)
			c.reply_to = strings.clone(cm.reply_to)
		}
		return true
	}
	end_side := diff_row_side(row)
	end, eok := diff_view_side_line(v, hi, end_side)
	start_row := diff_row_at(v, lo)
	start_side := diff_row_side(start_row)
	start, sok := diff_view_side_line(v, lo, start_side)
	if !eok || !sok {
		set_message(app, "comments go on code lines of the diff (not on titles, notes, or hidden lines)")
		return true
	}
	a := Pr_Anchor{path = v.src.path, line = end, side = .Left if end_side == .Old else .Right}
	if lo != hi {
		a.start_line, a.start_side = start, .Left if start_side == .Old else .Right
	}
	if ok, why := pr_anchor_check(v.data.pr.patch, a); !ok {
		set_message(app, "no comment there: %s", why)
		return true
	}
	side_word := "base" if a.side == .Left else "head"
	label := fmt.tprintf("%s:%d (%s)", a.path, a.line, side_word)
	if a.start_line > 0 {
		label = fmt.tprintf("%s:%d-%d (%s)", a.path, a.start_line, a.line, side_word)
	}
	key := fmt.tprintf("line\x00%s\x00%v\x00%d\x00%v\x00%d", a.path, a.side, a.line, a.start_side, a.start_line)
	c := prr_compose_begin(app, .Comment, key, label)
	if c != nil && len(c.anchor.path) == 0 {
		c.anchor = a
		c.anchor.path = strings.clone(a.path)
		c.view = strings.clone(v.key)
	}
	return true
}

// S: the submit box (its summary; Tab picks how).
prr_submit_open :: proc(app: ^App) {
	if !app.prs.review.on {
		return
	}
	prr_compose_begin(app, .Submit, "submit", fmt.tprintf("review of PR #%d", app.prs.review.number))
}

// The reader line the open box goes under (-1: the code's bottom).
prr_compose_line :: proc(app: ^App) -> int {
	c := &app.prs.rs.compose
	v := diff_view_shown(app)
	if v == nil || c.kind == .Submit {
		return -1
	}
	switch c.kind {
	case .None, .Submit:
	case .Comment:
		if v.key != c.view {
			return -1
		}
		side := Diff_Side.Old if c.anchor.side == .Left else Diff_Side.New
		for _, i in v.rows {
			if n, ok := diff_view_side_line(v, i, side); ok && n == c.anchor.line && diff_row_side(v.rows[i]) == side {
				return i
			}
		}
	case .Reply:
		last := -1
		for row, i in v.rows {
			if row.kind == .Comment && row.note < len(v.comments) && v.comments[row.note].thread_id == c.thread_id {
				last = i
			}
		}
		return last
	}
	return -1
}

// Keys while the box is open. Returns true when it took the key (it takes every key).
prr_compose_event :: proc(app: ^App, ev: Event) -> bool {
	rs := &app.prs.rs
	c := &rs.compose
	if c.kind == .None || !c.open {
		return false
	}
	switch e in ev {
	case rune:
		if e < ' ' || c.saving {
			return true
		}
		buf, n := utf8.encode_rune(e)
		inject_at(&c.text, c.cur, ..buf[:n])
		c.cur += n
	case Key:
		#partial switch e {
		case .Escape:
			if c.saving && rs.write != nil {
				pr_job_stop(rs.write)
				c.retry = true
				set_message(app, "stopping the save: GitHub may have it already; Ctrl-Enter again checks before it saves")
				return true
			}
			c.open = false
			prr_compose_stash(rs)
			if len(strings.trim_space(string(c.text[:]))) > 0 {
				set_message(app, "the %s stays unsent; Ctrl-Enter there opens it again", "summary" if c.kind == .Submit else "comment")
			} else {
				set_message(app, "box closed: nothing sent")
			}
		case .Enter:
			if !c.saving {
				inject_at(&c.text, c.cur, '\n')
				c.cur += 1
			}
		case .Backspace:
			if c.cur > 0 && !c.saving {
				from := prev_cp(c.text[:], c.cur)
				remove_range(&c.text, from, c.cur)
				c.cur = from
			}
		case .Delete:
			if c.cur < len(c.text) && !c.saving {
				remove_range(&c.text, c.cur, next_cp(c.text[:], c.cur))
			}
		case .Left:
			c.cur = prev_cp(c.text[:], c.cur)
		case .Right:
			c.cur = next_cp(c.text[:], c.cur)
		case .Up, .Down:
			ls := c.cur
			for ls > 0 && c.text[ls - 1] != '\n' {
				ls -= 1
			}
			col := utf8.rune_count(c.text[ls:c.cur])
			target := -1
			if e == .Up && ls > 0 {
				target = ls - 1
				for target > 0 && c.text[target - 1] != '\n' {
					target -= 1
				}
			} else if e == .Down {
				le := c.cur
				for le < len(c.text) && c.text[le] != '\n' {
					le += 1
				}
				if le < len(c.text) {
					target = le + 1
				}
			}
			if target >= 0 {
				p := target
				for k := 0; k < col && p < len(c.text) && c.text[p] != '\n'; k += 1 {
					p = next_cp(c.text[:], p)
				}
				c.cur = p
			}
		case .Tab:
			if c.kind == .Submit && !c.saving {
				c.event = Pr_Event((int(c.event) + 1) % len(Pr_Event))
			}
		case .Assist:
			prr_compose_send(app)
		}
	}
	return true
}

// Cmd-V in the open box: the clipboard's text at the cursor. False when no box is open.
prr_compose_paste :: proc(app: ^App) -> bool {
	c := &app.prs.rs.compose
	if c.kind == .None || !c.open {
		return false
	}
	if c.saving {
		return true
	}
	if text, ok := edit_clipboard(app); ok {
		clean := strings.builder_make(context.temp_allocator)
		for r in text {
			if r == '\n' || r == '\t' || prs_rune_ok(r) {
				strings.write_rune(&clean, r)
			}
		}
		inject_at(&c.text, c.cur, ..clean.buf[:])
		c.cur += len(clean.buf)
	}
	return true
}

@(private)
prr_compose_error :: proc(c: ^Prr_Compose, msg: string) {
	delete(c.error)
	c.error = strings.clone(msg)
}

PRR_EVENT_NAMES := [Pr_Event]string {
	.Comment         = "Comment",
	.Approve         = "Approve",
	.Request_Changes = "Request changes",
}

// Ctrl-Enter in the box: a draft or a reply saved to the pending review, or the submit
// question.
@(private)
prr_compose_send :: proc(app: ^App) {
	rs := &app.prs.rs
	rv := &app.prs.review
	c := &rs.compose
	body := string(c.text[:])
	switch {
	case c.saving:
		return
	case !app.prs.source.gh:
		prr_compose_error(c, PRS_NO_SOURCE)
		return
	case rs.write != nil:
		prr_compose_error(c, "another change is being sent to GitHub; wait for it")
		return
	case !rs.loaded:
		prr_compose_error(c, "the PR is not read from GitHub yet (r in the PRs tab reads it)")
		return
	}
	if c.kind == .Submit {
		if rs.submit_unclear {
			if rs.read != nil {
				prr_compose_error(c, "reading the PR again to see whether the last submit arrived…")
				return
			}
			rs.submit_unclear = false
			for post in rs.detail.conversation {
				if post.kind == .Review && post.mine && post.commit == rv.pinned {
					prr_compose_error(c, fmt.tprintf("GitHub has a review of yours on this commit (%s, %s): the last submit may have arrived. Check the PR; Ctrl-Enter again submits anyway", strings.to_lower(post.state, context.temp_allocator), prs_date(post.at)))
					return
				}
			}
		}
		if why := prr_submit_check(app, c.event, body); len(why) > 0 {
			prr_compose_error(c, why)
			return
		}
		prr_asked_clear(&rs.asked)
		rs.asked = {on = true, event = c.event, body = strings.clone(body), pending = strings.clone(rs.detail.pending.id), head = strings.clone(rv.pinned)}
		prs_ask(app, {kind = .Submit, number = rv.number, head = strings.clone(rv.pinned), info = strings.clone(prr_submit_info(app)), yes = strings.clone(PRR_EVENT_NAMES[c.event])})
		return
	}
	if len(strings.trim_space(body)) == 0 {
		prr_compose_error(c, "the comment is empty")
		return
	}
	if len(rs.retarget) > 0 {
		prr_compose_error(c, rs.retarget)
		return
	}
	if p := rs.detail.pending; len(p.id) > 0 && p.commit != rv.pinned {
		prr_compose_error(c, fmt.tprintf("your pending review on GitHub is on commit %s, and this review is at %s: submit or discard it on GitHub first, or move the review to that head", prs_short(p.commit), prs_short(rv.pinned)))
		return
	}
	switch c.kind {
	case .None, .Submit:
	case .Comment:
		v, found := app.diff.views[c.view]
		if !found || !v.loaded || v.data.pr == nil || v.src.head != rv.pinned {
			prr_compose_error(c, "the diff this comment is on is not open at the review's head any more: open the file again")
			return
		}
		if ok, why := pr_anchor_check(v.data.pr.patch, c.anchor); !ok {
			prr_compose_error(c, fmt.tprintf("not saved: %s", why))
			return
		}
		rs.write = pr_job_start(app.root, rv.repo, Pr_Comment_Request{number = rv.number, head = rv.pinned, anchor = c.anchor, body = body, patch = v.data.pr.patch, retry = c.retry}, rs.gen, app.hl.notify, app.prs.source.gh_exec, app.prs.source.gh_data)
		rs.write_kind = .Comment
	case .Reply:
		rs.write = pr_job_start(app.root, rv.repo, Pr_Reply_Request{number = rv.number, head = rv.pinned, thread_id = c.thread_id, reply_to = c.reply_to, body = body, retry = c.retry}, rs.gen, app.hl.notify, app.prs.source.gh_exec, app.prs.source.gh_data)
		rs.write_kind = .Reply
	}
	c.saving = true
	prr_compose_error(c, "")
	set_message(app, "saving to your pending review on GitHub (it is not sent to anyone)…")
}

// Why the review cannot be submitted as `event` with `body`; "" when it can.
prr_submit_check :: proc(app: ^App, event: Pr_Event, body: string) -> string {
	rs := &app.prs.rs
	rv := &app.prs.review
	d := &rs.detail
	switch {
	case !rs.loaded:
		return "the PR is not read from GitHub yet"
	case len(rs.retarget) > 0:
		return rs.retarget
	case d.state != "OPEN":
		return fmt.tprintf("the PR is %s", strings.to_lower(d.state, context.temp_allocator))
	case event != .Comment && d.mine:
		return "GitHub takes only Comment on your own PR"
	case event == .Approve && (d.head_oid != rv.pinned || (review_oid_ok(rv.remote_head) && rv.remote_head != rv.pinned)):
		newer := d.head_oid if d.head_oid != rv.pinned else rv.remote_head
		return fmt.tprintf("the PR has newer commits (%s) than this review (%s): approving would approve code you did not read. Move the review there first (Cmd-P \"newer head\")", prs_short(newer), prs_short(rv.pinned))
	case len(d.pending.id) > 0 && d.pending.commit != rv.pinned:
		return fmt.tprintf("your pending review is on commit %s, not on this review's %s", prs_short(d.pending.commit), prs_short(rv.pinned))
	case event != .Approve && len(strings.trim_space(body)) == 0 && d.pending.comments == 0:
		return "write a summary: a Comment or Request changes review without inline comments needs one"
	}
	return ""
}

// What the submit question says.
@(private)
prr_submit_info :: proc(app: ^App) -> string {
	rs := &app.prs.rs
	rv := &app.prs.review
	c := &rs.compose
	drafts := rs.detail.pending.comments
	summary := "no summary"
	if len(strings.trim_space(string(c.text[:]))) > 0 {
		summary = "your summary"
	}
	return fmt.tprintf("GitHub gets your review of PR #%d at %s as %s, with %s and %d inline %s from your pending review. Everyone on the PR sees it; it cannot be taken back from zdit.", rv.number, prs_short(rv.pinned), PRR_EVENT_NAMES[c.event], summary, drafts, "comment" if drafts == 1 else "comments")
}

// After the user's yes: submits (the checks run again first).
prr_submit_confirmed :: proc(app: ^App) {
	rs := &app.prs.rs
	rv := &app.prs.review
	c := &rs.compose
	if c.kind != .Submit {
		return
	}
	asked := rs.asked
	rs.asked = {}
	defer prr_asked_clear(&asked)
	body := string(c.text[:])
	if !asked.on || asked.event != c.event || asked.body != body || asked.pending != rs.detail.pending.id || asked.head != rv.pinned {
		prr_compose_error(c, "the review changed after the question (its kind, text, or drafts): nothing sent; Ctrl-Enter asks again")
		return
	}
	if why := prr_submit_check(app, asked.event, asked.body); len(why) > 0 {
		prr_compose_error(c, why)
		return
	}
	if rs.write != nil {
		prr_compose_error(c, "another change is being sent to GitHub; wait for it")
		return
	}
	rs.write = pr_job_start(app.root, rv.repo, Pr_Submit_Request{number = rv.number, head = asked.head, event = asked.event, body = asked.body, pending_id = asked.pending}, rs.gen, app.hl.notify, app.prs.source.gh_exec, app.prs.source.gh_data)
	rs.write_kind = .Submit
	c.saving = true
	prr_compose_error(c, "")
	set_message(app, "PR #%d: submitting your review as %s…", rv.number, PRR_EVENT_NAMES[c.event])
}

// A box's save that had an answer: whether it is unclear if GitHub has it.
@(private)
prr_unclear :: proc(k: Gh_Error_Kind) -> bool {
	#partial switch k {
	case .Network, .Stopped, .Bad_Reply, .Api:
		return true
	}
	return false
}

@(private)
prr_take_write :: proc(app: ^App, j: ^Pr_Job) {
	rs := &app.prs.rs
	c := &rs.compose
	kind := rs.write_kind
	rs.write_kind = .None
	msg := j.err.message if len(j.err.message) > 0 else fmt.tprintf("GitHub: %v", j.err.kind)
	switch kind {
	case .None:
	case .Viewed:
		sent := len(rs.write_paths) if j.err.kind == .None else 0
		if d, ok := j.result.(Pr_Viewed_Done); ok {
			sent = d.sent
		}
		sent = clamp(sent, 0, len(rs.write_paths))
		mark := Pr_Viewed.Viewed if rs.write_viewed else .Unviewed
		for p in rs.write_paths[:sent] {
			for &f in rs.files {
				if f.path == p {
					f.viewed = mark
				}
			}
			if rs.detail_job != nil {
				for &g in rs.detail.files {
					if g.path == p {
						g.viewed = mark
					}
				}
			}
		}
		prr_build_rows(app)
		n, total, _ := prr_progress(app)
		what := "marked viewed" if rs.write_viewed else "no longer viewed"
		switch {
		case j.err.kind == .None && len(rs.write_paths) == 1 && rs.write_paths[0] == rs.write_path:
			set_message(app, "%s %s on GitHub (%d of %d viewed)", rs.write_path, what, n, total)
		case j.err.kind == .None:
			set_message(app, "%s: %d %s %s on GitHub (%d of %d viewed)", rs.write_path, sent, "file" if sent == 1 else "files", what, n, total)
		case len(rs.write_paths) == 1:
			set_message(app, "%s: viewed mark not changed: %s", rs.write_path, prs_clean_line(msg, context.temp_allocator))
		case:
			set_message(app, "%s: %d of %d files %s, then: %s. Reading GitHub's marks again", rs.write_path, sent, len(rs.write_paths), what, prs_clean_line(msg, context.temp_allocator))
		}
		switch {
		case j.gen != rs.gen:
			prr_load(app) // the PR was read again meanwhile: GitHub's marks are the ones that count
		case j.err.kind != .None && len(rs.write_paths) > 1:
			prr_load(app) // a failed batch may be partly done: GitHub's marks say which
		}
	case .Comment, .Reply, .Submit:
		c.saving = false
		if j.err.kind != .None {
			c.retry = kind != .Submit && prr_unclear(j.err.kind)
			if kind == .Submit && prr_unclear(j.err.kind) {
				rs.submit_unclear = true
				prr_load(app) // what GitHub has now: the next Ctrl-Enter checks it
			}
			prr_compose_error(c, prs_clean_line(msg, context.temp_allocator))
			set_message(app, "not saved: %s", prs_clean_line(msg, context.temp_allocator))
			if j.err.kind == .Stale {
				prr_load(app)
			}
			return
		}
		prr_draft_forget(rs, c.key)
		prr_compose_clear(c)
		switch kind {
		case .None, .Viewed:
		case .Comment, .Reply:
			s, _ := j.result.(Pr_Saved)
			note := ""
			switch {
			case s.duplicate:
				note = " (it was saved before; no second copy)"
			case s.head_moved:
				note = " (the PR has newer commits than this review)"
			}
			set_message(app, "saved to your pending review: only you see it until you submit (S in the files)%s", note)
		case .Submit:
			s, _ := j.result.(Pr_Submitted)
			set_message(app, "review submitted (%s) %s", strings.to_lower(s.state, context.temp_allocator), prs_clean_line(s.url, context.temp_allocator))
		}
		prr_load(app) // the new drafts and threads (a read)
	}
}

// ---------------------------------------------------------------- the base commit

// F: fetch the PR's base commit, after the app asks.
prr_fetch_base_request :: proc(app: ^App) {
	rs := &app.prs.rs
	rv := &app.prs.review
	base := rs.detail.base_oid if rs.loaded && review_oid_ok(rs.detail.base_oid) else rv.base
	switch {
	case !review_oid_ok(base):
		set_message(app, "F: GitHub gave no base commit for PR #%d yet (r reads it again)", rv.number)
		return
	case rs.files_loaded && rs.files_base == base && len(rs.retarget) == 0:
		set_message(app, "F: the base commit %s is here already", prs_short(base))
		return
	case len(app.prs.busy) > 0:
		set_message(app, "review: %s; wait for it", app.prs.busy)
		return
	}
	prs_ask(app, {kind = .Fetch_Base, number = rv.number, main = strings.clone(rv.main), path = strings.clone(rv.path), remote = strings.clone(rv.remote), base = strings.clone(base)})
}

// After the user's yes.
prs_review_fetch_base :: proc(app: ^App, r: Prs_Request) {
	j := prs_job(app, .Fetch_Base, r.main)
	if j == nil {
		return
	}
	a := virtual.arena_allocator(&j.arena)
	j.number = r.number
	j.base = strings.clone(r.base, a)
	j.plan = plan_clone({number = r.number, main = r.main, path = r.path, remote = r.remote, at = .Ours}, a)
	app.prs.busy = "fetching the PR's base commit"
	set_message(app, "PR #%d: fetching the base commit %s from %s…", r.number, prs_short(r.base), r.remote)
	prs_job_start(app, j)
}

@(private)
prr_take_fetch_base :: proc(app: ^App, j: ^Prs_Job) {
	rv := &app.prs.review
	if len(j.why) > 0 {
		set_message(app, "PR #%d: base commit not fetched: %s", j.number, prs_clean_line(j.why, context.temp_allocator))
		return
	}
	if rv.on && rv.number == j.number {
		delete(rv.base)
		rv.base = strings.clone(j.base)
		rs := &app.prs.rs
		delete(rs.base_ref) // the next read of the PR is the new start
		delete(rs.retarget)
		rs.base_ref, rs.retarget = "", ""
		prr_load(app)
	}
	set_message(app, "PR #%d: the base commit %s is here; reading the files", j.number, prs_short(j.base))
}

// ---------------------------------------------------------------- the end

prr_stop :: proc(app: ^App) {
	rs := &app.prs.rs
	for j in ([]^Pr_Job{rs.read, rs.write}) {
		if j != nil {
			pr_job_stop(j)
		}
	}
	for j in rs.stale {
		pr_job_stop(j)
	}
	for j in ([]^Pr_Job{rs.read, rs.write, rs.detail_job}) {
		if j != nil {
			pr_job_free(j)
		}
	}
	for j in rs.stale {
		pr_job_free(j)
	}
	delete(rs.stale)
	if rs.files_job != nil {
		prr_files_job_free(rs.files_job)
	}
	virtual.arena_destroy(&rs.files_arena)
	delete(rs.rows)
	for k in rs.closed {
		delete(k)
	}
	delete(rs.closed)
	for k, v in rs.drafts {
		delete(k)
		delete(v)
	}
	delete(rs.drafts)
	for k in rs.unclear {
		delete(k)
	}
	delete(rs.unclear)
	prr_compose_clear(&rs.compose)
	prr_asked_clear(&rs.asked)
	delete(rs.error)
	delete(rs.files_base)
	delete(rs.files_head)
	delete(rs.marks_head)
	delete(rs.write_path)
	for p in rs.write_paths {
		delete(p)
	}
	delete(rs.write_paths)
	delete(rs.sel_path)
	delete(rs.base_ref)
	delete(rs.retarget)
	rs^ = {}
}
