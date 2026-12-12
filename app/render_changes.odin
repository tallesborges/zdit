package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

import nav "../navcore"

// The Git sidebar on the right: its Changes tab (navcore/changes_pane.odin has its rows
// and keys) and History tab (navcore/history.odin), and its button at the right of the
// status bar. Geometry is in device pixels.

C_PANE_FOLDER :: Color{176, 181, 191, 255}

// Sets l.pane and narrows the code area. A window too narrow for the tree, the sidebar,
// and some code gets the sidebar over the code instead (l.code_r stays at the edge).
// Also notes which rows this layout shows, so a press is matched against them.
layout_changes_pane :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: ^Layout, rows: int) {
	pane_mouse.laid_rev = -1
	if !app.has_files || !app.changes.shown {
		return
	}
	cw := gc.cell_w
	tree_cols := l.side_cols if l.side_w > 0 else 0
	right := l.code_r // left of the chat pane when it is open
	cols, overlay := nav.changes_pane_cols(right / cw, tree_cols, app.changes.cols)
	nav.changes_auto_fit(app, overlay)
	if !app.changes.shown {
		return // opened by itself, it would cover the code
	}
	defer {
		pane_mouse.laid_tab = app.changes.tab
		pane_mouse.laid_rev, pane_mouse.laid_scroll = pane_list(app)
	}
	pw := min(cols * cw + cw / 2, right)
	l.pane = {right - pw, 0, pw, l.text_h}
	if !overlay {
		l.code_r = l.pane[0]
	}
	// The first row is the title; a find or filter takes the last one (its text).
	query := 1 if nav.side_query(app).kind != .None else 0
	nav.changes_set_rows(app, max(rows - 1 - query, 1))
}

// ---------------------------------------------------------------- hit testing

@(private)
pane_in_rect :: proc(x, y: int, r: [4]int) -> bool {
	return x >= r[0] && y >= r[1] && x < r[0] + r[2] && y < r[1] + r[3]
}

in_changes_pane :: proc(l: Layout, x, y: int) -> bool {
	return l.pane[2] > 0 && pane_in_rect(x, y, l.pane)
}

// The shown tab's rows_rev and scroll.
@(private)
pane_list :: proc(app: ^nav.App) -> (rev, scroll: int) {
	if app.changes.tab == .History {
		return app.history.rows_rev, app.history.scroll
	}
	if app.changes.tab == .Branches {
		return app.branches.rows_rev, app.branches.scroll
	}
	if app.changes.tab == .PRs && app.prs.review.on {
		return app.prs.rs.rows_rev, app.prs.rs.scroll
	}
	if app.changes.tab == .PRs {
		return app.prs.rows_rev, app.prs.scroll
	}
	return app.changes.rows_rev, app.changes.scroll
}

// The shown tab's row count and rows that fit.
@(private)
pane_count :: proc(app: ^nav.App) -> (rows, view: int) {
	if app.changes.tab == .History {
		return len(app.history.rows), app.history.view_rows
	}
	if app.changes.tab == .Branches {
		return len(app.branches.rows), app.branches.view_rows
	}
	if app.changes.tab == .PRs && app.prs.review.on {
		return len(app.prs.rs.rows), app.prs.rs.view_rows
	}
	if app.changes.tab == .PRs {
		return len(app.prs.rows), app.prs.view_rows
	}
	return len(app.changes.rows), app.changes.view_rows
}

// The sidebar row at a point (an index into the shown tab's rows), or -1.
changes_row_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> int {
	lh := gc.line_h
	if !in_changes_pane(l, x, y) || y < lh {
		return -1
	}
	_, scroll := pane_list(app)
	n, view := pane_count(app)
	row := scroll + (y - lh) / lh
	if row - scroll >= max(view, 1) || row >= n {
		return -1
	}
	return row
}

// Where the title row's parts are: the tabs, and the History tab's "mine" box (w 0
// when it does not fit or another tab is shown). x and w in device pixels.
Pane_Title :: struct {
	tab_x, tab_w: [nav.Sidebar_Tab]int,
	names:        [nav.Sidebar_Tab]string, // PANE_TAB_NAMES, or shorter ones when they do not fit
	tabs_end:     int, // where the last tab's name ends
	mine_x:       int,
	mine_w:       int,
	right:        int, // where the title's other text must end
}

PANE_TAB_NAMES := [nav.Sidebar_Tab]string {
	.Changes  = "Changes",
	.History  = "History",
	.PRs      = "PRs",
	.Branches = "Branches",
}

// The names in a sidebar too narrow for PANE_TAB_NAMES.
PANE_TAB_SHORT := [nav.Sidebar_Tab]string {
	.Changes  = "Chg",
	.History  = "Hist",
	.PRs      = "PRs",
	.Branches = "Br",
}

// pane_title_at's part for the "mine" box (1 + a tab for the tabs).
PANE_TITLE_MINE :: 1 + len(nav.Sidebar_Tab)

MINE_LABEL :: "mine"

pane_title :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (t: Pane_Title) {
	cw := gc.cell_w
	g := tree_geom(gc)
	x0 := l.pane[0] + pane_edge(gc) + g.pad
	t.right = l.pane[0] + l.pane[2] - cw / 2
	// The full names when they fit, with 2 cells between them, else 1; else Branches
	// short; else all short. Room for History's "mine" box is kept on every tab, so the
	// names are the same whichever tab is shown and the tabs never move.
	mine_w := ui_width(gc, MINE_LABEL) + 2 * cw + cw / 2 // the box, the label, padding
	room := t.right - mine_w - cw / 2
	width :: proc(gc: ^Glyph_Cache, names: [nav.Sidebar_Tab]string, gap: int) -> int {
		w := (len(nav.Sidebar_Tab) - 1) * gap
		for n in names {
			w += ui_width(gc, n)
		}
		return w
	}
	some := PANE_TAB_NAMES
	some[.Branches] = PANE_TAB_SHORT[.Branches]
	gap := 2 * cw
	t.names = PANE_TAB_NAMES
	switch {
	case x0 + width(gc, PANE_TAB_NAMES, 2 * cw) <= room:
	case x0 + width(gc, PANE_TAB_NAMES, cw) <= room:
		gap = cw
	case x0 + width(gc, some, cw) <= room:
		t.names, gap = some, cw
	case:
		t.names, gap = PANE_TAB_SHORT, cw
	}
	x := x0
	for tab in nav.Sidebar_Tab {
		w := ui_width(gc, t.names[tab])
		t.tab_x[tab], t.tab_w[tab] = x - gap / 4, w + gap / 2 // a click a little around the name counts
		t.tabs_end = x + w
		x += w + gap
	}
	if app.changes.tab == .History && t.right - mine_w >= x {
		t.mine_x, t.mine_w = t.right - mine_w, mine_w
		t.right = t.mine_x - cw / 2
	}
	return
}

// The title part at a point: 0 none, 1 + a tab, or PANE_TITLE_MINE.
pane_title_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> int {
	if !in_changes_pane(l, x, y) || y >= gc.line_h {
		return 0
	}
	t := pane_title(app, gc, l)
	for tab in nav.Sidebar_Tab {
		if x >= t.tab_x[tab] && x < t.tab_x[tab] + t.tab_w[tab] {
			return 1 + int(tab)
		}
	}
	if t.mine_w > 0 && x >= t.mine_x && x < t.mine_x + t.mine_w {
		return PANE_TITLE_MINE
	}
	return 0
}

// Left edge of a row's content at `depth`. Deep rows in a narrow sidebar are drawn less
// indented, so that their mark and some of the name always fit.
pane_depth_x :: proc(gc: ^Glyph_Cache, l: Layout, depth: int) -> int {
	g := tree_geom(gc)
	room := l.pane[2] - pane_edge(gc) - g.pad - g.name_x - 8 * gc.cell_w
	return l.pane[0] + pane_edge(gc) + g.pad + min(depth, max(room / g.indent, 0)) * g.indent
}

@(private)
pane_edge :: proc(gc: ^Glyph_Cache) -> int {
	return max(1, gc.cell_w / 8)
}

// Whether x is on the open/close mark of folder or file row `row`.
changes_on_mark :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, row, x: int) -> bool {
	c := &app.changes
	if c.tab == .PRs || c.tab == .Branches {
		return false
	}
	if c.tab == .History {
		h := &app.history
		if row < 0 || row >= len(h.rows) || h.rows[row].kind != .Commit {
			return false
		}
		mx := pane_depth_x(gc, l, 0)
		return x >= mx - gc.cell_w / 2 && x < mx + tree_geom(gc).icon_x
	}
	if row < 0 || row >= len(c.rows) {
		return false
	}
	r := c.rows[row]
	if r.kind != .Folder && !nav.change_row_has_hunks(app, r) {
		return false // a section title, a hunk, or a file with nothing to open
	}
	mx := pane_depth_x(gc, l, r.depth)
	return x >= mx - gc.cell_w / 2 && x < mx + tree_geom(gc).icon_x
}

// The button at the right of the status bar (w = 0 when the window has no folder).
changes_button :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (x, y, w, h: int) {
	if !app.has_files {
		return
	}
	// Clear of the window's rounded corner, as the sidebar button on the left.
	w = 3 * gc.cell_w
	return l.w - gc.cell_w - w, l.text_h, w, l.h - l.text_h
}

changes_button_label :: proc(app: ^nav.App) -> string {
	return "Hide changes" if app.changes.shown else "Show changes"
}

CHANGES_SHORTCUT :: "⌃⇧G"

// ---------------------------------------------------------------- mouse

Pane_Mouse :: struct {
	row:         int, // sidebar row under the pointer plus one; 0 when none
	title:       int, // the title part under the pointer (pane_title_at)
	on_button:   bool, // over the status bar button
	scroll_acc:  f64, // scrolled rows not applied yet
	laid_rev:    int, // the shown tab's rows_rev and scroll at the last layout (-1: none)
	laid_scroll: int,
	laid_tab:    nav.Sidebar_Tab,
}

@(thread_local) // main thread only; tests drive it from several threads
pane_mouse: Pane_Mouse

// The sidebar takes clicks only when no panel (file picker, search, symbols, ...) is
// open: an open panel closes on a click outside it, as before.
@(private = "file")
pane_takes_input :: proc(app: ^nav.App) -> bool {
	#partial switch app.mode {
	case .Normal, .Tree, .Changes, .Search:
		return true
	}
	return false
}

// A button press. Returns true when it was for the sidebar or its button. A press
// elsewhere while the sidebar has the keyboard takes the keyboard from it, and the
// caller handles the press as usual.
changes_pane_mouse_down :: proc(st: ^State, x, y, clicks: int) -> bool {
	app := &st.app
	gc := &st.r.gc
	l := st.layout
	if bx, by, bw, bh := changes_button(app, gc, l); bw > 0 && pane_in_rect(x, y, {bx, by, bw, bh}) {
		nav.toggle_changes_pane(app)
		st.dirty = true
		return true
	}
	if !pane_takes_input(app) {
		return false
	}
	if b := pane_vbar(app, l); bar_hit(b, x, y) {
		// The scroll bar: the list moves; the selection and the keyboard stay.
		if app.mode == .Search {
			nav.close_panel(app)
		}
		bar_press(st, .Pane_V, b, x, y)
		return true
	}
	if in_changes_pane(l, x, y) {
		if app.mode == .Search {
			nav.close_panel(app)
		}
		row := changes_row_at(app, gc, l, x, y)
		rev, scroll := pane_list(app)
		switch part := pane_title_at(app, gc, l, x, y); {
		case part == 1 + int(nav.Sidebar_Tab.Changes):
			nav.sidebar_show_tab(app, .Changes)
			nav.focus_changes(app)
		case part == 1 + int(nav.Sidebar_Tab.History):
			nav.sidebar_show_tab(app, .History)
			nav.focus_changes(app)
		case part == 1 + int(nav.Sidebar_Tab.PRs):
			nav.sidebar_show_tab(app, .PRs)
			nav.focus_changes(app)
		case part == 1 + int(nav.Sidebar_Tab.Branches):
			nav.sidebar_show_tab(app, .Branches)
			nav.focus_changes(app)
		case part == PANE_TITLE_MINE:
			nav.focus_changes(app)
			nav.history_toggle_mine(app)
		case row >= 0 && (pane_mouse.laid_rev != rev || pane_mouse.laid_scroll != scroll || pane_mouse.laid_tab != app.changes.tab):
			// The rows changed since they were drawn (a refresh, a key): the press is not
			// on what it looked like it was on. It only gives the sidebar the keyboard.
			nav.focus_changes(app)
		case row >= 0 && app.changes.tab == .History:
			nav.history_click(app, row, changes_on_mark(app, gc, l, row, x))
		case row >= 0 && app.changes.tab == .PRs:
			nav.prs_click(app, row)
		case row >= 0 && app.changes.tab == .Branches:
			nav.branches_click(app, row)
		case row >= 0:
			nav.changes_click(app, row, changes_on_mark(app, gc, l, row, x))
		case:
			nav.focus_changes(app) // the title, or below the rows
		}
		st.dirty = true
		return true
	}
	if app.mode == .Changes {
		nav.blur_changes(app)
		st.dirty = true
	}
	return false
}

// Wheel or trackpad over the sidebar: scrolls it. Returns true when it was over it.
changes_pane_scroll :: proc(st: ^State, x, y: int, lines: f64) -> bool {
	app := &st.app
	if !in_changes_pane(st.layout, x, y) || !pane_takes_input(app) {
		return false
	}
	pane_mouse.scroll_acc += lines
	if n := int(pane_mouse.scroll_acc); n != 0 {
		pane_mouse.scroll_acc -= f64(n)
		if app.changes.tab == .History {
			nav.history_scroll(app, n)
		} else if app.changes.tab == .PRs {
			nav.prs_scroll(app, n)
		} else if app.changes.tab == .Branches {
			nav.branches_scroll(app, n)
		} else {
			nav.changes_scroll(app, n)
		}
		st.dirty = true
	}
	return true
}

// Hover state of the sidebar rows and the button; redraws only when it changes.
changes_pane_hover :: proc(st: ^State, x, y: int, inside: bool) {
	app := &st.app
	gc := &st.r.gc
	l := st.layout
	row := -1
	title := 0
	button := false
	if inside {
		if pane_takes_input(app) && !bar_hit(pane_vbar(app, l), x, y) {
			row = changes_row_at(app, gc, l, x, y)
			title = pane_title_at(app, gc, l, x, y)
		}
		if bx, by, bw, bh := changes_button(app, gc, l); bw > 0 {
			button = pane_in_rect(x, y, {bx, by, bw, bh})
		}
	}
	if row + 1 != pane_mouse.row || button != pane_mouse.on_button || title != pane_mouse.title {
		pane_mouse.row = row + 1
		pane_mouse.title = title
		pane_mouse.on_button = button
		st.dirty = true
	}
}

// ---------------------------------------------------------------- drawing

build_changes_pane :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	c := &app.changes
	res := c.result
	cw, lh := gc.cell_w, gc.line_h
	px, pw, ph := l.pane[0], l.pane[2], l.pane[3]
	bw := pane_edge(gc)
	push_rect(r, px, 0, pw, ph, C_PANEL)
	push_rect(r, px, 0, bw, ph, C_SELECT if mouse.on_pane_divider || mouse.drag == .Pane_Divider else C_BORDER)
	inner_x := px + bw
	right := pane_text_right(gc, l) // where right-aligned text ends
	focused := app.mode == .Changes
	g := tree_geom(gc)

	// Title: the two tabs; for Changes, the number of changed files and what git does.
	title_x := inner_x + g.pad
	pt := build_pane_title(r, app, l)
	push_rect(r, inner_x, lh - bw, pw - bw, bw, C_BORDER)
	defer build_pane_query(r, app, l)
	if c.tab == .History {
		build_history(r, app, l, pt)
		return
	}
	if c.tab == .PRs {
		build_prs(r, app, l, pt)
		return
	}
	if c.tab == .Branches {
		build_branches(r, app, l, pt)
		return
	}
	info: string
	info_color := C_DIM
	switch {
	case res == nil:
		info = "reading…"
	case len(res.error) > 0 && len(res.files) == 0:
		info = ""
	case:
		total := res.files_in[.Staged] + res.files_in[.Unstaged] + res.files_in[.Untracked]
		info = fmt.tprintf("%d", total)
		if res.truncated {
			info = fmt.tprintf("%d+", total)
		}
		if nav.changes_loading(app) {
			info = fmt.tprintf("%s …", info)
		}
	}
	if k := utf8.rune_count(info); k > 0 && pt.right - k * cw >= pt.tabs_end + cw {
		push_str(r, info, right - k * cw, 0, info_color)
	}

	cells := (right - title_x) / cw
	if res == nil || len(c.rows) == 0 {
		y := lh + lh / 4
		msg, sub: string
		color := C_DIM
		switch {
		case res == nil:
			msg = "Reading git…"
		case res.error == nav.CHANGES_NOT_GIT:
			msg, sub = "Not a Git repository.", "Open a folder inside a Git work tree."
		case len(res.error) > 0:
			msg, color = res.error, C_ERROR
		case nav.changes_filtering(app):
			msg, sub = "No changed file path has it.", "Esc: all changes."
		case:
			msg, sub = "No changes.", "The files match HEAD; no untracked files."
		}
		push_clipped(r, msg, title_x, y, color, cells)
		if len(sub) > 0 {
			push_clipped(r, sub, title_x, y + lh, C_DIM, cells)
		}
		return
	}

	if len(res.error) > 0 {
		// Some of git failed (untracked files not listed): say so under the rows.
		if y := lh + (len(c.rows) - c.scroll) * lh; y + lh <= ph {
			push_clipped(r, res.error, title_x, y, C_ERROR, cells)
		}
	}
	doc_path := app.doc.path if app.doc != nil else ""
	end := min(c.scroll + max(c.view_rows, 1), len(c.rows))
	for i in c.scroll ..< end {
		row := c.rows[i]
		y := lh + (i - c.scroll) * lh
		hover := pane_mouse.row == i + 1
		switch {
		case i == c.sel && focused:
			push_rect(r, inner_x, y, pw - bw, lh, C_SELECT)
		case i == c.sel:
			if hover {
				push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
			}
			push_frame(r, inner_x, y, pw - bw, lh, bw, C_SELECT_DIM + {14, 18, 26, 0})
		case hover && row.kind != .Header:
			push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
		}
		if row.kind == .Header {
			build_pane_header(r, app, row, title_x, right, y)
			continue
		}
		x := pane_depth_x(gc, l, row.depth)
		for k in 0 ..< row.depth {
			if gx := pane_depth_x(gc, l, k); gx < x {
				push_rect(r, gx + cw / 2, y, bw, lh, C_TREE_GUIDE)
			}
		}
		selected := i == c.sel && focused
		switch row.kind {
		case .Header:
		case .Folder:
			push_rune(r, '▾' if row.open else '▸', x, y, C_FG if selected else C_CHEVRON)
			node := nav.Tree_Node{is_dir = true}
			push_tree_icon(r, &node, row.open, x + g.icon_x, y + (lh - g.icon_h) / 2, g.icon_w, g.icon_h)
			push_clipped(r, row.label, x + g.name_x, y, C_PANE_FOLDER, (right - x - g.name_x) / cw)
		case .File:
			f := res.files[row.index]
			if nav.change_row_has_hunks(app, row) {
				push_rune(r, '▾' if row.open else '▸', x, y, C_FG if selected else C_CHEVRON)
			}
			active := f.path == doc_path
			if active {
				push_rect(r, inner_x, y, max(2, cw / 5), lh, C_ACCENT)
			}
			letter, lcolor := change_status_mark(f)
			push_str(r, letter, x + g.icon_x + (g.icon_w - cw) / 2, y, lcolor)
			name_color := C_FG if nav.change_file_openable(f) else C_DIM
			counts := file_counts(f)
			build_pane_row_text(r, row.label, counts, x + g.name_x, right, y, name_color, selected)
		case .Hunk:
			h := res.hunks[row.index]
			// "≈" marks a staged hunk whose line moved under unstaged edits: it is near.
			num := fmt.tprintf("%s%d", "" if h.exact else "≈", h.line)
			nn := utf8.rune_count(num)
			push_str(r, num, x + max(4 - nn, 0) * cw, y, C_DIM if h.exact else C_ACCENT) // right-aligned
			text := strings.trim_left(h.text, " \t")
			color := C_FG
			if h.removed_only {
				text = fmt.tprintf("−%s", text)
				color = C_ERROR
			}
			counts := Counts{h.new_count, h.old_count, ""}
			build_pane_row_text(r, text, counts, x + (max(nn, 4) + 1) * cw, right, y, color, selected)
		}
	}
	build_pane_bar(r, app, l)
}

@(private)
Counts :: struct {
	added, removed: int,
	tag:            string, // shown instead of the counts when there are none
}

@(private = "file")
file_counts :: proc(f: nav.Change_File) -> Counts {
	c := Counts{f.added, f.removed, ""}
	if f.added == 0 && f.removed == 0 {
		switch {
		case f.binary:
			c.tag = "binary"
		case f.status == .Untracked:
			c.tag = "new"
		case f.status == .Renamed:
			c.tag = "renamed"
		case f.status == .Copied:
			c.tag = "copied"
		case f.mode:
			c.tag = "mode"
		case f.status == .Conflict:
			c.tag = "conflict"
		}
	}
	return c
}

// One letter for a file's change, and its color.
@(private = "file")
change_status_mark :: proc(f: nav.Change_File) -> (string, Color) {
	return change_status_letter(f.status)
}

change_status_letter :: proc(status: nav.Change_Status) -> (string, Color) {
	switch status {
	case .Modified:
		return "M", C_ACCENT
	case .Added:
		return "A", C_ADD
	case .Deleted:
		return "D", C_ERROR
	case .Renamed:
		return "R", C_RENAME
	case .Copied:
		return "C", C_RENAME
	case .Conflict:
		return "!", C_ERROR
	case .Untracked:
		return "?", C_ADD
	}
	return " ", C_DIM
}

// A row's text from `x`, and its counts (+N −M) right-aligned at `right`. The counts
// go first when the row is too narrow for both and the text keeps at least 6 cells.
@(private)
build_pane_row_text :: proc(r: ^Renderer, text: string, counts: Counts, x, right, y: int, color: Color, selected: bool) {
	gc := &r.gc
	cw := gc.cell_w
	cells := (right - x) / cw
	plus, minus: string
	width := 0
	if len(counts.tag) > 0 {
		width = utf8.rune_count(counts.tag)
	} else if counts.added > 0 || counts.removed > 0 {
		plus = fmt.tprintf("+%d", counts.added)
		minus = fmt.tprintf("−%d", counts.removed)
		width = len(plus) + 1 + utf8.rune_count(minus)
	}
	if width > 0 && cells - width - 1 >= 6 {
		cx := right - width * cw
		if len(counts.tag) > 0 {
			push_str(r, counts.tag, cx, y, C_FG if selected else C_DIM)
		} else {
			push_str(r, plus, cx, y, C_ADD if counts.added > 0 else C_DIM)
			push_str(r, minus, cx + (len(plus) + 1) * cw, y, C_ERROR if counts.removed > 0 else C_DIM)
		}
		cells -= width + 1
	}
	push_clipped(r, text, x, y, color, max(cells, 1))
}

// A section title: its name, and its file count at the right.
@(private = "file")
build_pane_header :: proc(r: ^Renderer, app: ^nav.App, row: nav.Change_Row, x, right, y: int) {
	gc := &r.gc
	cw := gc.cell_w
	res := app.changes.result
	name: string
	switch row.section {
	case .Staged:
		name = "Staged"
	case .Unstaged:
		name = "Unstaged"
	case .Untracked:
		name = "Untracked"
	}
	n := push_str(r, name, x, y, C_CHEVRON)
	files := res.files_in[row.section]
	count := fmt.tprintf("%d", files)
	if (right - x) / cw >= n + 2 + len(count) {
		push_str(r, count, right - len(count) * cw, y, C_DIM)
	}
}

// The right end of the status bar, over anything the left text drew there: the active
// checkout (from `left_end` on, when it fits; checkout_label), the line and column
// indicator `right`, then the ZDX chat and Git changes buttons. left_end < 0: no checkout.
build_status_right :: proc(r: ^Renderer, app: ^nav.App, l: Layout, right: string, left_end := -1) {
	gc := &r.gc
	y := l.text_h
	bx, _, bw, _ := changes_button(app, gc, l)
	if ax, _, aw, _ := chat_button(app, gc, l); aw > 0 {
		bx = ax
	}
	end := bx - gc.cell_w / 2 if bw > 0 else l.w
	start := end - (len(right) + 1) * gc.cell_w if len(right) > 0 else end
	// A PR review session: which PR, at which head, and whether GitHub has a newer one.
	badge, newer := review_badge(app)
	badge_w := ui_width(gc, badge) if len(badge) > 0 else 0
	newer_w := ui_width(gc, newer) if len(newer) > 0 else 0
	bstart := start - badge_w - newer_w - (2 * gc.cell_w if badge_w > 0 else 0)
	if badge_w == 0 || bstart < l.w / 3 {
		badge, newer, bstart = "", "", start
	}
	// Outside a review (the badge says which one), the branch or commit checked out
	// here, only where the left text leaves room for it.
	head, hstart := status_checkout(app, gc, bstart, left_end)
	if len(badge) > 0 {
		head, hstart = "", bstart
	}
	if bw > 0 || len(right) > 0 || len(badge) > 0 || len(head) > 0 {
		cover := max(hstart - gc.cell_w, 0)
		push_rect(r, cover, y, l.w - cover, l.h - y, C_STATUS)
	}
	if len(head) > 0 {
		push_ui_str(r, head, hstart, y, C_DIM)
	}
	if len(badge) > 0 {
		pad := gc.cell_w / 2
		push_rect(r, bstart - pad, y + max(2, gc.line_h / 8), badge_w + 2 * pad, gc.line_h - 2 * max(2, gc.line_h / 8), C_SELECT)
		push_ui_str(r, badge, bstart, y, C_FG)
		if len(newer) > 0 {
			push_ui_str(r, newer, bstart + badge_w + gc.cell_w, y, C_ACCENT)
		}
	}
	if len(right) > 0 {
		push_str(r, right, start, y, C_DIM)
	}
	if bw > 0 {
		build_chat_button(r, app, l)
		build_changes_button(r, app, l)
	}
}

// The button: a window outline with its right pane filled while the sidebar is shown.
build_changes_button :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, bh := changes_button(app, gc, l)
	if bw == 0 {
		return
	}
	hover := pane_mouse.on_button
	if hover {
		inset := max(2, bh / 10)
		push_rect(r, bx, by + inset, bw, bh - 2 * inset, C_BUTTON_HOVER)
	}
	color := C_FG if hover else C_DIM
	iw := gc.cell_w * 2 - gc.cell_w / 8
	ih := min(gc.cell_w * 3 / 2, bh - 2 * max(2, bh / 5))
	ix := bx + (bw - iw) / 2
	iy := by + (bh - ih) / 2
	t := max(2, gc.cell_w / 9)
	push_frame(r, ix, iy, iw, ih, t, color)
	pane := iw * 2 / 5
	if app.changes.shown {
		push_rect(r, ix + iw - pane, iy, pane, ih, color)
	} else {
		push_rect(r, ix + iw - pane - t / 2, iy, t, ih, color)
	}
}

// The tooltip above the button while the pointer is on it.
build_changes_tooltip :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, _ := changes_button(app, gc, l)
	if bw == 0 || !pane_mouse.on_button {
		return
	}
	label := changes_button_label(app)
	cells := len(label) + 2 + utf8.rune_count(CHANGES_SHORTCUT)
	pad := gc.cell_w
	tw := cells * gc.cell_w + 2 * pad
	th := gc.line_h + gc.line_h / 2
	tx := clamp(bx + bw - tw, 0, max(l.w - tw, 0))
	ty := by - th - gc.line_h / 4
	push_rect(r, tx - 1, ty - 1, tw + 2, th + 2, C_BORDER)
	push_rect(r, tx, ty, tw, th, C_TOOLTIP)
	top := ty + (th - gc.line_h) / 2
	n := push_str(r, label, tx + pad, top, C_FG)
	push_str(r, CHANGES_SHORTCUT, tx + pad + (n + 2) * gc.cell_w, top, C_DIM)
}

// The status bar's review badge ("PR #12 @abc1234") and, when GitHub has a newer head,
// a note; "" outside a review.
review_badge :: proc(app: ^nav.App) -> (badge, newer: string) {
	rv := &app.prs.review
	if !rv.on {
		return
	}
	badge = fmt.tprintf("PR #%d @%s", rv.number, nav.prs_short(rv.pinned))
	if len(rv.remote_head) > 0 && rv.remote_head != rv.pinned {
		newer = fmt.tprintf("newer head %s", nav.prs_short(rv.remote_head))
	}
	return
}

// The status bar's active checkout and where it starts, left of `end` (the review
// badge or the line and column) and after `left_end` (the left text): "" and `end`
// in a PR review session, when it does not fit, or with left_end < 0.
status_checkout :: proc(app: ^nav.App, gc: ^Glyph_Cache, end, left_end: int) -> (label: string, start: int) {
	if app.prs.review.on || left_end < 0 {
		return "", end
	}
	label = checkout_label(app)
	if len(label) == 0 {
		return "", end
	}
	start = end - ui_width(gc, label) - 2 * gc.cell_w
	if start < left_end + gc.cell_w {
		return "", end
	}
	return
}

// The status bar's active checkout: "⎇ main", with the folder of a linked worktree when
// its name is not the branch's ("⎇ main · wt-a"), or "⎇ detached a1b2c3d"; "" before the
// first Git read, outside Git, or when HEAD could not be read.
checkout_label :: proc(app: ^nav.App) -> string {
	h := nav.git_head(app)
	if !h.ok {
		return ""
	}
	what := h.branch if len(h.branch) > 0 else fmt.tprintf("detached %s", nav.prs_short(h.oid))
	if len(h.worktree) > 0 && h.worktree != h.branch {
		return fmt.tprintf("⎇ %s · %s", what, h.worktree)
	}
	return fmt.tprintf("⎇ %s", what)
}
