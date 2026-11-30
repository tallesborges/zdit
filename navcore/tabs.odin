package navcore

import "core:strings"

// File tabs: one tab per open file, in app.tabs. The active tab is the one showing
// app.doc. Every way of showing a file (tree, picker, search, changes, jumps) goes
// through switch_doc, which adds the file's tab or focuses the one it already has.
// Each document keeps its own view (doc.last), so a tab comes back where it was left.
// Switching tabs is not a jump: Ctrl-O / Ctrl-I history is separate.

// Index of `d` in app.tabs, or -1.
tab_index :: proc(app: ^App, d: ^Document) -> int {
	if d == nil {
		return -1
	}
	for t, i in app.tabs {
		if t == d {
			return i
		}
	}
	return -1
}

// Adds a tab for `d` right of the active tab, unless it has one. Called by switch_doc
// before app.doc changes.
@(private)
tab_add :: proc(app: ^App, d: ^Document) {
	if tab_index(app, d) >= 0 {
		return
	}
	at := tab_index(app, app.doc)
	inject_at(&app.tabs, at + 1 if at >= 0 else len(app.tabs), d)
}

// Shows the tab at `delta` from the active one, wrapping around (Cmd-Shift-] / [).
tab_cycle :: proc(app: ^App, delta: int) {
	n := len(app.tabs)
	if n == 0 {
		set_message(app, "no open tabs")
		return
	}
	cur := tab_index(app, app.doc)
	if n == 1 && cur == 0 {
		set_message(app, "only one tab")
		return
	}
	i := ((max(cur, 0) + delta) % n + n) % n
	tab_show(app, app.tabs[i])
}

// Shows the tab of `d` with the view it was left in. Not a jump.
tab_show :: proc(app: ^App, d: ^Document) {
	d := d
	if d.stale {
		d = reload_doc(app, d)
	}
	if d != app.doc {
		switch_doc(app, d, d.last if d.has_last else View_State{})
		ensure_visible(app, false)
		highlight_prioritize(&app.hl, d)
	}
	app.message = ""
	if app.mode != .Tree {
		app.mode = .Normal
	}
}

// Cmd-W (when no panel is open): closes the active tab and shows the tab used before
// it (Zed: tabs.activate_on_close = "history"). Closing the last tab keeps the window
// and focuses the folder tree. Returns false in single-file mode (no folder), where
// the caller closes the window.
tab_close :: proc(app: ^App) -> bool {
	if !app.has_files {
		return false
	}
	i := tab_index(app, app.doc)
	if i < 0 {
		set_message(app, "no tab to close: Cmd-Q quits")
		return true
	}
	d := app.doc
	d.last = app.view
	d.has_last = true
	ordered_remove(&app.tabs, i)
	visual_cancel(app)
	if len(app.tabs) == 0 {
		app.doc = nil
		app.view = {}
		app.tree_shown = true
		app.mode = .Tree
		set_message(app, "closed %s", d.path)
		return true
	}
	next := app.tabs[min(i, len(app.tabs) - 1)]
	for p in app.mru {
		if p == d.path {
			continue
		}
		if dd, ok := app.docs[p]; ok && tab_index(app, dd) >= 0 {
			next = dd
			break
		}
	}
	// Show the next tab without saving the closed one's view again.
	app.doc = nil
	tab_show(app, next)
	set_message(app, "closed %s", d.path)
	return true
}

// Closes tab `i` (a middle click on it). The active tab closes as with Cmd-W. Another
// tab just leaves the strip: the reader, the focus, and the Ctrl-O / Ctrl-I history stay
// as they are (a jump into the closed file opens it again). Returns false when `i` is
// not a tab.
tab_close_at :: proc(app: ^App, i: int) -> bool {
	if i < 0 || i >= len(app.tabs) {
		return false
	}
	d := app.tabs[i]
	if d == app.doc {
		return tab_close(app)
	}
	ordered_remove(&app.tabs, i)
	set_message(app, "closed %s", d.path)
	return true
}

// The tabs Space b o closes: every tab but the shown file's (temp allocator). Empty when
// no tab is shown: then there is no tab to keep.
tab_others :: proc(app: ^App) -> []^Document {
	out := make([dynamic]^Document, context.temp_allocator)
	if tab_index(app, app.doc) < 0 {
		return out[:]
	}
	for t in app.tabs {
		if t != app.doc {
			append(&out, t)
		}
	}
	return out[:]
}

// Space b o, after the app asked about unsaved edits: closes every tab but the shown
// file's, as a middle click closes a tab. The shown file, its place, the focus, and the
// Ctrl-O history stay. A tab that still has unsaved edits stays open: the caller drops
// them first (edit_discard) or keeps them. Returns how many tabs closed.
tab_close_others :: proc(app: ^App) -> int {
	if tab_index(app, app.doc) < 0 {
		set_message(app, "no file is shown: no tab to keep")
		return 0
	}
	closed, kept := 0, 0
	for i := 0; i < len(app.tabs); {
		d := app.tabs[i]
		switch {
		case d == app.doc:
			i += 1
		case doc_dirty(app, d):
			kept += 1
			i += 1
		case:
			ordered_remove(&app.tabs, i)
			closed += 1
		}
	}
	switch {
	case closed == 0 && kept == 0:
		set_message(app, "no other tabs")
	case kept > 0:
		set_message(app, "closed %d other %s; %d with unsaved edits stay", closed, "tab" if closed == 1 else "tabs", kept)
	case:
		set_message(app, "closed %d other %s", closed, "tab" if closed == 1 else "tabs")
	}
	return closed
}

// Called by reload_doc when `old` is replaced by `new`.
@(private)
tab_remap :: proc(app: ^App, old, new: ^Document) {
	for &t in app.tabs {
		if t == old {
			t = new
		}
	}
}

// Label for a tab: the file name, plus its parent folder when another tab has the
// same file name.
tab_label :: proc(app: ^App, d: ^Document, allocator := context.temp_allocator) -> string {
	name := d.path[strings.last_index_byte(d.path, '/') + 1:]
	for t in app.tabs {
		if t == d {
			continue
		}
		if t.path[strings.last_index_byte(t.path, '/') + 1:] == name {
			parent := d.path[:max(strings.last_index_byte(d.path, '/'), 0)]
			if len(parent) == 0 {
				return name
			}
			return strings.concatenate({parent[strings.last_index_byte(parent, '/') + 1:], "/", name}, allocator)
		}
	}
	return name
}
