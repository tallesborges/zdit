package main

import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import nav "../navcore"

// The diff view (navcore/diff_view.odin) in the reader. Inline: the usual reader, with
// the old and new line numbers in the gutter, a − or + sign, and a tint per row.
// Split: the code area in two halves, old text left and new text right, each with its
// own line numbers; a row with one side only leaves the other side empty. Rows that are
// not code (the title, its lines, notes, hidden lines, threads) go across both halves
// from the left edge (diff_full_row_x; a click there finds its column the same way).
// The reader's line of a row is drawn on its own side (a removed line: the left) with
// the cursor, the selection, and the search matches; the other side is drawn from its
// text.

C_DIFF_DEL_CUR :: Color{88, 46, 52, 255} // a removed line under the cursor
C_DIFF_EMPTY :: Color{25, 26, 29, 255} // Split: no line on this side
C_DIFF_GAP :: Color{36, 40, 50, 255} // hidden unchanged lines
C_DIFF_COMMENT :: Color{33, 36, 46, 255} // a review thread's line
C_DIFF_COMMENT_CUR :: Color{44, 49, 64, 255}

// Digits of the larger side's last line number.
diff_digits :: proc(v: ^nav.Diff_View) -> int {
	old_n, new_n := nav.diff_view_sizes(v)
	n, digits := max(old_n, new_n), 1
	for n >= 10 {
		n /= 10
		digits += 1
	}
	return max(digits, 3)
}

// Sets the gutter and, in Split, the halves; returns the text cells a line shows.
layout_diff :: proc(gc: ^Glyph_Cache, l: ^Layout, v: ^nav.Diff_View) -> (cols: int) {
	cw := gc.cell_w
	digits := diff_digits(v)
	if v.mode == .Split {
		half := (l.code_r - l.code_x) / 2
		l.split_gutter = (digits + 4) * cw // number, blank, sign, blank
		l.split_x = l.code_x + half
		l.gutter_w = l.code_x + l.split_gutter
		return max((half - l.split_gutter - cw) / cw, 1)
	}
	l.gutter_w = l.code_x + (2 * digits + 5) * cw // old number, new number, blank, sign, blank
	return max((l.code_r - l.gutter_w - cw) / cw, 1)
}

// Split: the x where a row that is not code starts, across both halves; ok is false
// for code rows and in Inline.
diff_full_row_x :: proc(gc: ^Glyph_Cache, l: Layout, app: ^nav.App, line: int) -> (x: int, ok: bool) {
	v := nav.diff_view_shown(app)
	if v == nil || l.split_x == 0 {
		return 0, false
	}
	#partial switch nav.diff_row_at(v, line).kind {
	case .Title, .Header, .Note, .Gap, .Comment:
		return l.code_x + gc.cell_w, true
	}
	return 0, false
}

// The x where the code text starts in the half of the code area at `x`.
code_text_x :: proc(l: ^Layout, x: int) -> int {
	if l.split_x > 0 && x >= l.split_x {
		return l.split_x + l.split_gutter
	}
	return l.gutter_w
}

@(private = "file")
diff_row_bg :: proc(kind: nav.Diff_Row_Kind, old_side, cur: bool) -> (c: Color, ok: bool) {
	switch kind {
	case .Title, .Header:
		return C_STATUS, true
	case .Comment:
		return C_DIFF_COMMENT_CUR if cur else C_DIFF_COMMENT, true
	case .Gap:
		return C_SELECT_DIM if cur else C_DIFF_GAP, true
	case .Note, .Context:
		return C_CURLINE, cur
	case .Removed:
		return C_DIFF_DEL_CUR if cur else C_DIFF_DEL_BG, true
	case .Added:
		return C_DIFF_ADD_CUR if cur else C_DIFF_ADD_BG, true
	case .Changed:
		if old_side {
			return C_DIFF_DEL_CUR if cur else C_DIFF_DEL_BG, true
		}
		return C_DIFF_ADD_CUR if cur else C_DIFF_ADD_BG, true
	}
	return
}

@(private = "file")
push_num :: proc(r: ^Renderer, n, right, y: int, color: Color) {
	buf: [24]u8
	s := strconv.write_int(buf[:], i64(n), 10)
	push_str(r, s, right - len(s) * r.gc.cell_w, y, color)
}

// Inline: the row's tint, line numbers, and sign, before build_document draws its text.
build_diff_inline_gutter :: proc(r: ^Renderer, app: ^nav.App, l: Layout, v: ^nav.Diff_View, line, y: int, cur: bool) {
	gc := &r.gc
	cw := gc.cell_w
	row := nav.diff_row_at(v, line)
	if c, ok := diff_row_bg(row.kind, row.kind == .Removed, cur); ok {
		push_rect(r, l.code_x, y, l.code_r - l.code_x, gc.line_h, c)
	}
	digits := diff_digits(v)
	color := C_FG if cur else C_DIM
	if row.old_line >= 0 && row.kind != .Gap {
		push_num(r, row.old_line + 1, l.code_x + (digits + 1) * cw, y, color)
	}
	if row.new_line >= 0 && row.kind != .Gap {
		push_num(r, row.new_line + 1, l.code_x + (2 * digits + 2) * cw, y, color)
	}
	sx := l.code_x + (2 * digits + 3) * cw
	#partial switch row.kind {
	case .Removed:
		push_rune(r, '−', sx, y, C_ERROR)
	case .Added:
		push_rune(r, '+', sx, y, C_ADD)
	}
}

// Split: both halves of every row on screen.
build_diff_split :: proc(r: ^Renderer, app: ^nav.App, l: Layout, v: ^nav.Diff_View) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	d := app.doc
	view := app.view
	cur := nav.line_of(d, view.cursor)
	n := nav.line_count(d)
	digits := diff_digits(v)
	half := l.split_x - l.code_x
	full_cols := max((l.code_r - l.code_x - 2 * cw) / cw, 1)
	for i := 0; i <= app.rows; i += 1 {
		line := view.top + i
		if line >= n {
			break
		}
		y := l.text_y + i * lh
		row := nav.diff_row_at(v, line)
		is_cur := line == cur
		#partial switch row.kind {
		case .Title, .Header, .Note, .Gap, .Comment:
			// One row across both halves: what the view is, a message, hidden lines, or a
			// review thread's line.
			if c, ok := diff_row_bg(row.kind, false, is_cur); ok {
				push_rect(r, l.code_x, y, l.code_r - l.code_x, lh, c)
			}
			fx, _ := diff_full_row_x(gc, l, app, line)
			diff_draw_line(r, app, d, line, fx, y, full_cols, true, 0)
			continue
		}
		text_old, _, _ := nav.diff_row_text(row)
		for side in 0 ..< 2 {
			old := side == 0
			hx := l.code_x if old else l.split_x
			num := row.old_line if old else row.new_line
			if num < 0 {
				push_rect(r, hx, y, half, lh, C_DIFF_EMPTY)
				continue
			}
			if c, ok := diff_row_bg(row.kind, old, is_cur); ok && (row.kind != .Removed || old) && (row.kind != .Added || !old) {
				push_rect(r, hx, y, half, lh, c)
			}
			push_num(r, num + 1, hx + (digits + 1) * cw, y, C_FG if is_cur else C_DIM)
			if row.kind != .Context {
				push_rune(r, '−' if old else '+', hx + (digits + 2) * cw, y, C_ERROR if old else C_ADD)
			}
			tx := hx + l.split_gutter
			if old == text_old {
				diff_draw_line(r, app, d, line, tx, y, app.cols, true, view.left) // the reader's line
			} else {
				src := v.data.old if old else v.data.new
				diff_draw_line(r, app, src, num, tx, y, app.cols, false, view.left)
			}
		}
		push_rect(r, l.split_x - 1, y, max(1, cw / 8), lh, C_BORDER) // between the halves
	}
}

// Draws line `line` of `d` from column `left`, `cols` cells, at x. `live`: it is the
// reader's line, with the cursor, the selection, and the search matches.
@(private = "file")
diff_draw_line :: proc(r: ^Renderer, app: ^nav.App, d: ^nav.Document, line, x, y, cols: int, live: bool, left: int) {
	gc := &r.gc
	cw := gc.cell_w
	ls, le := nav.line_start(d, line), nav.line_end(d, line)
	text := d.text
	spans := nav.doc_spans(d)
	cursor := app.view.cursor if live && app.mode == .Normal && !app.chat.keys && app.assist.phase != .Prompt else -1
	sel_lo, sel_hi, has_sel := nav.visual_range(app)
	has_sel &&= live
	hits: [MAX_HITS][2]int
	nhits := 0
	if pat, whole := nav.search_highlight(app); live && len(pat) > 0 {
		off := ls
		for nhits < MAX_HITS {
			i := strings.index(string(text[off:le]), pat)
			if i < 0 {
				break
			}
			if whole && !nav.is_word_match(text, off + i, len(pat)) {
				off += i + 1
				continue
			}
			hits[nhits] = {off + i, off + i + len(pat)}
			nhits += 1
			off += i + len(pat)
		}
	}
	col, p, h := 0, ls, 0
	si := first_span_after(spans, ls)
	for p < le {
		ch, rw := utf8.decode_rune(text[p:le])
		w := nav.TAB_WIDTH - col % nav.TAB_WIDTH if ch == '\t' else 1
		if col + w > left {
			if col - left >= cols {
				break
			}
			cx := x + (col - left) * cw
			for h < nhits && hits[h][1] <= p {
				h += 1
			}
			if h < nhits && p >= hits[h][0] {
				push_rect(r, cx, y, w * cw, gc.line_h, C_MATCH)
			}
			if has_sel && p >= sel_lo && p < sel_hi {
				push_rect(r, cx, y, w * cw, gc.line_h, C_VISUAL)
			}
			is_cursor := p == cursor
			if is_cursor {
				push_rect(r, cx, y, cw, gc.line_h, C_CURSOR)
			}
			if ch != ' ' && ch != '\t' {
				color := C_FG
				for si < len(spans) && int(spans[si].end) <= p {
					si += 1
				}
				if si < len(spans) && int(spans[si].start) <= p {
					color = KIND_COLOR[spans[si].kind]
				}
				push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, cx, y, C_BG if is_cursor else color)
			}
		}
		col += w
		p += max(rw, 1)
	}
	if cursor >= le && nav.line_of(d, cursor) == line && col >= left && col - left < cols {
		push_rect(r, x + (col - left) * cw, y, cw, gc.line_h, C_CURSOR)
	}
}
