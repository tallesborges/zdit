package main

import nav "../navcore"

// Draws Markdown pipe tables laid out by navcore/md_table.odin, for both hosts: the chat
// transcript (render_chat.odin) and Markdown files in the code (build_md_reader_row
// below, from build_document). A host gives the table, a row, where it goes, its colors,
// and what to mark; scrolling, focus, and what keys do stay with the host.

// The colors a host gives a table.
Md_Theme :: struct {
	text:   Color, // body cells
	header: Color, // the header row's text
	rule:   Color, // │, ─, and ┼
}

// What a host marks on a table row: the cursor's byte (-1: none; a byte the table hides
// shows where md_table_cursor puts it), a selection (bytes [lo, hi)), search matches, and
// more link ranges to underline (the chat's file references).
Md_Marks :: struct {
	cursor:  int,
	sel:     [2]int, // empty: none
	matches: [][2]int,
	links:   [][2]int,
	labels:  []nav.Search_Label, // / labels, each at the byte it is drawn on
	clip:    [2]int, // only cells with x in [clip[0], clip[1]) (clip[1] == 0: all)
}

// Draws row `row` of `t` with the table's left edge at x and the row's top at y.
draw_md_table_row :: proc(r: ^Renderer, t: ^nav.Md_Table, row, x, y: int, th: Md_Theme, m: Md_Marks) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	tr := t.rows[row]
	cur := -1
	if m.cursor >= 0 {
		cur = nav.md_table_glyph(t, nav.md_table_cursor(t, m.cursor))
	}
	for g, gi in t.glyphs[tr.lo:tr.hi] {
		gx := x + g.col * cw
		if m.clip[1] > 0 && (gx < m.clip[0] || gx + cw > m.clip[1]) {
			continue
		}
		color := th.text
		switch g.style {
		case .Text:
			color = th.header if tr.kind == .Header else th.text
		case .Code:
			color = KIND_COLOR[.Code]
		case .Strong:
			color = th.header if tr.kind == .Header else KIND_COLOR[.Strong]
		case .Link:
			color = KIND_COLOR[.Link_Text]
		case .Rule, .Border:
			color = th.rule
		}
		underline := g.link >= 0
		if g.pos >= 0 {
			for l in m.links {
				if g.pos >= l[0] && g.pos < l[1] {
					color, underline = KIND_COLOR[.Link], true
				}
			}
		}
		if len(m.matches) > 0 && nav.md_glyph_marked(t, g, m.matches) {
			push_rect(r, gx, y, cw, lh, C_MATCH)
		}
		if g.pos >= 0 && g.pos >= m.sel[0] && g.pos < m.sel[1] {
			push_rect(r, gx, y, cw, lh, C_VISUAL)
		}
		is_cursor := tr.lo + gi == cur
		if is_cursor {
			push_rect(r, gx, y, cw, lh, C_CURSOR)
		}
		if underline {
			push_rect(r, gx, y + lh - max(1, lh / 14) - lh / 10, cw, max(1, lh / 14), color)
		}
		label: rune
		for l in m.labels {
			if g.pos >= 0 && l.pos == g.pos {
				label = l.ch
			}
		}
		if label != 0 {
			push_rect(r, gx, y, cw, lh, C_LABEL)
			push_rune(r, label, gx, y, C_BG)
		} else if g.ch != ' ' {
			push_rune(r, g.ch, gx, y, C_BG if is_cursor else color)
		}
	}
}

// A line of a Markdown file that is a table row drawn as cells (navcore/md_reader.odin),
// at screen row y, with the code's horizontal scroll: the cursor, the selection, the /
// matches (a match in a link's hidden target marks its label) and their labels.
build_md_reader_row :: proc(r: ^Renderer, app: ^nav.App, l: Layout, t: ^nav.Md_Table, row, line, y: int) {
	cw := r.gc.cell_w
	d := app.doc
	v := app.view
	ls, le := nav.line_start(d, line), nav.line_end(d, line)
	m := Md_Marks {
		cursor  = -1,
		matches = nav.search_hits_in(app, ls, le),
		clip    = {l.gutter_w, l.gutter_w + (app.cols + 1) * cw},
	}
	if nav.line_of(d, v.cursor) == line && app.mode == .Normal && !app.chat.keys && app.assist.phase != .Prompt {
		m.cursor = v.cursor
	}
	if lo, hi, ok := nav.visual_range(app); ok {
		m.sel = {lo, hi}
	}
	labels := make([dynamic]nav.Search_Label, context.temp_allocator)
	for lb in nav.search_labels(app) {
		if lb.pos >= ls && lb.pos < le {
			append(&labels, nav.Search_Label{nav.md_table_cursor(t, lb.pos), lb.ch})
		}
	}
	m.labels = labels[:]
	draw_md_table_row(r, t, row, l.gutter_w - v.left * cw, y, Md_Theme{C_FG, KIND_COLOR[.Heading], C_DIM}, m)
}
