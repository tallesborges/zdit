package main

import "core:fmt"
import "core:math"
import "core:unicode/utf8"

import nav "../navcore"

// File picker (Ctrl-P / Space f): one row per file, the file name first in full contrast,
// then its folder muted ("main.odin  app/"), as in Zed. The page icon of the tree, in
// the color of the file's language, leads the row. Matching and ranking use the whole
// path (fuzzy.odin); letters that matched are marked in the name and the folder alike.
// When a row is too narrow, the folder keeps its first part and its last folders around
// "…" ("zdx/…/model-dispatch/"), so files with the same name stay apart; a name that
// does not fit alone is shortened in the middle.

// A byte range of the path to draw, with "…" in front of it when `dots` is set.
Picker_Seg :: struct {
	lo, hi: int,
	dots:   bool,
}

// What a row shows: up to two parts of the name and two of the folder. Widths are in
// the units of the Row_Measure the row was laid out with.
Picker_Row :: struct {
	name:       [2]Picker_Seg,
	name_n:     int,
	dir:        [2]Picker_Seg,
	dir_n:      int,
	name_cells: int,
	dir_cells:  int,
}

PICKER_ICON_CELLS :: 2 // the icon and the space after it
PICKER_GAP_CELLS :: 1 // between the name and the folder
PICKER_MIN_DIR_CELLS :: 4 // a folder in less room is left out

// How picker_row measures text: in cells (code points) when gc is nil, else in device
// pixels of UI text (ui_text.odin). Gaps and minimums are cells of code text either way.
Row_Measure :: struct {
	gc: ^Glyph_Cache,
}

@(private = "file")
m_width :: proc(m: Row_Measure, s: string) -> int {
	return utf8.rune_count(s) if m.gc == nil else ui_width(m.gc, s)
}

@(private = "file")
m_unit :: proc(m: Row_Measure) -> int {
	return 1 if m.gc == nil else m.gc.cell_w
}

// Byte offset after the longest start of `s` at most `w` wide.
@(private = "file")
cut_head :: proc(m: Row_Measure, s: string, w: int) -> int {
	pen := 0.0
	for ch, b in s {
		pen += 1 if m.gc == nil else ui_adv(m.gc, ch)
		if pen > f64(w) + 1e-6 {
			return b
		}
	}
	return len(s)
}

// Byte offset where the longest end of `s` at most `w` wide starts.
@(private = "file")
cut_tail :: proc(m: Row_Measure, s: string, w: int) -> int {
	if m.gc == nil {
		return cut_head(m, s, max(utf8.rune_count(s) - w, 0))
	}
	total := 0.0
	for ch in s {
		total += ui_adv(m.gc, ch)
	}
	pre := 0.0
	for ch, b in s {
		if total - pre <= f64(w) + 1e-6 {
			return b
		}
		pre += ui_adv(m.gc, ch)
	}
	return len(s)
}

// The start of the end of folder path `dir` (it ends with '/') at most `w` wide, moved
// forward to a '/' when one follows, so no folder is shown cut: "…/b/c/", not
// "…ld_b/c/". A last folder that does not fit whole is cut.
@(private = "file")
dir_tail :: proc(m: Row_Measure, dir: string, w: int) -> int {
	t := cut_tail(m, dir, w)
	for i in t ..< len(dir) - 1 {
		if dir[i] == '/' {
			return i
		}
	}
	return t
}

// Lays out `path` in `max_w` (after the icon): cells, or pixels with m.gc set.
picker_row :: proc(path: string, max_w: int, m := Row_Measure{}) -> (row: Picker_Row) {
	unit := m_unit(m)
	dots := m_width(m, "…")
	base := nav.basename_offset(path)
	name := path[base:]
	dir := path[:base] // with its trailing '/'; "" at the top level
	nc := m_width(m, name)
	if nc > max_w {
		// The name alone: shortened in the middle, so its extension stays.
		if max_w < 3 * unit {
			cut := cut_head(m, name, max(max_w, 0))
			row.name[0] = {base, base + cut, false}
			row.name_n = 1
			row.name_cells = m_width(m, name[:cut])
			return
		}
		tail := (max_w - dots) / 2
		head := max_w - dots - tail
		h := cut_head(m, name, head)
		t := cut_tail(m, name, tail)
		row.name[0] = {base, base + h, false}
		row.name[1] = {base + t, len(path), true}
		row.name_n = 2
		row.name_cells = m_width(m, name[:h]) + dots + m_width(m, name[t:])
		return
	}
	row.name[0] = {base, len(path), false}
	row.name_n = 1
	row.name_cells = nc
	room := max_w - nc - PICKER_GAP_CELLS * unit
	dc := m_width(m, dir)
	switch {
	case dc == 0 || room < PICKER_MIN_DIR_CELLS * unit:
	case dc <= room:
		row.dir[0] = {0, base, false}
		row.dir_n = 1
		row.dir_cells = dc
	case:
		// The first folder, "…", then as much of the end as fits.
		first := 0
		for i in 0 ..< len(dir) {
			if dir[i] == '/' {
				first = i + 1
				break
			}
		}
		fc := m_width(m, dir[:first])
		if fc + dots + 3 * unit <= room && first < base {
			row.dir[0] = {0, first, false}
			row.dir[1] = {max(dir_tail(m, dir, room - fc - dots), first), base, true}
			row.dir_n = 2
			row.dir_cells = fc + dots + m_width(m, dir[row.dir[1].lo:])
		} else {
			row.dir[0] = {dir_tail(m, dir, room - dots), base, true}
			row.dir_n = 1
			row.dir_cells = dots + m_width(m, dir[row.dir[0].lo:])
		}
	}
	return
}

C_PICK_DIR :: SYM_MUTED

build_picker :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	cw := gc.cell_w
	p := &app.picker
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + cw
	max_cells := (pw - 2 * cw) / cw

	n := push_str(r, "> ", x, py, C_ACCENT)
	n += push_str(r, string(p.query[:]), x + n * cw, py, C_FG)
	push_rect(r, x + n * cw, py, cw, gc.line_h, C_CURSOR)

	info: string
	switch {
	case app.snap == nil && app.files_done:
		info = app.files.error
	case app.snap == nil:
		info = "listing…"
	case !app.files_done:
		info = fmt.tprintf("%d/%d+", len(p.matches), len(app.snap.paths))
	case:
		info = fmt.tprintf("%d/%d", len(p.matches), len(app.snap.paths))
	}
	push_ui_str(r, info, px + pw - cw - ui_width(gc, info), py, C_DIM)
	push_rect(r, px, py + gc.line_h, pw, max(1, cw / 8), C_BORDER)
	if app.snap == nil {
		return
	}
	query := string(p.query[:])
	positions: [256]int
	use_pos := len(query) > 0 && len(query) <= len(positions)
	g := tree_geom(gc)
	end := min(p.scroll + app.picker_rows, len(p.matches))
	for i in p.scroll ..< end {
		ry := py + (i - p.scroll + 1) * gc.line_h + gc.line_h / 8
		selected := i == p.sel
		if selected {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		path := app.snap.paths[p.matches[i].index]
		npos := 0
		if use_pos {
			if _, ok := nav.fuzzy_score(path, query, positions[:len(query)]); ok {
				npos = len(query)
			}
		}
		node := nav.Tree_Node{name = path[nav.basename_offset(path):]}
		push_tree_icon(r, &node, false, x, ry + (gc.line_h - g.icon_h) / 2, g.icon_w, g.icon_h)
		// On the grid the row is laid out in cells, as before; with the UI font, in pixels.
		row := picker_row(path, max_cells - PICKER_ICON_CELLS) if gc.ui_font == nil else picker_row(path, pw - (2 + PICKER_ICON_CELLS) * cw, {gc})
		muted := on_select(C_PICK_DIR) if selected else C_PICK_DIR
		cx := x + PICKER_ICON_CELLS * cw
		cx = push_segs(r, path, row.name[:row.name_n], positions[:npos], cx, ry, C_FG, muted, true)
		if row.dir_n > 0 {
			push_segs(r, path, row.dir[:row.dir_n], positions[:npos], cx + PICKER_GAP_CELLS * cw, ry, muted, muted, false)
		}
	}
}

// Draws the parts of `path` as UI text from x on; matched letters (byte offsets in
// `positions`, ascending) are in the accent color, and in the name also on the match
// background. Returns the x after the last letter.
@(private = "file")
push_segs :: proc(r: ^Renderer, path: string, segs: []Picker_Seg, positions: []int, x, y: int, color, dots: Color, mark_bg: bool) -> int {
	gc := &r.gc
	pen := f64(x)
	k := 0
	for seg in segs {
		if seg.dots {
			push_ui_rune(r, '…', pen, y, dots)
			pen += ui_adv(gc, '…')
		}
		for b := seg.lo; b < seg.hi; {
			ch, w := utf8.decode_rune(path[b:seg.hi])
			adv := ui_adv(gc, ch)
			for k < len(positions) && positions[k] < b {
				k += 1
			}
			c := color
			if k < len(positions) && positions[k] == b {
				if mark_bg {
					inset := max(1, gc.line_h / 10)
					x0, x1 := int(math.round(pen)), int(math.round(pen + adv))
					push_rect(r, x0, y + inset, x1 - x0, gc.line_h - 2 * inset, C_MATCH)
				}
				c = C_ACCENT
			}
			if ch != ' ' {
				push_ui_rune(r, ch if ch != utf8.RUNE_ERROR else '?', pen, y, c)
			}
			pen += adv
			b += max(w, 1)
		}
	}
	return int(math.round(pen))
}
