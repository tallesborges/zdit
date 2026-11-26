package navcore

// Pointer actions. The UI maps a click, drag, or scroll to a tree row, a tab, or a text
// position and calls these. They follow the same rules as the keys: a selection made by
// dragging is a `v` selection, so `y` and Cmd-C copy it.

// A click on tree row `row` (an index into tree.rows) selects it. A folder opens or
// closes and the tree gets focus; a file opens (or shows its tab) and the code gets focus.
tree_click :: proc(app: ^App, row: int) {
	defer visual_check(app)
	t := &app.tree
	if row < 0 || row >= len(t.rows) {
		return
	}
	close_panel(app)
	app.message = ""
	app.pending_g = false
	app.pending_space = false
	t.sel = row
	n := tree_selected(t)
	if n.is_dir {
		tree_set_expanded(t, n, !t.expanded[n.path])
		tree_scroll(app, 0)
		app.mode = .Tree
		return
	}
	if open_path(app, n.path) {
		app.mode = .Normal
	}
}

// Scrolls the tree by `delta` rows. The selection stays; the next key that moves it
// scrolls it back into view.
tree_scroll :: proc(app: ^App, delta: int) {
	t := &app.tree
	t.scroll = clamp(t.scroll + delta, 0, max(len(t.rows) - max(app.tree_rows, 1), 0))
}

// A click on tab `i` shows it and focuses the code.
tab_click :: proc(app: ^App, i: int) {
	defer visual_check(app)
	if i < 0 || i >= len(app.tabs) {
		return
	}
	close_panel(app)
	tab_show(app, app.tabs[i])
	app.mode = .Normal
}

// Byte offset of the character at visual `line` and `col` in the current document,
// clamped to the text (past the end of a line: its last character).
code_offset :: proc(app: ^App, line, col: int) -> int {
	d := app.doc
	if d == nil || len(d.text) == 0 {
		return 0
	}
	return offset_at_col(d, clamp(line, 0, line_count(d) - 1), max(col, 0))
}

// A click in the code moves the cursor there and focuses the code. Two clicks select
// the word, three the line. A click is not a jump (Ctrl-O does not return to it).
code_click :: proc(app: ^App, at: int, clicks: int) {
	defer visual_check(app)
	d := app.doc
	if d == nil {
		return
	}
	close_panel(app)
	app.mode = .Normal
	app.message = ""
	app.pending_g = false
	app.pending_space = false
	visual_cancel(app)
	pos := clamp(at, 0, len(d.text))
	app.view.cursor = pos
	if !d.binary && len(d.text) > 0 {
		switch {
		case clicks == 2:
			lo, hi := click_word(d, pos)
			app.visual = {.Char, lo, d}
			app.view.cursor = hi
		case clicks >= 3:
			app.visual = {.Line, pos, d}
		}
	}
	app.view.want_col = visual_col(d, app.view.cursor)
}

// Dragging in the code: the selection runs from where the button went down to `pos`.
code_drag :: proc(app: ^App, at: int) {
	d := app.doc
	if d == nil || d.binary || len(d.text) == 0 || app.mode != .Normal {
		return
	}
	pos := clamp(at, 0, len(d.text))
	if app.visual.kind == .None {
		if pos == app.view.cursor {
			return
		}
		app.visual = {.Char, app.view.cursor, d}
	}
	app.view.cursor = pos
	app.view.want_col = visual_col(d, pos)
}

// First and last character of the word (or run of punctuation, or blanks) at `pos`,
// on its line.
@(private)
click_word :: proc(d: ^Document, pos: int) -> (lo, hi: int) {
	line := line_of(d, pos)
	ls, le := line_start(d, line), line_end(d, line)
	if pos >= le {
		return pos, pos
	}
	c := char_class(d.text, pos)
	lo, hi = pos, pos
	for lo > ls {
		p := prev_cp(d.text, lo)
		if char_class(d.text, p) != c {
			break
		}
		lo = p
	}
	for {
		n := next_cp(d.text, hi)
		if n >= le || char_class(d.text, n) != c {
			break
		}
		hi = n
	}
	return lo, hi
}

// Width of the widest line in cells (tabs expanded, one cell per code point, as
// visual_col counts). Computed once per document version; a reload makes a new document.
doc_max_cols :: proc(d: ^Document) -> int {
	if d.max_cols > 0 {
		return d.max_cols - 1
	}
	widest := 0
	col := 0
	if !d.binary {
		for i := 0; i < len(d.text); i += 1 {
			c := d.text[i]
			switch {
			case c == '\n':
				widest = max(widest, col)
				col = 0
			case c == '\t':
				col += TAB_WIDTH - col % TAB_WIDTH
			case c == '\r' && i + 1 < len(d.text) && d.text[i + 1] == '\n':
			case c & 0xC0 != 0x80:
				col += 1 // the first byte of a code point
			}
		}
	}
	d.max_cols = max(widest, col) + 1
	return d.max_cols - 1
}

// Scrolls the code view by `delta` columns (trackpad, Shift-wheel, scroll bar). The
// cursor stays where it is; the next key that moves it scrolls it back into view.
scroll_columns :: proc(app: ^App, delta: int) {
	if app.doc == nil || app.doc.binary || (app.mode != .Normal && app.mode != .Tree) || delta == 0 {
		return
	}
	v := &app.view
	limit := max(doc_max_cols(app.doc) - app.cols, v.left, 0) // keyboard scrolling may go further
	v.left = clamp(v.left + delta, 0, limit)
}
