package navcore

import "core:os"
import "core:strings"

import "../syntax"

// Hunk review with the keyboard in the Changes sidebar: ]c and [c select the next and
// previous hunk in the sidebar's order (across files and sections, opening the folders
// and files on the way, wrapping at the ends), and j/k and the other row keys show a
// hunk row they reach. The reader shows the hunk and marks its lines; the sidebar keeps
// the keyboard.
//
// A shown hunk is a peek, not a visit: no tab, no recent file, no jump. A file read
// only for it is dropped again when the next peek shows another file. When the sidebar
// gives the keyboard away (Esc, a click in the code, another panel, the History tab),
// the last peek stays shown and becomes one visit: one tab and one jump from where the
// reader was before the first peek, so Ctrl-O goes back there. Enter (and l on a hunk)
// opens the selected row as before, from that same place. Peeks read the working tree
// on the UI thread, as the list previews do: nothing arrives late.

Changes_Peek :: struct {
	active: bool,
	doc:    ^Document, // where the reader was before the first peek (nil: no file)
	view:   View_State,
	shown:  ^Document, // what the last peek showed (compared)
	loaded: ^Document, // read for a peek only: not a tab, not visited
}

// Shows the selected hunk row in the reader; the sidebar keeps the keyboard. Other
// rows change nothing.
@(private)
changes_peek_selected :: proc(app: ^App) {
	c := &app.changes
	if app.mode != .Changes || c.tab != .Changes || c.sel >= len(c.rows) || c.rows[c.sel].kind != .Hunk {
		return
	}
	file, hunk, section, ok := changes_row_target(app)
	if !ok {
		return
	}
	p := &c.peek
	if !p.active {
		p^ = {active = true, doc = app.doc, view = app.view}
	}
	d := changes_peek_doc(app, file.path)
	if d == nil {
		set_message(app, "%s: cannot read it", file.path)
		return
	}
	app.doc = d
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
// it still shows the peek). The file read for it stays cached when it is `keep`.
@(private)
changes_peek_end :: proc(app: ^App, restore: bool, keep := "") {
	p := &app.changes.peek
	if !p.active {
		return
	}
	if p.loaded != nil && p.loaded.path == keep {
		p.loaded = nil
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
	p^ = {}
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
	p^ = {} // the file read for the peek is kept: it becomes a tab
	app.doc, app.view = origin, origin_view
	if origin == d {
		push_jump(app)
	} else if !open_path(app, d.path) {
		return
	}
	app.view = view
	app.changes.mark = mark
	ensure_visible(app, false)
}

// After each event: a peek ends as a visit once the sidebar's Changes tab no longer has
// the keyboard, or is forgotten when the reader shows something else.
@(private)
changes_peek_check :: proc(app: ^App) {
	p := &app.changes.peek
	if !p.active {
		return
	}
	if app.mode == .Changes && app.changes.tab == .Changes && app.doc == p.shown {
		return
	}
	changes_peek_commit(app)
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
	changes_peek_selected(app)
	if wrapped {
		msg := strings.clone(app.message, context.temp_allocator) // set_message writes where it points
		set_message(app, "%s, wrapped", msg)
	}
}
