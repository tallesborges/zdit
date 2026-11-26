package navcore

// Live preview for the symbol lists (Cmd-R / gs and Cmd-Shift-R / gS) and the name
// lists (gd / gr in this file, gR in all files): once the user moves the selection or
// types a filter, the reader shows the selected place while the list keeps focus. The
// name lists also mark the exact name there (preview_mark). Esc (or any other way out but Enter) restores the exact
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

// Called when a symbol list opens: ends an earlier preview (restoring it) and records
// where the reader is.
preview_begin :: proc(app: ^App) {
	preview_end(app, true)
	app.preview = {active = true, doc = app.doc, view = app.view}
}

// Shows `offset` in `d` with context, without visiting `d`. With `length`, the name of
// that many bytes there is marked.
@(private)
preview_show :: proc(app: ^App, d: ^Document, offset: int, length := 0) {
	p := &app.preview
	if !p.active {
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
	if cur, ok := app.docs[d.path]; ok && cur == d {
		delete_key(&app.docs, d.path)
	}
	nav_doc_replaced(app, d)
	if app.changes.mark.doc == d {
		app.changes.mark = {}
	}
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
	#partial switch app.mode {
	case .Symbols, .Project_Symbols, .Locations, .Project_Uses:
		return
	}
	if app.preview.active {
		preview_end(app, true)
	}
}
