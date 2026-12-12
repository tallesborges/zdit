package navcore

import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"

import "../syntax"

// The reader follows the selection of the sidebar's Changes and History tabs while the
// sidebar has the keyboard (changes_peek_follow):
//   - a file row of Changes: the file's whole diff for its section (staged, unstaged,
//     or untracked), every hunk in one view, Inline or Split as last chosen;
//   - a file row of History (also a branch's commits): the file's whole diff in that
//     commit, against its first parent, read from Git objects;
//   - a hunk row of Changes: the hunk in the working-tree file, its lines marked. ]c
//     and [c select the next and previous hunk in the sidebar's order (across files
//     and sections, opening the folders and files on the way, wrapping at the ends);
//   - any other row: the reader goes back to where it was before the first peek.
// Focusing the sidebar shows a file row that is selected; a hunk row waits for a move.
//
// A shown row is a peek, not a visit: no tab, no recent file, no jump. A file read or
// a diff view made only for it is dropped again when the next peek shows another one,
// so browsing keeps one at most. A diff is read on a worker, one read at a time: while
// one runs, only the newest selection is read after it (the others were dropped), and
// a read applies only to the view it was for (diff_view.odin). Hunk peeks read the
// working tree on the UI thread, as the list previews do.
//
// When the sidebar gives the keyboard away (Esc, a click in the code, another panel,
// the PRs or Branches tab), the last peek a key or a click moved to stays shown and
// becomes one visit: one tab and one jump from where the reader was before the first
// peek, so Ctrl-O goes back there. A peek shown only because the sidebar got the
// keyboard (or a Git read moved the selection) is undone instead: Cmd-0 then Esc leaves
// the reader as it was. Enter, o, and l on a Changes row open the working-tree file
// from that same place, as before; d on a file row, and Enter or o on a History file
// row, give the keyboard to the diff shown (no second view).

Changes_Peek :: struct {
	active:   bool,
	doc:      ^Document, // where the reader was before the first peek (nil: no file)
	view:     View_State,
	shown:    ^Document, // what the last peek showed (compared)
	loaded:   ^Document, // read for a peek only: not a tab, not visited
	diff:     ^Diff_View, // made for a peek only: not a tab, not visited
	pending:  bool, // the shown diff is read when the running peek read ends
	moved:    bool, // a key or a click moved the selection: leaving keeps the peek
	// Kept when a peek ends:
	at:       u64, // hash of the row followed (peek_row_id)
	following: bool, // `at` is set: the sidebar had the keyboard at the last check
	read_gen: int, // Diff_View.gen of the newest peek read started
}

// Ends the peek's state, keeping what the follower needs.
@(private = "file")
peek_reset :: proc(p: ^Changes_Peek) {
	p^ = {at = p.at, following = p.following, read_gen = p.read_gen}
}

// What the selected row of the tab with the keyboard is, as a hash the reader follows:
// a Changes file or hunk row, or a History file row; 0 for any other row. `hunk`: a
// hunk row.
@(private = "file")
peek_row_id :: proc(app: ^App) -> (id: u64, hunk: bool) {
	c := &app.changes
	s := ""
	#partial switch c.tab {
	case .Changes:
		r := c.result
		if r == nil || c.sel >= len(c.rows) {
			return
		}
		row := c.rows[c.sel]
		#partial switch row.kind {
		case .File:
			f := r.files[row.index]
			s = fmt.tprintf("f%d\x00%s\x00%s", int(row.section), f.path, f.old_path)
		case .Hunk:
			s = fmt.tprintf("h%d\x00%s\x00%d", int(row.section), row.path, r.hunks[row.index].new_start)
			hunk = true
		}
	case .History:
		h := &app.history
		if h.sel < len(h.rows) && h.rows[h.sel].kind == .File {
			row := h.rows[h.sel]
			f := history_row_file(app, row)
			s = fmt.tprintf("c%s\x00%s\x00%s", h.commits[row.commit].hash, f.path, f.old_path)
		}
	}
	if len(s) == 0 {
		return 0, false
	}
	return hash.fnv64a(transmute([]u8)s), hunk
}

// After each event and frame: while the sidebar's Changes or History tab has the
// keyboard, the reader shows its selected row when the selection changed (a key, a
// click, a Git read that moved it), and a diff read that waited starts. `passive`: no
// key moved the selection (a frame). Returns true when the reader may change.
@(private)
changes_peek_follow :: proc(app: ^App, passive := false) -> bool {
	c := &app.changes
	p := &c.peek
	if app.mode != .Changes || !c.shown || c.tab != .Changes && c.tab != .History {
		p.at, p.following = 0, false
		return false
	}
	changed := false
	id, hunk := peek_row_id(app)
	if !p.following || id != p.at {
		first := !p.following
		p.at, p.following = id, true
		if !first || !hunk {
			changes_peek_selected(app)
			changed = true
		}
		if p.active && !first && !passive {
			p.moved = true
		}
	}
	if p.pending && !peek_reading(app) {
		p.pending = false
		if p.active && p.shown != nil && p.shown == app.doc && p.shown.diff != nil {
			peek_read(app, p.shown.diff)
		}
	}
	return changed
}

// Whether the newest peek read still runs.
@(private = "file")
peek_reading :: proc(app: ^App) -> bool {
	for job in app.diff.jobs {
		if job.gen == app.changes.peek.read_gen {
			return true
		}
	}
	return false
}

// Starts reading `v`, or waits for the running peek read (rapid moves read only the
// last row).
@(private = "file")
peek_read :: proc(app: ^App, v: ^Diff_View) {
	p := &app.changes.peek
	if peek_reading(app) {
		p.pending = true
		return
	}
	p.pending = false
	diff_view_read(app, v)
	p.read_gen = v.gen
}

// Shows the selected row in the reader (see the top of the file); the sidebar keeps
// the keyboard.
@(private)
changes_peek_selected :: proc(app: ^App) {
	c := &app.changes
	if app.mode != .Changes {
		return
	}
	#partial switch c.tab {
	case .Changes:
		if c.result != nil && c.sel < len(c.rows) {
			#partial switch c.rows[c.sel].kind {
			case .Hunk:
				changes_peek_hunk(app)
				return
			case .File:
				changes_peek_file(app)
				return
			}
		}
	case .History:
		h := &app.history
		if h.sel < len(h.rows) && h.rows[h.sel].kind == .File {
			row := h.rows[h.sel]
			if v, _, made, ok := history_commit_view(app, h.commits[row.commit], row.file); ok {
				changes_peek_diff(app, v, made, read = !v.loaded || len(v.data.error) > 0)
				return
			}
		}
	}
	changes_peek_end(app, true) // a row with nothing to show: the reader as it was
}

// A Changes file row: its whole diff for its section, at its first hunk.
@(private = "file")
changes_peek_file :: proc(app: ^App) {
	c := &app.changes
	r := c.result
	file := r.files[c.rows[c.sel].index]
	if file.status == .Conflict {
		changes_peek_end(app, true)
		set_message(app, "%s: merge conflicts; no diff view (Enter: the file)", file.path)
		return
	}
	v, made := diff_view_change(app, file)
	if made && file.hunks > 0 {
		h := r.hunks[file.first_hunk]
		v.want = {h.old_start, h.old_count, h.new_start, h.new_count}
		v.has_want = true
	}
	changes_peek_diff(app, v, made, read = true) // the working tree may have changed
}

// Shows diff view `v` as a peek; `made`: made for it. With `read`, its texts are read
// again (one peek read at a time).
@(private = "file")
changes_peek_diff :: proc(app: ^App, v: ^Diff_View, made, read: bool) {
	p := &app.changes.peek
	if !p.active {
		if app.doc == v.doc {
			return // shown already (its tab): nothing to peek
		}
		p.active, p.doc, p.view = true, app.doc, app.view
	}
	old := p.diff
	if v != old {
		p.diff = v if made else nil
	}
	app.doc = v.doc
	app.view = v.doc.last if v.doc.has_last else View_State{}
	p.shown = v.doc
	if old != nil && old != v {
		peek_forget(app, old)
	}
	changes_peek_drop_loaded(app) // a file a hunk peek read
	ensure_visible(app, false)
	if read {
		peek_read(app, v)
	} else {
		p.pending = false
	}
}

// Drops diff view `v`, made for a peek, unless it is shown, a tab, or in the jumps.
@(private = "file")
peek_forget :: proc(app: ^App, v: ^Diff_View) {
	d := v.doc
	if d == app.doc || tab_index(app, d) >= 0 {
		return
	}
	for j in app.jumps {
		if j.doc == d {
			return
		}
	}
	diff_view_forget(app, v)
}

// Ends the peek of a diff view made for it (a hunk peek or no peek follows).
@(private = "file")
peek_drop_diff :: proc(app: ^App) {
	p := &app.changes.peek
	v := p.diff
	p.diff, p.pending = nil, false
	if v != nil {
		peek_forget(app, v)
	}
}

// When the peek shows diff view `v`: it becomes a visit and gets the keyboard (d, or
// Enter on a History file). Returns false when the peek shows something else.
@(private)
changes_peek_take :: proc(app: ^App, v: ^Diff_View) -> bool {
	p := &app.changes.peek
	if !p.active || app.doc != v.doc || p.shown != v.doc {
		return false
	}
	changes_peek_commit(app)
	app.mode = .Normal
	return true
}

// A Changes hunk row: the hunk in the working-tree file, its lines marked.
@(private = "file")
changes_peek_hunk :: proc(app: ^App) {
	c := &app.changes
	file, hunk, section, ok := changes_row_target(app)
	if !ok {
		changes_peek_end(app, true) // its message says why; no other file's place
		return
	}
	p := &c.peek
	if !p.active {
		p^ = {active = true, doc = app.doc, view = app.view, at = p.at, following = p.following, read_gen = p.read_gen}
	}
	d := changes_peek_doc(app, file.path)
	if d == nil {
		changes_peek_end(app, true)
		set_message(app, "%s: cannot read it", file.path)
		return
	}
	app.doc = d
	peek_drop_diff(app)
	switch {
	case d == p.doc:
		app.view = p.view
	case d.has_last:
		app.view = d.last
	case:
		app.view = {}
	}
	p.shown = d
	highlight_prioritize(&app.hl, d)
	change_place(app, d, file, hunk, section)
}

// The document for `rel`, read and cached when needed but not visited.
@(private = "file")
changes_peek_doc :: proc(app: ^App, rel: string) -> ^Document {
	p := &app.changes.peek
	if d, ok := app.docs[rel]; ok {
		if d.stale {
			return reload_doc(app, d)
		}
		return d
	}
	full := join_path(app.root, rel)
	info, serr := os.stat(full, context.temp_allocator)
	delete(full)
	if serr != nil || info.size > syntax.MAX_BYTES {
		return nil
	}
	d, ok := doc_load(app.root, rel)
	if !ok {
		return nil
	}
	app.docs[d.path] = d
	highlight_request(&app.hl, d)
	changes_peek_drop_loaded(app)
	p.loaded = d
	return d
}

// Forgets the document read for a peek only.
@(private = "file")
changes_peek_drop_loaded :: proc(app: ^App) {
	p := &app.changes.peek
	d := p.loaded
	p.loaded = nil
	if d == nil || d == p.doc || tab_index(app, d) >= 0 {
		return
	}
	if app.doc == d {
		app.doc, app.view = p.doc, p.view
	}
	retire_unvisited(app, d)
}

// Ends the peek. With `restore`, the reader goes back to where it was before it (when
// it still shows the peek). The file read for it stays cached when it is `keep`, and
// the diff view made for it when it is `keep_diff` (the caller opens them).
@(private)
changes_peek_end :: proc(app: ^App, restore: bool, keep := "", keep_diff: ^Diff_View = nil) {
	p := &app.changes.peek
	if !p.active {
		return
	}
	if p.loaded != nil && p.loaded.path == keep {
		p.loaded = nil
	}
	if p.diff != nil && p.diff == keep_diff {
		p.diff = nil
	}
	if restore && app.doc == p.shown {
		app.doc, app.view = p.doc, p.view
		if app.doc != nil && app.doc.stale {
			reload_doc(app, app.doc)
		}
	}
	if p.loaded != app.doc {
		changes_peek_drop_loaded(app)
	}
	peek_drop_diff(app)
	peek_reset(p)
}

// The last peek, still shown, becomes a visit: a tab, and one jump from where the reader
// was before the first peek. When something else replaced it in the reader, the peek
// is only forgotten.
changes_peek_commit :: proc(app: ^App) {
	p := &app.changes.peek
	if !p.active {
		return
	}
	d := app.doc
	if d == nil || d != p.shown {
		changes_peek_end(app, false)
		return
	}
	view := app.view
	mark := app.changes.mark
	origin, origin_view := p.doc, p.view
	peek_reset(p) // the file read or the diff view made for the peek is kept: it becomes a tab
	app.doc, app.view = origin, origin_view
	switch {
	case origin == d:
		push_jump(app)
	case d.diff != nil:
		push_jump(app)
		switch_doc(app, d, view)
	case !open_path(app, d.path):
		return
	}
	app.view = view
	app.changes.mark = mark
	ensure_visible(app, false)
}

// The sidebar gives the keyboard away: a peek a key or a click moved to stays, as a
// visit (changes_peek_commit); one shown only because the sidebar got the keyboard is
// undone, so Cmd-0 then Esc leaves the reader as it was.
changes_peek_leave :: proc(app: ^App) {
	p := &app.changes.peek
	if p.active && !p.moved {
		changes_peek_end(app, true)
		return
	}
	changes_peek_commit(app)
}

// After each event: the reader follows the sidebar's selection (changes_peek_follow); a
// peek ends (changes_peek_leave) once the sidebar's Changes or History tab no longer
// has the keyboard, or is forgotten when the reader shows something else.
@(private)
changes_peek_check :: proc(app: ^App) {
	changes_peek_follow(app)
	p := &app.changes.peek
	if !p.active {
		return
	}
	if app.mode == .Changes && (app.changes.tab == .Changes || app.changes.tab == .History) && app.doc == p.shown {
		return
	}
	if app.doc != p.shown {
		changes_peek_commit(app) // forgotten
		return
	}
	changes_peek_leave(app)
}

// Called by reload_doc when `old` is replaced by `new`.
@(private)
changes_peek_remap :: proc(app: ^App, old, new: ^Document, df: Text_Diff) {
	p := &app.changes.peek
	if !p.active {
		return
	}
	if p.doc == old {
		p.doc = new
		p.view = map_view(old, new, df, p.view)
	}
	if p.loaded == old {
		p.loaded = new
	}
	if p.shown == old {
		p.shown = new
	}
}

// ]c and [c in the sidebar: the next or previous hunk row in the sidebar's order, with
// the folders and file above it opened (others stay as they were), shown in the reader.
@(private)
changes_hunk_step :: proc(app: ^App, fwd: bool) {
	c := &app.changes
	cmd := "]c" if fwd else "[c"
	if c.result == nil {
		set_message(app, "%s: reading the Git changes…", cmd)
		return
	}
	r := c.result
	// Every folder and file open, to see all hunks in order; then the user's choice back.
	// c.toggled holds the folders the user closed and the files the user opened.
	saved := make([dynamic]string, context.temp_allocator)
	for k in c.toggled {
		append(&saved, strings.clone(k, context.temp_allocator))
	}
	for i := 0; i < len(c.rows); i += 1 {
		row := c.rows[i]
		if !row.open && (row.kind == .Folder || change_row_has_hunks(app, row)) {
			set_open(c, row, true)
			changes_build_rows(app, r) // its rows come next, and are checked in turn
		}
	}
	at := c.sel
	pick, wrapped, hunks := -1, false, 0
	for row, i in c.rows {
		if row.kind != .Hunk {
			continue
		}
		hunks += 1
		if fwd && i > at && pick < 0 {
			pick = i
		}
		if !fwd && i < at {
			pick = i
		}
	}
	if pick < 0 && hunks > 0 {
		wrapped = true
		for row, i in c.rows {
			if row.kind == .Hunk {
				pick = i
				if fwd {
					break
				}
			}
		}
	}
	// The folders and file above the pick: they stay open.
	need := make(map[string]bool, 8, context.temp_allocator)
	target: Row_Key
	if pick >= 0 {
		target = row_key(r, c.rows[pick])
		depth := c.rows[pick].depth
		for i := pick - 1; i >= 0 && depth > 0; i -= 1 {
			row := c.rows[i]
			if row.kind == .Header {
				break
			}
			if row.depth < depth {
				need[toggle_key(row.section, row.kind, row.path)] = true
				depth = row.depth
			}
		}
	}
	for k in c.toggled {
		delete(k)
	}
	clear(&c.toggled)
	for k in saved {
		if k in need && k[1] == 'd' {
			continue // a closed folder above the pick: open
		}
		c.toggled[strings.clone(k)] = true
	}
	for k in need {
		if k[1] == 'f' && k not_in c.toggled {
			c.toggled[strings.clone(k)] = true // the pick's file: open
		}
	}
	if pick < 0 {
		changes_build_rows(app, r)
		set_message(app, "%s: no hunks to show", cmd)
		return
	}
	changes_build_rows(app, r)
	for row, i in c.rows {
		if row.kind == .Hunk && row_key(r, row) == target {
			c.sel = i
			break
		}
	}
	changes_move(app, 0)
	changes_peek_follow(app)
	if wrapped {
		msg := strings.clone(app.message, context.temp_allocator) // set_message writes where it points
		set_message(app, "%s, wrapped", msg)
	}
}
