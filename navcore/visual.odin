package navcore

import "core:fmt"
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
visual_range :: proc(app: ^App) -> (lo, hi: int, ok: bool) {
	vs := app.visual
	if vs.doc != app.doc {
		return 0, 0, false
	}
	return visual_span(app.doc, vs.kind, vs.anchor, app.view.cursor)
}

// The bytes [lo, hi) a selection of `kind` from `anchor` to `cursor` covers in `d` (the
// reader's and the chat transcript's).
visual_span :: proc(d: ^Document, kind: Visual_Kind, anchor, cursor: int) -> (lo, hi: int, ok: bool) {
	if d == nil || d.binary {
		return 0, 0, false
	}
	return text_span(d.text, kind, anchor, cursor)
}

// The bytes [lo, hi) a selection of `kind` from `anchor` to `cursor` covers in `text` (a
// document's, or the chat message's). Characterwise: both ends are included, the end
// through its whole UTF-8 sequence; on an empty line (or past its last character) the
// line break is included. Linewise: whole lines with their breaks.
text_span :: proc(text: []u8, kind: Visual_Kind, anchor, cursor: int) -> (lo, hi: int, ok: bool) {
	if kind == .None || len(text) == 0 {
		return 0, 0, false
	}
	a := clamp(anchor, 0, len(text))
	c := clamp(cursor, 0, len(text))
	lo, hi = min(a, c), max(a, c)
	// After the line break of the line that holds `p` (the text's end on the last line).
	break_end :: proc(text: []u8, p: int) -> int {
		q := p
		for q < len(text) && text[q] != '\n' {
			q += 1
		}
		return min(q + 1, len(text))
	}
	switch kind {
	case .None:
		return 0, 0, false
	case .Char:
		if hi >= len(text) {
			hi = len(text)
		} else if hi >= text_line_end(text, hi) {
			hi = break_end(text, hi)
		} else {
			hi = next_cp(text, hi)
		}
	case .Line:
		lo = text_line_start(text, lo)
		hi = break_end(text, hi)
	}
	return lo, hi, lo < hi
}

// The selected text (a slice of the document; not a copy). Linewise text always ends
// with a line break, as in Vim, so the result is returned in `buf` when one is added.
visual_text :: proc(app: ^App, buf: ^strings.Builder) -> (text: string, ok: bool) {
	lo, hi, has := visual_range(app)
	if !has {
		return "", false
	}
	return visual_span_text(app.doc, app.visual.kind, lo, hi, buf), true
}

// The text of a span from visual_span; see visual_text.
visual_span_text :: proc(d: ^Document, kind: Visual_Kind, lo, hi: int, buf: ^strings.Builder) -> string {
	text := string(d.text[lo:hi])
	if kind == .Line && !strings.has_suffix(text, "\n") {
		strings.write_string(buf, text)
		strings.write_byte(buf, '\n')
		text = strings.to_string(buf^)
	}
	return text
}

// What a copy of `text`, the span [lo, hi) of `kind`, says ("copied 3 lines").
visual_copied :: proc(d: ^Document, kind: Visual_Kind, lo, hi: int, text: string) -> string {
	lines := line_of(d, max(hi - 1, lo)) - line_of(d, lo) + 1 // lines the selection touches
	n := utf8.rune_count(text)
	switch {
	case kind == .Line:
		return fmt.tprintf("copied %d %s", lines, "line" if lines == 1 else "lines")
	case lines == 1:
		return fmt.tprintf("copied %d %s", n, "character" if n == 1 else "characters")
	}
	return fmt.tprintf("copied %d characters over %d lines", n, lines)
}

visual_cancel :: proc(app: ^App) {
	app.visual = {}
}

// Selects the bytes [lo, hi) of the open document, as v and a motion would (vif, vaf,
// the S picker): linewise when they are whole lines (nothing but blanks before lo and
// after hi on their lines), else characterwise. The cursor goes to the last character.
visual_select :: proc(app: ^App, lo, hi: int) {
	d := app.doc
	if d == nil || d.binary || lo >= hi || hi > len(d.text) {
		return
	}
	blank :: proc(s: []u8) -> bool {
		for c in s {
			if c != ' ' && c != '\t' && c != '\r' {
				return false
			}
		}
		return true
	}
	first, last := line_of(d, lo), line_of(d, hi - 1)
	whole := blank(d.text[line_start(d, first):lo]) && blank(d.text[min(hi, line_end(d, last)):line_end(d, last)])
	app.visual = {.Line if whole else .Char, lo, d}
	app.view.cursor = valid_cursor(d, prev_cp(d.text, hi))
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, false)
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
	kind := app.visual.kind
	msg := visual_copied(d, kind, lo, hi, text)
	visual_cancel(app)
	if kind == .Line {
		app.view.cursor = first_non_blank(d, line_of(d, lo))
	} else {
		app.view.cursor = valid_cursor(d, lo)
	}
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, false)
	set_message(app, "%s", msg)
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
