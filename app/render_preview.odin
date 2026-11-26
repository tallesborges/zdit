package main

import "core:fmt"
import "core:unicode/utf8"

import nav "../navcore"

// The Preview switch of the result lists (navcore/preview.odin), and where a list goes.
// Every list draws itself in l.panel with the same rows in both places:
// - Preview on: docked under the code, across the code area only (the sidebars stay
//   visible), as tall as its results up to 2/5 of the code (3 to 12 rows). A bar over
//   it says which place is shown and holds the Preview button. The code above keeps at
//   least its other rows, so the previewed line is never under the list.
// - Preview off: the list floats over the code as before, with the button just above
//   its top right corner.
// The button and Cmd-Option-P do the same thing.

PREVIEW_SHORTCUT :: "⌘⌥P"

@(private = "file")
preview_button_label :: proc(on: bool) -> string {
	return "● Preview " + PREVIEW_SHORTCUT if on else "○ Preview " + PREVIEW_SHORTCUT
}

layout_preview :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: ^Layout, code_rows, list_rows: ^int) {
	l.strip, l.pbutton = {}, {}
	if _, ok := nav.preview_list(app.mode); !ok {
		return
	}
	lh := gc.line_h
	bw := (utf8.rune_count(preview_button_label(true)) + 2) * gc.cell_w
	if !nav.preview_docked(app) {
		px, py, pw := l.panel[0], l.panel[1], l.panel[2]
		l.pbutton = {px + pw - bw, py - lh, bw, lh}
		l.strip = l.pbutton
		return
	}
	text_rows := (l.text_h - l.text_y) / lh
	most := clamp(text_rows * 2 / 5, 3, 12)
	n := clamp(nav.panel_count(app), 3, most)
	ph := (n + 1) * lh + lh / 4 // the query line, the rows, a margin
	x, w := l.code_x, l.code_r - l.code_x
	l.panel = {x, l.text_h - ph, w, ph}
	l.strip = {x, l.panel[1] - lh, w, lh}
	l.pbutton = {x + w - bw, l.strip[1], bw, lh}
	code_rows^ = max(1, (l.strip[1] - l.text_y) / lh)
	list_rows^ = n
	l.hbar = {} // under the list
	if l.vbar[2] > 0 {
		l.vbar[3] = l.strip[1] - l.vbar[1]
	}
}

build_preview_strip :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	if l.pbutton[2] == 0 {
		return
	}
	gc := &r.gc
	on := nav.preview_docked(app)
	if on {
		s := l.strip
		push_rect(r, s[0], s[1], s[2], s[3], C_STATUS)
		push_rect(r, s[0], s[1], s[2], max(1, gc.cell_w / 8), C_ACCENT)
		x := s[0] + gc.cell_w
		room := ((l.pbutton[0] - x) / gc.cell_w - 1) * gc.cell_w
		if app.preview.shown && app.doc != nil {
			d := app.doc
			place := fmt.tprintf("%s:%d", d.path, nav.line_of(d, app.view.cursor) + 1)
			w := push_ui_str(r, "Preview  ", x, s[1], SYM_MUTED)
			push_ui_clipped(r, place, x + w, s[1], C_FG, room - w)
		} else {
			push_ui_clipped(r, "Preview: move the selection to show it in the code", x, s[1], SYM_MUTED, room)
		}
	}
	b := l.pbutton
	push_rect(r, b[0], b[1], b[2], b[3], C_SELECT if on else C_PANEL)
	if !on {
		push_rect(r, b[0], b[1], b[2], max(1, gc.cell_w / 8), C_BORDER)
	}
	push_ui_str(r, preview_button_label(on), b[0] + gc.cell_w, b[1], C_FG if on else SYM_MUTED)
}
