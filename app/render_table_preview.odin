package main

import nav "../navcore"

// Where the table preview's panel is (Space t: navcore/table_preview.odin) and the
// table it shows, laid out in the code's width (temp memory). It sits at the bottom of
// the code when the cursor is in the top half, else at the top, so the cursor's line
// stays in view. Keeps the cursor's row of the table in the panel (app.table.scroll).
Table_Panel :: struct {
	t:      nav.Md_Table,
	ok:     bool, // laid out: false when too narrow
	y:      int, // the panel's top (its title row)
	rows:   int, // the panel's rows, the title row included
	crow:   int, // the table row the cursor shows on
}

table_panel :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (p: Table_Panel, shown: bool) {
	if !nav.table_preview_on(app) {
		return
	}
	d := app.doc
	v := app.view
	p.t, p.ok = nav.table_preview_layout(app, max(app.cols, 1), context.temp_allocator)
	rows := app.rows
	n := len(p.t.rows) + 1 if p.ok else 1
	p.rows = min(n, max(rows / 2, 4), rows)
	cur_row := nav.shown_distance(app, v.top, nav.line_of(d, v.cursor))
	top := rows - p.rows if cur_row < rows / 2 else 0
	p.y = l.text_y + top * gc.line_h
	if p.ok {
		body := p.rows - 1
		s := &app.table.scroll
		p.crow = nav.md_table_row_of(&p.t, v.cursor)
		if p.crow < s^ {
			s^ = p.crow
		} else if p.crow >= s^ + body {
			s^ = p.crow - body + 1
		}
		s^ = clamp(s^, 0, max(len(p.t.rows) - body, 0))
	}
	return p, true
}

// The panel, drawn over the code: its first row says what the link under the cursor
// opens, or the keys.
build_table_preview :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	p, shown := table_panel(app, &r.gc, l)
	if !shown {
		return
	}
	lh := r.gc.line_h
	v := app.view
	width := max(app.cols, 1)
	x0, x1 := l.code_x, l.code_r
	push_rect(r, x0, p.y, x1 - x0, p.rows * lh, C_PANEL)
	edge := max(1, lh / 16)
	if p.y > l.text_y {
		push_rect(r, x0, p.y, x1 - x0, edge, C_BORDER)
	} else {
		push_rect(r, x0, p.y + p.rows * lh - edge, x1 - x0, edge, C_BORDER)
	}
	if !p.ok {
		push_clipped(r, "table preview: too narrow for this table's columns  ·  Space t or Esc hides it", l.gutter_w, p.y, C_DIM, width)
		return
	}
	t := &p.t
	on_link := nav.md_table_link_at(t, v.cursor) >= 0
	push_clipped(r, nav.table_preview_title(app, t), l.gutter_w, p.y, C_ACCENT if on_link else C_DIM, width)
	sel_lo, sel_hi, has_sel := nav.visual_range(app)
	m := Md_Marks {
		cursor  = v.cursor,
		matches = nav.search_hits_in(app, t.lines[0][0], t.lines[len(t.lines) - 1][1]),
	}
	if has_sel {
		m.sel = {sel_lo, sel_hi}
	}
	th := Md_Theme{C_FG, KIND_COLOR[.Heading], C_DIM}
	for i in 0 ..< p.rows - 1 {
		k := app.table.scroll + i
		if k >= len(t.rows) {
			break
		}
		y := p.y + (i + 1) * lh
		if k == p.crow {
			push_rect(r, x0, y, x1 - x0, lh, C_CURLINE)
		}
		draw_md_table_row(r, t, k, l.gutter_w, y, th, m)
	}
}

// A click in the panel: on a character, the cursor goes to the byte it shows (Enter then
// opens a link there); elsewhere in the panel nothing. False when the click is not in it.
table_panel_click :: proc(st: ^State, x, y: int) -> bool {
	app := &st.app
	gc := &st.r.gc
	l := st.layout
	p, shown := table_panel(app, gc, l)
	if !shown || x < l.code_x || x >= l.code_r || y < p.y || y >= p.y + p.rows * gc.line_h {
		return false
	}
	row := (y - p.y) / gc.line_h - 1
	if !p.ok || row < 0 || x < l.gutter_w {
		return true
	}
	if pos := nav.md_table_hit(&p.t, app.table.scroll + row, (x - l.gutter_w) / gc.cell_w); pos >= 0 {
		nav.visual_cancel(app)
		app.view.cursor = pos
		app.view.want_col = nav.visual_col(app.doc, pos)
		st.dirty = true
	}
	return true
}
