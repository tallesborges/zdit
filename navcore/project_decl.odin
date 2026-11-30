package navcore

import "core:strings"

// gD: the declarations of the name under the cursor in all files, from the index of
// Cmd-Shift-R and gS (project_symbols.odin). A declaration matches when its name is the
// same text, so a row can be another thing with the same name: no language server, and
// no scope. gd stays the file's own lookup, by scope.
// - The name is the run of word characters at the cursor (motion.odin).
// - The index must be complete. The first gD starts it; while files are parsed (also
//   after a change on disk), the request waits and runs once nothing is left to parse,
//   if the file, the cursor, and the mode did not change. The UI never waits for it.
// - One declaration: the cursor goes to it, as a jump (Ctrl-O comes back). Several: the
//   Cmd-Shift-R list with only them, each with its file and line (typing there lists by
//   name again). None: a message.

Project_Decl :: struct {
	pending: bool,
	doc:     ^Document, // compared, never read; cleared before it is freed
	at:      int, // cursor offset
	left:    int, // files left to parse when the message was last set
}

// The word under the cursor: [lo, hi) bytes; ok is false on a blank or punctuation.
ident_at :: proc(d: ^Document, pos: int) -> (lo, hi: int, ok: bool) {
	if d == nil || pos < 0 || pos >= len(d.text) || word_class(d.text, pos) != .Word {
		return
	}
	lo, hi = pos, pos
	for lo > 0 {
		p := prev_cp(d.text, lo)
		if word_class(d.text, p) != .Word {
			break
		}
		lo = p
	}
	for hi < len(d.text) && word_class(d.text, hi) == .Word {
		hi = next_cp(d.text, hi)
	}
	return lo, hi, true
}

// Whether `e` declares `name`: the name part of its label, not a heading or an impl
// (an impl names a type it does not declare).
decl_named :: proc(e: Symbol_Entry, name: string) -> bool {
	return e.kind != .Heading && e.kind != .Impl && e.label[e.base:] == name
}

// gD at the cursor.
pdecl_request :: proc(app: ^App) {
	d := app.doc
	p := &app.pdecl
	p.pending = false
	if !app.has_files {
		set_message(app, "gD: open a folder to find declarations in all files")
		return
	}
	if d == nil || d.binary {
		set_message(app, "gD: no name under the cursor")
		return
	}
	if _, _, ok := ident_at(d, app.view.cursor); !ok {
		set_message(app, "gD: no name under the cursor")
		return
	}
	if !app.psym.started {
		psym_start(app)
	}
	if psym_idle(app) {
		pdecl_run(app)
		return
	}
	p^ = {pending = true, doc = d, at = app.view.cursor, left = -1}
	pdecl_progress(app)
}

@(private = "file")
pdecl_progress :: proc(app: ^App) {
	p := &app.pdecl
	left := psym_pending(app)
	if left == p.left {
		return
	}
	p.left = left
	if app.snap == nil {
		set_message(app, "gD: reading the file list…")
	} else {
		set_message(app, "gD: indexing the declarations, %d files left…", left)
	}
}

// Runs a waiting gD once the index is complete, or drops it when the user moved on.
// Returns true when the screen may change.
@(private)
pdecl_poll :: proc(app: ^App) -> bool {
	p := &app.pdecl
	if !p.pending {
		return false
	}
	if app.doc == nil || app.doc != p.doc || app.view.cursor != p.at || app.mode != .Normal {
		p.pending = false
		return false
	}
	if !psym_idle(app) {
		left := p.left
		pdecl_progress(app)
		return left != p.left
	}
	p.pending = false
	pdecl_run(app)
	return true
}

// The file `d` is being replaced or freed: a waiting gD made on it is for its old text.
pdecl_doc_replaced :: proc(app: ^App, d: ^Document) {
	if app.pdecl.pending && app.pdecl.doc == d {
		app.pdecl.pending = false
		if app.mode == .Normal {
			set_message(app, "gD: the file changed; press it again")
		}
	}
}

// Looks up the name at the cursor in the complete index.
@(private = "file")
pdecl_run :: proc(app: ^App) {
	d := app.doc
	lo, hi, ok := ident_at(d, app.view.cursor)
	if !ok {
		set_message(app, "gD: no name under the cursor")
		return
	}
	name := strings.clone(string(d.text[lo:hi]), context.temp_allocator)
	ps := &app.psym
	found := make([dynamic]Psym_Match, context.temp_allocator)
	for _, f in ps.files {
		for e, i in f.entries {
			if decl_named(e, name) {
				append(&found, psym_match(f, i, 0))
			}
		}
	}
	psym_sort(found[:]) // file list order, then line order
	switch len(found) {
	case 0:
		skipped := ps.too_large + ps.too_slow
		if skipped > 0 {
			set_message(app, "gD: no declaration named %s in the indexed files (%d skipped: too large or too slow)", name, skipped)
		} else {
			set_message(app, "gD: no declaration named %s in the indexed files", name)
		}
	case 1:
		m := found[0]
		f := m.file
		e := f.entries[m.entry]
		if f.path == d.path && psym_locate(d, f.hash, e) == lo {
			set_message(app, "gD: this is the only declaration named %s", name)
			return
		}
		psym_goto(app, f, e)
		set_message(app, "gD: %s %s, %s:%d", symbol_kind_tag(e), name, f.path, line_of(app.doc, app.view.cursor) + 1)
	case:
		clear(&ps.query)
		append(&ps.query, ..transmute([]u8)name)
		open_project_symbols(app, exact = true)
		ps.sel = 0
		for m, i in ps.matches {
			// Start on the first one that is not the name under the cursor.
			e := m.file.entries[m.entry]
			if m.file.path != d.path || psym_locate(d, m.file.hash, e) != lo {
				ps.sel = i
				break
			}
		}
		psym_move(app, 0)
		set_message(app, "gD: %d declarations named %s", len(ps.matches), name)
	}
}
