package main

import "core:math"
import "core:unicode/utf8"

// UI text: file names, paths, and labels in the tree, the lists, the Preview bar, and the
// status bar. With a UI font (the default; not with ZDIT_FONTS=system) it is proportional:
// each glyph moves the pen by its own measured advance (no kerning), and each glyph is
// drawn at the pen rounded to a device pixel. Without one, these procs draw code text on the cell
// grid, so callers draw the same pixels as before. Widths are in device pixels.

// The advance of `ch` as UI text.
ui_adv :: proc(gc: ^Glyph_Cache, ch: rune) -> f64 {
	if gc.ui_font == nil {
		return f64(gc.cell_w)
	}
	return f64(ui_glyph(gc, ch).adv)
}

// The width of `s` as UI text, rounded up.
ui_width :: proc(gc: ^Glyph_Cache, s: string) -> int {
	if gc.ui_font == nil {
		return utf8.rune_count(s) * gc.cell_w
	}
	w := 0.0
	for ch in s {
		w += ui_adv(gc, ch)
	}
	return int(math.ceil(w - 1e-6))
}

// Draws `ch` as UI text with the pen at `pen` (device pixels, fractional).
push_ui_rune :: proc(r: ^Renderer, ch: rune, pen: f64, top: int, color: Color) {
	x := int(math.round(pen))
	if r.gc.ui_font == nil {
		push_rune(r, ch, x, top, color)
		return
	}
	push_glyph(r, ui_glyph(&r.gc, ch), x, top, color)
}

// Draws `s` as UI text from x; returns its width.
push_ui_str :: proc(r: ^Renderer, s: string, x, top: int, color: Color) -> int {
	pen := f64(x)
	for ch in s {
		if ch != ' ' {
			push_ui_rune(r, ch, pen, top, color)
		}
		pen += ui_adv(&r.gc, ch)
	}
	return int(math.ceil(pen - 1e-6)) - x
}

// Draws `s` as UI text in at most `max_w` pixels; a longer string is cut at the end with
// an ellipsis. Returns the width drawn. On the cell grid this is push_clipped with
// max_w / cell_w cells.
push_ui_clipped :: proc(r: ^Renderer, s: string, x, top: int, color: Color, max_w: int) -> int {
	gc := &r.gc
	if ui_width(gc, s) <= max_w {
		return push_ui_str(r, s, x, top, color)
	}
	dots := ui_adv(gc, '…')
	if f64(max_w) < dots {
		return 0
	}
	limit := f64(x + max_w) - dots
	pen := f64(x)
	for ch in s {
		a := ui_adv(gc, ch)
		if pen + a > limit + 1e-6 {
			break
		}
		if ch != ' ' {
			push_ui_rune(r, ch, pen, top, color)
		}
		pen += a
	}
	push_ui_rune(r, '…', pen, top, C_DIM)
	return int(math.ceil(pen + dots - 1e-6)) - x
}

// The x offset (device pixels, from the start of `s`) of byte `b` of `s`, as drawn:
// rounded as the pen is.
ui_offset :: proc(gc: ^Glyph_Cache, s: string, b: int) -> int {
	pen := 0.0
	for ch, i in s {
		if i >= b {
			break
		}
		pen += ui_adv(gc, ch)
	}
	return int(math.round(pen))
}

// Where to start `s` so that "…" and the rest fit in `max_w` pixels (the end is kept):
// 0 and false when all of `s` fits. Returns the width of what is shown.
ui_fit_tail :: proc(gc: ^Glyph_Cache, s: string, max_w: int) -> (start: int, dots: bool, w: int) {
	total := ui_width(gc, s)
	if total <= max_w {
		return 0, false, total
	}
	dw := ui_adv(gc, '…')
	sum := 0.0
	for ch in s {
		sum += ui_adv(gc, ch)
	}
	pre := 0.0
	for ch, b in s {
		if rest := sum - pre; dw + rest <= f64(max_w) + 1e-6 {
			return b, true, int(math.ceil(dw + rest - 1e-6))
		}
		pre += ui_adv(gc, ch)
	}
	return len(s), true, int(math.ceil(dw - 1e-6))
}
