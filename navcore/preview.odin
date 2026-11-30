package navcore

import "core:os"
import "core:strings"

import "../syntax"

// Live preview for every result list: files (Ctrl-P / Space f), project text search
// (Cmd-Shift-F), the symbol lists (gs, Cmd-Shift-R / gS), and the name lists
// (gd / gr, gR). Each list has its own Preview switch (Cmd-Option-P, or the button over
// the list), kept in the user preferences (prefs.odin). On, the list is docked under the
// code (the app lays it out) and, once the user moves the selection or types a filter,
// the reader shows the selected place while the list keeps focus; names and text
// matches are marked there (preview_mark). Off, the list floats over the code and the
// selection alone does not move the reader. Esc (or any other way out but Enter) restores the exact
// file, cursor, and scroll the list was opened from; Enter makes one jump from there,
// so Ctrl-O returns to it.
//
// A preview is not a visit: it does not add a tab, touch the recent files, push a jump,
// or save a document's last view. The reader just shows another document (app.doc) or
// place (app.view) until the list closes. A file that the preview had to read is
// dropped again when the preview moves on, unless Enter opens it.
//
// The preview of a place starts from the view a commit would start from (the origin
// view in the same file, the file's last view in another), so Enter shows the same
// lines the preview showed.

Preview :: struct {
	active: bool, // a symbol list is open; `doc` and `view` are where it was opened
	shown:  bool, // the user moved or filtered: the reader follows the selection
	doc:    ^Document, // origin (nil: no file was open)
	view:   View_State,
	loaded: ^Document, // read for the preview only: not a tab, not visited
	mark:   [2]int, // the name shown, in mark_doc (byte range); empty for symbols
	mark_doc: ^Document, // compared, never read
}

// The name the preview marks in the reader: a byte range of app.doc.
preview_mark :: proc(app: ^App) -> (lo, hi: int, ok: bool) {
	p := &app.preview
	if !p.active || !p.shown || p.mark_doc == nil || p.mark_doc != app.doc || p.mark[1] <= p.mark[0] {
		return
	}
	return p.mark[0], p.mark[1], true
}

// A list with its own Preview switch.
Preview_List :: enum u8 {
	Files, // Ctrl-P / Space f
	Text, // Cmd-Shift-F (rg)
	Symbols, // gs
	Project_Symbols, // Cmd-Shift-R / gS
	Names, // gd / gr location list
	Project_Uses, // gR
}

// Off for files: a list of paths is for opening one, and each preview reads a file.
// On for the lists of places, where the context is the point.
PREVIEW_DEFAULTS :: [Preview_List]bool {
	.Files           = false,
	.Text            = true,
	.Symbols         = true,
	.Project_Symbols = true,
	.Names           = true,
	.Project_Uses    = true,
}

// The list shown in `mode`, if it is one.
preview_list :: proc(mode: Mode) -> (Preview_List, bool) {
	#partial switch mode {
	case .Picker:
		return .Files, true
	case .Grep:
		return .Text, true
	case .Symbols:
		return .Symbols, true
	case .Project_Symbols:
		return .Project_Symbols, true
	case .Locations:
		return .Names, true
	case .Project_Uses:
		return .Project_Uses, true
	}
	return {}, false
}

// The open list previews (and is docked under the code).
preview_docked :: proc(app: ^App) -> bool {
	l, ok := preview_list(app.mode)
	return ok && app.preview_on[l]
}

// Cmd-Option-P or the Preview button: turns the open list's preview on or off and
// saves the choice. Off goes back to where the list was opened; on shows the selected
// row at once. The query and the selected row stay. Returns false when no list is open.
preview_toggle :: proc(app: ^App) -> bool {
	l, ok := preview_list(app.mode)
	if !ok {
		return false
	}
	app.preview_on[l] = !app.preview_on[l]
	prefs_save(app)
	if app.preview_on[l] {
		preview_selected(app)
	} else {
		preview_origin(app)
		app.preview.shown = false
	}
	return true
}

// Shows the selected row of the open list.
@(private)
preview_selected :: proc(app: ^App) {
	#partial switch app.mode {
	case .Picker:
		picker_preview(app)
	case .Grep:
		grep_preview(app)
	case .Symbols:
		symbols_preview(app, true)
	case .Project_Symbols:
		psym_preview(app, true)
	case .Locations:
		locations_preview(app)
	case .Project_Uses:
		puses_preview(app)
	}
}

// Called when a list opens: ends an earlier preview (restoring it) and records where
// the reader is. A hunk shown from the Changes sidebar stays shown, as a visit.
preview_begin :: proc(app: ^App) {
	preview_end(app, true)
	changes_peek_commit(app)
	app.preview = {active = true, doc = app.doc, view = app.view}
}

// Shows `offset` in `d` with context, without visiting `d`. With `length`, the name of
// that many bytes there is marked.
@(private)
preview_show :: proc(app: ^App, d: ^Document, offset: int, length := 0) {
	p := &app.preview
	if !p.active || !preview_docked(app) {
		return
	}
	p.shown = true
	if p.loaded != nil && p.loaded != d {
		preview_drop_loaded(app)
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
	app.view.cursor = valid_cursor(d, offset)
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	highlight_prioritize(&app.hl, d)
	p.mark_doc = d if length > 0 else nil
	p.mark = {app.view.cursor, min(app.view.cursor + length, len(d.text))}
}

// No row is selected (no match): the reader shows the origin again; the list stays.
@(private)
preview_origin :: proc(app: ^App) {
	p := &app.preview
	if !p.active || !p.shown {
		return
	}
	preview_drop_loaded(app)
	app.doc = p.doc
	app.view = p.view
	p.mark_doc = nil
}

// The document for `rel`, read and cached when needed but not visited. nil when it
// cannot be read.
@(private)
preview_doc :: proc(app: ^App, rel: string) -> ^Document {
	if d, ok := app.docs[rel]; ok {
		if d.stale {
			return reload_doc(app, d)
		}
		return d
	}
	// A file the editor would not color is not read just to be previewed either.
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
	if app.preview.loaded != nil {
		preview_drop_loaded(app)
	}
	app.preview.loaded = d
	return d
}

// Ends the preview. With `restore`, the reader goes back to the origin (Esc); without,
// it stays where the caller puts it (Enter restores first, then jumps; see
// preview_commit).
preview_end :: proc(app: ^App, restore: bool) {
	p := &app.preview
	if !p.active {
		return
	}
	if restore && p.shown {
		app.doc = p.doc
		app.view = p.view
		if app.doc != nil && app.doc.stale {
			reload_doc(app, app.doc) // changed on disk while another file was shown
		}
	}
	if p.loaded != nil && p.loaded != app.doc {
		preview_drop_loaded(app)
	}
	app.preview = {}
}

// Enter: back to the origin, so the jump that follows records it. The file read for
// the preview stays cached when it is `keep` (the file being opened).
@(private)
preview_commit :: proc(app: ^App, keep: string) {
	p := &app.preview
	if p.loaded != nil && p.loaded.path == keep {
		p.loaded = nil
	}
	preview_end(app, true)
}

// Forgets the document read for the preview only.
@(private)
preview_drop_loaded :: proc(app: ^App) {
	d := app.preview.loaded
	app.preview.loaded = nil
	if d == nil || d == app.preview.doc || tab_index(app, d) >= 0 {
		return
	}
	if app.doc == d {
		app.doc = app.preview.doc
		app.view = app.preview.view
	}
	retire_unvisited(app, d)
}

// Forgets document `d`, read only to be shown (a preview or a sidebar peek): not a tab
// and not shown now.
@(private)
retire_unvisited :: proc(app: ^App, d: ^Document) {
	if doc_dirty(app, d) {
		return // unsaved edits are never dropped
	}
	if cur, ok := app.docs[d.path]; ok && cur == d {
		delete_key(&app.docs, d.path)
	}
	nav_doc_replaced(app, d)
	if app.changes.mark.doc == d {
		app.changes.mark = {}
	}
	inline_doc_retired(app, d)
	highlight_retire(&app.hl, d)
}

// Called by reload_doc when `old` is replaced by `new`.
@(private)
preview_remap :: proc(app: ^App, old, new: ^Document, df: Text_Diff) {
	p := &app.preview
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
	if p.mark_doc == old {
		p.mark_doc = nil // offsets in the old text; the list shows the new place
	}
}

// Keys that move the selection or change the filter of a symbol list: they start the
// preview when they change the selection or the query, and update it after that.
@(private)
user_key :: proc(ev: Event) -> bool {
	switch e in ev {
	case rune:
		return true
	case Key:
		#partial switch e {
		case .Backspace, .Up, .Down, .Ctrl_P, .Ctrl_N, .Page_Up, .Page_Down:
			return true
		}
	}
	return false
}

// Leaving a list by any way other than Enter restores the origin.
@(private)
preview_check :: proc(app: ^App) {
	if _, ok := preview_list(app.mode); ok {
		return
	}
	if app.preview.active {
		preview_end(app, true)
	}
}

// Files (Ctrl-P): the selected file at its last view, or at the top.
@(private)
picker_preview :: proc(app: ^App) {
	p := &app.picker
	if app.mode != .Picker || app.snap == nil || p.sel >= len(p.matches) {
		preview_origin(app)
		return
	}
	d := preview_doc(app, app.snap.paths[p.matches[p.sel].index])
	if d == nil {
		preview_origin(app)
		return
	}
	off := 0
	switch {
	case d == app.preview.doc:
		off = app.preview.view.cursor
	case d.has_last:
		off = d.last.cursor
	}
	preview_show(app, d, off)
}

// Project text search: the selected match, marked. rg read the file earlier: when the
// text there is no longer the query, the occurrence nearest to that line is shown.
@(private)
grep_preview :: proc(app: ^App) {
	g := &app.grep
	if app.mode != .Grep {
		return
	}
	if g.sel >= len(g.hits) {
		if g.done {
			preview_origin(app) // no match; while rg runs, the last preview stays
		}
		return
	}
	h := g.hits[g.sel]
	d := preview_doc(app, h.path)
	if d == nil || d.binary {
		preview_origin(app)
		return
	}
	query := string(g.query[:])
	off := hit_offset(d, h.line, h.col)
	if !strings.has_prefix(string(d.text[off:]), query) {
		off = locate_word(d, 0, -1, h.line - 1, query, whole = false)
	}
	preview_show(app, d, off, len(query) if strings.has_prefix(string(d.text[off:]), query) else 0)
}

// Bytes of the symbol's name at `off` in `d`, to mark it; 0 when the text there is not
// the name (an impl, a changed file, a heading cleaned of its marks).
@(private)
symbol_name_len :: proc(d: ^Document, off: int, e: Symbol_Entry) -> int {
	name := e.label[e.base:]
	if e.kind == .Impl || off < 0 || off > len(d.text) || !strings.has_prefix(string(d.text[off:]), name) {
		return 0
	}
	return len(name)
}
