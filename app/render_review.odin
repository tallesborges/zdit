package main

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

import nav "../navcore"

// A PR review session's PRs tab (navcore/pr_review.odin): the overview and submit rows,
// then the PR's changed files as a folder tree. A file row has its change letter, its
// viewed mark from GitHub (✓ viewed, ↻ changed since viewed), its thread count, and its
// line counts. A folder row has its files' progress: ✓ when all are viewed, else
// viewed/total, with ↻ and a count when some changed since viewed. The box for a comment, a reply, or the summary is drawn over the code,
// under its line (build_review_box).

C_REVIEW_VIEWED :: Color{123, 156, 102, 255}
C_REVIEW_DRAFT :: Color{198, 160, 246, 255}

build_review_files :: proc(r: ^Renderer, app: ^nav.App, l: Layout, pt: Pane_Title) {
	gc := &r.gc
	rs := &app.prs.rs
	rv := &app.prs.review
	cw, lh := gc.cell_w, gc.line_h
	px, pw := l.pane[0], l.pane[2]
	bw := pane_edge(gc)
	inner_x := px + bw
	right := pane_text_right(gc, l)
	g := tree_geom(gc)
	title_x := inner_x + g.pad
	focused := app.mode == .Changes

	viewed, total, changed := nav.prr_progress(app)
	info := fmt.tprintf("%d/%d viewed", viewed, total)
	if changed > 0 {
		info = fmt.tprintf("%s · ↻ %d changed", info, changed)
	}
	if rs.loaded && rs.detail.head_oid != rv.pinned {
		// GitHub's marks are of its newer head; the files here are of the pinned one.
		info = fmt.tprintf("%s (marks @%s)", info, nav.prs_short(rs.detail.head_oid))
	}
	if rs.write != nil || rs.read != nil || rs.files_job != nil {
		info = fmt.tprintf("%s …", info)
	}
	if iw := ui_width(gc, info); pt.right - iw >= pt.tab_x[.PRs] + pt.tab_w[.PRs] + cw {
		push_ui_str(r, info, pt.right - iw, 0, C_DIM)
	}
	doc_path := ""
	if v := nav.diff_view_shown(app); v != nil && v.src.pr {
		doc_path = v.src.path
	}
	end := min(rs.scroll + max(rs.view_rows, 1), len(rs.rows))
	for i in rs.scroll ..< end {
		row := rs.rows[i]
		y := lh + (i - rs.scroll) * lh
		hover := pane_mouse.row == i + 1
		switch {
		case i == rs.sel && focused:
			push_rect(r, inner_x, y, pw - bw, lh, C_SELECT)
		case i == rs.sel:
			if hover {
				push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
			}
			push_frame(r, inner_x, y, pw - bw, lh, bw, C_SELECT_DIM + {14, 18, 26, 0})
		case hover && row.kind != .Note:
			push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
		}
		selected := i == rs.sel && focused
		fg := C_FG
		switch row.kind {
		case .Overview:
			n := push_ui_str(r, fmt.tprintf("#%d", rv.number), title_x, y, fg if selected else C_ACCENT)
			push_ui_clipped(r, rv.title, title_x + n + cw / 2, y, fg, max(right - title_x - n - cw, cw))
		case .Submit:
			push_ui_clipped(r, prr_status_text(app), title_x, y, fg if selected else prr_status_color(app), max(right - title_x, cw))
		case .Note:
			note := nav.prr_note(app)
			color := C_ERROR if len(rs.files_error) > 0 && rs.files_job == nil else C_DIM
			push_ui_clipped(r, note, title_x, y, color, max(right - title_x, cw))
		case .Dir:
			x := pane_depth_x(gc, l, row.depth)
			closed := rs.closed[row.path]
			push_rune(r, '▸' if closed else '▾', x, y, fg if selected else C_CHEVRON)
			node := nav.Tree_Node{is_dir = true}
			push_tree_icon(r, &node, !closed, x + g.icon_x, y + (lh - g.icon_h) / 2, g.icon_w, g.icon_h)
			slash := strings.last_index_byte(row.path, '/')
			tag, tcolor := "", C_DIM
			switch {
			case row.total == 0:
			case row.viewed == row.total:
				tag, tcolor = "✓", C_REVIEW_VIEWED
			case row.changed > 0:
				tag, tcolor = fmt.tprintf("↻ %d · %d/%d", row.changed, row.viewed, row.total), C_ACCENT
			case:
				tag = fmt.tprintf("%d/%d", row.viewed, row.total)
			}
			text_right := right
			if len(tag) > 0 {
				tw := utf8.rune_count(tag) * cw
				push_str(r, tag, right - tw, y, fg if selected else tcolor)
				text_right -= tw + cw
			}
			push_clipped(r, row.path[slash + 1:], x + g.name_x, y, C_DIM if row.total > 0 && row.viewed == row.total && !selected else C_PANE_FOLDER, (text_right - x - g.name_x) / cw)
		case .File:
			f := rs.files[row.file]
			x := pane_depth_x(gc, l, row.depth)
			for k in 0 ..< row.depth {
				if gx := pane_depth_x(gc, l, k); gx < x {
					push_rect(r, gx + cw / 2, y, bw, lh, C_TREE_GUIDE)
				}
			}
			if f.path == doc_path {
				push_rect(r, inner_x, y, max(2, cw / 5), lh, C_ACCENT)
			}
			// The viewed mark where a folder's chevron goes.
			switch f.viewed {
			case .Viewed:
				push_rune(r, '✓', x, y, fg if selected else C_REVIEW_VIEWED)
			case .Dismissed:
				push_rune(r, '↻', x, y, fg if selected else C_ACCENT)
			case .Unviewed:
			}
			letter, lcolor := review_status_letter(f.status)
			push_str(r, letter, x + g.icon_x + (g.icon_w - cw) / 2, y, lcolor)
			slash := strings.last_index_byte(f.path, '/')
			name := f.path[slash + 1:]
			tag := ""
			switch {
			case f.drafts > 0:
				tag = fmt.tprintf("%d draft%s", f.drafts, "" if f.drafts == 1 else "s")
			case f.open > 0:
				tag = fmt.tprintf("%d open", f.open)
			}
			counts := Counts{f.additions, f.deletions, ""}
			if !f.on_github {
				counts.tag = "not on GitHub"
			}
			text_right := right
			if len(tag) > 0 {
				tw := utf8.rune_count(tag) * cw
				push_str(r, tag, right - tw, y, fg if selected else (C_REVIEW_DRAFT if f.drafts > 0 else C_ACCENT))
				text_right -= tw + cw
			}
			name_color := C_DIM if f.viewed == .Viewed && !selected else C_FG
			build_pane_row_text(r, name, counts, x + g.name_x, text_right, y, name_color, selected)
		}
	}
	build_pane_bar(r, app, l)
}

@(private = "file")
review_status_letter :: proc(s: nav.Pr_Diff_Status) -> (string, Color) {
	switch s {
	case .Added:
		return "A", C_ADD
	case .Deleted:
		return "D", C_ERROR
	case .Renamed:
		return "R", C_ACCENT
	case .Type_Changed:
		return "T", C_ACCENT
	case .Modified:
	}
	return "M", C_ACCENT
}

// The submit row: the pending review's state, or what is wrong with the read.
@(private = "file")
prr_status_text :: proc(app: ^nav.App) -> string {
	rs := &app.prs.rs
	rv := &app.prs.review
	switch {
	case len(rs.error) > 0:
		return rs.error
	case !rs.loaded:
		return "Reading the PR from GitHub…"
	case len(rs.retarget) > 0:
		return "The base branch changed: F reads the new base"
	case rs.detail.head_oid != rv.pinned:
		return fmt.tprintf("Newer head %s: Cmd-P \"newer head\"", nav.prs_short(rs.detail.head_oid))
	case len(rs.detail.pending.id) > 0:
		n := rs.detail.pending.comments
		return fmt.tprintf("Pending: %d %s · S submits", n, "draft" if n == 1 else "drafts")
	}
	return "No drafts · S submits"
}

@(private = "file")
prr_status_color :: proc(app: ^nav.App) -> Color {
	rs := &app.prs.rs
	switch {
	case len(rs.error) > 0:
		return C_ERROR
	case !rs.loaded:
		return C_DIM
	case len(rs.retarget) > 0:
		return C_ERROR
	case rs.detail.head_oid != app.prs.review.pinned:
		return C_ACCENT
	case len(rs.detail.pending.id) > 0:
		return C_REVIEW_DRAFT
	}
	return C_DIM
}

// The open box, over the code: under its line in the diff, else at the code's bottom.
build_review_box :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	c := &app.prs.rs.compose
	if c.kind == .None || !c.open {
		return
	}
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	x := l.code_x + cw
	w := max(l.code_r - l.code_x - 2 * cw, 20 * cw)
	cols := max((w - 2 * cw) / cw, 10)

	Line :: struct {
		text:  string,
		color: Color,
		caret: int, // column of the caret; -1 none
	}
	lines := make([dynamic]Line, context.temp_allocator)
	head: string
	switch c.kind {
	case .None:
	case .Comment:
		head = fmt.tprintf("Comment on %s · a draft until you submit", c.label)
	case .Reply:
		head = fmt.tprintf("Reply (%s) · a draft until you submit", c.label)
	case .Submit:
		head = "Submit as:  "
		for name, e in nav.PRR_EVENT_NAMES {
			head = fmt.tprintf("%s%s  ", head, fmt.tprintf("[%s]", name) if e == c.event else name)
		}
	}
	wrap :: proc(lines: ^[dynamic]Line, text: string, color: Color, cols: int) {
		rest := text
		for utf8.rune_count(rest) > cols {
			cut, k, space := len(rest), 0, -1
			for _, i in rest {
				if k == cols {
					cut = i
					break
				}
				if rest[i] == ' ' {
					space = i
				}
				k += 1
			}
			if space > 0 {
				cut = space
			}
			append(lines, Line{rest[:cut], color, -1})
			rest = strings.trim_left(rest[cut:], " ")
		}
		append(lines, Line{rest, color, -1})
	}
	wrap(&lines, head, C_ACCENT, cols)
	text := string(c.text[:])
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i == len(text) || text[i] == '\n' {
			caret := -1
			if c.cur >= start && c.cur <= i && !c.saving {
				caret = utf8.rune_count(text[start:c.cur]) + 2
			}
			append(&lines, Line{fmt.tprintf("▏ %s", text[start:i]), C_FG, caret})
			start = i + 1
		}
	}
	if len(text) == 0 && c.kind == .Submit {
		lines[len(lines) - 1].text = "▏ "
	}
	switch {
	case c.saving:
		wrap(&lines, "sending to GitHub… · Esc stops (it may have arrived; Ctrl-Enter checks before it saves again)", C_ACCENT, cols)
	case len(c.error) > 0:
		wrap(&lines, c.error, C_ERROR, cols)
		if c.retry {
			wrap(&lines, "No clear answer: Ctrl-Enter checks GitHub for it and saves it only when it is not there", C_DIM, cols)
		}
	}
	hint := "Enter: new line · Ctrl-Enter: save the draft · Esc: close, keep the text"
	if c.kind == .Submit {
		hint = "Tab: how · Ctrl-Enter: submit (asks first) · Esc: close, keep the text"
	}
	wrap(&lines, hint, C_DIM, cols)

	h := len(lines) * lh + lh / 2
	y := l.text_h - h
	if line := nav.prr_compose_line(app); line >= 0 {
		for row in 0 ..< app.rows {
			if nav.reader_line_at(app, row) == line {
				y = min(l.text_y + (row + 1) * lh, l.text_h - h)
				break
			}
		}
	}
	y = max(y, l.text_y)
	push_rect(r, x - 2, y - 2, w + 4, h + 4, C_ACCENT)
	push_rect(r, x, y, w, h, C_PANEL)
	ty := y + lh / 4
	for ln in lines {
		push_clipped(r, ln.text, x + cw, ty, ln.color, cols)
		if ln.caret >= 0 {
			push_caret(r, x + cw + min(ln.caret, cols) * cw, ty, insert_bar_w(gc), lh)
		}
		ty += lh
	}
}
