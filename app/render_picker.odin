package main

import "core:fmt"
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

// What a row shows: up to two parts of the name and two of the folder.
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

// Byte offset after the first `cells` code points of `s`.
@(private = "file")
cut_head :: proc(s: string, cells: int) -> int {
	n := 0
	for _, b in s {
		if n == cells {
			return b
		}
		n += 1
	}
	return len(s)
}

// Byte offset where the last `cells` code points of `s` start.
@(private = "file")
cut_tail :: proc(s: string, cells: int) -> int {
	return cut_head(s, max(utf8.rune_count(s) - cells, 0))
}

// The start of the last `cells` code points of folder path `dir` (it ends with '/'),
// moved forward to a '/' when one follows, so no folder is shown cut: "…/b/c/", not
// "…ld_b/c/". A last folder that does not fit whole is cut.
@(private = "file")
dir_tail :: proc(dir: string, cells: int) -> int {
	t := cut_tail(dir, cells)
	for i in t ..< len(dir) - 1 {
		if dir[i] == '/' {
			return i
		}
	}
	return t
}

// Lays out `path` in `max_cells` cells (after the icon).
picker_row :: proc(path: string, max_cells: int) -> (row: Picker_Row) {
	base := nav.basename_offset(path)
	name := path[base:]
	dir := path[:base] // with its trailing '/'; "" at the top level
	nc := utf8.rune_count(name)
	if nc > max_cells {
		// The name alone: shortened in the middle, so its extension stays.
		if max_cells < 3 {
			row.name[0] = {base, base + cut_head(name, max(max_cells, 0)), false}
			row.name_n = 1
			row.name_cells = max(max_cells, 0)
			return
		}
		tail := (max_cells - 1) / 2
		head := max_cells - 1 - tail
		row.name[0] = {base, base + cut_head(name, head), false}
		row.name[1] = {base + cut_tail(name, tail), len(path), true}
		row.name_n = 2
		row.name_cells = max_cells
		return
	}
	row.name[0] = {base, len(path), false}
	row.name_n = 1
	row.name_cells = nc
	room := max_cells - nc - PICKER_GAP_CELLS
	dc := utf8.rune_count(dir)
	switch {
	case dc == 0 || room < PICKER_MIN_DIR_CELLS:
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
		fc := utf8.rune_count(dir[:first])
		if fc + 1 + 3 <= room && first < base {
			row.dir[0] = {0, first, false}
			row.dir[1] = {max(dir_tail(dir, room - fc - 1), first), base, true}
			row.dir_n = 2
			row.dir_cells = fc + 1 + utf8.rune_count(dir[row.dir[1].lo:])
		} else {
			row.dir[0] = {dir_tail(dir, room - 1), base, true}
			row.dir_n = 1
			row.dir_cells = 1 + utf8.rune_count(dir[row.dir[0].lo:])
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
	push_str(r, info, px + pw - (utf8.rune_count(info) + 1) * cw, py, C_DIM)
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
		row := picker_row(path, max_cells - PICKER_ICON_CELLS)
		muted := on_select(C_PICK_DIR) if selected else C_PICK_DIR
		cx := x + PICKER_ICON_CELLS * cw
		cx = push_segs(r, path, row.name[:row.name_n], positions[:npos], cx, ry, C_FG, muted, true)
		if row.dir_n > 0 {
			push_segs(r, path, row.dir[:row.dir_n], positions[:npos], cx + PICKER_GAP_CELLS * cw, ry, muted, muted, false)
		}
	}
}

// Draws the parts of `path` from x on; matched letters (byte offsets in `positions`,
// ascending) are in the accent color, and in the name also on the match background.
// Returns the x after the last cell.
@(private = "file")
push_segs :: proc(r: ^Renderer, path: string, segs: []Picker_Seg, positions: []int, x, y: int, color, dots: Color, mark_bg: bool) -> int {
	gc := &r.gc
	cx := x
	k := 0
	for seg in segs {
		if seg.dots {
			push_rune(r, '…', cx, y, dots)
			cx += gc.cell_w
		}
		for b := seg.lo; b < seg.hi; {
			ch, w := utf8.decode_rune(path[b:seg.hi])
			for k < len(positions) && positions[k] < b {
				k += 1
			}
			c := color
			if k < len(positions) && positions[k] == b {
				if mark_bg {
					inset := max(1, gc.line_h / 10)
					push_rect(r, cx, y + inset, gc.cell_w, gc.line_h - 2 * inset, C_MATCH)
				}
				c = C_ACCENT
			}
			if ch != ' ' {
				push_rune(r, ch if ch != utf8.RUNE_ERROR else '?', cx, y, c)
			}
			cx += gc.cell_w
			b += max(w, 1)
		}
	}
	return cx
}
