package main

import "core:fmt"
import "core:unicode/utf8"

import nav "../navcore"

// The inline assistant's box in the code (navcore/assist.odin), under the target's last
// line: the prompt with its caret, the references with what each sends, then a hint or
// the error; while the model works, what runs; with the answer, the removed and added
// lines and the keys that accept or reject it. The @ list (refs.odin) opens under the
// prompt. The box stays in the code area and moves up when the target is low.

ASSIST_DIFF_ROWS :: 12 // removed or added lines shown; more are counted

build_assist :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	ia := &app.assist
	d := app.doc
	if ia.phase == .None || d == nil || d.path != ia.path {
		return
	}
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	x := l.code_x + cw
	w := max(l.code_r - l.code_x - 2 * cw, 20 * cw)
	cols := max((w - 2 * cw) / cw, 10)

	Line :: struct {
		text:  string,
		color: Color,
		bg:    Color,
		caret: int, // the prompt's caret column; -1: none
	}
	lines := make([dynamic]Line, context.temp_allocator)
	add :: proc(lines: ^[dynamic]Line, text: string, color: Color, bg := Color{}, caret := -1) {
		append(lines, Line{text, color, bg, caret})
	}
	prompt := string(ia.prompt[:])
	head := "✦ "
	where_ := "at the cursor" if ia.insert else fmt.tprintf("lines %d-%d", nav.line_of(d, ia.lo) + 1, nav.line_of(d, max(ia.hi - 1, ia.lo)) + 1)
	switch ia.phase {
	case .None:
	case .Prompt:
		add(&lines, fmt.tprintf("%s%s", head, prompt), C_FG, {}, -1 if ia.mpick else utf8.rune_count(prompt[:ia.cur]) + 2)
		for ref in ia.refs {
			add(&lines, fmt.tprintf("  %s", nav.assist_ref_label(ref)), C_ERROR if len(ref.error) > 0 else C_DIM)
		}
		if len(ia.message) > 0 {
			add(&lines, ia.message, C_ACCENT)
		} else {
			add(&lines, fmt.tprintf("%s · Enter sends · Esc closes · @ file or thread · Ctrl-L model: %s", where_, nav.assist_model_label(ia)), C_DIM)
		}
	case .Running:
		add(&lines, fmt.tprintf("%s%s", head, prompt), C_DIM)
		for ref in ia.refs {
			add(&lines, fmt.tprintf("  %s", nav.assist_ref_label(ref)), C_DIM)
		}
		add(&lines, fmt.tprintf("asking zdx (model: %s; no tools, no saved thread) · Esc stops", nav.assist_model_label(ia)), C_ACCENT)
	case .Preview:
		removed, added := nav.assist_preview_lines(app)
		add(&lines, fmt.tprintf("%s%s", head, prompt), C_DIM)
		for ref in ia.refs {
			add(&lines, fmt.tprintf("  %s", nav.assist_ref_label(ref)), C_DIM)
		}
		for s, i in removed {
			if i == ASSIST_DIFF_ROWS {
				add(&lines, fmt.tprintf("  … %d more removed lines", len(removed) - i), C_DIM, C_DIFF_DEL_BG)
				break
			}
			add(&lines, fmt.tprintf("- %s", s), C_FG, C_DIFF_DEL_BG)
		}
		for s, i in added {
			if i == ASSIST_DIFF_ROWS {
				add(&lines, fmt.tprintf("  … %d more added lines", len(added) - i), C_DIM, C_DIFF_ADD_BG)
				break
			}
			add(&lines, fmt.tprintf("+ %s", s), C_FG, C_DIFF_ADD_BG)
		}
		if len(added) == 0 {
			add(&lines, "  (the answer deletes the target)" if len(removed) > 0 else "  (the answer is empty)", C_DIM)
		}
		add(&lines, "Enter/y accept (one undo; Cmd-S saves) · Esc/n reject · Ctrl-Enter edit request", C_ACCENT)
	case .Failed:
		add(&lines, fmt.tprintf("%s%s", head, prompt), C_DIM)
		add(&lines, ia.message, C_ERROR)
		add(&lines, "Enter changes the request · Esc closes", C_DIM)
	}
	if ia.phase == .Prompt && ia.mpick {
		// Ctrl-L: the model list, under the prompt line.
		m := &ia.models
		add(&lines, fmt.tprintf("model: %s▏", string(ia.mquery[:])), C_ACCENT)
		switch {
		case ia.mreading && !m.loaded:
			add(&lines, "  reading the models from the ZDX engine… (Esc goes back to the prompt)", C_DIM)
		case len(m.error) > 0:
			add(&lines, fmt.tprintf("  %s (Default still works)", m.error), C_ERROR)
		}
		for row, i in nav.assist_model_rows(ia) {
			mark := "✓ " if row.current else "  "
			text := fmt.tprintf("%s%s  %s", mark, row.label, row.detail) if len(row.detail) > 0 else fmt.tprintf("%s%s", mark, row.label)
			add(&lines, text, on_select(C_FG) if i == ia.msel else C_FG, C_SELECT if i == ia.msel else {})
		}
	}
	picker := &ia.picker
	nrows := len(lines) + ref_rows_count(app, picker)
	h := nrows * lh + lh / 2

	// Under the target's last line, when it shows; else at the code's bottom.
	last := nav.line_of(d, max(ia.hi - 1, ia.lo) if ia.hi > ia.lo else ia.lo)
	y := l.text_h - h
	for row in 0 ..< app.rows {
		if nav.reader_line_at(app, row) == last {
			y = min(l.text_y + (row + 1) * lh, l.text_h - h)
			break
		}
	}
	y = max(y, l.text_y)
	push_rect(r, x - 2, y - 2, w + 4, h + 4, C_ACCENT if ia.phase == .Prompt else C_BORDER)
	push_rect(r, x, y, w, h, C_PANEL)
	ty := y + lh / 4
	for ln in lines {
		if ln.bg != {} {
			push_rect(r, x, ty, w, lh, ln.bg)
		}
		push_clipped(r, ln.text, x + cw, ty, ln.color, cols)
		if ln.caret >= 0 {
			push_caret(r, x + cw + min(ln.caret, cols) * cw, ty, insert_bar_w(gc), lh)
		}
		ty += lh
	}
	if picker.open {
		build_ref_rows(r, app, picker, x, ty, w)
	}
}

// The @ list's rows from `y`: a thread with its title, a file with its path; the
// selected one marked. A note row first while the threads are being read, or when they
// could not be.
build_ref_rows :: proc(r: ^Renderer, app: ^nav.App, p: ^nav.Ref_Picker, x, y, w: int) {
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	cols := max((w - 2 * cw) / cw, 4)
	ry := y
	if note := ref_note(app, p); len(note) > 0 {
		push_rect(r, x, ry, w, lh, C_PANEL)
		push_clipped(r, note, x + cw, ry, C_DIM, cols)
		ry += lh
	}
	for row, i in p.rows {
		push_rect(r, x, ry, w, lh, C_SELECT if i == p.sel else C_PANEL)
		label := fmt.tprintf("thread  %s", row.title if len(row.title) > 0 else row.key) if row.kind == .Thread else fmt.tprintf("file    %s", row.key)
		push_clipped(r, label, x + cw, ry, on_select(C_FG) if i == p.sel else C_FG, cols)
		ry += lh
	}
}

// The @ list's note row ("" none): the threads being read, or why they are not listed.
ref_note :: proc(app: ^nav.App, p: ^nav.Ref_Picker) -> string {
	switch {
	case nav.ref_picker_reading(app, p):
		return "reading this project's threads…"
	case len(app.chat.threads_error) > 0 && len(p.threads) == 0:
		return fmt.tprintf("threads: %s", app.chat.threads_error)
	case len(p.rows) == 0:
		return "nothing matches"
	}
	return ""
}

// How many rows the @ list takes.
ref_rows_count :: proc(app: ^nav.App, p: ^nav.Ref_Picker) -> int {
	if !p.open {
		return 0
	}
	return len(p.rows) + (1 if len(ref_note(app, p)) > 0 else 0)
}

// The chat message's @ list, over the input.
build_chat_refs :: proc(r: ^Renderer, app: ^nav.App, g: Chat_Geom) {
	p := &app.chat.refs
	n := ref_rows_count(app, p)
	if n == 0 {
		return
	}
	lh := r.gc.line_h
	h := n * lh
	y := max(g.split_y - h - lh / 4, g.body_y)
	push_rect(r, g.x + pane_edge(&r.gc) - 2, y - 2, g.w - pane_edge(&r.gc) + 4, h + 4, C_BORDER)
	build_ref_rows(r, app, p, g.x + pane_edge(&r.gc), y, g.w - pane_edge(&r.gc))
}
