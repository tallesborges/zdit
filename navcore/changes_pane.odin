package navcore

import "core:fmt"
import "core:slice"
import "core:strings"

// The Git changes sidebar on the right of the code. Cmd-0 or Ctrl-Shift-G shows it and
// gives it the keyboard; pressed again from the sidebar it hides it. The button at the right of
// the status bar shows and hides it without moving the keyboard focus. A project folder
// opened as a new session shows it once, without the keyboard, when its first Git read
// lists changes (changes_auto_show).
//
// Rows: a title per section (staged, unstaged, untracked), the changed files grouped
// by folder (a chain of folders with nothing else in them is one row, "src/core"), and
// under an opened file its hunks. Folders start open, files closed. Enter or a click on
// a file opens it and jumps to its first hunk; on a hunk, to that hunk. The sidebar
// stays, the code gets the keyboard, and Ctrl-O goes back. Esc gives the keyboard back
// without hiding the sidebar. Read-only: nothing here stages or commits.

// Width of the sidebar in cells, and whether it must cover the code instead of taking
// room from it (a window too narrow for the tree, the sidebar, and some code). Dragging
// its left edge (app/mouse.odin) sets Changes.cols for both tabs, kept while zdit runs.
CHANGES_PANE_MIN :: 18
CHANGES_PANE_MAX :: 48 // the automatic width's limit
CHANGES_PANE_DRAG_MAX :: 160 // the dragged width's limit
CHANGES_CODE_MIN :: 30 // cells of code kept when the sidebar takes its room

// `user_cols`: the width set by dragging the sidebar's left edge (Changes.cols), or 0 for
// the automatic one. Either way the window must leave CHANGES_CODE_MIN cells of code.
changes_pane_cols :: proc(window_cols, tree_cols: int, user_cols := 0) -> (cols: int, overlay: bool) {
	want := clamp(window_cols / 4, 24, CHANGES_PANE_MAX)
	if user_cols > 0 {
		want = clamp(user_cols, CHANGES_PANE_MIN, CHANGES_PANE_DRAG_MAX)
	}
	room := window_cols - tree_cols - CHANGES_CODE_MIN
	switch {
	case room >= want:
		return want, false
	case room >= CHANGES_PANE_MIN:
		return room, false
	}
	return clamp(window_cols - 4, 1, want), true
}

// The width a drag of the sidebar's left edge asks for (`cols` cells from the window's
// right edge): at least CHANGES_PANE_MIN, at most what leaves CHANGES_CODE_MIN cells of
// code next to it. A window too narrow for that (the sidebar covers the code) allows up
// to 4 cells less than the window.
changes_drag_cols :: proc(window_cols, tree_cols, cols: int) -> int {
	room := window_cols - tree_cols - CHANGES_CODE_MIN
	if room < CHANGES_PANE_MIN {
		room = window_cols - 4
	}
	return clamp(cols, CHANGES_PANE_MIN, clamp(room, CHANGES_PANE_MIN, CHANGES_PANE_DRAG_MAX))
}

// Cmd-0, Ctrl-Shift-G: shows the Changes tab of the sidebar and gives it the keyboard;
// from it, hides the sidebar (from the History tab: shows Changes).
open_changes :: proc(app: ^App) {
	if !project_activate(app) {
		set_message(app, "open a folder to see its Git changes")
		return
	}
	if app.mode == .Changes && app.changes.tab == .Changes {
		hide_changes(app)
		return
	}
	app.changes.tab = .Changes
	focus_changes(app)
}

// The status bar button: shows or hides the sidebar; the keyboard stays where it is
// (with no file open, the sidebar gets it).
toggle_changes_pane :: proc(app: ^App) {
	if !project_activate(app) {
		return
	}
	if app.changes.shown {
		hide_changes(app)
		return
	}
	show_changes(app)
	if app.doc == nil && app.mode == .Normal {
		focus_changes(app)
	}
}

// Gives the sidebar the keyboard (showing it first).
focus_changes :: proc(app: ^App) {
	c := &app.changes
	show_changes(app)
	if app.mode != .Changes {
		c.ret = app.mode
		visual_cancel(app) // the code loses the keyboard, as for the other panels
	}
	app.mode = .Changes
	app.message = ""
	prefix_clear(app)
}

@(private)
show_changes :: proc(app: ^App) {
	c := &app.changes
	c.auto_arm, c.auto_fit = false, false
	if !c.shown {
		c.shown = true
		changes_refresh(app)
	} else if c.dirty {
		changes_refresh(app)
	}
	if c.tab == .History {
		history_wanted(app)
	} else if c.tab == .PRs {
		prs_wanted(app)
	} else if c.tab == .Branches {
		branches_wanted(app)
	}
}

hide_changes :: proc(app: ^App) {
	app.changes.shown = false
	app.changes.auto_arm, app.changes.auto_fit = false, false
	if app.mode == .Changes {
		close_changes(app)
	}
}

// A project folder was opened as a new session (not a file, not a PR review): its first
// Git read, the one the tree or the open file starts anyway, shows the sidebar once
// when it lists staged, unstaged, or untracked changes (changes_auto_show).
changes_auto_show_arm :: proc(app: ^App) {
	if app.has_files && !app.lone && app.changes.result == nil && !app.changes.shown {
		app.changes.auto_arm = true
	}
}

// The session is no longer shown, or the user chose otherwise: the first read shows nothing.
changes_auto_show_disarm :: proc(app: ^App) {
	app.changes.auto_arm = false
}

// Called when a Git read is taken. Shows the Changes tab without the keyboard: the
// code, its cursor, and the mode stay, and no row is previewed until the sidebar gets
// the keyboard (changes_peek_follow). A clean folder, a failed read, and later reads
// show nothing; showing, hiding, or focusing the sidebar first cancels it.
@(private)
changes_auto_show :: proc(app: ^App) {
	c := &app.changes
	if !c.auto_arm {
		return
	}
	c.auto_arm = false
	r := c.result
	if c.shown || r == nil || len(r.error) > 0 || len(r.files) == 0 {
		return
	}
	c.shown = true
	c.tab = .Changes
	c.auto_fit = true
}

// The layout's answer for a sidebar shown by changes_auto_show: when it would cover the
// code (a narrow window), it goes away again. Called once, by the first layout.
changes_auto_fit :: proc(app: ^App, overlay: bool) {
	c := &app.changes
	if !c.auto_fit {
		return
	}
	c.auto_fit = false
	if overlay {
		c.shown = false
	}
}

// Takes the keyboard from the sidebar (a click elsewhere); the sidebar stays.
blur_changes :: proc(app: ^App) {
	if app.mode == .Changes {
		close_changes(app)
	}
}

// Gives the keyboard back to where it was before the sidebar got it.
// A row shown from the sidebar stays shown, as a visit (changes_peek.odin).
@(private)
close_changes :: proc(app: ^App) {
	changes_peek_leave(app)
	switch {
	case app.changes.ret == .Tree && app.tree_shown:
		app.mode = .Tree
	case app.doc != nil:
		app.mode = .Normal
	case app.tree_shown:
		app.mode = .Tree
	case:
		app.mode = .Normal
	}
}

// Whether a file event can change what the sidebar lists, so git must run again: a
// listed file, a .gitignore, or a path that appears or goes away outside an ignored
// folder. Writes under ignored folders (a build) do not run git.
@(private)
changes_event_counts :: proc(app: ^App, path: string) -> bool {
	switch {
	case app.snap == nil:
		return true
	case app.files.walked:
		return false // not a Git work tree
	case path in app.snap.index_of:
		return true
	case path == ".gitignore" || strings.has_suffix(path, "/.gitignore"):
		return true
	}
	return listing_changed(app, path)
}

// Rows that fit below the sidebar title. Called by the UI layout.
changes_set_rows :: proc(app: ^App, rows: int) {
	c := &app.changes
	if max(rows, 1) != c.view_rows {
		c.view_rows = max(rows, 1)
		changes_move(app, 0)
	}
	history_set_rows(app, rows)
	prs_set_rows(app, rows)
	branches_set_rows(app, rows)
}

// ---------------------------------------------------------------- rows

@(private)
toggle_key :: proc(section: Change_Section, kind: Change_Row_Kind, path: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%d%c%s", int(section), 'd' if kind == .Folder else 'f', path, allocator = allocator)
}

// Whether a folder or file row is open: folders start open, files closed.
@(private)
row_is_open :: proc(c: ^Changes, section: Change_Section, kind: Change_Row_Kind, path: string) -> bool {
	toggled := toggle_key(section, kind, path) in c.toggled
	return !toggled if kind == .Folder else toggled
}

@(private)
set_open :: proc(c: ^Changes, row: Change_Row, open: bool) {
	if row.kind != .Folder && row.kind != .File || row.open == open {
		return
	}
	key := toggle_key(row.section, row.kind, row.path)
	if k, ok := delete_key(&c.toggled, key); ok {
		delete(k)
	} else {
		c.toggled[strings.clone(key)] = true
	}
}

// What identifies a row across rebuilds: its kind, section, path, and for a hunk its
// position in the index or working tree.
@(private)
Row_Key :: struct {
	kind:    Change_Row_Kind,
	section: Change_Section,
	path:    string,
	start:   int,
}

@(private)
row_key :: proc(r: ^Changes_Result, row: Change_Row) -> Row_Key {
	k := Row_Key{row.kind, row.section, row.path, -1}
	if row.kind == .Hunk {
		k.start = r.hunks[row.index].new_start
	}
	return k
}

// Rebuilds the rows from c.result. The selection stays on the same row when it is
// still listed, else on the nearest row of the same file or folder. `old` is the
// result the current rows were made from (still valid here; may be c.result).
@(private)
changes_build_rows :: proc(app: ^App, old: ^Changes_Result) {
	c := &app.changes
	r := c.result
	had := false
	key: Row_Key
	if old != nil && c.sel < len(c.rows) && c.rows[c.sel].kind != .Header {
		key = row_key(old, c.rows[c.sel])
		key.path = strings.clone(key.path, context.temp_allocator) // `old` may be freed next
		had = true
	}
	old_sel := c.sel
	old_scroll := c.scroll if had else 0
	// Scrolled away from the selection with the wheel: the list keeps its place.
	sel_shown := !had || old_sel >= c.scroll && old_sel < c.scroll + max(c.view_rows, 1)
	c.rows_rev += 1
	clear(&c.rows)
	if r == nil {
		c.sel, c.scroll = 0, 0
		return
	}
	filtering := changes_filtering(app)
	for sec in Change_Section {
		if r.files_in[sec] == 0 {
			continue
		}
		files := make([dynamic]int, 0, r.files_in[sec], context.temp_allocator)
		for f, i in r.files {
			if f.section == sec && (!filtering || changes_path_match(c, f.path)) {
				append(&files, i)
			}
		}
		if len(files) == 0 {
			continue // a filter: nothing of this section has the text
		}
		append(&c.rows, Change_Row{kind = .Header, section = sec})
		sort_files(r, files[:])
		emit_folder(c, r, sec, files[:], 0, 0)
	}
	c.sel, c.scroll = 0, 0
	if len(c.rows) == 0 {
		return
	}
	target := -1
	if had {
		// Else the closest row: the same file, or the deepest folder that holds it.
		best, best_len := -1, -1
		for row, i in c.rows {
			if row.kind == .Header || row.section != key.section {
				continue
			}
			k := row_key(r, row)
			if k == key {
				target = i
				break
			}
			n := -1
			switch {
			case row.path == key.path:
				n = len(row.path) + 1 // the file itself (or the same folder) wins
				if row.kind == .Hunk {
					n = -1
				}
			case strings.has_prefix(key.path, row.path) && len(key.path) > len(row.path) && key.path[len(row.path)] == '/':
				n = len(row.path)
			}
			if n > best_len {
				best, best_len = i, n
			}
		}
		if target < 0 {
			target = best if best >= 0 else min(old_sel, len(c.rows) - 1)
		}
	} else {
		for row, i in c.rows {
			if row.kind == .File {
				target = i // first open: the first file
				break
			}
		}
	}
	c.sel = max(target, 0)
	if !sel_shown {
		c.scroll = clamp(old_scroll, 0, max(len(c.rows) - max(c.view_rows, 1), 0))
		return
	}
	c.scroll = min(old_scroll, c.sel) // keep the list still where possible
	changes_move(app, 0)
}

// Sorts file indices by path (git lists them sorted; renames and untracked files may
// not be in the same order).
@(private)
sort_files :: proc(r: ^Changes_Result, files: []int) {
	Item :: struct {
		path: string,
		i:    int,
	}
	items := make([]Item, len(files), context.temp_allocator)
	for f, k in files {
		items[k] = {r.files[f].path, f}
	}
	slice.sort_by(items, proc(a, b: Item) -> bool {return a.path < b.path})
	for it, k in items {
		files[k] = it.i
	}
}

// Rows for the files in `files` (sorted by path) whose paths all start with the same
// `base` bytes: first a row per folder, then a row per file.
@(private)
emit_folder :: proc(c: ^Changes, r: ^Changes_Result, sec: Change_Section, files: []int, base, depth: int) {
	i := 0
	for i < len(files) {
		p := r.files[files[i]].path
		slash := strings.index_byte(p[base:], '/')
		if slash < 0 {
			i += 1
			continue
		}
		// The files under this folder are next to each other in path order.
		prefix := p[base:base + slash + 1]
		j := i
		for j < len(files) && strings.has_prefix(r.files[files[j]].path[base:], prefix) {
			j += 1
		}
		group := files[i:j]
		// A folder that holds only one folder is shown with it: "src/core".
		end := base + slash
		for {
			rest := p[end + 1:]
			s := strings.index_byte(rest, '/')
			if s < 0 {
				break
			}
			comp := rest[:s + 1]
			all := true
			for f in group {
				if !strings.has_prefix(r.files[f].path[end + 1:], comp) {
					all = false
					break
				}
			}
			if !all {
				break
			}
			end += 1 + s
		}
		row := Change_Row{kind = .Folder, section = sec, index = group[0], depth = depth, path = p[:end], label = p[base:end]}
		// A filter shows the folders above its files open.
		row.open = c.q.kind == .Filter && len(c.q.lower) > 0 || row_is_open(c, sec, .Folder, row.path)
		append(&c.rows, row)
		if row.open {
			emit_folder(c, r, sec, group, end + 1, depth + 1)
		}
		i = j
	}
	for f in files {
		file := r.files[f]
		if strings.index_byte(file.path[base:], '/') >= 0 {
			continue
		}
		row := Change_Row{kind = .File, section = sec, index = f, depth = depth, path = file.path, label = file.path[base:]}
		has_hunks := file.hunks > 0 && file.status != .Deleted
		row.open = has_hunks && row_is_open(c, sec, .File, file.path)
		append(&c.rows, row)
		if row.open {
			for h in file.first_hunk ..< file.first_hunk + file.hunks {
				append(&c.rows, Change_Row{kind = .Hunk, section = sec, index = h, depth = depth + 1, path = file.path})
			}
		}
	}
}

// Whether a file row has hunks to show when opened.
change_row_has_hunks :: proc(app: ^App, row: Change_Row) -> bool {
	r := app.changes.result
	if r == nil || row.kind != .File {
		return false
	}
	f := r.files[row.index]
	return f.hunks > 0 && f.status != .Deleted
}

// Moves the selection by `delta` rows, over section titles, and keeps it in view.
changes_move :: proc(app: ^App, delta: int) {
	c := &app.changes
	n := len(c.rows)
	if n == 0 {
		c.sel, c.scroll = 0, 0
		return
	}
	sel := clamp(c.sel + delta, 0, n - 1)
	if c.rows[sel].kind == .Header {
		step := 1 if delta >= 0 else -1
		next := sel + step
		if next < 0 || next >= n || c.rows[next].kind == .Header {
			next = sel - step
		}
		if next >= 0 && next < n {
			sel = next
		}
	}
	c.sel = sel
	rows := max(c.view_rows, 1)
	if c.sel < c.scroll {
		c.scroll = c.sel
	} else if c.sel >= c.scroll + rows {
		c.scroll = c.sel - rows + 1
	}
	// Keep the section title above the first row of a section in view.
	if rows > 1 && c.sel > 0 && c.sel == c.scroll && c.rows[c.sel - 1].kind == .Header {
		c.scroll = c.sel - 1
	}
	c.scroll = clamp(c.scroll, 0, max(n - rows, 0))
}

// Scrolls the sidebar by `delta` rows (mouse wheel). The selection stays.
changes_scroll :: proc(app: ^App, delta: int) {
	c := &app.changes
	c.scroll = clamp(c.scroll + delta, 0, max(len(c.rows) - max(c.view_rows, 1), 0))
}

// Opens or closes the selected folder or file.
@(private)
changes_set_selected_open :: proc(app: ^App, open: bool) -> bool {
	c := &app.changes
	if c.sel >= len(c.rows) {
		return false
	}
	row := c.rows[c.sel]
	if row.kind == .File && !change_row_has_hunks(app, row) || row.open == open {
		return false
	}
	if row.kind != .Folder && row.kind != .File {
		return false
	}
	set_open(c, row, open)
	changes_build_rows(app, c.result)
	return true
}

// Selects the folder or file that holds the selected row.
@(private)
changes_select_parent :: proc(app: ^App) {
	c := &app.changes
	if c.sel >= len(c.rows) {
		return
	}
	depth := c.rows[c.sel].depth
	for i := c.sel - 1; i >= 0; i -= 1 {
		row := c.rows[i]
		if row.kind == .Header {
			return
		}
		if row.depth < depth {
			c.sel = i
			changes_move(app, 0)
			return
		}
	}
}

// Enter, or a click: a folder opens or closes; a file opens to show its hunks and the
// code jumps to its first hunk; a hunk jumps to its place.
changes_activate :: proc(app: ^App) {
	c := &app.changes
	if c.sel >= len(c.rows) {
		return
	}
	row := c.rows[c.sel]
	switch row.kind {
	case .Header:
	case .Folder:
		set_open(c, row, !row.open)
		changes_build_rows(app, c.result)
	case .File:
		changes_set_selected_open(app, true)
		changes_open_row(app)
	case .Hunk:
		changes_open_row(app)
	}
}

// A click on sidebar row `row`. `on_mark`: on the folder or file's open/close mark,
// which only opens or closes it.
changes_click :: proc(app: ^App, row: int, on_mark: bool) {
	c := &app.changes
	if row < 0 || row >= len(c.rows) || c.rows[row].kind == .Header {
		return
	}
	focus_changes(app)
	if changes_filtering(app) && !on_mark {
		changes_filter_open(app, row) // as Enter in the filter
		return
	}
	c.q.typing = false
	c.sel = row
	changes_move(app, 0)
	r := c.rows[row]
	if on_mark && (r.kind == .Folder || r.kind == .File) {
		changes_set_selected_open(app, !r.open)
		return
	}
	changes_activate(app)
}

@(private)
changes_event :: proc(app: ^App, ev: Event) {
	c := &app.changes
	if key_prefix_event(app, ev, 0) {
		return
	}
	if c.tab == .Branches {
		// Its filter is its own (branches.odin): while it is on, Tab does nothing, as in
		// the other tabs' filters.
		if k, ok := ev.(Key); ok && k == .Tab && app.branches.q.kind == .None {
			app.message = ""
			sidebar_show_tab(app, .Changes)
			return
		}
		branches_event(app, ev)
		return
	}
	if side_query_event(app, ev) {
		return
	}
	if k, ok := ev.(Key); ok && k == .Tab {
		app.message = ""
		sidebar_show_tab(app, Sidebar_Tab((int(c.tab) + 1) % len(Sidebar_Tab))) // Changes, History, PRs, Branches
		return
	}
	if c.tab == .History {
		history_event(app, ev)
		return
	}
	if c.tab == .PRs {
		prs_event(app, ev)
		return
	}
	page := max(c.view_rows - 1, 1)
	switch e in ev {
	case rune:
		app.message = ""
		switch e {
		case 'j':
			changes_move_peek(app, 1)
		case 'k':
			changes_move_peek(app, -1)
		case 'G':
			changes_move_peek(app, len(c.rows))
		case 'g':
			app.pending_g = true
		case '[', ']':
			app.pending_bracket = u8(e) // ]c, [c: the next, previous hunk
		case ' ':
			app.pending_space = true // Space ?, or a pause: the keys
		case 'l':
			changes_right(app)
		case 'h':
			changes_left(app)
		case 'o':
			changes_activate(app)
		case 'd':
			changes_open_diff(app)
		case 'r':
			changes_refresh(app)
		case 'q':
			hide_changes(app)
		case 'f':
			side_query_start(app, .Find)
		case '/':
			side_query_start(app, .Filter)
		}
	case Key:
		#partial switch e {
		case .Escape:
			app.message = ""
			close_changes(app)
		case .Enter:
			changes_activate(app)
		case .Right:
			changes_right(app)
		case .Left:
			changes_left(app)
		case .Up:
			changes_move_peek(app, -1)
		case .Down:
			changes_move_peek(app, 1)
		case .Page_Up, .Ctrl_U:
			changes_move_peek(app, -page)
		case .Page_Down, .Ctrl_D:
			changes_move_peek(app, page)
		case .Ctrl_O:
			changes_peek_commit(app) // the hunk shown: Ctrl-O goes back from it
			jump_back(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		case .Ctrl_I:
			changes_peek_commit(app)
			jump_forward(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		}
	}
}

// A row key's move: the reader shows the row it reaches (changes_peek.odin).
@(private)
changes_move_peek :: proc(app: ^App, delta: int) {
	changes_move(app, delta)
	changes_peek_follow(app)
}

// l, Right: opens a closed folder or file; on an open one, goes to its first row; on a
// hunk, jumps to it.
@(private)
changes_right :: proc(app: ^App) {
	c := &app.changes
	if c.sel >= len(c.rows) {
		return
	}
	row := c.rows[c.sel]
	switch row.kind {
	case .Header:
	case .Folder, .File:
		if !changes_set_selected_open(app, true) && row.open {
			changes_move(app, 1)
		}
	case .Hunk:
		changes_open_row(app)
	}
}

// h, Left: closes an open folder or file; else goes to the folder or file that holds
// the row.
@(private)
changes_left :: proc(app: ^App) {
	if !changes_set_selected_open(app, false) {
		changes_select_parent(app)
	}
}
