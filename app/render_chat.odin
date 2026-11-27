package main

import "core:fmt"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The ZDX chat pane at the right edge of the window (navcore/chat.odin has its state and
// the engine client): a title row with its tabs (Chat, Threads), the transcript wrapped
// to the pane, a status line, and the message input. Geometry is in device pixels.

C_CHAT_USER :: Color{222, 205, 170, 255} // a user message: a soft warm tint, as the TUI

CHAT_TAB_NAMES := [nav.Chat_Tab]string {
	.Chat    = "Chat",
	.Threads = "Threads",
}

CHAT_INPUT_MAX_ROWS :: 6
CHAT_CHIPS_MAX :: 4 // attachment rows shown over the input; the last says how many more

// Where the pane's parts are.
Chat_Geom :: struct {
	x, w:        int, // the pane
	text_x:      int, // where text starts
	cols:        int, // text cells per row
	body_y:      int, // transcript or thread list
	body_rows:   int,
	status_y:    int,
	input_y:     int, // the input box (its top line)
	input_rows:  int,
	chips_y:     int, // the attachments of the message being typed, over the input
	chip_rows:   int,
	tab_x, tab_w: [nav.Chat_Tab]int,
}

// Puts the pane at the right edge (before the Git sidebar is laid out to its left).
layout_chat_pane :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: ^Layout) {
	c := &app.chat
	if !app.has_files || !c.shown {
		return
	}
	cw := gc.cell_w
	tree_cols := l.side_cols if l.side_w > 0 else 0
	cols, overlay := nav.chat_pane_cols(l.w / cw, tree_cols, c.cols)
	pw := min(cols * cw + cw / 2, l.w)
	l.chat = {l.w - pw, 0, pw, l.text_h}
	if !overlay {
		l.code_r = l.chat[0]
	}
	g := chat_geom(app, gc, l^)
	c.view_rows = g.body_rows
	rows := nav.chat_wrap(c, chat_wrap_cols(g))
	last := max(len(rows) - g.body_rows, 0)
	if c.follow {
		c.scroll = last
	}
	c.scroll = clamp(c.scroll, 0, last)
}

// Transcript text is indented two cells under its headers.
chat_wrap_cols :: proc(g: Chat_Geom) -> int {
	return max(g.cols - 2, 1)
}

chat_geom :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (g: Chat_Geom) {
	cw, lh := gc.cell_w, gc.line_h
	g.x, g.w = l.chat[0], l.chat[2]
	g.text_x = g.x + pane_edge(gc) + cw
	g.cols = max((g.w - pane_edge(gc) - 2 * cw) / cw, 1)
	x := g.text_x
	for tab in nav.Chat_Tab {
		w := ui_width(gc, CHAT_TAB_NAMES[tab])
		g.tab_x[tab], g.tab_w[tab] = x - cw / 2, w + cw
		x += w + 2 * cw
	}
	g.input_rows = clamp(len(chat_input_rows(&app.chat, g.cols - 2)), 1, CHAT_INPUT_MAX_ROWS)
	bottom := l.text_h - lh / 4
	g.input_y = bottom - g.input_rows * lh - lh / 4
	g.chip_rows = min(len(app.chat.draft), CHAT_CHIPS_MAX)
	g.chips_y = g.input_y - lh / 4 - g.chip_rows * lh
	g.status_y = (g.chips_y if g.chip_rows > 0 else g.input_y) - lh
	g.body_y = lh + lh / 4
	g.body_rows = max((g.status_y - g.body_y) / lh, 1)
	return
}

in_chat_pane :: proc(l: Layout, x, y: int) -> bool {
	return l.chat[2] > 0 && pane_in_rect(x, y, l.chat)
}

// The input's rows at `cols` cells: byte ranges, a line break ends a row.
chat_input_rows :: proc(c: ^nav.Chat, cols: int) -> [][2]int {
	rows := make([dynamic][2]int, context.temp_allocator)
	text := c.input[:]
	w := max(cols, 1)
	p, start, col := 0, 0, 0
	for p < len(text) {
		if text[p] == '\n' {
			append(&rows, [2]int{start, p})
			p += 1
			start, col = p, 0
			continue
		}
		_, n := utf8.decode_rune(text[p:])
		if col == w {
			append(&rows, [2]int{start, p})
			start, col = p, 0
		}
		col += 1
		p += max(n, 1)
	}
	append(&rows, [2]int{start, len(text)})
	return rows[:]
}

build_chat_pane :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	g := chat_geom(app, gc, l)
	push_rect(r, g.x, 0, g.w, l.text_h, C_PANEL)
	edge := C_SELECT if mouse.on_chat_divider || mouse.drag == .Chat_Divider else C_BORDER
	push_rect(r, g.x, 0, pane_edge(gc), l.text_h, edge)

	// The title row: the tabs, then the thread's title.
	bar := max(2, lh / 14)
	right := g.x + g.w - cw / 2
	tabs_end := g.text_x
	for tab in nav.Chat_Tab {
		name := CHAT_TAB_NAMES[tab]
		x := g.tab_x[tab] + cw / 2
		active := c.tab == tab
		color := C_ACCENT if active && c.keys else (C_FG if active else C_DIM)
		if x + ui_width(gc, name) > right {
			break
		}
		w := push_ui_str(r, name, x, 0, color)
		if active {
			push_rect(r, x, lh - 2 * bar, w, bar, C_ACCENT if c.keys else C_FG)
		}
		tabs_end = x + w + cw
	}
	title := c.title if len(c.title) > 0 else ("new conversation" if !c.saved else "")
	if room := right - tabs_end - cw; room > 4 * cw && len(title) > 0 {
		tw := min(ui_width(gc, title), room)
		push_ui_clipped(r, title, right - tw, 0, C_DIM, room)
	}
	push_rect(r, g.x, lh, g.w, max(1, cw / 8), C_BORDER)

	switch {
	case c.pick != .None:
		build_chat_pick(r, app, g)
	case c.tab == .Chat:
		build_chat_transcript(r, app, g)
	case:
		build_chat_threads(r, app, g)
	}

	// The status line: what runs, what went wrong, or the keys.
	// The status line: what runs, what went wrong, or the keys; at its right the model
	// this thread runs (a click picks another).
	cols := g.cols
	if label := nav.chat_model_label(c); len(label) > 0 && c.pick == .None {
		mx, mw := chat_model_button(app, gc, g)
		if mw > 0 {
			push_clipped(r, label, mx, g.status_y, C_FG if mouse.chat_model else C_DIM, mw / cw)
			cols = max((mx - g.text_x) / cw - 2, 0)
		}
	}
	status, color := c.status, C_ERROR if c.status_bad else C_DIM
	switch {
	case c.pick != .None:
		status, color = fmt.tprintf("%s: %s", "model" if c.pick == .Model else "thinking", string(c.pick_query[:])), C_ACCENT
	case len(c.refused) > 0 && c.tab == .Chat:
		status, color = fmt.tprintf("read-only here: %s", c.refused), C_DIM
	case len(status) == 0 && c.working:
		status, color = "ZDX is working… (Ctrl-C stops)", C_ACCENT
	case len(status) == 0 && c.keys && c.tab == .Threads:
		status = "Enter opens · n new · r reload · Tab chat"
	case len(status) == 0 && c.keys && len(c.draft) > 0:
		status = "Enter sends the question with the code · Backspace on an empty line drops the last"
	case len(status) == 0 && c.keys:
		status = "Enter sends · Ctrl-L model · Ctrl-T thinking · Cmd-N new · Tab threads"
	}
	push_clipped(r, status, g.text_x, g.status_y, color, cols)
	if c.pick != .None && c.keys {
		// The filter is typed here: its cursor.
		push_rect(r, g.text_x + min(utf8.rune_count(status), cols - 1) * cw, g.status_y, cw, lh, C_CURSOR)
	}
	typing := c.keys && c.pick == .None

	// The attachments, one row each: the reference (a click opens it) and × (drops it).
	for i in 0 ..< g.chip_rows {
		y := g.chips_y + i * lh
		if i == CHAT_CHIPS_MAX - 1 && len(c.draft) > CHAT_CHIPS_MAX {
			push_clipped(r, fmt.tprintf("+%d more attached", len(c.draft) - i), g.text_x + 2 * cw, y, C_DIM, g.cols - 2)
			continue
		}
		hover := mouse.chat_chip == i + 1
		push_rect(r, g.text_x, y + lh / 10, (g.cols) * cw, lh - lh / 5, C_TREE_HOVER if hover else C_SELECT_DIM)
		push_str(r, "▸", g.text_x + cw / 2, y, C_ACCENT)
		push_clipped(r, nav.code_sel_ref(c.draft[i]), g.text_x + 2 * cw, y, KIND_COLOR[.Link], g.cols - 5)
		push_str(r, "×", g.text_x + (g.cols - 2) * cw, y, C_FG if hover else C_DIM)
	}

	// The input box.
	push_rect(r, g.x + pane_edge(gc), g.input_y - lh / 8, g.w - pane_edge(gc), max(1, cw / 8), C_BORDER)
	push_str(r, "›", g.text_x, g.input_y, C_ACCENT if c.keys else C_DIM)
	ix := g.text_x + 2 * cw
	rows := chat_input_rows(c, g.cols - 2)
	cur_row := len(rows) - 1
	for row, i in rows {
		if c.cur >= row[0] && c.cur <= row[1] {
			cur_row = i
			break
		}
	}
	first := clamp(cur_row - g.input_rows + 1, 0, max(len(rows) - g.input_rows, 0))
	if len(c.input) == 0 && !c.keys {
		push_str(r, "Message ZDX (Cmd-L)", ix, g.input_y, C_DIM)
	}
	for i in first ..< min(first + g.input_rows, len(rows)) {
		y := g.input_y + (i - first) * lh
		row := rows[i]
		col := 0
		for p := row[0]; p < row[1]; {
			ch, n := utf8.decode_rune(c.input[p:row[1]])
			at_cur := typing && p == c.cur
			if at_cur {
				push_rect(r, ix + col * cw, y, cw, lh, C_CURSOR)
			}
			if ch != ' ' {
				push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, ix + col * cw, y, C_BG if at_cur else C_FG)
			}
			col += 1
			p += max(n, 1)
		}
		if typing && i == cur_row && c.cur == row[1] {
			push_rect(r, ix + col * cw, y, cw, lh, C_CURSOR)
		}
	}
}

@(private = "file")
build_chat_transcript :: proc(r: ^Renderer, app: ^nav.App, g: Chat_Geom) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	d := c.doc
	if d == nil {
		hints := []string {
			"Ask ZDX about this project.",
			"",
			"It works in this folder with its usual tools.",
			"File paths in replies open in the code.",
			"Threads (Tab) lists this project's conversations.",
		}
		if c.loading {
			hints = {"loading the thread…"}
		}
		for h, i in hints {
			push_clipped(r, h, g.text_x, g.body_y + i * lh, C_DIM, g.cols)
		}
		return
	}
	rows := nav.chat_wrap(c, chat_wrap_cols(g))
	spans := nav.doc_spans(d)
	li := 0
	for i in c.scroll ..< min(c.scroll + g.body_rows, len(rows)) {
		row := rows[i]
		y := g.body_y + (i - c.scroll) * lh
		kind := nav.chat_line_kind(c, row[0])
		x0 := g.text_x if kind == .User_Head || kind == .Agent_Head else g.text_x + 2 * cw
		base := C_FG
		#partial switch kind {
		case .User_Head:
			base = C_ACCENT
		case .Agent_Head:
			base = C_ADD
		case .User:
			base = C_CHAT_USER
		case .Notice, .Tool, .Sel_Head:
			base = C_DIM
		case .Error:
			base = C_ERROR
		case .Excerpt:
			push_rect(r, x0 - cw / 2, y, (chat_wrap_cols(g) + 1) * cw, lh, C_CURLINE) // a code block
		}
		use_spans := kind == .Agent || kind == .User || kind == .Excerpt
		for li < len(c.links) && c.links[li].end <= row[0] {
			li += 1
		}
		si := first_span_after(spans, row[0])
		col := 0
		first_word := kind == .Tool
		for p := row[0]; p < row[1]; {
			ch, n := utf8.decode_rune(d.text[p:row[1]])
			cells := nav.TAB_WIDTH - col % nav.TAB_WIDTH if ch == '\t' else 1
			x := x0 + col * cw
			color := base
			if use_spans {
				for si < len(spans) && int(spans[si].end) <= p {
					si += 1
				}
				if si < len(spans) && int(spans[si].start) <= p {
					color = KIND_COLOR[spans[si].kind]
				}
			}
			if kind == .Tool {
				// The outcome mark, then the tool's name, then what it worked on.
				switch {
				case p == row[0] && ch == '✓':
					color = C_ADD
				case p == row[0] && ch == '✗':
					color = C_ERROR
				case p > row[0] && first_word:
					if ch == ' ' && col > 2 {
						first_word = false
					} else {
						color = KIND_COLOR[.Function]
					}
				}
			}
			for li < len(c.links) && c.links[li].end <= p {
				li += 1
			}
			if li < len(c.links) && p >= c.links[li].start {
				color = KIND_COLOR[.Link]
				push_rect(r, x, y + lh - max(1, lh / 14) - lh / 10, cells * cw, max(1, lh / 14), KIND_COLOR[.Link])
			}
			if ch != ' ' && ch != '\t' {
				push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, x, y, color)
			}
			col += cells
			p += max(n, 1)
		}
	}
}

@(private = "file")
build_chat_threads :: proc(r: ^Renderer, app: ^nav.App, g: Chat_Geom) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	y := g.body_y
	for i in 0 ..= len(c.threads) {
		if (y - g.body_y) / lh >= g.body_rows {
			break
		}
		sel := i == c.threads_sel
		hover := mouse.chat_row == i + 1
		switch {
		case sel && c.keys:
			push_rect(r, g.x + pane_edge(gc), y, g.w - pane_edge(gc), lh, C_SELECT)
		case sel:
			push_frame(r, g.x + pane_edge(gc), y, g.w - pane_edge(gc), lh, max(1, cw / 8), C_SELECT_DIM + {14, 18, 26, 0})
		case hover:
			push_rect(r, g.x + pane_edge(gc), y, g.w - pane_edge(gc), lh, C_TREE_HOVER)
		}
		if i == 0 {
			push_clipped(r, "+ New conversation", g.text_x, y, C_ACCENT, g.cols)
			y += lh
			continue
		}
		t := c.threads[i - 1]
		date := t.modified
		if len(date) >= 16 {
			date = fmt.tprintf("%s %s", date[:10], date[11:16])
		}
		dw := utf8.rune_count(date)
		title := t.title if len(t.title) > 0 else t.id
		current := t.id == c.thread_id
		if g.cols > dw + 8 {
			push_str(r, date, g.text_x + (g.cols - dw) * cw, y, C_DIM)
			push_clipped(r, title, g.text_x, y, C_ACCENT if current else C_FG, g.cols - dw - 2)
		} else {
			push_clipped(r, title, g.text_x, y, C_ACCENT if current else C_FG, g.cols)
		}
		y += lh
	}
	switch {
	case c.threads_loading && len(c.threads) == 0:
		push_clipped(r, "reading the threads…", g.text_x, y + lh / 2, C_DIM, g.cols)
	case len(c.threads_error) > 0:
		push_clipped(r, c.threads_error, g.text_x, y + lh / 2, C_ERROR, g.cols)
	case len(c.threads) == 0:
		push_clipped(r, "no conversations in this project yet", g.text_x, y + lh / 2, C_DIM, g.cols)
	}
}

// The status line's model label: x and width (0 when the pane is too narrow for it).
// At most half the line, at its right end.
chat_model_button :: proc(app: ^nav.App, gc: ^Glyph_Cache, g: Chat_Geom) -> (x, w: int) {
	label := nav.chat_model_label(&app.chat)
	n := utf8.rune_count(label)
	if n == 0 || g.cols < 24 {
		return 0, 0
	}
	cells := min(n, g.cols / 2)
	w = cells * gc.cell_w
	return g.text_x + (g.cols - cells) * gc.cell_w, w
}

// The open model or thinking list, in place of the transcript: the current selection
// marked, the selected row filled; typed text filters it.
@(private = "file")
build_chat_pick :: proc(r: ^Renderer, app: ^nav.App, g: Chat_Geom) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	rows := nav.chat_pick_rows(c)
	head := "Model for this thread" if c.pick == .Model else "Thinking level for this thread"
	push_clipped(r, head, g.text_x, g.body_y, C_ACCENT, g.cols)
	push_clipped(r, "type to filter · Enter picks · Esc back", g.text_x, g.body_y + lh, C_DIM, g.cols)
	top := g.body_y + 2 * lh + lh / 4
	visible := max(g.body_rows - 3, 1)
	chat_pick_visible(c, visible, len(rows))
	if len(rows) == 0 {
		push_clipped(r, "nothing matches", g.text_x, top, C_DIM, g.cols)
	}
	for i in c.pick_scroll ..< min(c.pick_scroll + visible, len(rows)) {
		row := rows[i]
		y := top + (i - c.pick_scroll) * lh
		if i == c.pick_sel {
			push_rect(r, g.x + pane_edge(gc), y, g.w - pane_edge(gc), lh, C_SELECT)
		} else if mouse.chat_row == i + 1 {
			push_rect(r, g.x + pane_edge(gc), y, g.w - pane_edge(gc), lh, C_TREE_HOVER)
		}
		if row.current {
			push_str(r, "●", g.text_x, y, C_ACCENT)
		}
		x := g.text_x + 2 * cw
		label_cells := utf8.rune_count(row.label)
		push_clipped(r, row.label, x, y, C_FG, g.cols - 2)
		if room := g.cols - 2 - label_cells - 2; room > 6 && len(row.detail) > 0 {
			push_clipped(r, row.detail, x + (label_cells + 2) * cw, y, C_DIM, room)
		}
	}
}

// Keeps the selected row of the open list in view.
chat_pick_visible :: proc(c: ^nav.Chat, visible, n: int) {
	if c.pick_sel < c.pick_scroll {
		c.pick_scroll = c.pick_sel
	} else if c.pick_sel >= c.pick_scroll + visible {
		c.pick_scroll = c.pick_sel - visible + 1
	}
	c.pick_scroll = clamp(c.pick_scroll, 0, max(n - visible, 0))
}

// The open list's row at a point plus one, or 0.
chat_pick_row_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> int {
	c := &app.chat
	if !in_chat_pane(l, x, y) || c.pick == .None {
		return 0
	}
	g := chat_geom(app, gc, l)
	top := g.body_y + 2 * gc.line_h + gc.line_h / 4
	if y < top {
		return 0
	}
	i := c.pick_scroll + (y - top) / gc.line_h
	if (y - top) / gc.line_h >= max(g.body_rows - 3, 1) || i >= len(nav.chat_pick_rows(c)) {
		return 0
	}
	return i + 1
}

// ---------------------------------------------------------------- mouse

// The byte of the transcript at a point, or -1.
chat_pos_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> int {
	c := &app.chat
	if !in_chat_pane(l, x, y) || c.tab != .Chat || c.doc == nil {
		return -1
	}
	g := chat_geom(app, gc, l)
	if y < g.body_y || y >= g.body_y + g.body_rows * gc.line_h {
		return -1
	}
	i := c.scroll + (y - g.body_y) / gc.line_h
	rows := nav.chat_wrap(c, chat_wrap_cols(g))
	if i >= len(rows) {
		return -1
	}
	row := rows[i]
	kind := nav.chat_line_kind(c, row[0])
	x0 := g.text_x if kind == .User_Head || kind == .Agent_Head else g.text_x + 2 * gc.cell_w
	want := (x - x0) / gc.cell_w
	if x < x0 {
		return -1
	}
	col := 0
	for p := row[0]; p < row[1]; {
		ch, n := utf8.decode_rune(c.doc.text[p:row[1]])
		cells := nav.TAB_WIDTH - col % nav.TAB_WIDTH if ch == '\t' else 1
		if want < col + cells {
			return p
		}
		col += cells
		p += max(n, 1)
	}
	return -1
}

// The attachment row at a point (-1 none), and whether the point is on its ×.
chat_chip_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> (i: int, remove: bool) {
	c := &app.chat
	if !in_chat_pane(l, x, y) || len(c.draft) == 0 {
		return -1, false
	}
	g := chat_geom(app, gc, l)
	if y < g.chips_y || y >= g.chips_y + g.chip_rows * gc.line_h {
		return -1, false
	}
	i = (y - g.chips_y) / gc.line_h
	if i == CHAT_CHIPS_MAX - 1 && len(c.draft) > CHAT_CHIPS_MAX {
		return -1, false // "+N more"
	}
	return i, x >= g.text_x + (g.cols - 3) * gc.cell_w
}

// The Threads row at a point plus one (1: New conversation), or 0.
chat_thread_row_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> int {
	c := &app.chat
	if !in_chat_pane(l, x, y) || c.tab != .Threads {
		return 0
	}
	g := chat_geom(app, gc, l)
	if y < g.body_y {
		return 0
	}
	i := (y - g.body_y) / gc.line_h
	if i >= g.body_rows || i > len(c.threads) {
		return 0
	}
	return i + 1
}

// The pane's left edge, a little either side of it.
on_chat_divider :: proc(st: ^State, x, y: int) -> bool {
	l := &st.layout
	if l.chat[2] == 0 || y < 0 || y >= l.text_h {
		return false
	}
	slop := divider_slop(&st.r.gc)
	return x >= l.chat[0] - slop / 2 && x <= l.chat[0] + slop
}

// A press: in the pane it takes the keyboard there, picks a tab or a thread, or opens a
// file reference; elsewhere it gives the keyboard back to the code. True when the press
// was the pane's.
chat_mouse_down :: proc(st: ^State, x, y, clicks: int) -> bool {
	app := &st.app
	c := &app.chat
	gc := &st.r.gc
	l := st.layout
	if !in_chat_pane(l, x, y) {
		if c.keys {
			c.keys = false
			st.dirty = true
		}
		return false
	}
	st.dirty = true
	if !c.keys {
		chat_take_keys(st)
	}
	g := chat_geom(app, gc, l)
	if y < gc.line_h {
		for tab in nav.Chat_Tab {
			if x >= g.tab_x[tab] && x < g.tab_x[tab] + g.tab_w[tab] {
				nav.chat_pick_close(c)
				c.tab = tab
				if tab == .Threads {
					nav.chat_refresh_threads(app)
				}
			}
		}
		return true
	}
	if c.pick != .None {
		if row := chat_pick_row_at(app, gc, l, x, y); row > 0 {
			c.pick_sel = row - 1
			nav.chat_pick_accept(app)
		}
		return true
	}
	if mx, mw := chat_model_button(app, gc, g); mw > 0 && y >= g.status_y && y < g.status_y + gc.line_h && x >= mx && x < mx + mw {
		nav.chat_pick_open(app, .Model)
		return true
	}
	if i, remove := chat_chip_at(app, gc, l, x, y); i >= 0 {
		if remove {
			nav.chat_draft_remove(c, i)
		} else {
			sel := c.draft[i]
			nav.chat_open_link(app, {path = sel.path, line = sel.start_line, col = sel.start_col})
		}
		return true
	}
	switch c.tab {
	case .Chat:
		if pos := chat_pos_at(app, gc, l, x, y); pos >= 0 {
			if link, ok := nav.chat_link_at(c, pos); ok {
				nav.chat_open_link(app, link)
			} else if row, on := nav.chat_sel_row_at(c, pos); on {
				nav.chat_sel_toggle(c, row.item, row.sel) // the ▸ mark: its saved text
			}
		}
	case .Threads:
		if row := chat_thread_row_at(app, gc, l, x, y); row > 0 {
			c.threads_sel = row - 1
			nav.chat_threads_open(app)
		}
	}
	return true
}

// The wheel over the pane scrolls its transcript. True when it was over the pane.
chat_scroll_at :: proc(st: ^State, x, y: int, lines: f64) -> bool {
	if !in_chat_pane(st.layout, x, y) {
		return false
	}
	c := &st.app.chat
	if mouse.scroll_target != 4 {
		mouse.scroll_target = 4
		mouse.scroll_acc = 0
	}
	mouse.scroll_acc += lines
	if n := int(mouse.scroll_acc); n != 0 {
		mouse.scroll_acc -= f64(n)
		if c.tab == .Chat {
			nav.chat_scroll(c, n, len(c.rows))
		}
		st.dirty = true
	}
	return true
}

// The pointer over the pane: a hand over a link or a thread, an I-beam over the input.
// Returns the cursor (0 none of these).
chat_hover :: proc(st: ^State, x, y: int, inside: bool) -> int {
	app := &st.app
	gc := &st.r.gc
	l := st.layout
	row := 0
	cursor := 0
	on_model := false
	chip := -1
	if inside && in_chat_pane(l, x, y) {
		chip, _ = chat_chip_at(app, gc, l, x, y)
		g := chat_geom(app, gc, l)
		row = chat_pick_row_at(app, gc, l, x, y) if app.chat.pick != .None else chat_thread_row_at(app, gc, l, x, y)
		if mx, mw := chat_model_button(app, gc, g); app.chat.pick == .None && mw > 0 && y >= g.status_y && y < g.status_y + gc.line_h && x >= mx && x < mx + mw {
			on_model = true
		}
		switch {
		case row > 0 || on_model || chip >= 0:
			cursor = 3
		case y >= g.input_y:
			cursor = 1
		case y < gc.line_h:
			for tab in nav.Chat_Tab {
				if x >= g.tab_x[tab] && x < g.tab_x[tab] + g.tab_w[tab] {
					cursor = 3
				}
			}
		case:
			if pos := chat_pos_at(app, gc, l, x, y); pos >= 0 {
				if _, ok := nav.chat_link_at(&app.chat, pos); ok {
					cursor = 3
				}
			}
		}
	}
	if row != mouse.chat_row || on_model != mouse.chat_model || chip + 1 != mouse.chat_chip {
		mouse.chat_row = row
		mouse.chat_model = on_model
		mouse.chat_chip = chip + 1
		st.dirty = true
	}
	return cursor
}

// ---------------------------------------------------------------- keys

// The pane takes the keyboard: from the terminal and from an open list.
chat_take_keys :: proc(st: ^State) {
	terminal_keys(st, false)
	nav.prefix_clear(&st.app)
	for _ in 0 ..< 4 {
		if st.app.mode == .Changes || !nav.close_panel(&st.app) {
			break
		}
	}
	st.app.chat.keys = true
	st.dirty = true
}

// A key press while the pane has the keyboard.
chat_key_down :: proc(st: ^State, ev: ^NS.Event) {
	app := &st.app
	c := &app.chat
	st.dirty = true
	flags := ev->modifierFlags()
	code := ev->keyCode()
	chars := ev->charactersIgnoringModifiers()->odinString()
	cmd, ctrl, option, shift := .Command in flags, .Control in flags, .Option in flags, .Shift in flags
	if cmd {
		switch {
		case chars == "v" && !shift:
			if text, ok := clipboard_read(context.temp_allocator); ok {
				nav.chat_input_insert(c, text)
			}
			return
		case chars == "n" && !shift:
			nav.chat_new(app)
			c.tab = .Chat
			return
		case code == KEY_DELETE:
			from := c.cur
			for from > 0 && c.input[from - 1] != '\n' {
				from -= 1
			}
			remove_range(&c.input, from, c.cur)
			c.cur = from
			return
		case code == 123 || code == 124: // Cmd-Left, Cmd-Right: the line's start or end
			chat_line_edge(c, code == 124)
			return
		}
	}
	if cmd || (ctrl && shift) || (ctrl && code == KEY_GRAVE) {
		buf: [48]u8
		spec := global_spec(cmd, ctrl, option, shift, code, chars, buf[:])
		act := nav.global_action(spec)
		switch {
		case act == .None:
		case act == .Close:
			nav.chat_hide(app) // Cmd-W: closes the pane, as a panel
		case terminal_route(act) == .Navigator && act != .Chat_Toggle:
			c.keys = false
			run_global(st, act, ev->isARepeat())
		case:
			run_global(st, act, ev->isARepeat())
		}
		return
	}
	if ctrl {
		switch chars {
		case "c":
			nav.chat_cancel(app)
		case "l":
			nav.chat_pick_open(app, .Model)
		case "t":
			nav.chat_pick_open(app, .Thinking)
		case "e":
			nav.chat_sel_toggle_all(c)
		case "n", "p":
			if c.pick != .None {
				nav.chat_pick_move(c, 1 if chars == "n" else -1)
			}
		}
		return
	}
	if c.pick != .None {
		switch code {
		case 53:
			nav.chat_pick_close(c)
		case 36, 76:
			nav.chat_pick_accept(app)
		case 51:
			nav.chat_pick_backspace(c)
		case 125, 126:
			nav.chat_pick_move(c, 1 if code == 125 else -1)
		case 116, 121:
			nav.chat_pick_move(c, 10 if code == 121 else -10)
		case 48:
		case:
			for ch in ev->characters()->odinString() {
				if ch >= 32 && ch != 0x7f && !(ch >= 0xF700 && ch <= 0xF8FF) {
					buf, n := utf8.encode_rune(ch)
					nav.chat_pick_type(c, string(buf[:n]))
				}
			}
		}
		return
	}
	threads := c.tab == .Threads
	switch code {
	case 53: // Esc: the keyboard back to the code; the pane stays
		c.keys = false
	case 48: // Tab: the other tab
		c.tab = .Chat if threads else .Threads
		if c.tab == .Threads {
			nav.chat_refresh_threads(app)
		}
	case 36, 76:
		switch {
		case threads:
			nav.chat_threads_open(app)
		case shift || option:
			nav.chat_input_insert(c, "\n")
		case:
			nav.chat_send(app)
		}
	case 51:
		switch {
		case threads:
		case c.cur == 0 && len(c.draft) > 0:
			nav.chat_draft_remove(c, len(c.draft) - 1) // the last attachment
		case:
			nav.chat_input_backspace(c, option)
		}
	case 123, 124:
		if !threads {
			nav.chat_input_move(c, -1 if code == 123 else 1, option)
		}
	case 125, 126: // Down, Up
		if threads {
			nav.chat_threads_move(c, 1 if code == 125 else -1)
		} else {
			nav.chat_scroll(c, 3 if code == 125 else -3, len(c.rows))
		}
	case 116, 121: // PageUp, PageDown
		page := max(c.view_rows - 2, 1)
		nav.chat_scroll(c, page if code == 121 else -page, len(c.rows))
	case 115, 119: // Home, End
		nav.chat_scroll(c, -len(c.rows) if code == 115 else len(c.rows), len(c.rows))
	case:
		text := ev->characters()->odinString()
		if threads {
			switch text {
			case "j":
				nav.chat_threads_move(c, 1)
			case "k":
				nav.chat_threads_move(c, -1)
			case "n":
				nav.chat_new(app)
				c.tab = .Chat
			case "r":
				nav.chat_refresh_threads(app)
			}
			return
		}
		for ch in text {
			// Skip control characters, DEL, and AppKit function-key code points.
			if ch >= 32 && ch != 0x7f && !(ch >= 0xF700 && ch <= 0xF8FF) {
				buf, n := utf8.encode_rune(ch)
				nav.chat_input_insert(c, string(buf[:n]))
			}
		}
	}
}

@(private = "file")
chat_line_edge :: proc(c: ^nav.Chat, end: bool) {
	if end {
		for c.cur < len(c.input) && c.input[c.cur] != '\n' {
			c.cur += 1
		}
	} else {
		for c.cur > 0 && c.input[c.cur - 1] != '\n' {
			c.cur -= 1
		}
	}
}
