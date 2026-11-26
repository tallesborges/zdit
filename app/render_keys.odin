package main

import "base:runtime"
import "core:fmt"
import "core:unicode/utf8"

import nav "../navcore"

// The which-key hint and the Cmd-/ list (navcore/keymap.odin, navcore/keys.odin). Keys
// are drawn in the accent color, as typed: "g d", "Ctrl-O", "Cmd-Shift-R"; what they do
// in the text color; group headings (Move, Search, ...) in C_GROUP.

C_GROUP :: Color{97, 175, 239, 255}

// Cells kept for what a key does in the hint; longer text ends with "…".
@(private = "file")
HINT_DOES_CELLS :: 34

// A cell of the hint's columns: a group heading or a key.
Sheet_Cell :: struct {
	col, row: int,
	heading:  bool,
	cont:     bool, // a heading repeated at the top of a column: the group goes on
	group:    nav.Key_Group,
	item:     int, // keys: index into the items
}

// Places groups of keys (`sizes`: keys per group, in order) in `cols` columns of
// `per_col` rows. Each group starts with its heading; a heading never ends a column (it
// moves to the next one with its first key), and a group that goes on in the next
// column repeats its heading there. Returns false when it needs more columns; `cells`
// then holds what fits.
sheet_place :: proc(sizes: []int, groups: []nav.Key_Group, cols, per_col: int, cells: ^[dynamic]Sheet_Cell) -> bool {
	clear(cells)
	if per_col < 2 {
		return false
	}
	col, row, item := 0, 0, 0
	for n, gi in sizes {
		g := groups[gi]
		if row > 0 && row + 2 > per_col {
			col, row = col + 1, 0
		}
		if col >= cols {
			return false
		}
		append(cells, Sheet_Cell{col = col, row = row, heading = true, group = g})
		row += 1
		for _ in 0 ..< n {
			if row >= per_col {
				col, row = col + 1, 0
				if col >= cols {
					return false
				}
				append(cells, Sheet_Cell{col = col, row = row, heading = true, cont = true, group = g})
				row += 1
			}
			append(cells, Sheet_Cell{col = col, row = row, group = g, item = item})
			row += 1
			item += 1
		}
	}
	return true
}

Sheet_Item :: struct {
	keys, does: string,
}

// How the hint's keys are laid out: the cells, and per column where it starts and how
// many cells its keys and what they do get (in cells of the box's inner width).
Sheet_Plan :: struct {
	cells:   [dynamic]Sheet_Cell,
	cols:    int,
	per_col: int,
	col_x:   []int,
	key_w:   []int,
	does_w:  []int,
	hidden:  int, // keys that did not fit (the last cell then says how many)
	cut:     int, // keys or texts shortened with "…"
	splits:  int, // groups that go on in another column
}

// Least cells for what a key does; below that a column is not worth having.
SHEET_MIN_DOES :: 14

// Chooses the hint's layout for a box `inner` cells wide and `max_rows` rows high:
// every column count, and a limit on how wide the keys may be (22, 16, or 12 cells),
// placed with sheet_place, each column as wide as its own keys need. The plan that
// hides the fewest keys wins, then the one that shortens the fewest (a shortened key
// counts three times), then the one that splits the fewest groups over two columns,
// then the lowest box.
sheet_plan :: proc(items: []Sheet_Item, sizes: []int, groups: []nav.Key_Group, inner, max_rows: int) -> (best: Sheet_Plan) {
	best.hidden = max(int)
	lines := len(items) + len(groups)
	cells := make([dynamic]Sheet_Cell, context.temp_allocator)
	for cols in 1 ..= max(min(lines, 12), 1) {
		for cap in ([]int{22, 16, 12}) {
			per_col := -1
			for pc := max((lines + cols - 1) / cols, 2); pc <= max_rows; pc += 1 {
				if sheet_place(sizes, groups, cols, pc, &cells) {
					per_col = pc
					break
				}
			}
			hidden := 0
			if per_col < 0 {
				// Not all fit: as many as do, the last cell kept for the note.
				per_col = max(max_rows, 2)
				sheet_place(sizes, groups, cols, per_col, &cells)
				for len(cells) > 0 {
					last := cells[len(cells) - 1]
					if !(last.col == cols - 1 && last.row == per_col - 1) && !last.heading {
						break
					}
					pop(&cells)
				}
				shown := 0
				for c in cells {
					if !c.heading {
						shown = c.item + 1
					}
				}
				hidden = len(items) - shown
			}
			// Each column: its widest keys (up to `cap`), its widest text (up to
			// HINT_DOES_CELLS), and headings.
			key_w := make([]int, cols, context.temp_allocator)
			need := make([]int, cols, context.temp_allocator)
			head := make([]int, cols, context.temp_allocator)
			for c in cells {
				if c.heading {
					head[c.col] = max(head[c.col], utf8.rune_count(nav.KEY_GROUP_NAMES[c.group]) + (8 if c.cont else 0))
					continue
				}
				it := items[c.item]
				key_w[c.col] = max(key_w[c.col], min(utf8.rune_count(it.keys), cap))
				need[c.col] = max(need[c.col], min(utf8.rune_count(it.does), HINT_DOES_CELLS))
			}
			// The widest text every column may have: as much as fits.
			width :: proc(key_w, need, head: []int, x: int) -> int {
				total := 3 * (len(key_w) - 1)
				for kw, c in key_w {
					total += max(kw + 2 + min(need[c], x), head[c])
				}
				return total
			}
			x := HINT_DOES_CELLS
			for x > SHEET_MIN_DOES && width(key_w, need, head, x) > inner {
				x -= 1
			}
			if width(key_w, need, head, x) > inner {
				continue
			}
			cut, splits := 0, 0
			for c in cells {
				if c.heading {
					splits += 1 if c.cont else 0
					continue
				}
				it := items[c.item]
				if utf8.rune_count(it.keys) > key_w[c.col] {
					cut += 3
				}
				if utf8.rune_count(it.does) > min(need[c.col], x) {
					cut += 1
				}
			}
			Score :: [4]int // compared in order: lower is better
			now, was := Score{hidden, cut, splits, per_col}, Score{best.hidden, best.cut, best.splits, best.per_col}
			better := false
			for k in 0 ..< len(now) {
				if now[k] != was[k] {
					better = now[k] < was[k]
					break
				}
			}
			if !better {
				continue
			}
			best.hidden, best.cut, best.splits, best.cols, best.per_col = hidden, cut, splits, cols, per_col
			best.cells = make([dynamic]Sheet_Cell, len(cells), context.temp_allocator)
			copy(best.cells[:], cells[:])
			best.col_x = make([]int, cols, context.temp_allocator)
			best.key_w = make([]int, cols, context.temp_allocator)
			best.does_w = make([]int, cols, context.temp_allocator)
			at := 0
			for c in 0 ..< cols {
				best.col_x[c] = at
				best.key_w[c] = key_w[c]
				best.does_w[c] = min(need[c], x)
				at += max(key_w[c] + 2 + best.does_w[c], head[c]) + 3
			}
		}
	}
	if best.cols == 0 {
		// Nothing fits at all (a tiny window): one column, keys only.
		best.cols, best.per_col, best.hidden = 1, max(max_rows, 2), 0
		best.col_x = make([]int, 1, context.temp_allocator)
		best.key_w = make([]int, 1, context.temp_allocator)
		best.does_w = make([]int, 1, context.temp_allocator)
		best.key_w[0] = max(min(22, inner / 2), 4)
		best.does_w[0] = max(inner - best.key_w[0] - 2, 1)
		best.cells = make([dynamic]Sheet_Cell, context.temp_allocator)
		sheet_place(sizes, groups, 1, best.per_col, &best.cells)
		for len(best.cells) > 0 && (best.cells[len(best.cells) - 1].row == best.per_col - 1 || best.cells[len(best.cells) - 1].heading) {
			pop(&best.cells)
		}
		shown := 0
		for c in best.cells {
			if !c.heading {
				shown = c.item + 1
			}
		}
		best.hidden = len(items) - shown
	}
	return
}

// The hint after a pause on g, z, d, [, ], or Space: a box over the bottom of the
// window, its keys in columns under their group headings. After Space it lists every
// key of the view (Space e is shown as "Space e", g d as "g d"); after another prefix
// only the keys that follow it. The box grows up to the height of the code and adds
// columns, shortening what the keys do, to show every key; only a window too small for
// that ends with "… N more: Cmd-/".
build_key_hint :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	if !nav.key_hint_visible(app) {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	p := nav.key_pending(app)
	rows := make([dynamic]int, context.temp_allocator)
	nav.key_hint_rows(app, &rows)
	items := make([dynamic]Sheet_Item, 0, len(rows), context.temp_allocator)
	sizes := make([dynamic]int, context.temp_allocator)
	groups := make([dynamic]nav.Key_Group, context.temp_allocator)
	for i in rows {
		b := &nav.BINDINGS[i]
		k := nav.binding_keys(b) if p == .Space else nav.binding_after(b, p)
		append(&items, Sheet_Item{k, b.does})
		if len(groups) == 0 || groups[len(groups) - 1] != b.group {
			append(&groups, b.group)
			append(&sizes, 0)
		}
		sizes[len(sizes) - 1] += 1
	}
	box_x := cw
	box_w := l.w - 2 * cw
	inner := box_w / cw - 2
	max_rows := max(l.text_h / lh - 3, 2)
	plan := sheet_plan(items[:], sizes[:], groups[:], inner, max_rows)
	cells := plan.cells
	per_col, cols := plan.per_col, plan.cols
	shown := len(items) - plan.hidden
	box_h := (per_col + 2) * lh
	box_y := max(l.text_h - box_h - lh / 2, 0)
	push_rect(r, box_x - 2, box_y - 2, box_w + 4, box_h + 4, C_BORDER)
	push_rect(r, box_x, box_y, box_w, box_h, C_PANEL)

	x := box_x + cw
	ctx := nav.key_context(app)
	title: string
	if p == .Space {
		title = fmt.tprintf("Space: every key in the %s (%d)", nav.KEY_CONTEXT_NAMES[ctx], len(items))
	} else {
		title = fmt.tprintf("%s: keys that follow", nav.KEY_PREFIX_NAMES[p])
	}
	n := push_str(r, title, x, box_y, C_FG)
	help := "Esc cancels · Cmd-/ searches all keys"
	if hn := utf8.rune_count(help); n + 2 + hn <= inner {
		push_str(r, help, box_x + box_w - (hn + 1) * cw, box_y, SYM_MUTED)
	}
	push_rect(r, box_x, box_y + lh, box_w, max(1, cw / 8), C_BORDER)

	for c in cells {
		cx := x + plan.col_x[c.col] * cw
		cy := box_y + (c.row + 1) * lh + lh / 8
		if c.heading {
			name := nav.KEY_GROUP_NAMES[c.group]
			hn := push_str(r, name, cx, cy, SYM_MUTED if c.cont else C_GROUP)
			if c.cont {
				push_str(r, "(cont.)", cx + (hn + 1) * cw, cy, SYM_MUTED)
			}
			continue
		}
		it := items[c.item]
		kw := plan.key_w[c.col]
		push_clipped(r, it.keys, cx, cy, C_ACCENT, kw)
		push_clipped(r, it.does, cx + (kw + 2) * cw, cy, C_FG, plan.does_w[c.col])
	}
	if shown < len(items) {
		last := cols - 1
		push_clipped(r, fmt.tprintf("… %d more: Cmd-/", len(items) - shown), x + plan.col_x[last] * cw, box_y + per_col * lh + lh / 8, SYM_MUTED, plan.key_w[last] + 2 + plan.does_w[last])
	}
}

// Cells for the keys column of the Cmd-/ list.
KEYS_KEY_CELLS :: 22

// The Cmd-/ list, in the list panel over the view: the filter line, then the view's own
// keys under their group headings, then the other views' keys the same way, with the
// views they work in on the right. A line marks where the other views' part starts.
// The Cmd-P palette is drawn the same way with the view's commands only, each with all
// its keys.
build_keys_screen :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	if !app.keys.open {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	ks := &app.keys
	cw, lh := gc.cell_w, gc.line_h
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + cw
	max_cells := (pw - 2 * cw) / cw

	n := push_str(r, "> " if ks.run else "? ", x, py, C_ACCENT)
	n += push_str(r, string(ks.query[:]), x + n * cw, py, C_FG)
	push_rect(r, x + n * cw, py, cw, lh, C_CURSOR)
	if len(ks.query) == 0 {
		hint := "type a command: what it does, its keys, or a group; Enter runs it" if ks.run else "type to filter: a key, what it does, a group, or a view"
		n += 1 + push_str(r, hint, x + (n + 1) * cw, py, SYM_MUTED)
	}
	info := fmt.tprintf("%d keys in the %s, %d in other views", ks.here, nav.KEY_CONTEXT_NAMES[ks.ctx], ks.others)
	if ks.run {
		info = fmt.tprintf("%d commands in the %s", ks.here, nav.KEY_CONTEXT_NAMES[ks.ctx])
	}
	if in_ := utf8.rune_count(info); in_ < max_cells - n - 2 {
		push_str(r, info, px + pw - (in_ + 1) * cw, py, SYM_MUTED)
	}
	push_rect(r, px, py + lh, pw, max(1, cw / 8), C_BORDER)

	if len(ks.rows) == 0 {
		push_str(r, "no command matches" if ks.run else "no key matches", x, py + lh + lh / 8, SYM_MUTED)
		return
	}
	end := min(ks.scroll + app.picker_rows, len(ks.rows))
	for i in ks.scroll ..< end {
		row := ks.rows[i]
		ry := py + (i - ks.scroll + 1) * lh + lh / 8
		if i == ks.split && i > ks.scroll {
			push_rect(r, px + cw, ry, pw - 2 * cw, max(1, cw / 8), C_BORDER)
		}
		if row.binding < 0 {
			hn := push_str(r, nav.KEY_GROUP_NAMES[row.group], x, ry, C_GROUP)
			if !row.here {
				push_str(r, "· other views", x + (hn + 1) * cw, ry, SYM_MUTED)
			}
			continue
		}
		b := &nav.BINDINGS[row.binding]
		selected := i == ks.sel
		if selected {
			push_rect(r, px, ry, pw, lh, C_SELECT)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		where_ := "" if row.here else nav.binding_where(b)
		where_n := min(utf8.rune_count(where_), max_cells / 3)
		if where_n > 0 {
			push_clipped(r, where_, px + pw - (where_n + 1) * cw, ry, muted, where_n)
		}
		kx := x + 2 * cw // keys are indented under their heading
		keys := nav.palette_keys(app, row) if ks.run else nav.binding_keys(b)
		push_clipped(r, keys, kx, ry, on_select(C_ACCENT) if selected else C_ACCENT, KEYS_KEY_CELLS - 2)
		push_clipped(r, b.does, x + (KEYS_KEY_CELLS + 2) * cw, ry, C_FG, max_cells - KEYS_KEY_CELLS - 2 - where_n - 2)
	}
}
