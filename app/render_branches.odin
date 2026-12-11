package main

import "core:fmt"
import "core:strings"

import nav "../navcore"

// The Branches tab of the sidebar (navcore/branches.odin): under "Worktrees", per
// worktree its folder name with a tag (current, open here, PR review, missing), then a
// dim row with its branch or detached commit, its path, and whether it has local
// changes; under "Branches", per branch its name with where it is checked out, then its
// tip, date, and subject. The current worktree and branch have the accent mark.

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
		owner := i if row.kind != .Info else i - 1
		selected_row := owner == b.sel
		hover := pane_mouse.row == owner + 1 || pane_mouse.row == owner + 2
		switch {
		case selected_row && focused:
			push_rect(r, inner_x, y, pw - bw, lh, C_SELECT)
		case selected_row:
			if hover {
				push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
			}
			t := bw
			push_rect(r, inner_x, y, t, lh, C_SELECT_DIM + {14, 18, 26, 0})
			push_rect(r, px + pw - t, y, t, lh, C_SELECT_DIM + {14, 18, 26, 0})
			if row.kind != .Info {
				push_rect(r, inner_x, y, pw - bw, t, C_SELECT_DIM + {14, 18, 26, 0})
			} else {
				push_rect(r, inner_x, y + lh - t, pw - bw, t, C_SELECT_DIM + {14, 18, 26, 0})
			}
		case hover:
			push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
		}
		selected := selected_row && focused
		x0 := pane_depth_x(gc, l, 0)
		text_x := x0 + g.icon_x + cw / 2
		if row.section == .Worktrees {
			build_branches_worktree(r, app, row, x0, text_x, right, y, selected)
		} else {
			build_branches_branch(r, app, row, x0, text_x, right, y, selected)
		}
	}
	build_pane_bar(r, app, l)
}

// A tag at the right of a row when it leaves 8 cells of text; returns the width left.
@(private = "file")
branches_tag :: proc(r: ^Renderer, tag: string, color: Color, right, y, avail: int, selected: bool) -> int {
	if len(tag) == 0 {
		return avail
	}
	gc := &r.gc
	tw := ui_width(gc, tag)
	if avail - tw - gc.cell_w < 8 * gc.cell_w {
		return avail
	}
	push_ui_str(r, tag, right - tw, y, C_FG if selected else color)
	return avail - tw - gc.cell_w
}

@(private = "file")
build_branches_worktree :: proc(r: ^Renderer, app: ^nav.App, row: nav.Branches_Row, x0, text_x, right, y: int, selected: bool) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	b := &app.branches
	w := b.worktrees[row.index]
	if w.current {
		push_rect(r, l_inner(r, x0), y, max(2, cw / 5), lh, C_ACCENT)
	}
	switch row.kind {
	case .Header, .Branch:
	case .Worktree:
		mark := '●' if w.current else '○'
		push_rune(r, mark, x0, y, C_ERROR if w.missing else C_ACCENT if w.current else C_CHEVRON)
		avail := right - text_x
		tag, color := "", C_DIM
		switch {
		case w.missing:
			tag, color = "missing", C_ERROR
		case w.bare:
			tag = "bare"
		case w.current:
			tag, color = "current", C_ACCENT
		case w.review > 0:
			tag, color = fmt.tprintf("PR #%d review", w.review), C_RENAME
		case nav.branches_worktree_open(app, w):
			tag = "open"
		}
		avail = branches_tag(r, tag, color, right, y, avail, selected)
		name := nav.project_name(w.path)
		if w.locked {
			name = fmt.tprintf("%s (locked)", name)
		}
		push_ui_clipped(r, name, text_x, y, C_DIM if w.missing else C_FG, max(avail, cw))
	case .Info:
		avail := right - text_x
		status, scolor := "", C_DIM
		switch {
		case w.missing:
			status = ""
		case w.bare:
		case:
			switch w.status {
			case .Unknown, .Reading:
				status = "…"
			case .Clean:
				status = "clean"
			case .Changes:
				status, scolor = "changes", C_ACCENT
			case .Failed:
				status = "status ?"
			}
		}
		avail = branches_tag(r, status, scolor, right, y, avail, selected)
		what: string
		switch {
		case w.missing:
			what = fmt.tprintf("folder gone: %s", nav.project_display(w.path))
		case w.bare:
			what = nav.project_display(w.path)
		case len(w.branch) > 0:
			what = fmt.tprintf("%s · %s", w.branch, branches_path_label(b, w.path))
		case nav.review_oid_ok(w.head):
			what = fmt.tprintf("detached %s · %s", nav.prs_short(w.head), branches_path_label(b, w.path))
		case:
			what = branches_path_label(b, w.path)
		}
		push_ui_clipped(r, what, text_x, y, C_ERROR if w.missing && !selected else C_FG if selected else C_DIM, max(avail, cw))
	}
}

@(private = "file")
build_branches_branch :: proc(r: ^Renderer, app: ^nav.App, row: nav.Branches_Row, x0, text_x, right, y: int, selected: bool) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	b := &app.branches
	br := b.branches[row.index]
	current := br.worktree >= 0 && b.worktrees[br.worktree].current
	if current {
		push_rect(r, l_inner(r, x0), y, max(2, cw / 5), lh, C_ACCENT)
	}
	switch row.kind {
	case .Header, .Worktree:
	case .Branch:
		avail := right - text_x
		tag, color := "", C_DIM
		switch {
		case current:
			tag, color = "current", C_ACCENT
		case br.worktree >= 0:
			tag, color = fmt.tprintf("in %s", nav.project_name(b.worktrees[br.worktree].path)), C_RENAME
		}
		avail = branches_tag(r, tag, color, right, y, avail, selected)
		push_ui_clipped(r, br.name, text_x, y, C_FG, max(avail, cw))
	case .Info:
		avail := right - text_x
		avail = branches_tag(r, br.track, C_DIM, right, y, avail, selected)
		text := fmt.tprintf("%s · %s · %s", br.short, br.date, br.subject)
		push_ui_clipped(r, text, text_x, y, C_FG if selected else C_DIM, max(avail, cw))
	}
}

// A worktree's path as shown: from the folder that holds the main worktree when it is
// there ("repo-worktrees/x"), else with the home folder as ~.
@(private = "file")
branches_path_label :: proc(b: ^nav.Branches, path: string) -> string {
	if len(b.worktrees) > 0 {
		main := b.worktrees[0].path
		if i := strings.last_index_byte(main, '/'); i > 0 && strings.has_prefix(path, main[:i + 1]) {
			return path[i + 1:]
		}
	}
	return nav.project_display(path)
}

// The sidebar's inner left edge for a row whose content starts at x0.
@(private = "file")
l_inner :: proc(r: ^Renderer, x0: int) -> int {
	return x0 - tree_geom(&r.gc).pad
}
