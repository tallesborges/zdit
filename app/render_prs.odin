package main

import "core:fmt"
import "core:strings"

import nav "../navcore"

// The PRs tab of the sidebar (navcore/prs.odin): under each group's title (this branch,
// review requested, open), per PR its number and title, then a dim row with its author,
// branches, and date. The PR whose overview is shown has the accent mark.

PRS_GROUP_NAMES := [nav.Prs_Group]string {
	.Current_Branch   = "This branch",
	.Review_Requested = "Review requested",
	.Other            = "Open",
}

C_PR_APPROVED :: Color{123, 156, 102, 255}
C_PR_CHANGES :: Color{177, 91, 99, 255}

build_prs :: proc(r: ^Renderer, app: ^nav.App, l: Layout, pt: Pane_Title) {
	if app.prs.review.on {
		build_review_files(r, app, l, pt) // a review session: the PR's files (render_review.odin)
		return
	}
	today := nav.date_today(app)
	gc := &r.gc
	p := &app.prs
	cw, lh := gc.cell_w, gc.line_h
	px, pw := l.pane[0], l.pane[2]
	bw := pane_edge(gc)
	inner_x := px + bw
	right := pane_text_right(gc, l)
	g := tree_geom(gc)
	title_x := inner_x + g.pad
	focused := app.mode == .Changes

	if p.loaded && len(p.list.prs) > 0 || nav.prs_reading(app) {
		info := fmt.tprintf("%d%s%s", len(p.list.prs), "+" if p.list.cut else "", " …" if nav.prs_reading(app) else "")
		if !p.loaded {
			info = "…"
		}
		iw := ui_width(gc, info)
		if pt.right - iw >= pt.tabs_end + cw {
			push_ui_str(r, info, pt.right - iw, 0, C_DIM)
		}
	}
	cells := (right - title_x) / cw
	if len(p.rows) == 0 {
		y := lh + lh / 4
		msg, sub: string
		color := C_DIM
		switch {
		case !p.loaded:
			msg = "Reading pull requests…"
		case p.error == nav.PRS_NO_SOURCE:
			msg, sub = "Pull requests are not connected yet.", "This build has no GitHub service."
		case len(p.error) > 0:
			msg, color = p.error, C_ERROR
			sub = "r reads again."
		case:
			msg, sub = "No open pull requests.", "r reads GitHub again."
		}
		push_ui_clipped(r, msg, title_x, y, color, cells * cw)
		if len(sub) > 0 {
			push_ui_clipped(r, sub, title_x, y + lh, C_DIM, cells * cw)
		}
		return
	}
	shown := nav.prs_doc_number(app, app.doc)
	end := min(p.scroll + max(p.view_rows, 1), len(p.rows))
	for i in p.scroll ..< end {
		row := p.rows[i]
		y := lh + (i - p.scroll) * lh
		if row.kind == .Header {
			n := push_ui_str(r, PRS_GROUP_NAMES[row.group], title_x, y, C_CHEVRON)
			count := 0
			for it in p.list.prs {
				count += 1 if it.group == row.group else 0
			}
			c := fmt.tprintf("%d", count)
			if cw_ := ui_width(gc, c); right - cw_ > title_x + n + cw {
				push_ui_str(r, c, right - cw_, y, C_DIM)
			}
			continue
		}
		owner := i if row.kind == .PR else i - 1
		selected_row := owner == p.sel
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
			if row.kind == .PR {
				push_rect(r, inner_x, y, pw - bw, t, C_SELECT_DIM + {14, 18, 26, 0})
			} else {
				push_rect(r, inner_x, y + lh - t, pw - bw, t, C_SELECT_DIM + {14, 18, 26, 0})
			}
		case hover:
			push_rect(r, inner_x, y, pw - bw, lh, C_TREE_HOVER)
		}
		selected := selected_row && focused
		it := p.list.prs[row.index]
		x0 := pane_depth_x(gc, l, 0)
		text_x := x0 + g.icon_x
		if shown == it.number {
			push_rect(r, inner_x, y, max(2, cw / 5), lh, C_ACCENT) // its overview is open
		}
		switch row.kind {
		case .Header:
		case .PR:
			num := fmt.tprintf("#%d", it.number)
			w := push_ui_str(r, num, x0, y, C_FG if selected else C_ACCENT)
			avail := right - x0 - w - cw / 2
			lead, tag, tcolor := prs_tag(it)
			if p.review.on && p.review.number == it.number {
				lead, tag, tcolor = "", "reviewing", C_ACCENT
			}
			if len(tag) > 0 {
				tw := ui_width(gc, tag)
				lw := ui_width(gc, lead) if len(lead) > 0 else 0
				if avail - lw - tw - cw >= 8 * cw {
					if lw > 0 {
						push_ui_str(r, lead, right - tw - lw, y, C_FG if selected else C_DIM)
					}
					push_ui_str(r, tag, right - tw, y, C_FG if selected else tcolor)
					avail -= lw + tw + cw
				}
			}
			push_ui_clipped(r, nav.prs_clean_line(it.title, context.temp_allocator), x0 + w + cw / 2, y, C_FG, max(avail, cw))
		case .Info:
			author := nav.prs_clean_line(it.author, context.temp_allocator)
			who := fmt.tprintf("@%s", author) if len(author) > 0 else "deleted account"
			head := nav.prs_clean_line(it.head_ref, context.temp_allocator)
			if it.cross_repo {
				owner_name := it.head_repo[:strings.index_byte(it.head_repo, '/')] if strings.index_byte(it.head_repo, '/') > 0 else "fork"
				head = fmt.tprintf("%s:%s", nav.prs_clean_line(owner_name, context.temp_allocator), head)
			}
			text := fmt.tprintf("%s · %s → %s · %s", who, head, nav.prs_clean_line(it.base_ref, context.temp_allocator), nav.date_list(it.day, today, nav.prs_date(it.updated_at)))
			push_ui_clipped(r, text, text_x, y, C_FG if selected else C_DIM, max(right - text_x, cw))
		}
	}
	build_pane_bar(r, app, l)
}

// The short state at a PR row's right: GitHub's review decision (approved, changes) and,
// apart from it, whether the PR is a draft: "draft · " as `lead`, or "draft" alone.
prs_tag :: proc(it: nav.Prs_Item) -> (lead, tag: string, color: Color) {
	switch it.review_decision {
	case "APPROVED":
		tag, color = "approved", C_PR_APPROVED
	case "CHANGES_REQUESTED":
		tag, color = "changes", C_PR_CHANGES
	}
	switch {
	case !it.draft:
	case len(tag) > 0:
		lead = "draft · "
	case:
		tag, color = "draft", C_DIM
	}
	return
}
