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
	prefix_clear(app)
	if t.q.kind == .Filter {
		app.mode = .Tree
		tree_filter_open(app, row) // the filter ends; the whole tree shows the row
		return
	}
	tree_query_end(t) // a find ends where the click is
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
	ln := clamp(line, 0, line_count(d) - 1)
	if t, row, ok := md_reader_line(app, ln); ok {
		if p := md_table_hit(t, row, max(col, 0)); p >= 0 {
			return p // the character drawn there
		}
	}
	return reader_offset_at_col(app, ln, max(col, 0))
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
	prefix_clear(app)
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
	if clicks == 1 {
		diff_view_click(app) // a diff view's hidden lines: shown
	}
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
	c := word_class(d.text, pos)
	lo, hi = pos, pos
	for lo > ls {
		p := prev_cp(d.text, lo)
		if word_class(d.text, p) != c {
			break
		}
		lo = p
	}
	for {
		n := next_cp(d.text, hi)
		if n >= le || word_class(d.text, n) != c {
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

// The list in the open panel: its selection, scroll, and number of rows. ok = false
// when the panel has no list a click can use: no panel, the `/` input, the Git changes
// panel (its rows are not handled here), or a list that is not drawn yet.
@(private)
panel_list :: proc(app: ^App) -> (sel, scroll: ^int, count: int, ok: bool) {
	#partial switch app.mode {
	case .Picker:
		if app.snap == nil {
			return
		}
		return &app.picker.sel, &app.picker.scroll, len(app.picker.matches), true
	case .Grep:
		return &app.grep.sel, &app.grep.scroll, len(app.grep.hits), true
	case .Symbols:
		if !symbols_ready(app) {
			return
		}
		return &app.symbols.sel, &app.symbols.scroll, len(app.symbols.matches), true
	case .Locations:
		return &app.nav.sel, &app.nav.scroll, len(app.nav.locs), true
	case .Project_Symbols:
		return &app.psym.sel, &app.psym.scroll, psym_match_count(app), true
	case .Project_Uses:
		return &app.puses.sel, &app.puses.scroll, puses_match_count(app), true
	}
	return
}

// Results in the open list (0 when no list is open or it is not ready yet).
panel_count :: proc(app: ^App) -> int {
	_, _, n, ok := panel_list(app)
	return n if ok else 0
}

// Whether visible row `row` (0 = the first row under the panel's query line) of the
// open panel holds a result.
panel_row_valid :: proc(app: ^App, row: int) -> bool {
	_, scroll, count, ok := panel_list(app)
	return ok && row >= 0 && row < max(app.picker_rows, 1) && scroll^ + row < count
}

// A click on visible row `row` of the open panel: selects that result the way the
// arrow keys do, then accepts it with Enter, so the jump and Ctrl-O work as from the
// keyboard. Returns false (and changes nothing) when the row holds no result.
panel_click :: proc(app: ^App, row: int) -> bool {
	if !panel_row_valid(app, row) {
		return false
	}
	sel, scroll, _, _ := panel_list(app)
	delta := scroll^ + row - sel^
	#partial switch app.mode {
	case .Picker:
		picker_move(app, delta)
	case .Grep:
		grep_move(app, delta)
	case .Symbols:
		symbols_move(app, delta)
	case .Locations:
		locations_move(app, delta)
	case .Project_Symbols:
		psym_move(app, delta)
	case .Project_Uses:
		puses_move(app, delta)
	}
	handle_event(app, Key.Enter)
	return true
}

// Scrolls the open panel's list by `delta` rows (mouse wheel, trackpad). The selection
// stays; the next arrow key brings it back into view.
panel_scroll :: proc(app: ^App, delta: int) {
	_, scroll, count, ok := panel_list(app)
	if !ok || delta == 0 {
		return
	}
	scroll^ = clamp(scroll^ + delta, 0, max(count - max(app.picker_rows, 1), 0))
}
