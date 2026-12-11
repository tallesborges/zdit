package main

import nav "../navcore"

// Scroll bars: vertical and horizontal for the code, vertical for the tree and for the
// Git sidebar (its shown tab: Changes or History). Each is
// shown only when its content does not fit. The track rects are set by layout (device
// pixels); the thumb is computed from the live scroll position, so a bar is right even
// before the next layout. Bars are drawn over the content, on an opaque track.

Bar_Kind :: enum u8 {
	None,
	Code_V,
	Code_H,
	Tree_V,
	Pane_V, // the Git sidebar
}

Bar :: struct {
	track:    [4]int, // x, y, w, h; w == 0: hidden
	vertical: bool,
	total:    int, // lines, columns, or rows of content
	visible:  int, // how many fit
	pos:      int, // first visible one
}

C_BAR_TRACK :: Color{35, 37, 41, 255}
C_BAR_THUMB :: Color{68, 72, 81, 255}
C_BAR_HOVER :: Color{92, 97, 108, 255}
C_BAR_DRAG :: Color{118, 124, 137, 255}

// Thickness of the code bars, and how far the tree's divider grab area reaches.
bar_size :: proc(gc: ^Glyph_Cache) -> int {
	return max(gc.cell_w * 3 / 4, int(7 * gc.scale))
}

// The left edge of the tree's scroll bar at its widest (under the pointer): it ends
// where the divider's grab area starts.
tree_bar_x :: proc(gc: ^Glyph_Cache, side_w: int) -> int {
	return side_w - divider_slop(gc) - gc.cell_w * 3 / 4
}

divider_slop :: proc(gc: ^Glyph_Cache) -> int {
	return max(int(4 * gc.scale), gc.cell_w / 3)
}

bar_max_pos :: proc(b: Bar) -> int {
	return max(b.total - b.visible, 0)
}

// Thumb start (offset in the track) and length, in pixels.
bar_thumb :: proc(b: Bar) -> (start, length: int) {
	track := b.track[3] if b.vertical else b.track[2]
	min_len := min(max(track / 10, 2 * (b.track[2] if b.vertical else b.track[3])), track)
	length = clamp(track * b.visible / max(b.total, 1), min_len, track)
	start = (track - length) * clamp(b.pos, 0, bar_max_pos(b)) / max(bar_max_pos(b), 1)
	return
}

// The position that puts the thumb's start at `offset` pixels into the track.
bar_pos_at :: proc(b: Bar, offset: int) -> int {
	track := b.track[3] if b.vertical else b.track[2]
	_, length := bar_thumb(b)
	room := track - length
	if room <= 0 {
		return 0
	}
	return clamp((offset * bar_max_pos(b) + room / 2) / room, 0, bar_max_pos(b))
}

// Offset of the point along the bar's axis, from the track start.
bar_offset :: proc(b: Bar, x, y: int) -> int {
	return y - b.track[1] if b.vertical else x - b.track[0]
}

bar_hit :: proc(b: Bar, x, y: int) -> bool {
	t := b.track
	return t[2] > 0 && x >= t[0] && y >= t[1] && x < t[0] + t[2] && y < t[1] + t[3]
}

code_vbar :: proc(app: ^nav.App, l: Layout) -> Bar {
	if app.doc == nil {
		return {}
	}
	total, top := nav.reader_rows(app) // a closed fold is one row
	return {track = l.vbar, vertical = true, total = total, visible = app.rows, pos = top}
}

code_hbar :: proc(app: ^nav.App, l: Layout) -> Bar {
	if app.doc == nil {
		return {}
	}
	return {track = l.hbar, total = nav.doc_max_cols(app.doc), visible = app.cols, pos = app.view.left}
}

tree_vbar :: proc(app: ^nav.App, l: Layout) -> Bar {
	return {track = l.tbar, vertical = true, total = len(app.tree.rows), visible = app.tree_rows, pos = app.tree.scroll}
}

// The Git sidebar's bar: its shown tab's rows. Hidden (w 0) when they fit now, also
// before the next layout.
pane_vbar :: proc(app: ^nav.App, l: Layout) -> Bar {
	rows, view := pane_count(app)
	if !app.changes.shown || rows <= view {
		return {}
	}
	_, scroll := pane_list(app)
	return {track = l.sbar, vertical = true, total = rows, visible = view, pos = scroll}
}

// The track of the Git sidebar's bar: at its right edge, beside the rows (not over the
// title or the find / filter row). Called by layout after the sidebar's rows are set.
layout_pane_bar :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: ^Layout) {
	rows, view := pane_count(app)
	if l.pane[2] == 0 || rows <= view {
		return
	}
	bs := bar_size(gc)
	right := l.pane[0] + l.pane[2]
	l.sbar = {right - bs, gc.line_h, bs, view * gc.line_h}
}

// Where right-aligned text of the sidebar rows ends: clear of its scroll bar.
pane_text_right :: proc(gc: ^Glyph_Cache, l: Layout) -> int {
	if l.sbar[2] > 0 {
		return l.sbar[0] - gc.cell_w / 4
	}
	return l.pane[0] + l.pane[2] - gc.cell_w / 2
}

// Sets the scroll position of a bar's content.
bar_scroll_to :: proc(app: ^nav.App, kind: Bar_Kind, pos: int) {
	switch kind {
	case .None:
	case .Code_V:
		_, top := nav.reader_rows(app)
		nav.scroll_view(app, pos - top)
	case .Code_H:
		nav.scroll_columns(app, pos - app.view.left)
	case .Tree_V:
		nav.tree_scroll(app, pos - app.tree.scroll)
	case .Pane_V:
		// The selection, the keyboard, and the rows stay; the next page of History is
		// read only from its last row, as before.
		if app.changes.tab == .History {
			nav.history_scroll(app, pos - app.history.scroll)
		} else if app.changes.tab == .PRs {
			nav.prs_scroll(app, pos - (app.prs.rs.scroll if app.prs.review.on else app.prs.scroll))
		} else if app.changes.tab == .Branches {
			nav.branches_scroll(app, pos - app.branches.scroll)
		} else {
			nav.changes_scroll(app, pos - app.changes.scroll)
		}
	}
}

// Track rects for the code and tree bars. Called by layout once the text area is known.
// Returns the code rows that fit above the horizontal bar.
layout_bars :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: ^Layout, cols: int) -> (rows: int) {
	bs := bar_size(gc)
	rows = (l.text_h - l.text_y) / gc.line_h
	if app.has_files && app.tree_shown && l.side_w > 0 && len(app.tree.rows) > app.tree_rows {
		x := tree_bar_x(gc, l.side_w)
		l.tbar = {x, gc.line_h, l.side_w - divider_slop(gc) - x, l.text_h - gc.line_h}
	}
	d := app.doc
	if d == nil || d.binary {
		return
	}
	if nav.doc_max_cols(d) > cols {
		l.hbar = {l.gutter_w, l.text_h - bs, l.code_r - l.gutter_w, bs}
		rows = (l.text_h - l.text_y - bs) / gc.line_h
	}
	if nav.line_count(d) > rows {
		l.vbar = {l.code_r - bs, l.text_y, bs, l.text_h - l.text_y}
		if l.hbar[2] > 0 {
			l.vbar[3] -= bs
			l.hbar[2] -= bs // the corner belongs to neither bar
		}
	}
	return
}

@(private = "file")
push_bar :: proc(r: ^Renderer, b: Bar, kind: Bar_Kind, inset: int) {
	if b.track[2] == 0 {
		return
	}
	t := b.track
	push_rect(r, t[0], t[1], t[2], t[3], C_BAR_TRACK)
	start, length := bar_thumb(b)
	color := C_BAR_THUMB
	if mouse.drag_bar == kind {
		color = C_BAR_DRAG
	} else if mouse.on_bar == kind {
		color = C_BAR_HOVER
	}
	if b.vertical {
		push_rect(r, t[0] + inset, t[1] + start, t[2] - 2 * inset, length, color)
	} else {
		push_rect(r, t[0] + start, t[1] + inset, length, t[3] - 2 * inset, color)
	}
}

build_code_bars :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	inset := max(2, bar_size(&r.gc) / 5)
	if l.hbar[2] > 0 {
		// Hide the part of the next line that shows under the bar, line number too.
		push_rect(r, l.code_x, l.hbar[1], l.gutter_w - l.code_x, l.text_h - l.hbar[1], C_BG)
	}
	push_bar(r, code_vbar(app, l), .Code_V, inset)
	push_bar(r, code_hbar(app, l), .Code_H, inset)
	if l.vbar[2] > 0 && l.hbar[2] > 0 {
		push_rect(r, l.vbar[0], l.hbar[1], l.vbar[2], l.hbar[3], C_BAR_TRACK)
	}
}

build_tree_bar :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	if l.tbar[2] == 0 {
		return
	}
	push_thin_bar(r, tree_vbar(app, l), .Tree_V, false)
}

// The Git sidebar's bar, as the tree's; under the pointer its track shows too.
build_pane_bar :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	b := pane_vbar(app, l)
	if b.track[2] == 0 {
		return
	}
	push_thin_bar(r, b, .Pane_V, true)
}

// No track: a thin thumb at the right of the track that widens under the pointer
// (`track`: then the track shows too).
@(private = "file")
push_thin_bar :: proc(r: ^Renderer, b: Bar, kind: Bar_Kind, track: bool) {
	start, length := bar_thumb(b)
	t := b.track
	active := mouse.drag_bar == kind || mouse.on_bar == kind
	if active && track {
		push_rect(r, t[0], t[1], t[2], t[3], C_BAR_TRACK)
	}
	w := t[2] if active else t[2] / 2
	color := C_BAR_DRAG if mouse.drag_bar == kind else (C_BAR_HOVER if active else C_BAR_THUMB)
	push_rect(r, t[0] + t[2] - w, t[1] + start, w, length, color)
}
