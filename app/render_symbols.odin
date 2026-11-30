package main

import "base:runtime"
import "core:fmt"
import "core:unicode/utf8"

import nav "../navcore"
import "../syntax"

// Secondary text in the panel (scope, line numbers, placeholder): the comment gray,
// which reads better on the panel than C_DIM (4.0:1 against 2.5:1).
SYM_MUTED :: Color{127, 132, 142, 255}

// Kind tag colors, from the syntax palette: what the name is colored as in the code.
sym_kind_color :: proc(k: syntax.Symbol_Kind) -> Color {
	switch k {
	case .Function, .Method:
		return KIND_COLOR[.Function]
	case .Struct, .Class, .Enum, .Union, .Interface, .Trait, .Type, .Impl:
		return KIND_COLOR[.Type]
	case .Constant:
		return KIND_COLOR[.Constant]
	case .Variable:
		return KIND_COLOR[.Attribute]
	case .Macro:
		return KIND_COLOR[.Keyword]
	case .Module:
		return KIND_COLOR[.Namespace]
	case .Heading:
		return KIND_COLOR[.Heading]
	}
	return C_FG
}

// The same color halfway to white: readable on the selection (palette colors on C_SELECT
// fall to 2.2-3.5:1; lifted, all are 4.6:1 or more).
on_select :: proc(c: Color) -> Color {
	return {u8((int(c.r) + 255) / 2), u8((int(c.g) + 255) / 2), u8((int(c.b) + 255) / 2), 255}
}

// Cells for the kind tag column ("struct", "method": 6, then two spaces).
@(private = "file")
SYM_TAG_CELLS :: 8

// Symbol list panel (gs): query line, then one row per symbol: the kind tag in its
// syntax color, the scope muted, the name (matched letters marked as in project search),
// the declared signature of a function or method muted, and the line number on the right.
build_symbols :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	s := &app.symbols
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + gc.cell_w
	max_cells := (pw - 2 * gc.cell_w) / gc.cell_w

	n := push_str(r, "@ ", x, py, C_ACCENT)
	n += push_str(r, string(s.query[:]), x + n * gc.cell_w, py, C_FG)
	push_rect(r, x + n * gc.cell_w, py, gc.cell_w, gc.line_h, C_CURSOR)
	end_x := x + n * gc.cell_w // after the query
	if len(s.query) == 0 {
		end_x += gc.cell_w + push_ui_str(r, "go to a symbol in this file: type its name", end_x + gc.cell_w, py, SYM_MUTED)
	}

	info: string
	color := SYM_MUTED
	res := s.result
	ready := nav.symbols_ready(app)
	switch {
	case !ready:
		info = "reading symbols…"
	case !res.ok && !syntax.symbols_supported(res.lang):
		info = nav.SYMBOLS_UNSUPPORTED
	case !res.ok:
		info = "cannot parse this file"
		color = C_ERROR
	case len(res.entries) == 0:
		info = "no symbols in this file"
	case len(s.query) > 0 && len(s.matches) == 0:
		info = "no matching symbol"
	case:
		info = fmt.tprintf("%d/%d symbols", len(s.matches), len(res.entries))
	}
	if info_w := ui_width(gc, info); end_x + 2 * gc.cell_w + info_w < x + max_cells * gc.cell_w {
		push_ui_str(r, info, px + pw - gc.cell_w - info_w, py, color)
	}
	push_rect(r, px, py + gc.line_h, pw, max(1, gc.cell_w / 8), C_BORDER)
	if !ready {
		return
	}

	query := string(s.query[:])
	positions: [256]int
	use_pos := len(query) > 0 && len(query) <= len(positions)
	end := min(s.scroll + app.picker_rows, len(s.matches))
	for i in s.scroll ..< end {
		e := res.entries[s.matches[i].index]
		ry := py + (i - s.scroll + 1) * gc.line_h + gc.line_h / 8
		selected := i == s.sel
		if selected {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		kind := sym_kind_color(e.kind)
		push_str(r, nav.symbol_kind_tag(e), x, ry, on_select(kind) if selected else kind)
		cell := SYM_TAG_CELLS
		// Unfiltered, the list keeps the file's nesting; filtered, it is flat.
		if len(query) == 0 {
			cell += min(e.depth, 8) * 2
		}
		num := fmt.tprintf("%d", e.line + 1)
		sym_row_text(r, e, x + cell * gc.cell_w, ry, max_cells - cell - len(num) - 2, query, positions[:], use_pos, muted)
		push_str(r, num, px + pw - (len(num) + 1) * gc.cell_w, ry, muted)
	}
}

// The label of a symbol row from x on, in at most `avail` cells: the scope muted, the
// name (matched letters marked as in project search), then the declared signature
// muted in the cells the name leaves (cut with "…", or left out when fewer than 4 cells
// are free).
@(private = "file")
sym_row_text :: proc(r: ^Renderer, e: nav.Symbol_Entry, x, ry, avail: int, query: string, positions: []int, use_pos: bool, muted: Color) {
	gc := &r.gc
	npos := 0
	if use_pos {
		if _, ok := nav.fuzzy_match(e.label, e.lower, e.base, query, nav.ascii_lower(query, context.temp_allocator), positions[:len(query)]); ok {
			npos = len(query)
		}
	}
	k := 0
	col := 0
	for ch, b in e.label {
		if col >= avail {
			break
		}
		for k < npos && positions[k] < b {
			k += 1
		}
		cx := x + col * gc.cell_w
		c := muted if b < e.scope else C_FG
		if k < npos && positions[k] == b {
			// Inset, so matches in the same column of adjacent rows stay apart.
			inset := max(1, gc.line_h / 10)
			push_rect(r, cx, ry + inset, gc.cell_w, gc.line_h - 2 * inset, C_MATCH)
			c = C_ACCENT
		}
		if col == avail - 1 && b + utf8.rune_size(ch) < len(e.label) {
			push_rune(r, '…', cx, ry, muted)
			break
		}
		if ch != ' ' {
			push_rune(r, ch, cx, ry, c)
		}
		col += 1
	}
	if sig_cells := avail - col; len(e.sig) > 0 && sig_cells >= 4 && col == utf8.rune_count(e.label) {
		sig_n := utf8.rune_count(e.sig)
		j := 0
		for ch in e.sig {
			cx := x + col * gc.cell_w
			if j == sig_cells - 1 && sig_n > sig_cells {
				push_rune(r, '…', cx, ry, muted)
				break
			}
			if ch != ' ' {
				push_rune(r, ch, cx, ry, muted)
			}
			col += 1
			j += 1
		}
	}
}

// Project symbol panel (Cmd-Shift-R; Cmd-O: types only; gD: one exact name, "="): query
// line with the index state, then one row per
// match: kind tag, label and signature as in the gs list, and "path:line" on the
// right, cut from the left so the file name and line stay.
build_project_symbols :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	ps := &app.psym
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + gc.cell_w
	max_cells := (pw - 2 * gc.cell_w) / gc.cell_w

	n := push_str(r, "= " if ps.exact else "T " if ps.types else "# ", x, py, C_ACCENT)
	n += push_str(r, string(ps.query[:]), x + n * gc.cell_w, py, C_FG)
	push_rect(r, x + n * gc.cell_w, py, gc.cell_w, gc.line_h, C_CURSOR)
	end_x := x + n * gc.cell_w // after the query
	if len(ps.query) == 0 {
		hint := "go to a type in any file: type its name (Cmd-Option-O: all symbols)" if ps.types else "go to a symbol in any file: type its name"
		end_x += gc.cell_w + push_ui_str(r, hint, end_x + gc.cell_w, py, SYM_MUTED)
	}
	what, total := "symbols", ps.entries
	if ps.types {
		what, total = "types", ps.type_count
	}

	matches := nav.psym_match_count(app)
	pending := nav.psym_pending(app)
	info: string
	switch {
	case app.snap == nil:
		info = "reading the file list…"
	case ps.exact:
		info = fmt.tprintf("gD: %d declarations named this; type to search by name", matches)
	case pending > 0 && len(ps.query) > 0:
		info = fmt.tprintf("%d found, indexing %d files…", matches, pending)
	case pending > 0:
		info = fmt.tprintf("%d %s, indexing %d files…", total, what, pending)
	case len(ps.query) > 0 && matches == 0:
		info = "no matching type" if ps.types else "no matching symbol"
	case len(ps.query) > 0:
		info = fmt.tprintf("%d/%d %s", matches, total, what)
	case ps.too_large + ps.too_slow > 0:
		info = fmt.tprintf("%d %s in %d files, %d skipped (over 8 MiB or too slow)", total, what, len(ps.files), ps.too_large + ps.too_slow)
	case:
		info = fmt.tprintf("%d %s in %d files", total, what, len(ps.files))
	}
	if info_w := ui_width(gc, info); end_x + 2 * gc.cell_w + info_w < x + max_cells * gc.cell_w {
		push_ui_str(r, info, px + pw - gc.cell_w - info_w, py, SYM_MUTED)
	}
	push_rect(r, px, py + gc.line_h, pw, max(1, gc.cell_w / 8), C_BORDER)

	query := string(ps.query[:])
	positions: [256]int
	use_pos := len(query) > 0 && len(query) <= len(positions)
	// The place column takes at most a third of the row, at least 12 cells.
	loc_max := max(12, max_cells / 3)
	end := min(ps.scroll + app.picker_rows, matches)
	for i in ps.scroll ..< end {
		path, e := nav.psym_row(app, i)
		ry := py + (i - ps.scroll + 1) * gc.line_h + gc.line_h / 8
		selected := i == ps.sel
		if selected {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		kind := sym_kind_color(e.kind)
		push_str(r, nav.symbol_kind_tag(e), x, ry, on_select(kind) if selected else kind)
		// The name keeps up to 20 cells; the place gets what is left, or is left out when
		// fewer than 6 cells remain (a very narrow window).
		// The place is UI text; it keeps its end: "…dir/file.rs:12".
		loc := fmt.tprintf("%s:%d", path, e.line + 1)
		loc_w := 0
		loc_cap := min(loc_max, max_cells - SYM_TAG_CELLS - 2 - min(utf8.rune_count(e.label), 20))
		if loc_cap >= 6 {
			start, dots, w := ui_fit_tail(gc, loc, loc_cap * gc.cell_w)
			if dots {
				loc = fmt.tprintf("…%s", loc[start:])
			}
			loc_w = w
			push_ui_str(r, loc, px + pw - gc.cell_w - loc_w, ry, muted)
		}
		loc_cells := (loc_w + gc.cell_w - 1) / gc.cell_w
		sym_row_text(r, e, x + SYM_TAG_CELLS * gc.cell_w, ry, max_cells - SYM_TAG_CELLS - loc_cells - 2, query, positions[:], use_pos, muted)
	}
}
