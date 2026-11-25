package main

import "base:runtime"
import "core:fmt"
import "core:unicode/utf8"

import nav "../navcore"

// gd / gr location list: the title, then one row per place: the kind tag (declarations
// in their syntax color, uses muted), the line with the name marked, the line number.
build_locations :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	n := &app.nav
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + gc.cell_w
	max_cells := (pw - 2 * gc.cell_w) / gc.cell_w

	push_clipped(r, n.title, x, py, C_ACCENT, max_cells - 22)
	help := "Enter jumps, Esc closes"
	push_str(r, help, px + pw - (len(help) + 1) * gc.cell_w, py, SYM_MUTED)
	push_rect(r, px, py + gc.line_h, pw, max(1, gc.cell_w / 8), C_BORDER)

	end := min(n.scroll + app.picker_rows, len(n.locs))
	for i in n.scroll ..< end {
		loc := n.locs[i]
		ry := py + (i - n.scroll + 1) * gc.line_h + gc.line_h / 8
		selected := i == n.sel
		if selected {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		tag_color := muted
		switch loc.decl {
		case .None:
		case .Global:
			tag_color = sym_kind_color(loc.sym)
		case .Member:
			tag_color = KIND_COLOR[.Property]
		case .Local, .Definition:
			tag_color = KIND_COLOR[.Attribute]
		}
		if selected && loc.decl != .None {
			tag_color = on_select(tag_color)
		}
		push_str(r, loc.tag, x, ry, tag_color)
		cell := 8
		num := fmt.tprintf("%d", loc.line + 1)
		avail := max_cells - cell - len(num) - 2
		col := 0
		for ch, b in loc.label {
			if col >= avail {
				break
			}
			cx := x + (cell + col) * gc.cell_w
			c := C_FG
			if b >= loc.name_start && b < loc.name_end {
				inset := max(1, gc.line_h / 10)
				push_rect(r, cx, ry + inset, gc.cell_w, gc.line_h - 2 * inset, C_MATCH)
				c = C_ACCENT
			}
			if col == avail - 1 && b + utf8.rune_size(ch) < len(loc.label) {
				push_rune(r, '…', cx, ry, muted)
				break
			}
			if ch != ' ' && ch != '\t' {
				push_rune(r, ch if ch != utf8.RUNE_ERROR else '?', cx, ry, c)
			}
			col += 1
		}
		push_str(r, num, px + pw - (len(num) + 1) * gc.cell_w, ry, muted)
	}
}
