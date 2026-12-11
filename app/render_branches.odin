package main

import "core:fmt"

import nav "../navcore"

// The Branches tab of the sidebar (navcore/branches.odin): under "Worktrees", one row
// per worktree, under "Local branches" one per branch: the name and a few short marks
// (a branch: its tip's age too, when the whole name fits).
// The current worktree and branch have the accent mark. The selected item's details are
// in the status bar (nav.branches_describe), not in the list.

build_branches :: proc(r: ^Renderer, app: ^nav.App, l: Layout, pt: Pane_Title) {
	gc := &r.gc
	b := &app.branches
	cw, lh := gc.cell_w, gc.line_h
	px, pw := l.pane[0], l.pane[2]
	bw := pane_edge(gc)
	inner_x := px + bw
	right := pane_text_right(gc, l)
	g := tree_geom(gc)
	title_x := inner_x + g.pad
	focused := app.mode == .Changes

	if b.loaded && len(b.worktrees) + len(b.branches) > 0 || nav.branches_reading(app) {
		info := fmt.tprintf("%d · %d%s", len(b.worktrees), len(b.branches), " …" if nav.branches_reading(app) else "")
		if !b.loaded {
			info = "…"
		}
		iw := ui_width(gc, info)
		if pt.right - iw >= pt.tabs_end + cw {
			push_ui_str(r, info, pt.right - iw, 0, C_DIM)
		}
	}
	cells := (right - title_x) / cw
	if len(b.rows) == 0 {
		y := lh + lh / 4
		msg, sub: string
		color := C_DIM
		switch {
		case !b.loaded:
			msg = "Reading git…"
		case b.error == nav.CHANGES_NOT_GIT:
			msg, sub = "Not a Git repository.", "Open a folder inside a Git work tree."
		case len(b.error) > 0:
			msg, color = b.error, C_ERROR
			sub = "r reads again."
		case b.q.kind == .Filter && len(b.q.text) > 0:
			msg, sub = "No worktree or branch has it.", "Esc: all of them."
		case:
			msg = "No worktrees or branches."
		}
		push_ui_clipped(r, msg, title_x, y, color, cells * cw)
		if len(sub) > 0 {
			push_ui_clipped(r, sub, title_x, y + lh, C_DIM, cells * cw)
		}
		return
	}
	end := min(b.scroll + max(b.view_rows, 1), len(b.rows))
	for i in b.scroll ..< end {
		row := b.rows[i]
		y := lh + (i - b.scroll) * lh
		if row.kind == .Header {
			name := "Worktrees" if row.section == .Worktrees else "Local branches"
			n := push_ui_str(r, name, title_x, y, C_CHEVRON)
			count := 0
			for x in b.rows {
				count += 1 if x.section == row.section && (x.kind == .Worktree || x.kind == .Branch) else 0
			}
			c := fmt.tprintf("%d", count)
			if cw_ := ui_width(gc, c); right - cw_ > title_x + n + cw {
				push_ui_str(r, c, right - cw_, y, C_DIM)
			}
			continue
		}
		selected_row := i == b.sel
		hover := pane_mouse.row == i + 1
		switch {
		case selected_row && focused:
			push_rect(r, inner_x, y, pw - bw, lh, C_SELECT)
		case selected_row:
			if hover {
				push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
			}
			push_frame(r, inner_x, y, pw - bw, lh, bw, C_SELECT_DIM + {14, 18, 26, 0})
		case hover:
			push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
		}
		selected := selected_row && focused
		x0 := pane_depth_x(gc, l, 0)
		text_x := x0 + g.icon_x + cw / 2
		if row.section == .Worktrees {
			build_branches_worktree(r, app, row, inner_x, x0, text_x, right, y, selected)
		} else {
			build_branches_branch(r, app, row, inner_x, x0, text_x, right, y, selected)
		}
	}
	build_pane_bar(r, app, l)
}

// A row's short marks at its right, as many as fit while the name keeps 8 cells; the
// first ones matter most. Returns where the name must end.
@(private = "file")
Branches_Mark :: struct {
	text:  string,
	color: Color,
}

@(private = "file")
branches_marks :: proc(r: ^Renderer, marks: []Branches_Mark, text_x, right, y: int, selected: bool) -> int {
	gc := &r.gc
	cw := gc.cell_w
	gap := ui_width(gc, " ")
	n := len(marks)
	for n > 0 {
		w := 0
		for m, k in marks[:n] {
			w += ui_width(gc, m.text) + (gap if k > 0 else 0)
		}
		if right - w - cw - text_x >= 8 * cw {
			x := right - w
			for m in marks[:n] {
				x += push_ui_str(r, m.text, x, y, on_select(m.color) if selected else m.color) + gap
			}
			return right - w - cw
		}
		n -= 1
	}
	return right
}

// A worktree's row: a ring (filled: this project's), its name, then marks: missing or
// bare, its PR review, local changes (… not read yet, ? not read), open here.
@(private = "file")
build_branches_worktree :: proc(r: ^Renderer, app: ^nav.App, row: nav.Branches_Row, inner_x, x0, text_x, right, y: int, selected: bool) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	b := &app.branches
	w := b.worktrees[row.index]
	if w.current {
		push_rect(r, inner_x, y, max(2, cw / 5), lh, C_ACCENT)
	}
	push_rune(r, '●' if w.current else '○', x0, y, C_ERROR if w.missing else C_ACCENT if w.current else C_CHEVRON)
	marks := make([dynamic]Branches_Mark, context.temp_allocator)
	switch {
	case w.missing:
		append(&marks, Branches_Mark{"missing", C_ERROR})
	case w.bare:
		append(&marks, Branches_Mark{"bare", C_DIM})
	case:
		if w.review > 0 {
			append(&marks, Branches_Mark{fmt.tprintf("PR #%d", w.review), C_RENAME})
		}
		#partial switch w.status {
		case .Changes:
			append(&marks, Branches_Mark{"changes", C_ACCENT})
		case .Unknown, .Reading:
			append(&marks, Branches_Mark{"…", C_DIM})
		case .Failed:
			append(&marks, Branches_Mark{"?", C_DIM})
		}
		if !w.current && nav.branches_worktree_open(app, w) {
			append(&marks, Branches_Mark{"open", C_DIM})
		}
	}
	end := branches_marks(r, marks[:], text_x, right, y, selected)
	name := nav.branches_worktree_label(b, row.index)
	nw := push_ui_clipped(r, name, text_x, y, C_DIM if w.missing else C_FG, max(end - text_x, cw))
	// A detached worktree says where, quietly, when it fits.
	if !w.missing && !w.bare && len(w.branch) == 0 && nav.review_oid_ok(w.head) {
		at := fmt.tprintf("@%s", nav.prs_short(w.head))
		if x := text_x + nw + cw / 2; x + ui_width(gc, at) <= end {
			push_ui_str(r, at, x, y, C_FG if selected else C_DIM)
		}
	}
}

// A branch's row: its name (this worktree's: in the accent color), then where it is
// checked out when that is another worktree.
@(private = "file")
build_branches_branch :: proc(r: ^Renderer, app: ^nav.App, row: nav.Branches_Row, inner_x, x0, text_x, right, y: int, selected: bool) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	b := &app.branches
	br := b.branches[row.index]
	current := br.worktree >= 0 && b.worktrees[br.worktree].current
	if current {
		push_rect(r, inner_x, y, max(2, cw / 5), lh, C_ACCENT)
	}
	marks := make([dynamic]Branches_Mark, context.temp_allocator)
	if br.worktree >= 0 && !current {
		append(&marks, Branches_Mark{nav.branches_worktree_label(b, br.worktree), C_RENAME})
	}
	end := branches_marks(r, marks[:], text_x, right, y, selected)
	nw := push_ui_clipped(r, br.name, text_x, y, C_FG if selected || !current else C_ACCENT, max(end - text_x, cw))
	// The tip's age, quietly, when the whole name and it fit.
	if ago := nav.date_relative(br.day, nav.date_today(app)); len(ago) > 0 && ui_width(gc, br.name) <= end - text_x {
		if x := text_x + nw + cw; x + ui_width(gc, ago) <= end {
			push_ui_str(r, ago, x, y, C_FG if selected else C_DIM)
		}
	}
}
