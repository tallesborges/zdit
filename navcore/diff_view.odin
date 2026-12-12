package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../syntax"

// The diff view: one file's change as a read-only document, Inline (one column, removed
// lines above the added ones) or Split (old text left, new text right, row by row).
// `d` on a file or hunk in the Git sidebar opens it, a file of a commit in History too
// (history.odin), and a file of a pull request (pr_diff.odin). The first row says what
// is compared and has both modes, the shown one in brackets: `d s` or a click on the
// other one switches (the last mode chosen is the one the next view opens in; Inline at
// first).
//
// The model (diff_align) takes the two texts' line counts and the hunks of a diff with
// no context (`git diff -U0`), and gives the aligned rows: each row has an old line, a
// new line, or both (-1: none), so both sides scroll together. Unchanged lines more
// than DIFF_CONTEXT away from a change are one Gap row; Enter (or a click) on it shows
// them. Nothing here is about local changes: a caller with two texts and their hunks
// (diff_data_prepare, then diff_view_show) gets the same view.
//
// The reader shows the view as an ordinary git_view document with one line per row: a
// code row's line is that side's text (Removed: the old line; else the new line), so
// the cursor, motions, search, selection, and copying work as in any file. The colors
// come from each side's own syntax highlighting. The two sides, the line numbers, and
// the tints are drawn from the rows (app/render_diff.odin).
//
// Local changes: staged compares HEAD with the index, unstaged the index with the file
// on disk (not unsaved edits), untracked nothing with the file. Git and the highlighting
// run on a worker thread; a result applies only to the view and the read it was for.

Diff_Mode :: enum u8 {
	Inline,
	Split,
}

DIFF_CONTEXT :: 3 // unchanged lines shown around a change
MAX_DIFF_SIDE :: 8 * 1024 * 1024 // bytes of one side read; larger: not shown

// One hunk as a hunk header writes it: "@@ -old_start,old_count +new_start,new_count @@".
// Starts are 1-based; with a count of 0 the lines go after line `start` (0: the top).
Diff_Hunk :: struct {
	old_start, old_count: int,
	new_start, new_count: int,
}

Diff_Row_Kind :: enum u8 {
	Title, // the file, what is compared, and the modes
	Header, // a line about what is compared (Diff_View.header; `count`: which)
	Note, // a message: reading, an error, a binary file
	Context, // unchanged: the same line on both sides
	Removed, // an old line only
	Added, // a new line only
	Changed, // Split: an old line beside the new line in its place
	Gap, // unchanged lines not shown
	Comment, // a line of a review thread (Diff_View.comments), under its line or at the top
}

Diff_Row :: struct {
	kind:     Diff_Row_Kind,
	old_line: int, // 0-based line of the old text; -1: none (Gap: its first hidden line)
	new_line: int, // the same for the new text
	count:    int, // Gap: how many lines it hides
	gap:      int, // Gap: which unchanged run (i: before hunk i; len(hunks): after the last); else -1
	hunk:     int, // Removed, Added, Changed: the hunk; else -1 (Comment: its line's)
	note:     int, // Comment: which of Diff_View.comments; `count`: its line
}

// A hunk's 0-based lines [lo, hi) on one side.
hunk_range :: proc(start, count: int) -> (lo, hi: int) {
	lo = start - 1 if count > 0 else start
	return lo, lo + count
}

// Lines of a text: none when empty; a final newline does not start one.
text_lines :: proc(text: []u8) -> int {
	if len(text) == 0 {
		return 0
	}
	n := bytes.count(text, {'\n'})
	if text[len(text) - 1] != '\n' {
		n += 1
	}
	return n
}

// The aligned rows of a diff of an old text of `old_n` lines and a new one of `new_n`.
// `hunks` come from a diff without context, in order. `open[i]`: unchanged run i shows
// all its lines. ok is false when the hunks do not fit the texts (a stale or wrong read).
diff_align :: proc(old_n, new_n: int, hunks: []Diff_Hunk, mode: Diff_Mode, ctx := DIFF_CONTEXT, open: []bool = nil, allocator := context.allocator) -> (rows: [dynamic]Diff_Row, ok: bool) {
	rows = make([dynamic]Diff_Row, allocator)
	o, n := 0, 0
	for i := 0; i <= len(hunks); i += 1 {
		olo, ohi, nlo, nhi := old_n, old_n, new_n, new_n
		if i < len(hunks) {
			olo, ohi = hunk_range(hunks[i].old_start, hunks[i].old_count)
			nlo, nhi = hunk_range(hunks[i].new_start, hunks[i].new_count)
			if hunks[i].old_count < 0 || hunks[i].new_count < 0 || ohi > old_n || nhi > new_n {
				return rows, false
			}
		}
		run := olo - o
		if run < 0 || nlo - n != run {
			return rows, false
		}
		// The unchanged lines before the hunk: those near a change, or all of them.
		lead := ctx if i > 0 else 0
		trail := ctx if i < len(hunks) else 0
		hidden := run - lead - trail
		if hidden <= 1 || (i < len(open) && open[i]) {
			for k in 0 ..< run {
				append(&rows, Diff_Row{kind = .Context, old_line = o + k, new_line = n + k, gap = -1, hunk = -1})
			}
		} else {
			for k in 0 ..< lead {
				append(&rows, Diff_Row{kind = .Context, old_line = o + k, new_line = n + k, gap = -1, hunk = -1})
			}
			append(&rows, Diff_Row{kind = .Gap, old_line = o + lead, new_line = n + lead, count = hidden, gap = i, hunk = -1})
			for k in run - trail ..< run {
				append(&rows, Diff_Row{kind = .Context, old_line = o + k, new_line = n + k, gap = -1, hunk = -1})
			}
		}
		if i == len(hunks) {
			break
		}
		oc, nc := ohi - olo, nhi - nlo
		switch mode {
		case .Inline:
			for k in 0 ..< oc {
				append(&rows, Diff_Row{kind = .Removed, old_line = olo + k, new_line = -1, gap = -1, hunk = i})
			}
			for k in 0 ..< nc {
				append(&rows, Diff_Row{kind = .Added, old_line = -1, new_line = nlo + k, gap = -1, hunk = i})
			}
		case .Split:
			for k in 0 ..< max(oc, nc) {
				row := Diff_Row{kind = .Changed, old_line = olo + k, new_line = nlo + k, gap = -1, hunk = i}
				if k >= oc {
					row.kind, row.old_line = .Added, -1
				} else if k >= nc {
					row.kind, row.new_line = .Removed, -1
				}
				append(&rows, row)
			}
		}
		o, n = ohi, nhi
	}
	return rows, true
}

// The hunks of `git diff -U0` output for one file. binary: Git found a binary file.
// ok is false for a combined diff (merge conflicts).
diff_parse_hunks :: proc(text: string, allocator := context.allocator) -> (hunks: [dynamic]Diff_Hunk, binary: bool, ok: bool) {
	hunks = make([dynamic]Diff_Hunk, allocator)
	rest := text
	for len(rest) > 0 {
		line := rest
		if i := strings.index_byte(rest, '\n'); i >= 0 {
			line, rest = rest[:i], rest[i + 1:]
		} else {
			rest = ""
		}
		switch {
		case strings.has_prefix(line, "@@@"):
			return hunks, false, false
		case strings.has_prefix(line, "@@ "):
			os_, oc, ns, nc, _, hok := parse_hunk_header(line)
			if !hok {
				return hunks, false, false
			}
			append(&hunks, Diff_Hunk{os_, oc, ns, nc})
		case strings.has_prefix(line, "Binary files "), strings.has_prefix(line, "GIT binary patch"):
			binary = true
		}
	}
	return hunks, binary, true
}

// ---------------------------------------------------------------- data

// What a view shows: the two sides (documents with their own highlighting) and the
// hunks between them. Ready to show once prepared; owned by the view after that.
Diff_Data :: struct {
	old, new: ^Document, // nil: not read
	hunks:    [dynamic]Diff_Hunk,
	binary:   bool,
	error:    string, // static text; the view says it instead of the rows
	pr:       ^Pr_Diff, // a pull request's file (pr_diff.odin); nil for others
}

// Builds the data of a diff from two texts (taken; heap allocator) and their hunks
// (taken). The paths name each side's language. Highlights both sides: call it on a
// worker thread when the texts may be large. A caller with its own Git reads (a pull
// request) passes the base and head texts here, then diff_view_show.
diff_data_prepare :: proc(old_path: string, old_text: []u8, new_path: string, new_text: []u8, hunks: [dynamic]Diff_Hunk) -> (data: Diff_Data) {
	context.allocator = runtime.heap_allocator()
	data.old = doc_from_bytes(strings.clone(old_path), old_text)
	data.new = doc_from_bytes(strings.clone(new_path), new_text)
	data.hunks = hunks
	data.binary = data.old.binary || data.new.binary
	if data.binary {
		return
	}
	ctx: syntax.Context
	defer syntax.context_destroy(&ctx)
	for d in ([]^Document{data.old, data.new}) {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // the caller's temporary memory stays
		d.lang = syntax.language_for_file(d.path, d.text)
		if spans := syntax.highlight(&ctx, d.text, d.lang); spans != nil {
			d.spans = spans
			sync.atomic_store(&d.hl_state, Highlight_State.Ready)
		}
	}
	return
}

diff_data_destroy :: proc(data: ^Diff_Data) {
	context.allocator = runtime.heap_allocator()
	if data.old != nil {
		doc_destroy(data.old)
	}
	if data.new != nil {
		doc_destroy(data.new)
	}
	delete(data.hunks)
	if data.pr != nil {
		delete(data.pr.merge_base)
		delete(data.pr.head)
		delete(data.pr.patch)
		delete(data.pr.local_path)
		free(data.pr)
	}
	data^ = {}
}

// ---------------------------------------------------------------- views

// Where a view's texts come from.
Diff_Source :: struct {
	section:  Change_Section, // local changes: which section
	path:     string, // the new path (owned)
	old_path: string, // the old path of a rename (owned); "" when the same
	local:    bool, // read from Git and the working tree here (diff_view_open_change)
	pr:       bool, // a pull request's file, read from Git objects (pr_diff_open)
	commit:   bool, // a commit's file, read from Git objects (history_show_commit_file)
	base:     string, // pr: the pinned base and head commits (owned); commit: the parent ("": none) and the commit
	head:     string,
}

Diff_View :: struct {
	key:     string, // owned; the key in Diff_Views.views
	title:   string, // owned: what is compared ("unstaged: index → working tree")
	doc:     ^Document, // the reader's document: one line per row (git_view)
	data:    Diff_Data,
	rows:    [dynamic]Diff_Row,
	open:    [dynamic]bool, // unchanged runs shown in full (diff_align's `open`)
	mode:    Diff_Mode,
	src:     Diff_Source,
	loaded:  bool, // data holds a read
	gen:     int, // the read whose result applies
	want:    Diff_Hunk, // after the next read: the cursor to this hunk
	has_want: bool,
	added:   int,
	removed: int,
	comments: [dynamic]Diff_Comment, // a PR's threads (pr_review.odin): shown as Comment rows
	header:  [dynamic]string, // owned: lines under the title (a commit's subject, author, parent)
	mode_at: [Diff_Mode][2]int, // where the title shows each mode ([lo, hi) bytes of the first line); {0, 0}: not shown
}

@(private)
Diff_Job :: struct {
	root:   string,
	key:    string,
	gen:    int,
	src:    Diff_Source, // paths are the job's own copies
	data:   Diff_Data,
	done:   bool, // atomic
	worker: ^thread.Thread,
	notify: proc(),
}

Diff_Views :: struct {
	views: map[string]^Diff_View,
	jobs:  [dynamic]^Diff_Job,
	mode:  Diff_Mode, // the mode a new view opens in: the last one chosen
	gens:  int,
}

// The diff view the reader shows, or nil.
diff_view_shown :: proc(app: ^App) -> ^Diff_View {
	if app.doc == nil {
		return nil
	}
	return app.doc.diff
}

// The row of the reader's line `line` (a Title row outside the rows).
diff_row_at :: proc(v: ^Diff_View, line: int) -> Diff_Row {
	if line < 0 || line >= len(v.rows) {
		return {kind = .Note, old_line = -1, new_line = -1, gap = -1, hunk = -1}
	}
	return v.rows[line]
}

// Which side a row's reader line holds: the old text's line (Removed) or the new one's.
// ok is false for Title, Note, and Gap rows.
diff_row_text :: proc(row: Diff_Row) -> (old_side: bool, line: int, ok: bool) {
	#partial switch row.kind {
	case .Removed:
		return true, row.old_line, true
	case .Context, .Added, .Changed:
		return false, row.new_line, true
	}
	return false, -1, false
}

// Line counts of the two sides.
diff_view_sizes :: proc(v: ^Diff_View) -> (old_n, new_n: int) {
	if v.data.old != nil {
		old_n = text_lines(v.data.old.text)
	}
	if v.data.new != nil {
		new_n = text_lines(v.data.new.text)
	}
	return
}

@(private)
diff_view_key :: proc(src: Diff_Source) -> string {
	if src.pr {
		return fmt.aprintf("pr\x00%s\x00%s\x00%s\x00%s", src.base, src.head, src.path, src.old_path)
	}
	if src.commit {
		return fmt.aprintf("commit\x00%s\x00%s\x00%s\x00%s", src.base, src.head, src.path, src.old_path)
	}
	return fmt.aprintf("%d\x00%s\x00%s", int(src.section), src.path, src.old_path)
}

@(private)
section_word :: proc(s: Change_Section) -> string {
	switch s {
	case .Staged:
		return "staged"
	case .Unstaged:
		return "unstaged"
	case .Untracked:
		return "untracked"
	}
	return ""
}

// Shows the diff of a changed file of the Git sidebar: `hunk`, when set, gets the
// cursor once it is read. Reads it again when the view was open before.
diff_view_open_change :: proc(app: ^App, file: Change_File, hunk: ^Change_Hunk) {
	if file.status == .Conflict {
		set_message(app, "%s: merge conflicts; no diff view", file.path)
		return
	}
	v, _ := diff_view_change(app, file)
	v.has_want = hunk != nil
	if hunk != nil {
		v.want = {hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count}
	}
	diff_view_read(app, v)
	diff_view_show_doc(app, v)
	if !v.loaded {
		set_message(app, "%s: reading the diff…", file.path)
	}
}

// The diff view of a changed file of the Git sidebar, made (`made`) when it has none.
@(private)
diff_view_change :: proc(app: ^App, file: Change_File) -> (v: ^Diff_View, made: bool) {
	src := Diff_Source{section = file.section, path = file.path, local = true}
	if file.old_path != file.path {
		src.old_path = file.old_path
	}
	key := diff_view_key(src)
	defer delete(key)
	found: bool
	if v, found = app.diff.views[key]; found {
		return v, false
	}
	title: string
	switch {
	case file.section == .Staged:
		title = "staged: HEAD → index"
	case file.section == .Unstaged:
		title = "unstaged: index → working tree"
	case:
		title = "untracked: a new file"
	}
	return diff_view_new(app, key, fmt.tprintf("%s @%s", file.path, section_word(file.section)), title, src), true
}

// A new view under `key` (copied), with `doc_path` as its reader path and `title` on its
// first row. src's paths are copied.
@(private)
diff_view_new :: proc(app: ^App, key, doc_path, title: string, src: Diff_Source) -> ^Diff_View {
	if app.diff.views == nil {
		app.diff.views = make(map[string]^Diff_View)
	}
	v := new(Diff_View)
	v.key = strings.clone(key)
	v.title = strings.clone(title)
	v.mode = app.diff.mode
	v.src = src
	v.src.path = strings.clone(src.path)
	v.src.old_path = strings.clone(src.old_path)
	v.src.base = strings.clone(src.base)
	v.src.head = strings.clone(src.head)
	v.doc = doc_from_bytes(strings.clone(doc_path), nil)
	v.doc.git_view = true
	v.doc.diff = v
	app.diff.views[v.key] = v
	diff_view_rebuild(app, v, false)
	return v
}

// Shows a diff view whose data the caller read (a pull request's base and head): `key`
// names it (the same key shows the same view again), `doc_path` is the reader path (not
// a file name: "path @rev"), `title` says what is compared. Takes `data`.
diff_view_show :: proc(app: ^App, key, doc_path, title: string, data: Diff_Data) -> ^Diff_View {
	v, found := app.diff.views[key]
	if !found {
		v = diff_view_new(app, key, doc_path, title, {})
	}
	v.gen += 1 // a local read still running for it no longer applies
	diff_view_apply(app, v, data)
	diff_view_show_doc(app, v)
	return v
}

@(private)
diff_view_show_doc :: proc(app: ^App, v: ^Diff_View) {
	d := v.doc
	if d != app.doc {
		push_jump(app)
		switch_doc(app, d, d.last if d.has_last else View_State{})
	}
	app.mode = .Normal
	ensure_visible(app, false)
}

// Starts reading a local view's texts and hunks again (a result of an older read is
// dropped).
@(private)
diff_view_read :: proc(app: ^App, v: ^Diff_View) {
	if !v.src.local && !v.src.pr && !v.src.commit {
		return
	}
	app.diff.gens += 1
	v.gen = app.diff.gens
	job := new(Diff_Job)
	job.root = strings.clone(app.root)
	job.key = strings.clone(v.key)
	job.gen = v.gen
	job.src = v.src
	job.src.path = strings.clone(v.src.path)
	job.src.old_path = strings.clone(v.src.old_path)
	job.src.base = strings.clone(v.src.base)
	job.src.head = strings.clone(v.src.head)
	job.notify = app.hl.notify
	job.worker = thread.create_and_start_with_poly_data(job, diff_worker)
	if job.worker == nil {
		job.data.error = "cannot start a thread"
		sync.atomic_store(&job.done, true)
	}
	append(&app.diff.jobs, job)
}

// Reads the open local diff view again after a Git read: its file may have changed.
diff_views_after_changes :: proc(app: ^App) {
	if v := diff_view_shown(app); v != nil && v.src.local {
		diff_view_read(app, v)
	}
}

@(private)
diff_job_free :: proc(job: ^Diff_Job) {
	if job.worker != nil {
		thread.join(job.worker)
		thread.destroy(job.worker)
	}
	diff_data_destroy(&job.data)
	delete(job.root)
	delete(job.key)
	delete(job.src.path)
	delete(job.src.old_path)
	delete(job.src.base)
	delete(job.src.head)
	free(job)
}

// Takes finished reads. Returns true when the screen may change.
diff_views_poll :: proc(app: ^App) -> bool {
	changed := false
	for i := 0; i < len(app.diff.jobs); {
		job := app.diff.jobs[i]
		if !sync.atomic_load(&job.done) {
			i += 1
			continue
		}
		ordered_remove(&app.diff.jobs, i)
		if v, ok := app.diff.views[job.key]; ok && v.gen == job.gen {
			diff_view_apply(app, v, job.data)
			job.data = {}
			changed = true
		}
		diff_job_free(job)
	}
	return changed
}

// The view's data is `data` now (taken); the rows follow, and the cursor stays on its
// line (or goes to the hunk asked for).
@(private)
diff_view_apply :: proc(app: ^App, v: ^Diff_View, data: Diff_Data) {
	same := v.loaded && v.data.old != nil && data.old != nil && v.data.new != nil && data.new != nil && len(v.data.error) == 0 && len(data.error) == 0 && bytes.equal(v.data.old.text, data.old.text) && bytes.equal(v.data.new.text, data.new.text) && !v.has_want
	if same {
		d := data
		v.data.pr, d.pr = d.pr, v.data.pr // the head may be checked out here now
		diff_data_destroy(&d) // nothing changed: the rows and the cursor stay
		return
	}
	if len(v.data.hunks) != len(data.hunks) {
		clear(&v.open) // other hunks: other unchanged runs
	}
	diff_data_destroy(&v.data)
	v.data = data
	v.loaded = true
	v.added, v.removed = 0, 0
	for h in data.hunks {
		v.added += h.new_count
		v.removed += h.old_count
	}
	diff_view_rebuild(app, v, !v.has_want)
	if v.has_want {
		v.has_want = false
		diff_view_place_hunk(app, v, v.want)
	}
}

// Rebuilds the rows and the reader's text; with `keep`, the cursor stays on the same
// line of the same side.
@(private)
diff_view_rebuild :: proc(app: ^App, v: ^Diff_View, keep: bool) {
	d := v.doc
	shown := app.doc == d
	view := app.view if shown else d.last
	at := Diff_Row{kind = .Note, old_line = -1, new_line = -1}
	cur, col := 0, 0
	if keep && len(d.text) > 0 {
		cur = line_of(d, clamp(view.cursor, 0, len(d.text)))
		col = view.cursor - line_start(d, cur)
		at = diff_row_at(v, cur)
	}
	screen := cur - view.top
	clear(&v.rows)
	append(&v.rows, Diff_Row{kind = .Title, old_line = -1, new_line = -1, gap = -1, hunk = -1})
	for _, k in v.header {
		append(&v.rows, Diff_Row{kind = .Header, old_line = -1, new_line = -1, count = k, gap = -1, hunk = -1})
	}
	note := ""
	switch {
	case !v.loaded:
		note = "Reading git…"
	case len(v.data.error) > 0:
		note = v.data.error
	case v.data.binary:
		note = "A binary file: no text to compare."
	}
	if len(note) == 0 {
		old_n, new_n := diff_view_sizes(v)
		resize(&v.open, len(v.data.hunks) + 1)
		rows, ok := diff_align(old_n, new_n, v.data.hunks[:], v.mode, DIFF_CONTEXT, v.open[:], context.temp_allocator)
		if !ok {
			note = "The diff does not match the files (they changed while Git read them): read again with r in the Git sidebar."
		} else {
			diff_place_comments(v, rows[:])
			if len(v.data.hunks) == 0 {
				note = "No text changes." if old_n + new_n > 0 else "Both sides are empty."
			}
		}
	}
	if len(note) > 0 {
		append(&v.rows, Diff_Row{kind = .Note, old_line = -1, new_line = -1, gap = -1, hunk = -1})
	}
	text, spans := diff_view_text(v, note)
	diff_doc_set(d, text, spans)
	// The cursor: the same line of the same side, else the nearest row after it.
	line := 0
	if keep && at.kind != .Note {
		line = diff_find_row(v, at)
	}
	nv := View_State{cursor = line_start(d, line) + min(col, max(line_end(d, line) - line_start(d, line), 0)), top = max(line - screen, 0), left = view.left}
	nv.want_col = visual_col(d, nv.cursor)
	if shown {
		visual_cancel(app)
		app.view = nv
		ensure_visible(app, false)
	} else {
		d.last = nv
		d.has_last = true
	}
}

// The rows with the threads: those at the top first (outdated, on the file), then each
// one under its line's row (a hidden line: its gap). Not placed at all when no row has
// the line (it is not in the diff): at the top too.
@(private)
diff_place_comments :: proc(v: ^Diff_View, rows: []Diff_Row) {
	if len(v.comments) == 0 {
		append(&v.rows, ..rows)
		return
	}
	at := make([]int, len(v.comments), context.temp_allocator) // the row index each goes under; -1 top
	for c, k in v.comments {
		at[k] = -1
		if c.line <= 0 {
			continue
		}
		for row, i in rows {
			l := row.old_line if c.side == .Old else row.new_line
			if row.kind == .Gap {
				if l >= 0 && c.line - 1 >= l && c.line - 1 < l + row.count {
					at[k] = i
				}
				continue
			}
			if l == c.line - 1 && (row.kind != .Removed || c.side == .Old) && (row.kind != .Added || c.side == .New) {
				at[k] = i
			}
		}
	}
	add :: proc(v: ^Diff_View, k, hunk: int) {
		for _, n in v.comments[k].lines {
			append(&v.rows, Diff_Row{kind = .Comment, old_line = -1, new_line = -1, gap = -1, hunk = hunk, note = k, count = n})
		}
	}
	for k in 0 ..< len(v.comments) {
		if at[k] < 0 {
			add(v, k, -1)
		}
	}
	for row, i in rows {
		append(&v.rows, row)
		for k in 0 ..< len(v.comments) {
			if at[k] == i {
				add(v, k, row.hunk)
			}
		}
	}
}

// The row index that shows the line `at` showed: the same side's line, else the first
// row past it.
@(private)
diff_find_row :: proc(v: ^Diff_View, at: Diff_Row) -> int {
	old_side, want, ok := diff_row_text(at)
	if at.kind == .Gap {
		old_side, want, ok = true, at.old_line, true
	}
	if at.kind == .Title || at.kind == .Header {
		for row, i in v.rows {
			if row.kind == at.kind && row.count == at.count {
				return i
			}
		}
		return 0
	}
	if at.kind == .Comment {
		for row, i in v.rows {
			if row.kind == .Comment && row.note == at.note && row.count == at.count {
				return i
			}
		}
		return 0
	}
	if !ok {
		return 0
	}
	best := -1
	for row, i in v.rows {
		line := row.old_line if old_side else row.new_line
		if line < 0 && row.kind == .Gap {
			continue
		}
		if row.kind == .Gap && want >= line && want < line + row.count {
			return i // the line is hidden: its gap
		}
		if line == want && row.kind != .Gap {
			return i
		}
		if best < 0 && line > want {
			best = i
		}
	}
	return best if best >= 0 else max(len(v.rows) - 1, 0)
}

// Puts the cursor on the first row of hunk `h` (by its place), centered; else the
// first change.
@(private)
diff_view_place_hunk :: proc(app: ^App, v: ^Diff_View, h: Diff_Hunk) {
	want := -1
	for x, i in v.data.hunks {
		if x.old_start == h.old_start && x.new_start == h.new_start {
			want = i
			break
		}
	}
	line := 0
	for row, i in v.rows {
		if row.hunk >= 0 && (want < 0 || row.hunk == want) {
			line = i
			break
		}
	}
	diff_cursor_to(app, v, line, true)
}

@(private)
diff_cursor_to :: proc(app: ^App, v: ^Diff_View, at: int, center: bool) {
	d := v.doc
	line := clamp(at, 0, line_count(d) - 1)
	if app.doc != d {
		d.last = {cursor = line_start(d, line)}
		d.has_last = true
		return
	}
	app.view.cursor = first_non_blank(d, line)
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, center)
}

// The reader's text (one line per row) and its colors, taken from each side's spans.
@(private)
diff_view_text :: proc(v: ^Diff_View, note: string) -> (text: []u8, spans: []syntax.Span) {
	b := make([dynamic]u8)
	out := make([dynamic]syntax.Span, runtime.heap_allocator())
	for row, i in v.rows {
		at := len(b)
		switch row.kind {
		case .Title:
			// The two modes first, so a narrow reader still shows both and the key that
			// switches them; then what is compared, the sizes, and the file.
			for m in Diff_Mode {
				word := "Inline" if m == .Inline else "Split"
				lo := len(b)
				append(&b, ..transmute([]u8)(fmt.tprintf("[%s]", word) if m == v.mode else fmt.tprintf(" %s ", word)))
				v.mode_at[m] = {lo, len(b)}
				append(&out, syntax.Span{u32(lo), u32(len(b)), .String if m == v.mode else .Comment})
				append(&b, ' ')
			}
			hint := " d s: switch"
			append(&b, ..transmute([]u8)hint)
			append(&out, syntax.Span{u32(len(b) - len(hint)), u32(len(b)), .Comment})
			at = len(b)
			name := v.src.path if len(v.src.old_path) == 0 else fmt.tprintf("%s → %s", v.src.old_path, v.src.path)
			append(&b, ..transmute([]u8)fmt.tprintf("   %s", v.title))
			if v.loaded && len(v.data.error) == 0 && !v.data.binary {
				append(&b, ..transmute([]u8)fmt.tprintf("  +%d −%d", v.added, v.removed))
			}
			append(&b, ..transmute([]u8)fmt.tprintf("  %s", name))
			append(&out, syntax.Span{u32(at), u32(len(b)), .Keyword})
		case .Header:
			if row.count < len(v.header) {
				append(&b, ..transmute([]u8)v.header[row.count])
			}
			append(&out, syntax.Span{u32(at), u32(len(b)), .Keyword if row.count == 0 else .Comment})
		case .Note:
			append(&b, ..transmute([]u8)note)
			append(&out, syntax.Span{u32(at), u32(len(b)), .Comment})
		case .Gap:
			append(&b, ..transmute([]u8)fmt.tprintf("⋯ %d unchanged %s (Enter: show)", row.count, "line" if row.count == 1 else "lines"))
			append(&out, syntax.Span{u32(at), u32(len(b)), .Comment})
		case .Comment:
			if row.note >= 0 && row.note < len(v.comments) && row.count < len(v.comments[row.note].lines) {
				append(&b, ..transmute([]u8)v.comments[row.note].lines[row.count])
			}
			append(&out, syntax.Span{u32(at), u32(len(b)), .String if row.count == 0 else .Comment})
		case .Context, .Removed, .Added, .Changed:
			old_side, line, _ := diff_row_text(row)
			src := v.data.old if old_side else v.data.new
			ls, le := line_start(src, line), line_end(src, line)
			append(&b, ..src.text[ls:le])
			src_spans := doc_spans(src)
			for k := span_after(src_spans, ls); k < len(src_spans) && int(src_spans[k].start) < le; k += 1 {
				s := src_spans[k]
				lo, hi := max(int(s.start), ls), min(int(s.end), le)
				if hi > lo {
					append(&out, syntax.Span{u32(at + lo - ls), u32(at + hi - ls), s.kind})
				}
			}
		}
		if i + 1 < len(v.rows) {
			append(&b, '\n')
		}
	}
	return b[:], out[:]
}

// The first span that ends after `pos`.
@(private)
span_after :: proc(spans: []syntax.Span, pos: int) -> int {
	lo, hi := 0, len(spans)
	for lo < hi {
		mid := (lo + hi) / 2
		if int(spans[mid].end) <= pos {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// Gives a git_view document new text (taken) and colors (taken; heap allocator).
@(private)
diff_doc_set :: proc(d: ^Document, text: []u8, spans: []syntax.Span) {
	delete(d.text)
	d.text = text
	delete(d.spans, runtime.heap_allocator())
	delete(d.interim, runtime.heap_allocator())
	d.spans = spans
	d.interim = nil
	d.binary = false
	d.max_cols = 0
	d.born = time.tick_now()
	clear(&d.folds)
	clear(&d.hidden)
	build_line_index(d)
	sync.atomic_store(&d.hl_state, Highlight_State.Ready)
}

// ---------------------------------------------------------------- keys

// d s: Inline or Split, in the diff view shown.
diff_view_toggle :: proc(app: ^App) {
	v := diff_view_shown(app)
	if v == nil {
		set_message(app, "ds: not a diff view (d on a file in the Git sidebar opens one)")
		return
	}
	diff_view_set_mode(app, v, .Split if v.mode == .Inline else .Inline)
}

// Shows view `v` in mode `m`; the next view opens in it too.
diff_view_set_mode :: proc(app: ^App, v: ^Diff_View, m: Diff_Mode) {
	v.mode = m
	app.diff.mode = m
	diff_view_rebuild(app, v, true)
	if m == .Split {
		set_message(app, "split view: old text left, new text right (d s: inline)")
	} else {
		set_message(app, "inline view: removed lines above added ones (d s: split)")
	}
}

// Enter in a diff view: a Gap row shows its lines; a code row opens the file at that
// line (a local view: the working tree). Returns false when the reader is not a diff view.
diff_view_enter :: proc(app: ^App) -> bool {
	v := diff_view_shown(app)
	if v == nil {
		return false
	}
	line := line_of(app.doc, app.view.cursor)
	row := diff_row_at(v, line)
	switch row.kind {
	case .Gap:
		diff_view_expand(app, v, row)
	case .Title:
		if m, ok := diff_title_mode_at(v, app.view.cursor); ok {
			diff_view_set_mode(app, v, m)
		}
	case .Header, .Note, .Comment:
	case .Context, .Removed, .Added, .Changed:
		diff_view_open_file(app, v, line)
	}
	return true
}

// A click on a Gap row shows its lines; on a mode in the title, shows that mode.
diff_view_click :: proc(app: ^App) {
	v := diff_view_shown(app)
	if v == nil || app.visual.kind != .None {
		return
	}
	#partial switch row := diff_row_at(v, line_of(app.doc, app.view.cursor)); row.kind {
	case .Gap:
		diff_view_expand(app, v, row)
	case .Title:
		if m, ok := diff_title_mode_at(v, app.view.cursor); ok {
			diff_view_set_mode(app, v, m)
		}
	}
}

// The mode the title shows at byte `pos` of the reader's text.
diff_title_mode_at :: proc(v: ^Diff_View, pos: int) -> (m: Diff_Mode, ok: bool) {
	for r, mode in v.mode_at {
		if r[1] > r[0] && pos >= r[0] && pos < r[1] {
			return mode, true
		}
	}
	return
}

@(private)
diff_view_expand :: proc(app: ^App, v: ^Diff_View, row: Diff_Row) {
	if row.gap < 0 || row.gap >= len(v.open) {
		return
	}
	v.open[row.gap] = true
	diff_view_rebuild(app, v, true)
	set_message(app, "showed %d unchanged %s", row.count, "line" if row.count == 1 else "lines")
}

// The new line (0-based) of the reader's row `line`; removed: the row has no new line
// (a removed line), so it is the new line in its place.
@(private)
diff_new_target :: proc(v: ^Diff_View, line: int) -> (target: int, removed: bool) {
	target = -1
	if line >= 0 && line < len(v.rows) {
		removed = v.rows[line].new_line < 0
	}
	for i := line; i < len(v.rows) && target < 0; i += 1 {
		target = v.rows[i].new_line if v.rows[i].kind != .Gap else -1
	}
	for i := line; i >= 0 && target < 0; i -= 1 {
		if v.rows[i].kind != .Gap && v.rows[i].new_line >= 0 {
			target = v.rows[i].new_line + 1 // the removed lines were below it
		}
	}
	return max(target, 0), removed
}

// Opens the real file at the new line of the reader's row `line` (a removed line: the
// new line in its place).
@(private)
diff_view_open_file :: proc(app: ^App, v: ^Diff_View, line: int) {
	if v.src.pr {
		pr_diff_open_file(app, v, line)
		return
	}
	if v.src.commit {
		commit_diff_open_file(app, v, line)
		return
	}
	if !v.src.local {
		set_message(app, "this diff is not of a file here")
		return
	}
	target, _ := diff_new_target(v, line)
	path := v.src.path
	full := join_path(app.root, path)
	defer delete(full)
	if !os.exists(full) {
		set_message(app, "%s: not in the working tree", path)
		return
	}
	near := false
	wt := max(target, 0) + 1
	if v.src.section == .Staged {
		// An index line: past the unstaged changes of the file, it is somewhere else.
		if r := app.changes.result; r != nil {
			if f := find_change_file(r, .Unstaged, path); f != nil {
				exact: bool
				wt, exact = index_to_worktree(wt, r.hunks[f.first_hunk:][:f.hunks])
				near = !exact
			}
		}
	}
	key := strings.clone(path, context.temp_allocator)
	if !open_path(app, key) {
		return
	}
	d := app.doc
	app.view.cursor = first_non_blank(d, clamp(wt - 1, 0, line_count(d) - 1))
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	app.mode = .Normal
	set_message(app, "%s:%d%s", path, wt, " (near: unstaged edits moved it)" if near else "")
}

// ]c [c in a diff view: the next or previous change (wraps), centered.
diff_view_hunk_step :: proc(app: ^App, fwd: bool) {
	v := diff_view_shown(app)
	if v == nil {
		return
	}
	cur := line_of(app.doc, app.view.cursor)
	// The first row of each change: a change row after a row that is not of that hunk.
	starts := make([dynamic]int, context.temp_allocator)
	for row, i in v.rows {
		if row.hunk >= 0 && (i == 0 || v.rows[i - 1].hunk != row.hunk) {
			append(&starts, i)
		}
	}
	if len(starts) == 0 {
		set_message(app, "no changes in this diff")
		return
	}
	to := -1
	if fwd {
		for s in starts {
			if s > cur {
				to = s
				break
			}
		}
		if to < 0 {
			to = starts[0]
		}
	} else {
		for i := len(starts) - 1; i >= 0; i -= 1 {
			if starts[i] < cur {
				to = starts[i]
				break
			}
		}
		if to < 0 {
			to = starts[len(starts) - 1]
		}
	}
	push_jump(app)
	diff_cursor_to(app, v, to, true)
	k := 0
	for s, i in starts {
		if s == to {
			k = i
		}
	}
	set_message(app, "change %d of %d", k + 1, len(starts))
}

diff_views_stop :: proc(app: ^App) {
	for job in app.diff.jobs {
		diff_job_free(job)
	}
	delete(app.diff.jobs)
	for _, v in app.diff.views {
		diff_view_free(v)
	}
	delete(app.diff.views)
	app.diff = {}
}

@(private)
diff_view_free :: proc(v: ^Diff_View) {
	diff_data_destroy(&v.data)
	if v.doc != nil {
		doc_destroy(v.doc)
	}
	delete(v.rows)
	delete(v.open)
	diff_comments_free(v)
	delete(v.comments)
	for l in v.header {
		delete(l)
	}
	delete(v.header)
	delete(v.key)
	delete(v.title)
	delete(v.src.path)
	delete(v.src.old_path)
	delete(v.src.base)
	delete(v.src.head)
	free(v)
}

// Forgets view `v`, made for a sidebar peek only: the caller checks that it is not a
// tab, not shown, and not in the jumps. A read still running for it is dropped.
@(private)
diff_view_forget :: proc(app: ^App, v: ^Diff_View) {
	delete_key(&app.diff.views, v.key)
	d := v.doc
	v.doc = nil
	d.diff = nil
	retire_unvisited(app, d) // with the references to it; frees it
	diff_view_free(v)
}

// ---------------------------------------------------------------- worker

@(private)
diff_worker :: proc(job: ^Diff_Job) {
	context.allocator = runtime.heap_allocator()
	defer {
		sync.atomic_store(&job.done, true)
		if job.notify != nil {
			job.notify()
		}
	}
	src := job.src
	if src.pr {
		job.data = pr_diff_load(job.root, {base = src.base, head = src.head, path = src.path, old_path = src.old_path})
		return
	}
	if src.commit {
		job.data = commit_diff_load(job.root, {parent = src.base, commit = src.head, path = src.path, old_path = src.old_path})
		return
	}
	old_path := src.old_path if len(src.old_path) > 0 else src.path
	// A side Git cannot read is empty (an added or deleted file); hunks that do not fit
	// the texts then say the read went wrong (diff_align).
	old_text, new_text: []u8
	diff_args := make([dynamic]string, context.temp_allocator)
	append(&diff_args, "git", "--no-optional-locks", "--literal-pathspecs", "-c", "core.quotepath=off", "-c", "diff.autoRefreshIndex=false", "diff")
	append(&diff_args, ..DIFF_ARGS)
	switch src.section {
	case .Staged:
		old_text = diff_git_blob(job.root, fmt.tprintf("HEAD:./%s", old_path))
		new_text = diff_git_blob(job.root, fmt.tprintf(":./%s", src.path))
		append(&diff_args, "--cached")
	case .Unstaged:
		old_text = diff_git_blob(job.root, fmt.tprintf(":./%s", old_path))
		new_text = diff_read_file(job.root, src.path)
	case .Untracked:
		new_text = diff_read_file(job.root, src.path)
	}
	if len(old_text) > MAX_DIFF_SIDE || len(new_text) > MAX_DIFF_SIDE {
		job.data.error = "The file is too large to compare here."
		delete(old_text)
		delete(new_text)
		return
	}
	hunks: [dynamic]Diff_Hunk
	binary := false
	if src.section == .Untracked {
		if n := text_lines(new_text); n > 0 {
			append(&hunks, Diff_Hunk{0, 0, 1, n})
		}
	} else {
		append(&diff_args, "--")
		if len(src.old_path) > 0 {
			append(&diff_args, src.old_path)
		}
		append(&diff_args, src.path)
		state, out, errout, err := process_exec({working_dir = job.root, command = diff_args[:]}, context.allocator)
		defer delete(out)
		defer delete(errout)
		if err != nil || !state.exited || state.exit_code != 0 {
			job.data.error = "git diff failed."
			delete(old_text)
			delete(new_text)
			return
		}
		hok: bool
		hunks, binary, hok = diff_parse_hunks(string(out))
		if !hok {
			job.data.error = "Git gave a diff this view cannot show (merge conflicts?)."
			delete(hunks)
			delete(old_text)
			delete(new_text)
			return
		}
	}
	job.data = diff_data_prepare(old_path, old_text, src.path, new_text, hunks)
	job.data.binary ||= binary
}

// The bytes of blob `spec` ("HEAD:./path", ":./path"), read in `root` (heap); none when
// Git cannot read it.
@(private)
diff_git_blob :: proc(root, spec: string) -> []u8 {
	state, stdout, stderr, err := process_exec({working_dir = root, command = {"git", "--no-optional-locks", "cat-file", "blob", spec}}, context.allocator)
	delete(stderr)
	if err != nil || !state.exited || state.exit_code != 0 {
		delete(stdout)
		return nil
	}
	return stdout
}

@(private)
diff_read_file :: proc(root, rel: string) -> []u8 {
	full := join_path(root, rel)
	defer delete(full)
	data, err := os.read_entire_file(full, context.allocator)
	if err != nil {
		return nil
	}
	return data
}
