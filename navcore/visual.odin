package navcore

import "core:strings"
import "core:unicode/utf8"

// Visual selection in the reader: `v` characterwise, `V` linewise. The selection runs
// from `anchor` to the cursor; reader motions move the cursor and so extend it. `y`
// (or Cmd-C, through visual_copy) copies it with app.copy; Esc cancels it.
// The selection belongs to one document. It ends when the reader loses focus to
// anything but the `/` input, when another document is shown, or on Ctrl-O. When the
// file changes on disk, reload_doc maps the anchor into the new text.

Visual_Kind :: enum u8 {
	None,
	Char,
	Line,
}

Visual :: struct {
	kind:   Visual_Kind,
	anchor: int, // byte offset where the selection started
	doc:    ^Document, // the document it was started in (compared, never read)
}

// Byte range [lo, hi) covered by the selection, or ok = false when there is none.
// Characterwise: both ends are included, the end through its whole UTF-8 sequence; on
// an empty line the line break is included. Linewise: whole lines with their breaks.
visual_range :: proc(app: ^App) -> (lo, hi: int, ok: bool) {
	vs := app.visual
	d := app.doc
	if vs.kind == .None || d == nil || vs.doc != d || d.binary || len(d.text) == 0 {
		return 0, 0, false
	}
	a := clamp(vs.anchor, 0, len(d.text))
	c := clamp(app.view.cursor, 0, len(d.text))
	lo, hi = min(a, c), max(a, c)
	switch vs.kind {
	case .None:
		return 0, 0, false
	case .Char:
		if hi >= len(d.text) {
			hi = len(d.text)
		} else if hi >= line_end(d, line_of(d, hi)) {
			// On an empty line (or past its last character): through the line break.
			hi = line_break_end(d, line_of(d, hi))
		} else {
			hi = next_cp(d.text, hi)
		}
	case .Line:
		lo = line_start(d, line_of(d, lo))
		hi = line_break_end(d, line_of(d, hi))
	}
	return lo, hi, lo < hi
}

// End of `line` including its line break ("\n" or "\r\n").
@(private)
line_break_end :: proc(d: ^Document, line: int) -> int {
	if line + 1 < line_count(d) {
		return line_start(d, line + 1)
	}
	return len(d.text)
}

// The selected text (a slice of the document; not a copy). Linewise text always ends
// with a line break, as in Vim, so the result is returned in `buf` when one is added.
visual_text :: proc(app: ^App, buf: ^strings.Builder) -> (text: string, ok: bool) {
	lo, hi, has := visual_range(app)
	if !has {
		return "", false
	}
	text = string(app.doc.text[lo:hi])
	if app.visual.kind == .Line && !strings.has_suffix(text, "\n") {
		strings.write_string(buf, text)
		strings.write_byte(buf, '\n')
		text = strings.to_string(buf^)
	}
	return text, true
}

visual_cancel :: proc(app: ^App) {
	app.visual = {}
}

// Starts or switches the selection kind; the same key again ends it (as in Vim).
@(private)
visual_toggle :: proc(app: ^App, kind: Visual_Kind) {
	d := app.doc
	if d == nil {
		return
	}
	if d.binary || len(d.text) == 0 {
		set_message(app, "nothing to select")
		return
	}
	switch {
	case app.visual.kind == kind:
		visual_cancel(app)
	case app.visual.kind != .None:
		app.visual.kind = kind
	case:
		app.visual = {kind, app.view.cursor, d}
	}
}

// Copies the selection with app.copy and ends it. The cursor goes to the start of
// the selection, as after a Vim yank. Returns false when nothing was copied.
visual_copy :: proc(app: ^App) -> bool {
	buf := strings.builder_make(context.temp_allocator)
	text, ok := visual_text(app, &buf)
	if !ok {
		if app.mode == .Normal {
			set_message(app, "nothing selected: v or V starts a selection")
		}
		return false
	}
	if app.copy == nil || !app.copy(text) {
		set_message(app, "cannot copy to the clipboard")
		return false
	}
	d := app.doc
	lo, hi, _ := visual_range(app)
	lines := line_of(d, max(hi - 1, lo)) - line_of(d, lo) + 1 // lines the selection touches
	kind := app.visual.kind
	visual_cancel(app)
	if kind == .Line {
		app.view.cursor = first_non_blank(d, line_of(d, lo))
	} else {
		app.view.cursor = valid_cursor(d, lo)
	}
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, false)
	n := utf8.rune_count(text)
	switch {
	case kind == .Line:
		set_message(app, "copied %d %s", lines, "line" if lines == 1 else "lines")
	case lines == 1:
		set_message(app, "copied %d %s", n, "character" if n == 1 else "characters")
	case:
		set_message(app, "copied %d characters over %d lines", n, lines)
	}
	return true
}

// Reader keys that belong to the selection. Returns true when the key was used.
@(private)
visual_event :: proc(app: ^App, ev: Event) -> bool {
	switch e in ev {
	case rune:
		switch e {
		case 'v':
			visual_toggle(app, .Char)
			return true
		case 'V':
			visual_toggle(app, .Line)
			return true
		case 'y':
			if app.visual.kind != .None {
				visual_copy(app)
				return true
			}
		}
	case Key:
		#partial switch e {
		case .Escape:
			if app.visual.kind != .None {
				visual_cancel(app)
				return true
			}
		case .Ctrl_O, .Ctrl_I, .Tab:
			visual_cancel(app) // then jump as usual
		}
	}
	return false
}

// Ends a selection that no longer fits the state: another document, or focus moved
// away from the reader (the `/` input keeps it, so a search can extend it).
@(private)
visual_check :: proc(app: ^App) {
	vs := &app.visual
	if vs.kind == .None {
		return
	}
	if app.doc == nil || vs.doc != app.doc || app.doc.binary || (app.mode != .Normal && app.mode != .Search) {
		visual_cancel(app)
	}
}

// Called by reload_doc when `old` is replaced by `new` on screen.
@(private)
visual_remap :: proc(app: ^App, old, new: ^Document, df: Text_Diff) {
	if app.visual.kind == .None || app.visual.doc != old {
		return
	}
	if new.binary || len(new.text) == 0 {
		visual_cancel(app)
		return
	}
	app.visual.anchor = map_offset(old, new, df, app.visual.anchor)
	app.visual.doc = new
}
