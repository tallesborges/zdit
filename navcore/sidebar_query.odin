package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"

// Find and filter in the Git sidebar's two tabs, as in the folder tree
// (tree_query.odin):
//
//   f  find: the rows stay; the selection moves to a shown row that has the text.
//      Changes: a folder or file row's name as shown. History: a loaded commit's
//      subject, author name or email, or hash (from its start), or a file of an
//      opened commit (its path).
//   /  filter: only what has the text is listed. Changes: the changed files whose
//      path has it, also inside closed folders, under their folders (shown open) and
//      in their own sections (staged, unstaged, untracked). History: the commits
//      reachable from HEAD whose subject, author, or hash has it, read with
//      `git log` in the background from the newest commit on, HISTORY_PAGE matches at
//      a time (the last row reads more); with Only mine, only your commits. Commit
//      messages past the subject and diffs are not read.
//
// The text is literal and matched without ASCII case. Both start with a typing step
// (every letter is text; Down / Up move; Enter ends the typing), then the find goes on
// with n / N and the filter is browsed. Esc, in either step, puts back the selection,
// scroll, and opened folders, files, and commits from before. Switching tabs or hiding
// the sidebar ends them the same way. Leaving the sidebar for the code ends a find
// where it is and a Changes filter as Esc does (as in the tree); a History filter
// stays, so a diff read from it can be left and come back to.

Side_Query :: struct {
	kind:         Tree_Query_Kind,
	typing:       bool,
	text:         [dynamic]u8, // as typed
	lower:        [dynamic]u8, // ASCII lowercase
	saved_sel:    int,
	saved_scroll: int,
	saved_open:   map[string]bool, // owned keys: Changes.toggled or History.open when it started
	saved_row:    Row_Key, // Changes: the selected row (path owned)
	saved_hist:   History_Key, // History: the selected row (owned)
}

// The full History list while a filter shows its matches instead (owned).
@(private)
History_Saved :: struct {
	on:       bool,
	arena:    virtual.Arena,
	arena_ok: bool,
	commits:  [dynamic]History_Commit,
	more:     bool,
	dirty:    bool, // the list must be read again when it comes back
}

@(private)
side_query_free_saved :: proc(q: ^Side_Query) {
	for k in q.saved_open {
		delete(k)
	}
	delete(q.saved_open)
	q.saved_open = nil
	delete(q.saved_row.path)
	q.saved_row = {}
	delete(q.saved_hist.hash)
	delete(q.saved_hist.path)
	q.saved_hist = {}
}

@(private)
side_query_destroy :: proc(q: ^Side_Query) {
	side_query_free_saved(q)
	delete(q.text)
	delete(q.lower)
	q^ = {}
}

@(private)
copy_set :: proc(m: map[string]bool) -> map[string]bool {
	out := make(map[string]bool, len(m))
	for k in m {
		out[strings.clone(k)] = true
	}
	return out
}

@(private)
replace_set :: proc(dst: ^map[string]bool, src: map[string]bool) {
	for k in dst {
		delete(k)
	}
	clear(dst)
	for k in src {
		dst[strings.clone(k)] = true
	}
}

// Whether `hay` has `needle` (ASCII lowercase), without ASCII case.
@(private)
contains_fold :: proc(hay, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	outer: for i := 0; i + len(needle) <= len(hay); i += 1 {
		for k in 0 ..< len(needle) {
			if lower_byte(hay[i + k]) != needle[k] {
				continue outer
			}
		}
		return true
	}
	return false
}

// Whether a commit has the text: its subject, author name or email, or the start of
// its hash.
commit_matches :: proc(subject, author, email, hash, needle: string) -> bool {
	if len(needle) == 0 {
		return false
	}
	if len(needle) <= len(hash) && contains_fold(hash[:len(needle)], needle) {
		return true
	}
	return contains_fold(subject, needle) || contains_fold(author, needle) || contains_fold(email, needle)
}

// The query of the tab that has the sidebar (Branches: its filter, branches.odin).
side_query :: proc(app: ^App) -> ^Side_Query {
	#partial switch app.changes.tab {
	case .History:
		return &app.history.q
	case .Branches:
		return &app.branches.q
	}
	return &app.changes.q
}

// Whether the Changes rows are filtered (a filter with text).
changes_filtering :: proc(app: ^App) -> bool {
	q := &app.changes.q
	return q.kind == .Filter && len(q.lower) > 0
}

// Whether the History rows are a filter's matches.
history_filtering :: proc(app: ^App) -> bool {
	return app.history.saved.on
}

// Whether a History filter is reading git log.
history_searching :: proc(app: ^App) -> bool {
	for j in app.history.jobs {
		if j.kind == .Filter && j.gen == app.history.fgen {
			return true
		}
	}
	return false
}

// Whether a changed file's path has the filter's text.
@(private)
changes_path_match :: proc(c: ^Changes, path: string) -> bool {
	return contains_fold(path, string(c.q.lower[:]))
}

// The rows that match the find or filter (temp allocator).
side_matches :: proc(app: ^App, tab: Sidebar_Tab) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	if tab == .Changes {
		c := &app.changes
		needle := string(c.q.lower[:])
		if len(needle) == 0 || c.result == nil {
			return nil
		}
		for row, i in c.rows {
			#partial switch row.kind {
			case .File:
				if contains_fold(row.path if c.q.kind == .Filter else row.label, needle) {
					append(&out, i)
				}
			case .Folder:
				if c.q.kind == .Find && contains_fold(row.label, needle) {
					append(&out, i)
				}
			}
		}
		return out[:]
	}
	h := &app.history
	needle := string(h.q.lower[:])
	if len(needle) == 0 {
		return nil
	}
	for row, i in h.rows {
		#partial switch row.kind {
		case .Commit:
			c := h.commits[row.commit]
			if h.q.kind == .Filter || commit_matches(c.subject, c.author, c.email, c.hash, needle) {
				append(&out, i)
			}
		case .File:
			if h.q.kind == .Find && contains_fold(history_row_file(app, row).path, needle) {
				append(&out, i)
			}
		}
	}
	return out[:]
}

// What the sidebar title shows while a find or filter runs: its label and how many
// rows match.
side_query_info :: proc(app: ^App) -> (label, info: string, ok: bool) {
	if app.changes.tab == .Branches {
		return branches_query_info(app)
	}
	q := side_query(app)
	if q.kind == .None {
		return
	}
	text := string(q.text[:])
	label = fmt.tprintf("%s %q", "filter" if q.kind == .Filter else "find", text)
	tab := app.changes.tab
	n := len(side_matches(app, tab))
	searching := tab == .History && q.kind == .Filter && history_searching(app)
	switch {
	case len(text) == 0:
		info = "type"
	case n == 0 && searching:
		info = "searching…"
	case n == 0:
		info = "no match"
	case q.kind == .Find:
		at := side_match_index(app, tab)
		info = fmt.tprintf("%d/%d", at + 1, n) if at >= 0 else fmt.tprintf("%d shown", n)
	case:
		more := tab == .History && app.history.more
		info = fmt.tprintf("%d%s%s", n, "+" if more else "", " …" if searching else "")
	}
	return label, info, true
}

@(private)
side_sel :: proc(app: ^App, tab: Sidebar_Tab) -> int {
	return app.history.sel if tab == .History else app.changes.sel
}

@(private)
side_set_sel :: proc(app: ^App, tab: Sidebar_Tab, sel: int) {
	if tab == .History {
		app.history.sel = sel
		history_move(app, 0)
	} else {
		app.changes.sel = sel
		changes_move(app, 0)
	}
}

@(private)
side_match_index :: proc(app: ^App, tab: Sidebar_Tab) -> int {
	sel := side_sel(app, tab)
	for m, i in side_matches(app, tab) {
		if m == sel {
			return i
		}
	}
	return -1
}

// `/` or `f` in a tab: starts typing the text.
@(private)
side_query_start :: proc(app: ^App, kind: Tree_Query_Kind) {
	tab := app.changes.tab
	side_query_cancel(app, tab, false)
	q := side_query(app)
	q.kind = kind
	q.typing = true
	if tab == .History {
		h := &app.history
		q.saved_sel, q.saved_scroll = h.sel, h.scroll
		q.saved_open = copy_set(h.open)
		q.saved_hist = history_sel_key(app)
	} else {
		c := &app.changes
		q.saved_sel, q.saved_scroll = c.sel, c.scroll
		q.saved_open = copy_set(c.toggled)
		if c.result != nil && c.sel < len(c.rows) && c.rows[c.sel].kind != .Header {
			q.saved_row = row_key(c.result, c.rows[c.sel])
			q.saved_row.path = strings.clone(q.saved_row.path)
		}
	}
	what := "a commit's subject, author, or hash" if tab == .History else "a name"
	if kind == .Filter {
		if tab == .History {
			set_message(app, "filter: type a subject, author, or hash (all history); Enter ends the typing, Esc: all commits")
		} else {
			set_message(app, "filter: type a path; Enter ends the typing, Esc: all changes")
		}
	} else {
		set_message(app, "find: type %s; Enter ends the typing, then n / N go on, Esc goes back", what)
	}
}

// Ends the find or filter of `tab`. `restore`: puts back the selection, scroll, and
// opened rows from before (Esc); else the selection stays where it is.
@(private)
side_query_cancel :: proc(app: ^App, tab: Sidebar_Tab, restore: bool) {
	q := &app.history.q if tab == .History else &app.changes.q
	if q.kind == .None {
		return
	}
	kind := q.kind
	clear(&q.text)
	clear(&q.lower)
	q.kind = .None
	q.typing = false
	if tab == .History {
		h := &app.history
		if restore {
			replace_set(&h.open, q.saved_open)
		}
		if h.saved.on {
			history_unswap(app)
		}
		if restore {
			history_build_rows(app, q.saved_hist)
			if len(q.saved_hist.hash) == 0 {
				h.sel = clamp(q.saved_sel, 0, max(len(h.rows) - 1, 0))
			}
			h.scroll = clamp(q.saved_scroll, 0, max(len(h.rows) - max(h.view_rows, 1), 0))
			history_move(app, 0)
		} else {
			history_rebuild(app)
		}
		if h.saved.dirty {
			h.saved.dirty = false
			history_refresh(app)
		}
	} else {
		c := &app.changes
		if restore {
			replace_set(&c.toggled, q.saved_open)
		}
		changes_build_rows(app, c.result)
		if restore {
			if !changes_select_key(app, q.saved_row) {
				c.sel = clamp(q.saved_sel, 0, max(len(c.rows) - 1, 0))
			}
			c.scroll = clamp(q.saved_scroll, 0, max(len(c.rows) - max(c.view_rows, 1), 0))
			changes_move(app, 0)
		}
	}
	side_query_free_saved(q)
	if restore {
		if kind == .Filter {
			set_message(app, "filter off: all commits" if tab == .History else "filter off: all changes")
		} else {
			set_message(app, "find cancelled")
		}
	}
}

// Selects the row with key `k`; false when it is not listed.
@(private)
changes_select_key :: proc(app: ^App, k: Row_Key) -> bool {
	c := &app.changes
	if c.result == nil || len(k.path) == 0 {
		return false
	}
	for row, i in c.rows {
		if row.kind != .Header && row_key(c.result, row) == k {
			c.sel = i
			changes_move(app, 0)
			return true
		}
	}
	return false
}

// Called after each event and frame: a find or filter ends when its tab is not shown
// (as Esc), or when the keyboard leaves the sidebar: a find where it is, a Changes
// filter as Esc; a History filter stays (its typing ends).
@(private)
side_query_check :: proc(app: ^App) {
	c := &app.changes
	in_sidebar := app.mode == .Changes
	if bq := &app.branches.q; bq.typing && (!in_sidebar || !c.shown || c.tab != .Branches) {
		bq.typing = false // the Branches filter stays (branches.odin); its typing ends
	}
	if c.q.kind != .None && (!c.shown || c.tab != .Changes || !in_sidebar) {
		side_query_cancel(app, .Changes, c.q.kind == .Filter || !c.shown || c.tab != .Changes)
	}
	h := &app.history
	if h.q.kind != .None {
		switch {
		case !c.shown || c.tab != .History:
			side_query_cancel(app, .History, true)
		case !in_sidebar && h.q.kind == .Find:
			side_query_cancel(app, .History, false)
		case !in_sidebar:
			h.q.typing = false
		}
	}
}

// Keys while the text has the keyboard.
@(private)
side_query_input :: proc(app: ^App, ev: Event) {
	q := side_query(app)
	tab := app.changes.tab
	switch e in ev {
	case rune:
		if e >= 32 && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&q.text, ..buf[:n])
			side_query_changed(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			side_query_cancel(app, tab, true)
		case .Backspace:
			if len(q.text) == 0 {
				side_query_cancel(app, tab, true)
			} else {
				pop_rune(&q.text)
				side_query_changed(app)
			}
		case .Enter:
			side_query_enter(app)
		case .Down, .Ctrl_N:
			side_query_step(app, true)
		case .Up, .Ctrl_P:
			side_query_step(app, false)
		}
	}
}

// Down / Up while typing: the next row of the filter, or the next match of the find.
@(private)
side_query_step :: proc(app: ^App, fwd: bool) {
	tab := app.changes.tab
	if side_query(app).kind == .Find {
		side_find_step(app, fwd, false)
	} else if tab == .History {
		history_move(app, 1 if fwd else -1)
	} else {
		changes_move(app, 1 if fwd else -1)
	}
}

@(private)
side_query_changed :: proc(app: ^App) {
	tab := app.changes.tab
	q := side_query(app)
	clear(&q.lower)
	for c in q.text {
		append(&q.lower, lower_byte(c))
	}
	text := string(q.text[:])
	if q.kind == .Find {
		// From the row where f was typed, that row included.
		side_set_sel(app, tab, q.saved_sel)
		if len(text) == 0 {
			side_restore_scroll(app, tab)
			set_message(app, "find: type the text")
			return
		}
		if !side_find_step(app, true, true) {
			side_restore_scroll(app, tab)
		}
		return
	}
	if tab == .History {
		history_filter_apply(app)
		if len(text) == 0 {
			set_message(app, "filter: type a subject, author, or hash")
		} else {
			set_message(app, "filter %q: searching the history…", text)
		}
		return
	}
	c := &app.changes
	changes_build_rows(app, c.result)
	if len(text) == 0 {
		if !changes_select_key(app, q.saved_row) {
			c.sel = clamp(q.saved_sel, 0, max(len(c.rows) - 1, 0))
		}
		side_restore_scroll(app, tab)
		set_message(app, "filter: type a path")
		return
	}
	// The selection stays on a matching file; else the first one.
	matches := side_matches(app, .Changes)
	keep := false
	for m in matches {
		keep = keep || m == c.sel
	}
	if !keep && len(matches) > 0 {
		c.sel = matches[0]
		c.scroll = 0
	}
	changes_move(app, 0)
	if len(matches) == 0 {
		set_message(app, "filter %q: no changed file path has it", text)
	} else {
		set_message(app, "filter %q: %d %s", text, len(matches), "file" if len(matches) == 1 else "files")
	}
}

@(private)
side_restore_scroll :: proc(app: ^App, tab: Sidebar_Tab) {
	q := side_query(app)
	if tab == .History {
		h := &app.history
		h.scroll = clamp(q.saved_scroll, 0, max(len(h.rows) - max(h.view_rows, 1), 0))
		history_move(app, 0)
	} else {
		c := &app.changes
		c.scroll = clamp(q.saved_scroll, 0, max(len(c.rows) - max(c.view_rows, 1), 0))
		changes_move(app, 0)
	}
}

// Enter while typing: the typing ends. With no text the find or filter ends; a find
// with no match ends too. A filter with no match keeps the keyboard (a History filter
// that is still searching does not).
@(private)
side_query_enter :: proc(app: ^App) {
	tab := app.changes.tab
	q := side_query(app)
	text := string(q.text[:])
	if len(text) == 0 {
		side_query_cancel(app, tab, true)
		return
	}
	n := len(side_matches(app, tab))
	if q.kind == .Filter {
		searching := tab == .History && history_searching(app)
		if n == 0 && !searching {
			set_message(app, "filter %q: no match; change the text, or Esc", text)
			return
		}
		q.typing = false
		set_message(app, "filter %q: j / k move, Enter opens, / edits, Esc: all %s", text, "commits" if tab == .History else "changes")
		return
	}
	if n == 0 {
		msg := fmt.tprintf("find %q: no shown row has it (/ filters all of them)", text)
		side_query_cancel(app, tab, true)
		set_message(app, "%s", msg)
		return
	}
	q.typing = false
	set_message(app, "find %q: %d/%d. n / N next / previous, Esc goes back", text, side_match_index(app, tab) + 1, n)
}

// The next (or previous) match, from the selection (`here`: the selected row counts).
// Wraps. Returns false when no row matches.
@(private)
side_find_step :: proc(app: ^App, fwd, here: bool) -> bool {
	tab := app.changes.tab
	text := string(side_query(app).text[:])
	matches := side_matches(app, tab)
	if len(matches) == 0 {
		set_message(app, "find %q: no shown row has it (/ filters all of them)", text)
		return false
	}
	sel := side_sel(app, tab)
	pick := -1
	wrapped := false
	if fwd {
		for m, i in matches {
			if m > sel || (here && m == sel) {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = 0, true
		}
	} else {
		for i := len(matches) - 1; i >= 0; i -= 1 {
			if matches[i] < sel || (here && matches[i] == sel) {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = len(matches) - 1, true
		}
	}
	side_set_sel(app, tab, matches[pick])
	set_message(app, "find %q: %d/%d%s", text, pick + 1, len(matches), ", wrapped" if wrapped else "")
	return true
}

// The keys of the sidebar while a find or filter is on, before its usual keys. Returns
// true when used. A prefix (g, Space) was handled before.
@(private)
side_query_event :: proc(app: ^App, ev: Event) -> bool {
	q := side_query(app)
	if q.kind == .None {
		return false
	}
	if q.typing {
		side_query_input(app, ev)
		return true
	}
	tab := app.changes.tab
	if q.kind == .Find {
		switch e in ev {
		case rune:
			switch e {
			case 'n':
				side_find_step(app, true, false)
				return true
			case 'N':
				side_find_step(app, false, false)
				return true
			}
		case Key:
			if e == .Escape {
				side_query_cancel(app, tab, true)
				return true
			}
		}
		return false // the tab's usual keys
	}
	if tab == .History {
		history_filter_key(app, ev)
	} else {
		changes_filter_key(app, ev)
	}
	return true
}

// ---------------------------------------------------------------- Changes filter

@(private)
changes_filter_key :: proc(app: ^App, ev: Event) {
	c := &app.changes
	page := max(c.view_rows - 1, 1)
	switch e in ev {
	case rune:
		switch e {
		case 'j':
			changes_move(app, 1)
		case 'k':
			changes_move(app, -1)
		case 'G':
			changes_move(app, len(c.rows))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case 'l', 'o':
			changes_filter_open(app, c.sel)
		case 'h':
			changes_select_parent(app)
		case '/':
			c.q.typing = true
			set_message(app, "filter: edit the path; Enter ends the typing")
		}
	case Key:
		#partial switch e {
		case .Escape:
			side_query_cancel(app, .Changes, true)
		case .Enter, .Right:
			changes_filter_open(app, c.sel)
		case .Left:
			changes_select_parent(app)
		case .Down:
			changes_move(app, 1)
		case .Up:
			changes_move(app, -1)
		case .Page_Down, .Ctrl_D:
			changes_move(app, page)
		case .Page_Up, .Ctrl_U:
			changes_move(app, -page)
		}
	}
}

// Enter, l, o, or a click on row `row` of a Changes filter: the filter ends and the
// whole list shows that row, its folders open; a file or hunk then opens in the code
// as Enter does, a folder stays selected.
@(private)
changes_filter_open :: proc(app: ^App, row: int) {
	c := &app.changes
	if c.result == nil || row < 0 || row >= len(c.rows) || c.rows[row].kind == .Header {
		return
	}
	r := c.rows[row]
	key := row_key(c.result, r)
	key.path = strings.clone(key.path, context.temp_allocator)
	side_query_cancel(app, .Changes, false)
	// Every folder above the row opens (folders are open unless closed by the user).
	for i := 0; i < len(key.path); i += 1 {
		if key.path[i] == '/' {
			if k, ok := delete_key(&c.toggled, toggle_key(r.section, .Folder, key.path[:i])); ok {
				delete(k)
			}
		}
	}
	if r.kind == .Folder {
		if k, ok := delete_key(&c.toggled, toggle_key(r.section, .Folder, key.path)); ok {
			delete(k)
		}
	}
	changes_build_rows(app, c.result)
	if !changes_select_key(app, key) {
		return
	}
	c.scroll = max(0, c.sel - max(c.view_rows, 1) / 3)
	changes_move(app, 0)
	if r.kind == .Folder {
		set_message(app, "%s: shown open in all changes", key.path)
		return
	}
	changes_activate(app)
}

// ---------------------------------------------------------------- History filter

@(private)
history_filter_key :: proc(app: ^App, ev: Event) {
	h := &app.history
	page := max(h.view_rows - 1, 1)
	switch e in ev {
	case rune:
		switch e {
		case 'j':
			history_move(app, 1)
		case 'k':
			history_move(app, -1)
		case 'G':
			history_move(app, len(h.rows))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case 'l':
			history_right(app)
		case 'h':
			history_left(app)
		case 'o':
			history_activate(app)
		case 'm':
			history_toggle_mine(app)
		case 'r':
			history_refresh(app)
			set_message(app, "filter: searching again…")
		case '/':
			h.q.typing = true
			set_message(app, "filter: edit the text; Enter ends the typing")
		}
	case Key:
		#partial switch e {
		case .Escape:
			side_query_cancel(app, .History, true)
		case .Enter:
			history_activate(app)
		case .Right:
			history_right(app)
		case .Left:
			history_left(app)
		case .Down:
			history_move(app, 1)
		case .Up:
			history_move(app, -1)
		case .Page_Down, .Ctrl_D:
			history_move(app, page)
		case .Page_Up, .Ctrl_U:
			history_move(app, -page)
		}
	}
}

// The filter's text changed: with text, the matches replace the list and a new search
// starts (an older one stops); without, the list comes back.
@(private)
history_filter_apply :: proc(app: ^App) {
	h := &app.history
	history_filter_stop(app)
	if len(h.q.lower) == 0 {
		if h.saved.on {
			history_unswap(app)
		}
		history_build_rows(app, h.q.saved_hist)
		h.scroll = clamp(h.q.saved_scroll, 0, max(len(h.rows) - max(h.view_rows, 1), 0))
		history_move(app, 0)
		return
	}
	if !h.saved.on {
		history_swap(app)
	} else {
		history_clear_list(h)
	}
	history_start_filter(app, 0)
	history_build_rows(app, {})
	h.scroll = 0
}

// The full list goes aside; the shown list is empty until matches come.
@(private)
history_swap :: proc(app: ^App) {
	h := &app.history
	s := &h.saved
	s.on = true
	s.arena, s.arena_ok, s.commits, s.more = h.arena, h.arena_ok, h.commits, h.more
	// A read of the full list that runs now is dropped; the list is read again later.
	s.dirty = history_reading(app) || h.dirty
	h.dirty = false
	h.gen += 1
	h.arena, h.commits = {}, {}
	h.arena_ok = virtual.arena_init_growing(&h.arena) == nil
	h.more = false
}

// The full list comes back.
@(private)
history_unswap :: proc(app: ^App) {
	h := &app.history
	history_filter_stop(app)
	if h.arena_ok {
		virtual.arena_destroy(&h.arena)
	}
	delete(h.commits)
	s := &h.saved
	h.arena, h.arena_ok, h.commits, h.more = s.arena, s.arena_ok, s.commits, s.more
	dirty := s.dirty
	h.saved = {}
	h.saved.dirty = dirty
}

@(private)
history_clear_list :: proc(h: ^History) {
	if h.arena_ok {
		virtual.arena_destroy(&h.arena)
	}
	h.arena = {}
	h.arena_ok = virtual.arena_init_growing(&h.arena) == nil
	clear(&h.commits)
	h.more = false
}

// Stops the filter's searches: their results are dropped.
@(private)
history_filter_stop :: proc(app: ^App) {
	h := &app.history
	h.fgen += 1
	for job in h.jobs {
		if job.kind == .Filter {
			sync.atomic_store(&job.quit, true)
			sync.mutex_lock(&job.mutex)
			if job.running {
				_ = os.process_kill(job.process)
			}
			sync.mutex_unlock(&job.mutex)
		}
	}
}

// Starts a search for the filter's text from commit `skip` (0: the newest), for
// HISTORY_PAGE matches.
@(private)
history_start_filter :: proc(app: ^App, skip: int) {
	h := &app.history
	job := history_job(app, .Filter)
	job.gen = h.fgen
	job.skip = skip
	job.limit = HISTORY_PAGE
	job.key = strings.clone(string(h.q.lower[:]))
	if h.only_mine && len(h.email) > 0 {
		job.mine = strings.clone(h.email)
	}
	job_args(job, "log", "--no-color", "-z", "--date=short", "--format=%H%x1f%h%x1f%P%x1f%an%x1f%ae%x1f%ad%x1f%s")
	if skip > 0 {
		job_args(job, fmt.tprintf("--skip=%d", skip))
	}
	if len(job.mine) > 0 {
		job_args(job, "-i", "-F", fmt.tprintf("--author=<%s>", job.mine))
	}
	job_args(job, history_rev(h), "--")
	history_job_start(app, job)
}

// The next page of matches: the last row of a filter.
@(private)
history_filter_more :: proc(app: ^App) {
	h := &app.history
	if !h.more || history_searching(app) {
		return
	}
	history_start_filter(app, h.fscanned)
	h.rows_rev += 1
	set_message(app, "filter: searching older commits…")
}

// The worker of a filter search: reads `git log` as it comes and keeps the records
// that match, HISTORY_PAGE of them at most; the main thread takes them as they come
// (history_take_found).
@(private)
history_filter_scan :: proc(job: ^History_Job) {
	stopped, ok := history_git_stream(job, job.args[:], job, proc(data: rawptr, chunk: []u8) -> bool {
		job := (^History_Job)(data)
		append(&job.pending, ..chunk)
		start := 0
		stop := false
		for i := 0; i < len(job.pending); i += 1 {
			if job.pending[i] != 0 {
				continue
			}
			if history_filter_record(job, string(job.pending[start:i])) {
				stop = true
				start = i + 1
				break
			}
			start = i + 1
		}
		remove_range(&job.pending, 0, start)
		return stop
	})
	if ok && !stopped && len(job.pending) > 0 {
		history_filter_record(job, string(job.pending[:]))
	}
	job.ok = ok
}

// One `git log -z` record of a filter search. Returns true when the page is full.
@(private)
history_filter_record :: proc(job: ^History_Job, record: string) -> bool {
	rec := strings.trim_left(record, "\n")
	if len(rec) == 0 {
		return false
	}
	job.scanned += 1
	f: [7]string
	rest := rec
	for k in 0 ..< 6 {
		i := strings.index_byte(rest, 0x1f)
		if i < 0 {
			return false
		}
		f[k], rest = rest[:i], rest[i + 1:]
	}
	f[6] = rest
	if !commit_matches(f[6], f[3], f[4], f[0], job.key) {
		return false
	}
	sync.mutex_lock(&job.mutex)
	append(&job.found, ..transmute([]u8)rec)
	append(&job.found, 0)
	job.nfound += 1
	full := job.nfound >= job.limit
	job.full = full
	sync.mutex_unlock(&job.mutex)
	if job.notify != nil {
		job.notify()
	}
	return full
}

// Takes the matches a filter search found since the last call. Returns true when some
// came.
@(private)
history_take_found :: proc(app: ^App, job: ^History_Job) -> bool {
	h := &app.history
	sync.mutex_lock(&job.mutex)
	found := job.found
	job.found = {}
	sync.mutex_unlock(&job.mutex)
	defer delete(found)
	if len(found) == 0 || job.gen != h.fgen || !h.saved.on || !h.arena_ok {
		return false
	}
	more := h.more
	history_parse_log(h, string(found[:]), max(int))
	h.more = more
	return true
}
