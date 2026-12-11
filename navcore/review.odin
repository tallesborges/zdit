package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

import "../syntax"

// Review motions behind a `[` or `]` prefix (Vim style; the prefix is cancelled by Esc,
// any other key, or a global shortcut, and is only read in the reader and the tree, so
// pickers and the `/` input still take `[` and `]` as text).
//
// Reader:
//   ]c [c  next / previous Git hunk of the open file (wraps), centered and marked
//   ]m [m  next / previous function or method start; ]M [M their ends
//   ]] [[  next / previous section start (a top-level declaration, a Markdown heading);
//   ][ []  section ends
//   ]b [b  next / previous tab; ]B [B last / first tab (tab order, not jump history)
// Tree:
//   ]c [c  next / previous changed file: selects it (opening folders), and says how it
//          changed; ]b [b ]B [B as in the reader
//
// Hunk and file motions use the Git changes the sidebar reads (changes.odin), also
// while it is hidden: the first one reads them in the background and moves when they
// are ready; after that they stay fresh as files change. Function and section motions
// parse the open file in the background (the gs symbol query, syntax/symbols.odin);
// a parse is reused while the text stays the same. Every hunk, function, and section
// move is a jump (Ctrl-O goes back); a waiting move is dropped when the cursor, the
// file, or the focus changes first.

Review_Motion :: enum u8 {
	None,
	Hunk_Next,
	Hunk_Prev,
	Func_Start_Next,
	Func_Start_Prev,
	Func_End_Next,
	Func_End_Prev,
	Section_Start_Next,
	Section_Start_Prev,
	Section_End_Next,
	Section_End_Prev,
	File_Next, // tree
	File_Prev,
	Diff_Here, // d o: the inline diff (inline_diff.odin)
	Fold_Toggle, // za (fold.odin)
	Fold_Open, // zo
	Fold_Close, // zc
	Fold_Close_All, // zM
}

Outline_Result :: struct {
	text: []u8, // the parsed text (heap allocator)
	lang: syntax.Language,
	syms: []syntax.Symbol, // heap allocator
	ok:   bool,
}

@(private)
Outline_Job :: struct {
	result: ^Outline_Result,
	done:   bool, // atomic
	worker: ^thread.Thread,
	notify: proc(),
}

Review :: struct {
	outline:     ^Outline_Result, // last finished parse (may be for other text)
	job:         ^Outline_Job,
	parses:      int, // outline parses started (tests and diagnostics)
	follow:      bool, // Git changes were asked for: keep them fresh while the sidebar is hidden
	// A motion waiting for Git changes or a parse.
	pending:     Review_Motion,
	pending_doc: ^Document, // compared, never read
	pending_at:  int, // cursor offset, or tree row
	pending_mode: Mode,
}

// ]b [b: the next or previous tab; ]B [B: the last or first. Tab order, not a jump.
@(private)
review_tab :: proc(app: ^App, fwd, end: bool) {
	if !end {
		tab_cycle(app, 1 if fwd else -1)
		return
	}
	if len(app.tabs) == 0 {
		set_message(app, "no open tabs")
		return
	}
	tab_show(app, app.tabs[len(app.tabs) - 1] if fwd else app.tabs[0])
}

@(private)
motion_needs_git :: proc(m: Review_Motion) -> bool {
	#partial switch m {
	case .Hunk_Next, .Hunk_Prev, .File_Next, .File_Prev, .Diff_Here:
		return true
	}
	return false
}

@(private)
motion_name :: proc(m: Review_Motion) -> string {
	switch m {
	case .None:
		return ""
	case .Hunk_Next:
		return "]c"
	case .Hunk_Prev:
		return "[c"
	case .Func_Start_Next:
		return "]m"
	case .Func_Start_Prev:
		return "[m"
	case .Func_End_Next:
		return "]M"
	case .Func_End_Prev:
		return "[M"
	case .Section_Start_Next:
		return "]]"
	case .Section_Start_Prev:
		return "[["
	case .Section_End_Next:
		return "]["
	case .Section_End_Prev:
		return "[]"
	case .File_Next:
		return "]c"
	case .File_Prev:
		return "[c"
	case .Diff_Here:
		return "do"
	case .Fold_Toggle:
		return "za"
	case .Fold_Open:
		return "zo"
	case .Fold_Close:
		return "zc"
	case .Fold_Close_All:
		return "zM"
	}
	return ""
}

// Runs a motion now when its data is ready, else starts reading it and runs the motion
// when it is (review_poll).
@(private)
review_request :: proc(app: ^App, m: Review_Motion) {
	r := &app.review
	r.pending = .None
	if (m == .Hunk_Next || m == .Hunk_Prev) && diff_view_shown(app) != nil {
		diff_view_hunk_step(app, m == .Hunk_Next) // the view's own changes (diff_view.odin)
		return
	}
	if motion_needs_git(m) {
		if !project_activate(app) {
			set_message(app, "%s: open a folder to see its Git changes", motion_name(m))
			return
		}
		if m == .Hunk_Next || m == .Hunk_Prev || m == .Diff_Here {
			if app.doc == nil {
				return
			}
		}
		r.follow = true
		c := &app.changes
		if c.result != nil && c.job == nil && !c.dirty {
			review_run(app, m)
			return
		}
		if c.job == nil {
			changes_refresh(app)
		}
		review_wait(app, m)
		set_message(app, "%s: reading the Git changes…", motion_name(m))
		return
	}
	d := app.doc
	if d == nil {
		return
	}
	lang := syntax.language_for_file(d.path, d.text)
	if d.binary || !syntax.symbols_supported(lang) || len(d.text) > syntax.MAX_BYTES {
		folds := m == .Fold_Toggle || m == .Fold_Open || m == .Fold_Close || m == .Fold_Close_All
		set_message(app, "%s: no %s for this file type", motion_name(m), "folds" if folds else "functions or sections")
		return
	}
	if outline_matches(r.outline, d, lang) {
		review_run(app, m)
		return
	}
	if r.job == nil {
		outline_start(app, d, lang)
	}
	review_wait(app, m)
	set_message(app, "%s: reading the file…", motion_name(m))
}

@(private)
review_wait :: proc(app: ^App, m: Review_Motion) {
	r := &app.review
	r.pending = m
	r.pending_doc = app.doc
	r.pending_mode = app.mode
	r.pending_at = app.tree.sel if app.mode == .Tree else app.view.cursor
}

@(private)
outline_matches :: proc(o: ^Outline_Result, d: ^Document, lang: syntax.Language) -> bool {
	return o != nil && o.lang == lang && bytes.equal(o.text, d.text)
}

@(private)
outline_start :: proc(app: ^App, d: ^Document, lang: syntax.Language) {
	r := &app.review
	o := new(Outline_Result)
	o.text = make([]u8, len(d.text), runtime.heap_allocator())
	copy(o.text, d.text)
	o.lang = lang
	job := new(Outline_Job)
	job.result = o
	job.notify = app.hl.notify
	job.worker = thread.create_and_start_with_poly_data(job, outline_worker)
	if job.worker == nil {
		outline_destroy(o)
		free(job)
		set_message(app, "cannot start the symbol parser")
		return
	}
	r.parses += 1
	r.job = job
}

@(private)
outline_worker :: proc(job: ^Outline_Job) {
	context.allocator = runtime.heap_allocator()
	o := job.result
	ctx: syntax.Symbol_Context
	o.syms, o.ok = syntax.symbols(&ctx, o.text, o.lang)
	syntax.symbol_context_destroy(&ctx)
	free_all(context.temp_allocator)
	sync.atomic_store(&job.done, true)
	if job.notify != nil {
		job.notify()
	}
}

@(private)
outline_destroy :: proc(o: ^Outline_Result) {
	if o == nil {
		return
	}
	delete(o.syms, runtime.heap_allocator())
	delete(o.text, runtime.heap_allocator())
	free(o)
}

review_stop :: proc(r: ^Review) {
	if job := r.job; job != nil {
		thread.join(job.worker)
		thread.destroy(job.worker)
		outline_destroy(job.result)
		free(job)
		r.job = nil
	}
	outline_destroy(r.outline)
	r.outline = nil
}

// Takes a finished parse and runs a waiting motion whose data is ready. Returns true
// when the screen may change.
@(private)
review_poll :: proc(app: ^App) -> bool {
	r := &app.review
	changed := false
	if r.job != nil && sync.atomic_load(&r.job.done) {
		job := r.job
		r.job = nil
		thread.join(job.worker)
		thread.destroy(job.worker)
		outline_destroy(r.outline)
		r.outline = job.result
		free(job)
		changed = true
	}
	if r.pending == .None {
		return changed
	}
	m := r.pending
	at := app.tree.sel if app.mode == .Tree else app.view.cursor
	if app.doc != r.pending_doc || app.mode != r.pending_mode || at != r.pending_at {
		r.pending = .None // the user moved on
		return true
	}
	if motion_needs_git(m) {
		c := &app.changes
		if c.job != nil {
			return changed
		}
		if c.dirty || c.result == nil {
			changes_refresh(app) // changed again while git ran: read once more
			return changed
		}
		r.pending = .None
		review_run(app, m)
		return true
	}
	d := app.doc
	if r.job != nil {
		return changed
	}
	lang := syntax.language_for_file(d.path, d.text)
	if !outline_matches(r.outline, d, lang) {
		outline_start(app, d, lang) // the file changed while it was read
		return changed
	}
	r.pending = .None
	review_run(app, m)
	return true
}

@(private)
review_run :: proc(app: ^App, m: Review_Motion) {
	switch m {
	case .None:
	case .Hunk_Next, .Hunk_Prev:
		hunk_motion(app, m == .Hunk_Next)
	case .File_Next, .File_Prev:
		changed_file_motion(app, m == .File_Next)
	case .Diff_Here:
		inline_open(app)
	case .Func_Start_Next, .Func_Start_Prev, .Func_End_Next, .Func_End_Prev, .Section_Start_Next, .Section_Start_Prev, .Section_End_Next, .Section_End_Prev:
		outline_motion(app, m)
	case .Fold_Toggle, .Fold_Open, .Fold_Close, .Fold_Close_All:
		fold_run(app, m)
	}
}

// ---------------------------------------------------------------- Git hunks

// A changed place in the open file, in working-tree lines.
Review_Hunk :: struct {
	line:     int, // 1-based
	span:     int, // lines marked
	removed:  bool, // lines were removed there (none added)
	exact:    bool, // false: a staged hunk under unstaged edits; the line is near
	sections: bit_set[Change_Section],
	added:    int,
	deleted:  int,
}

// The changed places of `path` from the last Git read: its unstaged and staged hunks
// (in working-tree lines), or the whole file when it is untracked. Sorted by line; one
// entry per line.
review_hunks :: proc(app: ^App, path: string, allocator := context.temp_allocator) -> []Review_Hunk {
	out := make([dynamic]Review_Hunk, allocator)
	r := app.changes.result
	if r == nil {
		return out[:]
	}
	for f in r.files {
		if f.path != path || f.status == .Deleted {
			continue
		}
		if f.section == .Untracked {
			append(&out, Review_Hunk{line = 1, span = max(f.added, 1), exact = true, sections = {.Untracked}})
			continue
		}
		for h in r.hunks[f.first_hunk:][:f.hunks] {
			append(&out, Review_Hunk{line = h.line, span = max(h.span, 1), removed = h.new_count == 0, exact = h.exact, sections = {f.section}, added = h.new_count, deleted = h.old_count})
		}
	}
	slice.sort_by(out[:], proc(a, b: Review_Hunk) -> bool {
		if a.line != b.line {
			return a.line < b.line
		}
		return .Unstaged in a.sections && .Unstaged not_in b.sections
	})
	// One stop per line: a staged and an unstaged hunk on the same line are one place.
	n := 0
	for h, i in out {
		if i > 0 && h.line == out[n - 1].line {
			out[n - 1].sections += h.sections
			out[n - 1].span = max(out[n - 1].span, h.span)
			continue
		}
		out[n] = h
		n += 1
	}
	resize(&out, n)
	return out[:]
}

// The hunks of `path` at working-tree line `line` (1-based), unstaged first, as keys:
// what one ]c stop is made of (review_hunks).
@(private)
review_hunk_keys :: proc(app: ^App, path: string, line: int) -> []Change_Key {
	out := make([dynamic]Change_Key, context.temp_allocator)
	r := app.changes.result
	if r == nil {
		return nil
	}
	for section in ([]Change_Section{.Unstaged, .Staged, .Untracked}) {
		for f in r.files {
			if f.section != section || f.path != path || f.status == .Deleted {
				continue
			}
			if section == .Untracked {
				if line == 1 {
					append(&out, change_key_untracked())
				}
				continue
			}
			for h in r.hunks[f.first_hunk:][:f.hunks] {
				if h.line == line {
					append(&out, change_key(section, h))
				}
			}
		}
	}
	return out[:]
}

@(private)
sections_text :: proc(s: bit_set[Change_Section]) -> string {
	switch {
	case s == {.Staged, .Unstaged}:
		return "staged and unstaged"
	case .Untracked in s:
		return "untracked file"
	case .Staged in s:
		return "staged"
	}
	return "unstaged"
}

@(private)
hunk_motion :: proc(app: ^App, fwd: bool) {
	d := app.doc
	cmd := "]c" if fwd else "[c"
	hunks := review_hunks(app, d.path)
	if len(hunks) == 0 {
		n := 0
		if r := app.changes.result; r != nil {
			n = r.files_in[.Staged] + r.files_in[.Unstaged] + r.files_in[.Untracked]
		}
		if n > 0 {
			set_message(app, "%s: no Git changes in this file (%d changed %s: ]c in the tree)", cmd, n, "file" if n == 1 else "files")
		} else {
			set_message(app, "%s: no Git changes", cmd)
		}
		return
	}
	line := line_of(d, app.view.cursor) + 1
	pick := -1
	wrapped := false
	if fwd {
		for h, i in hunks {
			if h.line > line {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = 0, true
		}
	} else {
		for i := len(hunks) - 1; i >= 0; i -= 1 {
			if hunks[i].line < line {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = len(hunks) - 1, true
		}
	}
	h := hunks[pick]
	first := clamp(h.line - 1, 0, line_count(d) - 1)
	inline_follow(app, d, h.line)
	if first + 1 != line {
		jump_to(app, 0 if d.binary else first_non_blank(d, first), true)
	} else {
		ensure_visible(app, false)
	}
	last := clamp(first + h.span - 1, first, line_count(d) - 1)
	if !h.exact {
		last = first
	}
	mark := Change_Mark{doc = d, first = first, last = last, removed = h.removed, gen = app.changes.result_gen}
	for k in review_hunk_keys(app, d.path, h.line) {
		if mark.n_keys < len(mark.keys) {
			mark.keys[mark.n_keys] = k
			mark.n_keys += 1
		}
	}
	app.changes.mark = mark
	what := sections_text(h.sections)
	wrap := ", wrapped" if wrapped else ""
	switch {
	case .Untracked in h.sections:
		set_message(app, "%s: hunk %d/%d, %s%s", cmd, pick + 1, len(hunks), what, wrap)
	case !h.exact:
		set_message(app, "%s: hunk %d/%d, line %d (near), %s%s", cmd, pick + 1, len(hunks), first + 1, what, wrap)
	case h.removed:
		set_message(app, "%s: hunk %d/%d, line %d, %s, %d %s removed%s", cmd, pick + 1, len(hunks), first + 1, what, h.deleted, "line" if h.deleted == 1 else "lines", wrap)
	case:
		set_message(app, "%s: hunk %d/%d, line %d, %s, +%d −%d%s", cmd, pick + 1, len(hunks), first + 1, what, h.added, h.deleted, wrap)
	}
}

// ---------------------------------------------------------------- changed files (tree)

Path_Change :: struct {
	status:   Change_Status,
	sections: bit_set[Change_Section],
}

// Indexes the changed paths of c.result (called when a Git read is taken).
@(private)
changes_index_paths :: proc(c: ^Changes) {
	clear(&c.by_path)
	clear(&c.by_folder)
	r := c.result
	if r == nil {
		return
	}
	for f in r.files {
		pc, had := c.by_path[f.path]
		if !had || f.section == .Unstaged {
			pc.status = f.status // the working tree wins: what the reader shows
		}
		pc.sections += {f.section}
		c.by_path[f.path] = pc
	}
	// Each folder above a changed path: the strongest kind below it. Keys are slices of
	// the paths, in the result's arena.
	for path, pc in c.by_path {
		kind := change_kind(pc.status)
		for i := len(path) - 1; i > 0; i -= 1 {
			if path[i] != '/' {
				continue
			}
			dir := path[:i]
			if old, ok := c.by_folder[dir]; !ok || kind > old {
				c.by_folder[dir] = kind
			}
		}
	}
}

// What a change looks like in the tree, weakest first: a folder takes the strongest
// kind below it.
Change_Kind :: enum u8 {
	None,
	Added, // added, untracked
	Modified, // modified, renamed, copied, deleted
	Conflict,
}

change_kind :: proc(s: Change_Status) -> Change_Kind {
	switch s {
	case .Added, .Untracked:
		return .Added
	case .Modified, .Renamed, .Copied, .Deleted:
		return .Modified
	case .Conflict:
		return .Conflict
	}
	return .None
}

// The strongest change below folder `path` in the last Git read; .None when nothing
// changed there or no Git read is kept fresh (as change_status_of).
change_kind_below :: proc(app: ^App, path: string) -> Change_Kind {
	c := &app.changes
	if c.result == nil || !changes_followed(app) {
		return .None
	}
	return c.by_folder[path]
}

// Whether the last Git read is kept fresh: the sidebar is shown, ]c used it, or the
// gutter or the tree wants it (gutter.odin).
@(private)
changes_followed :: proc(app: ^App) -> bool {
	return app.changes.shown || app.review.follow || app.gutter.follow
}

// How `path` changed in the last Git read, for the tree: its status and where. ok =
// false when it did not change, or when no Git read is kept fresh (changes_followed).
change_status_of :: proc(app: ^App, path: string) -> (status: Change_Status, sections: bit_set[Change_Section], ok: bool) {
	c := &app.changes
	if c.result == nil || !changes_followed(app) {
		return
	}
	pc, found := c.by_path[path]
	return pc.status, pc.sections, found
}

@(private)
changed_file_motion :: proc(app: ^App, fwd: bool) {
	t := &app.tree
	cmd := "]c" if fwd else "[c"
	r := app.changes.result
	if r == nil || len(t.nodes) == 0 {
		set_message(app, "%s: no Git changes", cmd)
		return
	}
	// The changed files in tree order: a walk of the tree, folders before files.
	changed := make(map[string]bool, len(r.files), context.temp_allocator)
	deleted := 0
	for f in r.files {
		if f.status == .Deleted {
			deleted += 1
		} else {
			changed[f.path] = true
		}
	}
	order := make([dynamic]i32, context.temp_allocator) // changed file nodes
	pos := make(map[i32]int, len(t.nodes), context.temp_allocator) // node -> walk position
	stack := make([dynamic]i32, context.temp_allocator)
	append(&stack, 0)
	walk := 0
	for len(stack) > 0 {
		idx := pop(&stack)
		n := &t.nodes[idx]
		pos[idx] = walk
		walk += 1
		if !n.is_dir && n.path in changed {
			append(&order, idx)
		}
		for k := len(n.kids) - 1; k >= 0; k -= 1 {
			append(&stack, n.kids[k])
		}
	}
	if len(order) == 0 {
		set_message(app, "%s: no changed files in the tree%s", cmd, fmt.tprintf(" (%d deleted)", deleted) if deleted > 0 else "")
		return
	}
	here := -1
	if t.sel >= 0 && t.sel < len(t.rows) {
		here = pos[t.rows[t.sel]] or_else -1
	}
	pick := -1
	wrapped := false
	if fwd {
		for idx, i in order {
			if pos[idx] > here {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = 0, true
		}
	} else {
		for i := len(order) - 1; i >= 0; i -= 1 {
			if pos[order[i]] < here {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = len(order) - 1, true
		}
	}
	path := t.nodes[order[pick]].path
	tree_reveal(t, path, app.tree_rows)
	status, sections, _ := change_status_of(app, path)
	added, removed := 0, 0
	for f in r.files {
		if f.path == path {
			added += f.added
			removed += f.removed
		}
	}
	what := strings.to_lower(fmt.tprint(status), context.temp_allocator)
	counts := fmt.tprintf(", +%d −%d", added, removed) if added + removed > 0 else ""
	set_message(app, "%s: changed file %d/%d: %s (%s, %s%s)%s", cmd, pick + 1, len(order), path, what, sections_text(sections), counts, ", wrapped" if wrapped else "")
}

// ---------------------------------------------------------------- functions, sections

// The places a function or section motion stops at, by byte offset, sorted.
@(private)
Stop :: struct {
	at:   int,
	name: string,
}

@(private)
outline_stops :: proc(app: ^App, m: Review_Motion) -> []Stop {
	o := app.review.outline
	d := app.doc
	text := d.text
	out := make([dynamic]Stop, context.temp_allocator)
	starts := m == .Func_Start_Next || m == .Func_Start_Prev || m == .Section_Start_Next || m == .Section_Start_Prev
	funcs := m == .Func_Start_Next || m == .Func_Start_Prev || m == .Func_End_Next || m == .Func_End_Prev
	headings := o.lang == .Markdown
	for s, i in o.syms {
		if funcs && s.kind != .Function && s.kind != .Method {
			continue
		}
		if !funcs && !headings && s.parent >= 0 {
			continue // sections: top-level declarations
		}
		name := string(text[s.name_start:s.name_end])
		if starts {
			append(&out, Stop{first_non_blank(d, line_of(d, int(s.name_start))), name})
			continue
		}
		end := int(s.end)
		if headings {
			// A Markdown section ends before the next heading of the same or a higher level.
			end = len(text)
			for t in o.syms[i + 1:] {
				if t.kind == .Heading && t.level <= s.level {
					end = int(t.start)
					break
				}
			}
		}
		append(&out, Stop{last_text_before(d, end), name})
	}
	slice.sort_by(out[:], proc(a, b: Stop) -> bool {return a.at < b.at})
	n := 0
	for s, i in out {
		if i > 0 && s.at == out[n - 1].at {
			continue
		}
		out[n] = s
		n += 1
	}
	resize(&out, n)
	return out[:]
}

// The last non-blank character before byte `end`.
@(private)
last_text_before :: proc(d: ^Document, end: int) -> int {
	p := clamp(end, 0, len(d.text))
	for p > 0 {
		c := d.text[p - 1]
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			break
		}
		p -= 1
	}
	return valid_cursor(d, prev_cp(d.text, p) if p > 0 else 0)
}

@(private)
outline_motion :: proc(app: ^App, m: Review_Motion) {
	d := app.doc
	cmd := motion_name(m)
	stops := outline_stops(app, m)
	fwd := m == .Func_Start_Next || m == .Func_End_Next || m == .Section_Start_Next || m == .Section_End_Next
	funcs := m == .Func_Start_Next || m == .Func_Start_Prev || m == .Func_End_Next || m == .Func_End_Prev
	what := "function" if funcs else ("heading" if app.review.outline.lang == .Markdown else "section")
	if len(stops) == 0 {
		set_message(app, "%s: no %ss in this file", cmd, what)
		return
	}
	cur := app.view.cursor
	pick := -1
	if fwd {
		for s, i in stops {
			if s.at > cur {
				pick = i
				break
			}
		}
	} else {
		for i := len(stops) - 1; i >= 0; i -= 1 {
			if stops[i].at < cur {
				pick = i
				break
			}
		}
	}
	if pick < 0 {
		set_message(app, "%s: no %s %s", cmd, what, "below" if fwd else "above")
		return
	}
	s := stops[pick]
	jump_to(app, s.at, true)
	set_message(app, "%s: %s, line %d (%d/%d)", cmd, clean_name(s.name), line_of(d, s.at) + 1, pick + 1, len(stops))
}
