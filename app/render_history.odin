package main

import "core:fmt"
import "core:strings"

import nav "../navcore"

// The sidebar's title row (its tabs) and the History tab (navcore/history.odin):
// per commit its subject, then a dim row with its short hash, age, and author; under an
// opened commit, notes (merge, root) and the files it changed with their counts.

// The tabs and, on the History tab, the "mine" box. Returns where they are.
build_pane_title :: proc(r: ^Renderer, app: ^nav.App, l: Layout) -> Pane_Title {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	pt := pane_title(app, gc, l)
	focused := app.mode == .Changes
	bar := max(2, lh / 14)
	for tab in nav.Sidebar_Tab {
		name := pt.names[tab]
		x := pt.tab_x[tab] + (pt.tab_w[tab] - ui_width(gc, name)) / 2
		active := app.changes.tab == tab
		hover := pane_mouse.title == 1 + int(tab)
		color := C_DIM
		switch {
		case active && focused:
			color = C_ACCENT
		case active || hover:
			color = C_FG
		}
		if x + ui_width(gc, name) > l.pane[0] + l.pane[2] {
			break // too narrow for this tab's name
		}
		w := push_ui_str(r, name, x, 0, color)
		if active {
			push_rect(r, x, lh - 2 * bar, w, bar, C_ACCENT if focused else C_FG)
		}
	}
	if pt.mine_w > 0 {
		// A check box and its label, as the tree's "ignored" box.
		h := &app.history
		on := h.only_mine
		hover := pane_mouse.title == PANE_TITLE_MINE
		inset := max(2, lh / 8)
		if hover {
			push_rect(r, pt.mine_x, inset, pt.mine_w, lh - 2 * inset, C_TREE_HOVER)
		}
		bw := max(1, cw / 8)
		box := cw - cw / 8
		bx, by := pt.mine_x + cw / 2, (lh - box) / 2
		usable := len(h.email) > 0 || !h.loaded
		if on {
			push_rect(r, bx, by, box, box, C_SELECT + {20, 30, 40, 0})
			push_rect(r, bx + box / 4, by + box / 4, box - box / 2, box - box / 2, C_FG)
		} else {
			push_frame(r, bx, by, box, box, max(2, bw), C_FG if hover && usable else C_DIM)
		}
		push_ui_str(r, MINE_LABEL, pt.mine_x + 2 * cw, 0, C_FG if (on || hover) && usable else C_DIM)
	}
	return pt
}

// The History tab's rows, or why there are none.
build_history :: proc(r: ^Renderer, app: ^nav.App, l: Layout, pt: Pane_Title) {
	gc := &r.gc
	h := &app.history
	today := nav.date_today(app)
	cw, lh := gc.cell_w, gc.line_h
	px, pw := l.pane[0], l.pane[2]
	bw := pane_edge(gc)
	inner_x := px + bw
	right := pane_text_right(gc, l)
	g := tree_geom(gc)
	title_x := inner_x + g.pad
	focused := app.mode == .Changes

	// The commit count at the right of the title, when there is room.
	if h.loaded && len(h.commits) > 0 {
		info := fmt.tprintf("%d%s%s", len(h.commits), "+" if h.more else "", " …" if nav.history_reading(app) else "")
		iw := ui_width(gc, info)
		if pt.right - iw >= pt.tabs_end + cw {
			push_ui_str(r, info, pt.right - iw, 0, C_DIM)
		}
	}
	cells := (right - title_x) / cw
	// No commit rows (a branch shown keeps its first row): why, under the rows.
	if len(h.rows) == 0 || len(h.rows) == 1 && h.rows[0].kind == .Branch {
		y := lh + (len(h.rows) - h.scroll) * lh + lh / 4
		msg, sub: string
		color := C_DIM
		switch {
		case h.error == nav.HISTORY_REF_GONE:
			msg, color = fmt.tprintf("Branch %s is not here now.", h.ref_name), C_ERROR
			sub = "Deleted or renamed. b: back to Branches."
		case nav.history_filtering(app) && nav.history_searching(app):
			msg = "Searching the history…"
		case nav.history_filtering(app):
			msg = "No commit has it."
			sub = "Esc: all commits. m: all authors." if h.only_mine else "Esc: all commits."
		case !h.loaded:
			msg = "Reading git…"
		case h.error == nav.CHANGES_NOT_GIT:
			msg, sub = "Not a Git repository.", "Open a folder inside a Git work tree."
		case len(h.error) > 0:
			msg, color = h.error, C_ERROR
		case h.no_commits:
			msg, sub = "No commits yet.", "This branch has no commits."
		case len(h.mine) > 0:
			msg, sub = fmt.tprintf("No commits by %s.", h.mine), "m shows all authors."
		case:
			msg = "No commits."
		}
		push_ui_clipped(r, msg, title_x, y, color, cells * cw)
		if len(sub) > 0 {
			push_ui_clipped(r, sub, title_x, y + lh, C_DIM, cells * cw)
		}
		if len(h.rows) == 0 {
			return
		}
	}
	doc_path := app.doc.path if app.doc != nil && app.doc.git_view else ""
	end := min(h.scroll + max(h.view_rows, 1), len(h.rows))
	for i in h.scroll ..< end {
		row := h.rows[i]
		y := lh + (i - h.scroll) * lh
		// The info row and the notes belong to their commit: its selection covers them.
		owner := i
		for owner > 0 && (h.rows[owner].kind == .Info || h.rows[owner].kind == .Note) {
			owner -= 1
		}
		selected_row := row.kind == .Info && owner == h.sel || i == h.sel
		hover := pane_mouse.row == i + 1 || row.kind == .Info && pane_mouse.row == owner + 1
		switch {
		case selected_row && focused:
			push_rect(r, inner_x, y, pw - bw, lh, C_SELECT)
		case selected_row:
			if hover {
				push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
			}
			// One outline around a commit and its info row.
			t := bw
			push_rect(r, inner_x, y, t, lh, C_SELECT_DIM + {14, 18, 26, 0})
			push_rect(r, px + pw - t, y, t, lh, C_SELECT_DIM + {14, 18, 26, 0})
			if row.kind != .Info {
				push_rect(r, inner_x, y, pw - bw, t, C_SELECT_DIM + {14, 18, 26, 0})
			}
			if row.kind != .Commit {
				push_rect(r, inner_x, y + lh - t, pw - bw, t, C_SELECT_DIM + {14, 18, 26, 0})
			}
		case hover && row.kind != .Note:
			push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
		}
		selected := selected_row && focused
		x0 := pane_depth_x(gc, l, 0)
		text_x := x0 + g.icon_x
		switch row.kind {
		case .Commit:
			c := h.commits[row.commit]
			open := h.open[c.hash]
			push_rune(r, '▾' if open else '▸', x0, y, C_FG if selected else C_CHEVRON)
			avail := right - text_x
			if c.parents > 1 {
				tag := "merge"
				tw := ui_width(gc, tag)
				if avail - tw - cw >= 6 * cw {
					push_ui_str(r, tag, right - tw, y, C_FG if selected else C_RENAME)
					avail -= tw + cw
				}
			}
			push_ui_clipped(r, c.subject, text_x, y, C_FG, avail)
		case .Info:
			c := h.commits[row.commit]
			w := push_ui_str(r, c.short, text_x, y, C_FG if selected else C_CHEVRON)
			avail := right - text_x - w
			if s, ok := nav.history_commit_stats(app, row.commit); ok {
				// The size at the right, when it leaves room for the author.
				parts := commit_stats_fit(gc, s, avail - ui_width(gc, "  ") - HISTORY_AUTHOR_MIN * cw)
				if sw := commit_stats_width(gc, parts); sw > 0 {
					build_commit_stats(r, parts, right - sw, y, selected)
					avail -= sw + cw
				}
			}
			// The age before the author: a long name is cut, not the age.
			rest := fmt.tprintf("  %s · %s", nav.date_list(c.day, today, c.date), c.author)
			push_ui_clipped(r, rest, text_x + w, y, C_FG if selected else C_DIM, max(avail, cw))
		case .Note:
			text := nav.history_note_text(app, row)
			x := pane_depth_x(gc, l, 1) + g.icon_x
			push_ui_clipped(r, text, x, y, C_ERROR if row.note == .Error else C_DIM, max(right - x, cw))
		case .File:
			c := h.commits[row.commit]
			f := nav.history_row_file(app, row)
			x := pane_depth_x(gc, l, 1)
			if gx := pane_depth_x(gc, l, 0); gx < x {
				push_rect(r, gx + cw / 2, y, bw, lh, C_TREE_GUIDE)
			}
			if len(doc_path) > 0 && doc_path == fmt.tprintf("%s @%s", f.path, c.short) {
				push_rect(r, inner_x, y, max(2, cw / 5), lh, C_ACCENT) // its diff is open
			}
			letter, lcolor := commit_status_letter(f.status)
			push_str(r, letter, x + g.icon_x + (g.icon_w - cw) / 2, y, lcolor)
			counts := Counts{f.added, f.removed, ""}
			switch {
			case f.binary:
				counts.tag = "binary"
			case f.added == 0 && f.removed == 0 && f.status == 'R':
				counts.tag = "renamed"
			case f.added == 0 && f.removed == 0 && f.status == 'C':
				counts.tag = "copied"
			case f.added == 0 && f.removed == 0:
				counts.tag = "mode" if f.status == 'M' || f.status == 'T' else "empty"
			}
			label := f.path
			if len(f.old_path) > 0 {
				label = fmt.tprintf("%s ← %s", f.path, f.old_path[strings.last_index_byte(f.old_path, '/') + 1:])
			}
			build_pane_row_text(r, label, counts, x + g.name_x, right, y, C_FG, selected)
		case .More:
			text := "Reading more commits…" if nav.history_reading_more(app) else fmt.tprintf("Load %d more commits", nav.HISTORY_PAGE)
			if nav.history_filtering(app) {
				text = "Searching older commits…" if nav.history_reading_more(app) else "Search older commits for more matches"
			}
			push_ui_clipped(r, text, text_x, y, C_FG if selected else C_ACCENT, max(right - text_x, cw))
		case .Branch:
			// Which branch the list is: its name, where it is checked out, and the way back.
			back := "b: back"
			bw_ := ui_width(gc, back)
			avail := right - x0
			if avail - bw_ - cw >= 8 * cw {
				push_ui_str(r, back, right - bw_, y, C_FG if selected else C_DIM)
				avail -= bw_ + cw
			}
			label := fmt.tprintf("◂ branch %s", h.ref_name)
			if len(h.ref_where) > 0 {
				label = fmt.tprintf("%s · in %s", label, nav.project_name(h.ref_where))
			}
			push_ui_clipped(r, label, x0, y, C_FG if selected else C_ACCENT, max(avail, cw))
		}
	}
	build_pane_bar(r, app, l)
}

// Cells kept for the author on a commit's info row before its size is left out.
HISTORY_AUTHOR_MIN :: 8

// Subdued line counts on the info rows: the Changes tab's green and red, a quarter of
// the way to the panel color.
C_STAT_ADD :: Color{123, 156, 102, 255}
C_STAT_DEL :: Color{177, 91, 99, 255}

// A commit's size as drawn: the files ("3 files", "1 binary file", "no files", "40+
// files") then "+12" and "−4" (a part is "" when it is not shown).
Stats_Parts :: struct {
	files, plus, minus: string,
}

commit_stats_parts :: proc(s: nav.Commit_Stats, with_files := true) -> (p: Stats_Parts) {
	if with_files {
		switch {
		case s.files == 0:
			p.files = "no files"
		case s.binaries == s.files:
			p.files = fmt.tprintf("%d%s binary %s", s.files, "+" if s.cut else "", "file" if s.files == 1 else "files")
		case:
			p.files = fmt.tprintf("%d%s %s", s.files, "+" if s.cut else "", "file" if s.files == 1 else "files")
		}
	}
	if s.added > 0 {
		p.plus = fmt.tprintf("+%d", s.added)
	}
	if s.removed > 0 {
		p.minus = fmt.tprintf("−%d", s.removed)
	}
	return
}

commit_stats_width :: proc(gc: ^Glyph_Cache, p: Stats_Parts) -> int {
	w, n := 0, 0
	gap := ui_width(gc, " ")
	for part in ([]string{p.files, p.plus, p.minus}) {
		if len(part) > 0 {
			w += ui_width(gc, part) + (gap if n > 0 else 0)
			n += 1
		}
	}
	return w
}

// The most of the size that fits in `room` pixels: all of it, else the line counts
// alone (or the files when there are no line counts), else nothing.
commit_stats_fit :: proc(gc: ^Glyph_Cache, s: nav.Commit_Stats, room: int) -> Stats_Parts {
	full := commit_stats_parts(s)
	if commit_stats_width(gc, full) <= room {
		return full
	}
	lines := commit_stats_parts(s, false)
	if len(lines.plus) + len(lines.minus) > 0 && commit_stats_width(gc, lines) <= room {
		return lines
	}
	return {}
}

build_commit_stats :: proc(r: ^Renderer, p: Stats_Parts, x, y: int, selected: bool) {
	gc := &r.gc
	gap := ui_width(gc, " ")
	at := x
	if len(p.files) > 0 {
		at += push_ui_str(r, p.files, at, y, C_FG if selected else C_DIM) + gap
	}
	if len(p.plus) > 0 {
		at += push_ui_str(r, p.plus, at, y, on_select(C_STAT_ADD) if selected else C_STAT_ADD) + gap
	}
	if len(p.minus) > 0 {
		push_ui_str(r, p.minus, at, y, on_select(C_STAT_DEL) if selected else C_STAT_DEL)
	}
}

// The find or filter of the shown tab, on the sidebar's last row: what it is and its
// text in the accent color (a cursor while it is typed), then how many rows match.
build_pane_query :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	label, info, on := nav.side_query_info(app)
	if !on {
		return
	}
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	q := nav.side_query(app)
	rows := app.changes.view_rows
	#partial switch app.changes.tab {
	case .History:
		rows = app.history.view_rows
	case .Branches:
		rows = app.branches.view_rows
	}
	bw := pane_edge(gc)
	x0, w := l.pane[0] + bw, l.pane[2] - bw
	y := lh + rows * lh
	if y + lh > l.pane[3] {
		return
	}
	push_rect(r, x0, y, w, lh, C_STATUS)
	push_rect(r, x0, y, w, bw, C_BORDER)
	x := x0 + tree_geom(gc).pad
	right := l.pane[0] + l.pane[2] - cw / 2
	iw := ui_width(gc, info)
	room := right - x
	if room - iw - cw >= 6 * cw {
		push_ui_str(r, info, right - iw, y, C_DIM)
		room -= iw + cw
	}
	lw := push_ui_clipped(r, label, x, y, C_ACCENT, room - (cw if q.typing else 0))
	if q.typing && lw + cw <= room {
		push_caret(r, x + lw, y, max(2, cw / 6), lh)
	}
}

// The letter of a file's change in a commit, and its color (as in the Changes tab).
commit_status_letter :: proc(status: u8) -> (string, Color) {
	switch status {
	case 'A':
		return change_status_letter(.Added)
	case 'D':
		return change_status_letter(.Deleted)
	case 'R':
		return change_status_letter(.Renamed)
	case 'C':
		return change_status_letter(.Copied)
	case 'U':
		return change_status_letter(.Conflict)
	}
	return change_status_letter(.Modified)
}
