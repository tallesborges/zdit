package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

import nav "../navcore"

// The which-key hint and the Cmd-/ list (navcore/keymap.odin, navcore/keys.odin). Keys
// are drawn in the accent color, as typed: "g d", "Ctrl-O", "Cmd-Shift-R"; what they do
// in the text color; group headings (Move, Search, ...) in C_GROUP.

C_GROUP :: Color{97, 175, 239, 255}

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

// How the hint's lines are laid out: the cells, and per column where it starts and how
// many cells its keys and texts get (each column as wide as its own lines, so they are
// read whole).
Sheet_Plan :: struct {
	cells:   [dynamic]Sheet_Cell,
	cols:    int,
	per_col: int,
	col_x:   []int,
	key_w:   []int,
	does_w:  []int,
	width:   int, // cells of all columns
	hidden:  int, // lines that did not fit: the note says where they are
}

// Widest keys a column gets; longer ones end with "…" (the hint's texts are short
// already: navcore.overview_does). The Branches tab's "o, l, Enter, Right, w" fits.
SHEET_KEY_MAX :: 21
// Cells between columns.
SHEET_GAP :: 4

// Chooses the hint's layout for a box `inner` cells wide and `max_rows` rows high, from
// one to twelve columns, each as wide as its own keys and texts: the plan that shows
// every line in the fewest rows; when none does, the one that shows the most (in group
// order, the last row kept for the note). A window narrower than one column cuts the
// texts to fit.
sheet_plan :: proc(items: []nav.Key_Overview_Item, sizes: []int, groups: []nav.Key_Group, inner, max_rows: int) -> (best: Sheet_Plan) {
	rows := max(max_rows, 2)
	lines := len(items) + len(groups)
	cells := make([dynamic]Sheet_Cell, context.temp_allocator)
	best.hidden = max(int)
	best.per_col = max(int)
	for cols in 1 ..= 12 {
		per_col := -1
		for pc := max((lines + cols - 1) / cols, 2); pc <= rows; pc += 1 {
			if sheet_place(sizes, groups, cols, pc, &cells) {
				per_col = pc
				break
			}
		}
		hidden := 0
		if per_col < 0 {
			per_col = rows
			sheet_place(sizes, groups, cols, rows, &cells)
			for len(cells) > 0 {
				last := cells[len(cells) - 1]
				if !(last.col == cols - 1 && last.row == rows - 1) && !last.heading {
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
		used := 0
		for c in cells {
			used = max(used, c.col + 1)
		}
		key_w := make([]int, max(used, 1), context.temp_allocator)
		does_w := make([]int, max(used, 1), context.temp_allocator)
		for c in cells {
			if c.heading {
				does_w[c.col] = max(does_w[c.col], utf8.rune_count(nav.KEY_GROUP_NAMES[c.group]) + (8 if c.cont else 0) - key_w[c.col] - 2)
				continue
			}
			it := items[c.item]
			key_w[c.col] = max(key_w[c.col], min(utf8.rune_count(it.keys), SHEET_KEY_MAX))
			does_w[c.col] = max(does_w[c.col], utf8.rune_count(it.does))
		}
		width := 0
		for k in 0 ..< len(key_w) {
			width += key_w[k] + 2 + max(does_w[k], 0) + (SHEET_GAP if k > 0 else 0)
		}
		if width > inner {
			if cols > 1 {
				continue
			}
			does_w[0] = max(inner - key_w[0] - 2, 8) // a narrow window: texts end with "…"
			width = inner
		}
		// Fewest hidden, then the lowest box, then the fewest columns.
		if hidden > best.hidden || (hidden == best.hidden && per_col >= best.per_col) {
			continue
		}
		best.hidden, best.per_col, best.cols, best.width = hidden, per_col, max(used, 1), width
		best.cells = make([dynamic]Sheet_Cell, len(cells), context.temp_allocator)
		copy(best.cells[:], cells[:])
		best.key_w, best.does_w = key_w, does_w
		best.col_x = make([]int, len(key_w), context.temp_allocator)
		at := 0
		for k in 0 ..< len(key_w) {
			best.col_x[k] = at
			at += key_w[k] + 2 + max(does_w[k], 0) + SHEET_GAP
		}
	}
	return
}

// The hint after a pause on g, z, d, [, ], or Space: a box over the bottom of the
// window, its lines in columns under their group headings, each key with what it does
// in short (navcore.key_overview: after Space, the view's own keys, one line per thing
// they do). Every line is read whole; when the window cannot hold them all, the note
// on the last row says how many more and where, and Space ? (or Cmd-/) lists every key.
build_key_hint :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	if !nav.key_hint_visible(app) {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	p := nav.key_pending(app)
	items := make([dynamic]nav.Key_Overview_Item, context.temp_allocator)
	nav.key_overview(app, &items)
	sizes := make([dynamic]int, context.temp_allocator)
	groups := make([dynamic]nav.Key_Group, context.temp_allocator)
	for it in items {
		if len(groups) == 0 || groups[len(groups) - 1] != it.group {
			append(&groups, it.group)
			append(&sizes, 0)
		}
		sizes[len(sizes) - 1] += 1
	}
	ctx := nav.key_context(app)
	title: string
	if p == .Space {
		title = fmt.tprintf("Space: keys of the %s", nav.KEY_CONTEXT_NAMES[ctx])
	} else {
		title = fmt.tprintf("%s: keys that follow", nav.KEY_PREFIX_NAMES[p])
	}
	help := "Esc closes · Space ? all keys, with search" if p == .Space else "Esc closes · Cmd-/ all keys"
	max_w := l.w - 2 * cw
	max_inner := max_w / cw - 2
	max_rows := max(l.text_h / lh - 3, 2)
	plan := sheet_plan(items[:], sizes[:], groups[:], max_inner, max_rows)
	inner := clamp(max(plan.width, utf8.rune_count(title) + 2 + utf8.rune_count(help)), 1, max_inner)
	box_w := (inner + 2) * cw
	box_x := (l.w - box_w) / 2
	box_h := (plan.per_col + 1) * lh + lh / 2 // the title row, the lines, a margin
	box_y := max(l.text_h - box_h - lh / 2, 0)
	push_rect(r, box_x - 2, box_y - 2, box_w + 4, box_h + 4, C_BORDER)
	push_rect(r, box_x, box_y, box_w, box_h, C_PANEL)

	x := box_x + cw
	n := push_str(r, title, x, box_y, C_FG)
	if hn := utf8.rune_count(help); n + 2 + hn <= inner {
		push_str(r, help, box_x + box_w - (hn + 1) * cw, box_y, SYM_MUTED)
	}
	push_rect(r, box_x, box_y + lh, box_w, max(1, cw / 8), C_BORDER)

	for c in plan.cells {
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
	if plan.hidden > 0 {
		// Where the lines that do not fit are: their groups.
		names := make([dynamic]string, context.temp_allocator)
		for it in items[len(items) - plan.hidden:] {
			name := nav.KEY_GROUP_NAMES[it.group]
			if len(names) == 0 || names[len(names) - 1] != name {
				append(&names, name)
			}
		}
		note := fmt.tprintf("… %d more, Space ?: %s", plan.hidden, strings.join(names[:], ", ", context.temp_allocator))
		last := plan.cols - 1
		push_clipped(r, note, x + plan.col_x[last] * cw, box_y + plan.per_col * lh + lh / 8, SYM_MUTED, max(inner - plan.col_x[last], 8))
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
	push_caret(r, x + n * cw, py, cw, lh)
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
