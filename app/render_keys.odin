package main

import "base:runtime"
import "core:fmt"
import "core:unicode/utf8"

import nav "../navcore"

// The which-key hint and the Cmd-/ list (navcore/keymap.odin, navcore/keys.odin). Keys
// are drawn in the accent color, as typed: "g d", "Ctrl-O", "Cmd-Shift-R"; what they do
// in the text color.

// Cells kept for what a key does in the hint; longer text ends with "…".
@(private = "file")
HINT_DOES_CELLS :: 34

// The hint after a pause on g, z, [, ], or Space: a box over the bottom of the window,
// its keys in columns. After Space it lists every key of the view (Space e is shown as
// "Space e", g d as "g d"); after another prefix only the keys that follow it. The box
// grows up to the height of the code and adds columns, shortening what the keys do, to
// show every key; only a window too small for that ends with "… N more: Cmd-/".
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
	Item :: struct {
		keys, does: string,
	}
	items := make([dynamic]Item, 0, len(rows), context.temp_allocator)
	key_w := 1
	for i in rows {
		b := &nav.BINDINGS[i]
		k := nav.binding_keys(b) if p == .Space else nav.binding_after(b, p)
		append(&items, Item{k, b.does})
		key_w = max(key_w, utf8.rune_count(k))
	}
	key_w = min(key_w, 22)
	does_w := 1
	for it in items {
		does_w = max(does_w, utf8.rune_count(it.does))
	}
	does_w = min(does_w, HINT_DOES_CELLS)
	col_cells := key_w + 2 + does_w + 3

	box_x := cw
	box_w := l.w - 2 * cw
	inner := box_w / cw - 2
	n_items := max(len(items), 1)
	max_rows := max(l.text_h / lh - 3, 1)
	cols := clamp(inner / col_cells, 1, n_items)
	per_col := (n_items + cols - 1) / cols
	shown := len(items)
	if per_col > max_rows {
		// More columns, with shorter text, until every key fits.
		cols = (n_items + max_rows - 1) / max_rows
		col_cells = inner / cols
		does_w = col_cells - key_w - 4
		per_col = (n_items + cols - 1) / cols
		if does_w < 12 {
			// Too small a window: as many as fit, then a note.
			does_w = 12
			col_cells = key_w + 2 + does_w + 2
			cols = max(inner / col_cells, 1)
			per_col = max_rows
			shown = min(len(items), cols * per_col - 1)
		}
	}
	box_h := (per_col + 2) * lh
	box_y := max(l.text_h - box_h - lh / 2, 0)
	push_rect(r, box_x - 2, box_y - 2, box_w + 4, box_h + 4, C_BORDER)
	push_rect(r, box_x, box_y, box_w, box_h, C_PANEL)

	x := box_x + cw
	ctx := nav.key_context(app)
	title: string
	if p == .Space {
		title = fmt.tprintf("Space: every key in the %s", nav.KEY_CONTEXT_NAMES[ctx])
	} else {
		title = fmt.tprintf("%s: keys that follow", nav.KEY_PREFIX_NAMES[p])
	}
	n := push_str(r, fmt.tprintf("%s (%d)", title, len(items)) if p == .Space else title, x, box_y, C_FG)
	help := "Esc cancels · Cmd-/ searches all keys"
	if hn := utf8.rune_count(help); n + 2 + hn <= inner {
		push_str(r, help, box_x + box_w - (hn + 1) * cw, box_y, SYM_MUTED)
	}
	push_rect(r, box_x, box_y + lh, box_w, max(1, cw / 8), C_BORDER)

	for it, i in items[:shown] {
		col, row := i / per_col, i % per_col
		cx := x + col * col_cells * cw
		cy := box_y + (row + 1) * lh + lh / 8
		push_clipped(r, it.keys, cx, cy, C_ACCENT, key_w)
		push_clipped(r, it.does, cx + (key_w + 2) * cw, cy, C_FG, does_w)
	}
	if shown < len(items) {
		i := shown
		col, row := i / per_col, i % per_col
		push_clipped(r, fmt.tprintf("… %d more: Cmd-/", len(items) - shown), x + col * col_cells * cw, box_y + (row + 1) * lh + lh / 8, SYM_MUTED, col_cells)
	}
}

// Cells for the keys column of the Cmd-/ list.
KEYS_KEY_CELLS :: 22

// The Cmd-/ list, in the list panel over the view: the filter line, then a row per key:
// the keys, what they do, and for keys of other views their names on the right. The
// view's own keys come first; a line marks where the other views' keys start.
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

	n := push_str(r, "? ", x, py, C_ACCENT)
	n += push_str(r, string(ks.query[:]), x + n * cw, py, C_FG)
	push_rect(r, x + n * cw, py, cw, lh, C_CURSOR)
	if len(ks.query) == 0 {
		n += 1 + push_str(r, "type to filter: a key, what it does, or a view", x + (n + 1) * cw, py, SYM_MUTED)
	}
	info := fmt.tprintf("%d keys in the %s, %d in other views", ks.here, nav.KEY_CONTEXT_NAMES[ks.ctx], len(ks.rows) - ks.here)
	if in_ := utf8.rune_count(info); in_ < max_cells - n - 2 {
		push_str(r, info, px + pw - (in_ + 1) * cw, py, SYM_MUTED)
	}
	push_rect(r, px, py + lh, pw, max(1, cw / 8), C_BORDER)

	if len(ks.rows) == 0 {
		push_str(r, "no key matches", x, py + lh + lh / 8, SYM_MUTED)
		return
	}
	end := min(ks.scroll + app.picker_rows, len(ks.rows))
	for i in ks.scroll ..< end {
		row := ks.rows[i]
		b := &nav.BINDINGS[row.binding]
		ry := py + (i - ks.scroll + 1) * lh + lh / 8
		selected := i == ks.sel
		if selected {
			push_rect(r, px, ry, pw, lh, C_SELECT)
		}
		if i == ks.here && i > ks.scroll {
			push_rect(r, px + cw, ry, pw - 2 * cw, max(1, cw / 8), C_BORDER)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		where_ := "" if row.here else nav.binding_where(b)
		where_n := min(utf8.rune_count(where_), max_cells / 3)
		if where_n > 0 {
			push_clipped(r, where_, px + pw - (where_n + 1) * cw, ry, muted, where_n)
		}
		push_clipped(r, nav.binding_keys(b), x, ry, on_select(C_ACCENT) if selected else C_ACCENT, KEYS_KEY_CELLS)
		push_clipped(r, b.does, x + (KEYS_KEY_CELLS + 2) * cw, ry, C_FG, max_cells - KEYS_KEY_CELLS - 2 - where_n - 2)
	}
}
