package main

import "core:fmt"
import "core:strings"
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
CHAT_BODY_MIN :: 2 // transcript rows the input leaves at least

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
	input_max:   int, // most rows the input may take (the transcript keeps two)
	split_y:     int, // the line over the input: drag it to set the input's height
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
	wrap := chat_wrap_cols(g)
	rows := nav.chat_wrap(c, wrap)
	last := max(len(rows) - g.body_rows, 0)
	switch {
	case c.follow:
		c.scroll = last
	case c.anchor_cols > 0 && c.anchor_cols != wrap:
		// The width changed: the row that holds the text shown first before.
		for row, i in rows {
			if row[1] > c.anchor || i == len(rows) - 1 {
				c.scroll = i
				break
			}
		}
	}
	if nav.chat_search_typing(c) && !(c.keys && c.vim == .Normal && c.focus == .Transcript && c.tab == .Chat && c.doc != nil) {
		nav.chat_search_cancel(c) // the transcript lost the keyboard while / was typed
	}
	if c.vim == .Normal && c.focus == .Transcript && c.keys && !nav.chat_search_typing(c) {
		nav.chat_trow_show(c) // while / is typed, the view shows the next match instead
	}
	c.scroll = clamp(c.scroll, 0, last)
	if c.scroll < len(rows) {
		c.anchor, c.anchor_cols = rows[c.scroll][0], wrap
	}
	// The input shows the cursor's row.
	irows := chat_input_rows(c, chat_input_cols(g))
	cur := chat_input_cursor_row(c, irows)
	if cur < c.input_scroll {
		c.input_scroll = cur
	} else if cur >= c.input_scroll + g.input_rows {
		c.input_scroll = cur - g.input_rows + 1
	}
	c.input_scroll = clamp(c.input_scroll, 0, max(len(irows) - g.input_rows, 0))
}

// Text cells per input row (after the › mark).
chat_input_cols :: proc(g: Chat_Geom) -> int {
	return max(g.cols - 2, 1)
}

// The input row that holds the cursor.
chat_input_cursor_row :: proc(c: ^nav.Chat, rows: [][2]int) -> int {
	for row, i in rows {
		if c.cur >= row[0] && c.cur <= row[1] && (c.cur < row[1] || i == len(rows) - 1 || rows[i + 1][0] > row[1]) {
			return i
		}
	}
	return max(len(rows) - 1, 0)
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
	bottom := l.text_h - lh / 4
	g.body_y = lh + lh / 4
	// The input's height: its text's rows (1 to 6), or the rows set by hand, never so
	// many that the transcript has fewer than two.
	g.input_max = max((bottom - lh / 4 - lh - g.body_y) / lh - CHAT_BODY_MIN, 1)
	auto := clamp(len(chat_input_rows(&app.chat, chat_input_cols(g))), 1, CHAT_INPUT_MAX_ROWS)
	g.input_rows = clamp(app.chat.input_set if app.chat.input_set > 0 else auto, 1, g.input_max)
	g.input_y = bottom - g.input_rows * lh - lh / 4
	g.split_y = g.input_y - lh / 8
	g.status_y = g.input_y - lh
	g.body_rows = max((g.status_y - g.body_y) / lh, 1)
	return
}

in_chat_pane :: proc(l: Layout, x, y: int) -> bool {
	return l.chat[2] > 0 && pane_in_rect(x, y, l.chat)
}

// The input's rows at `cols` cells: byte ranges. A line break ends a row; a chip is
// never split: one that does not fit starts the next row.
chat_input_rows :: proc(c: ^nav.Chat, cols: int) -> [][2]int {
	rows := make([dynamic][2]int, context.temp_allocator)
	text := c.input[:]
	w := max(cols, 1)
	p, start, col, k := 0, 0, 0, 0
	brk, brk_k := -1, 0 // after the row's last space, and the chips before it
	for p < len(text) {
		if text[p] == '\n' {
			append(&rows, [2]int{start, p})
			p += 1
			start, col, brk = p, 0, -1
			continue
		}
		ch, n := utf8.decode_rune(text[p:])
		cells := 1
		chip := ch == nav.SEL_CHIP_RUNE && k < len(c.draft)
		if chip {
			cells = nav.code_sel_chip_cells(c.draft[k])
		}
		if col > 0 && col + cells > w {
			if ch != ' ' && brk > start {
				// Back to the last space: the word goes to the next row whole.
				append(&rows, [2]int{start, brk})
				start, p, k, col, brk = brk, brk, brk_k, 0, -1
				continue
			}
			append(&rows, [2]int{start, p})
			start, col, brk = p, 0, -1
		}
		if chip {
			k += 1
			brk, brk_k = p + max(n, 1), k // a chip ends a word too
		}
		col += cells
		p += max(n, 1)
		if ch == ' ' {
			brk, brk_k = p, k
		}
	}
	append(&rows, [2]int{start, len(text)})
	return rows[:]
}

build_chat_pane :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	g := chat_geom(app, gc, l)
	defer build_chat_refs(r, app, g) // the @ list, over the transcript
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
	case c.peek > 0 && c.peek <= len(c.draft):
		build_chat_peek(r, app, g)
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
	case nav.chat_search_typing(c):
		status, color = nav.chat_search_status(c), C_ACCENT // the / query, typed here
	case len(c.refused) > 0 && c.tab == .Chat:
		status, color = fmt.tprintf("read-only here: %s", c.refused), C_DIM
	case len(status) == 0 && c.working:
		status, color = "ZDX is working… (Ctrl-C stops)", C_ACCENT
	case len(status) == 0 && c.tab == .Threads && len(nav.chat_threads_status(c)) > 0:
		status = nav.chat_threads_status(c)
	case c.peek > 0 && c.peek <= len(c.draft):
		status, color = "Ctrl-G opens it in the code · Up/Down scroll · Esc back to the message", C_ACCENT
	case !c.status_bad && len(nav.chat_link_hint(c)) > 0:
		// The transcript cursor on a table link: its target, in place of the keys (after
		// a search's match count).
		hint := nav.chat_link_hint(c)
		status, color = fmt.tprintf("%s  %s", status, hint) if len(status) > 0 else hint, C_ACCENT
	case len(status) == 0 && c.keys && c.vim == .Normal && c.focus == .Transcript && c.tvis != .None:
		status = "move to select · y copy · Esc cancel · ⇧Tab message"
	case len(status) == 0 && c.keys && c.vim == .Normal && c.focus == .Transcript:
		status = "hjkl w b e move · / find · v select · Enter open · yy copy · ⇧Tab message · Esc code"
	case len(status) == 0 && c.keys && c.vim == .Normal && c.dvis != .None:
		status = "move to select · y copy · d delete · c change · Cmd-C clipboard · Esc cancel"
	case len(status) == 0 && c.keys && c.vim == .Normal:
		status = "i/a type · hjkl w b e f move · v select · d c y x p edit · u undo · ⇧Tab read · Esc code"
	case len(status) == 0 && c.keys && len(c.draft) > 0:
		status = "Enter sends · on a chip: Ctrl-E its code, Ctrl-G open · Esc Normal mode"
	case len(status) == 0 && c.keys:
		status = "Enter sends · Esc Normal mode · ⇧Tab read · Ctrl-L model · Tab threads"
	}
	sx := g.text_x
	if c.keys && c.tab == .Chat && c.pick == .None {
		// The mode, first: NORMAL (in the transcript: VIEW, or VISUAL with a selection)
		// or INSERT.
		vis := c.tvis if c.focus == .Transcript else c.dvis
		tag := "INSERT" if c.vim == .Insert else "VISUAL" if vis == .Char else "V-LINE" if vis == .Line else "VIEW" if c.focus == .Transcript else "NORMAL"
		tw := (utf8.rune_count(tag) + 2) * cw
		push_rect(r, sx, g.status_y + lh / 10, tw, lh - lh / 5, C_ACCENT if c.vim == .Normal else C_SELECT)
		push_str(r, tag, sx + cw, g.status_y, C_BG if c.vim == .Normal else C_FG)
		sx += tw + cw
		cols = max(cols - (tw + cw) / cw, 0)
	}
	push_clipped(r, status, sx, g.status_y, color, cols)
	if c.pick != .None && c.keys {
		// The filter is typed here: its cursor.
		push_caret(r, g.text_x + min(utf8.rune_count(status), cols - 1) * cw, g.status_y, cw, lh)
	}
	if nav.chat_search_typing(c) && c.keys {
		q := 1 + utf8.rune_count(string(c.search.input[:])) // "/" and the query
		push_caret(r, sx + min(q, max(cols - 1, 0)) * cw, g.status_y, cw, lh)
	}
	// The message's cursor: a bar in Insert mode, a block on its character in Normal
	// mode; none while the transcript has the cursor.
	typing := c.keys && c.pick == .None && c.focus == .Draft
	block := c.vim == .Normal

	// The line over the input (drag it to set the input's height), then the input:
	// text, and each chip as its file's name and lines on a tinted box.
	split := C_SELECT if mouse.on_chat_split || mouse.drag == .Chat_Split else C_BORDER
	push_rect(r, g.x + pane_edge(gc), g.split_y, g.w - pane_edge(gc), max(1, cw / 8), split)
	push_str(r, "›", g.text_x, g.input_y, C_ACCENT if c.keys else C_DIM)
	ix := g.text_x + 2 * cw
	rows := chat_input_rows(c, chat_input_cols(g))
	cur_row := chat_input_cursor_row(c, rows)
	first := c.input_scroll
	if len(c.input) == 0 && !c.keys {
		push_str(r, "Message ZDX (Cmd-L)", ix, g.input_y, C_DIM)
	}
	caret := max(2, cw / 6)
	sel_lo, sel_hi, has_sel := 0, 0, false
	if typing {
		sel_lo, sel_hi, has_sel = nav.chat_dselection(c)
	}
	for i in first ..< min(first + g.input_rows, len(rows)) {
		y := g.input_y + (i - first) * lh
		row := rows[i]
		col := 0
		k := nav.chat_chips_before(c, row[0])
		for p := row[0]; p < row[1]; {
			ch, n := utf8.decode_rune(c.input[p:row[1]])
			at_cur := typing && p == c.cur
			x := ix + col * cw
			if has_sel && p >= sel_lo && p < sel_hi {
				cells := nav.code_sel_chip_cells(c.draft[k]) if ch == nav.SEL_CHIP_RUNE && k < len(c.draft) else 1
				push_rect(r, x, y, cells * cw, lh, C_VISUAL)
			}
			if ch == nav.SEL_CHIP_RUNE && k < len(c.draft) {
				label := nav.code_sel_chip(c.draft[k])
				cells := nav.code_sel_chip_cells(c.draft[k])
				on := typing && (nav.chat_chip_at_cursor(c) == k || (has_sel && p >= sel_lo && p < sel_hi))
				hover := mouse.chat_chip == k + 1
				push_rect(r, x + cw / 4, y + lh / 10, cells * cw - cw / 2, lh - lh / 5, C_SELECT if on else (C_TREE_HOVER if hover else C_SELECT_DIM))
				push_clipped(r, label, x + cw, y, KIND_COLOR[.Link], max(chat_input_cols(g) - col - 1, 1))
				if at_cur && !block {
					push_caret(r, x, y, caret, lh) // before the chip
				}
				col += cells
				k += 1
			} else {
				if at_cur && block {
					push_rect(r, x, y, cw, lh, C_CURSOR)
				} else if at_cur {
					push_caret(r, x, y, caret, lh)
				}
				if ch != ' ' {
					push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, x, y, C_BG if at_cur && block else C_FG)
				}
				col += 1
			}
			p += max(n, 1)
		}
		// A selected line break: one cell after the row's text.
		if has_sel && row[1] < len(c.input) && c.input[row[1]] == '\n' && row[1] >= sel_lo && row[1] < sel_hi {
			push_rect(r, ix + col * cw, y, cw, lh, C_VISUAL)
		}
		if typing && i == cur_row && c.cur == row[1] && (c.cur == len(c.input) || c.input[c.cur] == '\n') {
			if block {
				push_rect(r, ix + col * cw, y, cw, lh, C_CURSOR)
			} else {
				push_caret(r, ix + col * cw, y, caret, lh)
			}
		}
	}
}

// The saved text of the draft chip at the cursor (Ctrl-E), in place of the transcript.
@(private = "file")
build_chat_peek :: proc(r: ^Renderer, app: ^nav.App, g: Chat_Geom) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	sel := c.draft[c.peek - 1]
	push_clipped(r, fmt.tprintf("▾ %s", nav.code_sel_ref(sel)), g.text_x, g.body_y, KIND_COLOR[.Link], g.cols)
	push_clipped(r, "the code as it was taken", g.text_x, g.body_y + lh, C_DIM, g.cols)
	top := g.body_y + 2 * lh + lh / 4
	visible := max(g.body_rows - 3, 1)
	lines := strings.split_lines(strings.trim_suffix(sel.text, "\n"), context.temp_allocator)
	c.peek_scroll = clamp(c.peek_scroll, 0, max(len(lines) - visible, 0))
	for i in c.peek_scroll ..< min(c.peek_scroll + visible, len(lines)) {
		y := top + (i - c.peek_scroll) * lh
		push_rect(r, g.text_x - cw / 2, y, (g.cols + 1) * cw, lh, C_CURLINE)
		col := 0
		for ch in lines[i] {
			cells := nav.TAB_WIDTH - col % nav.TAB_WIDTH if ch == '\t' else 1
			if col >= g.cols {
				break
			}
			if ch != ' ' && ch != '\t' && ch != '\r' {
				push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, g.text_x + col * cw, y, C_FG)
			}
			col += cells
		}
	}
	if len(lines) > visible {
		push_clipped(r, fmt.tprintf("lines %d-%d of %d", c.peek_scroll + 1, min(c.peek_scroll + visible, len(lines)), len(lines)), g.text_x, top + visible * lh, C_DIM, g.cols)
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
	trow := nav.chat_trow(c) if c.keys && c.vim == .Normal && c.focus == .Transcript else -1
	sel_lo, sel_hi, has_sel := 0, 0, false
	if trow >= 0 {
		sel_lo, sel_hi, has_sel = nav.chat_tselection(c)
	}
	// The file references, for the tables' cells (prose draws them below).
	ref_links := make([][2]int, len(c.links), context.temp_allocator)
	for l, k in c.links {
		ref_links[k] = {l.start, l.end}
	}
	// The / matches (all of the transcript, found once per query) and, while it is
	// typed, the labels on the matches shown.
	hits := nav.chat_search_hits(c)
	labels := nav.chat_search_labels(c)
	label_at := make([]nav.Search_Label, len(labels), context.temp_allocator)
	for l, k in labels {
		label_at[k] = {nav.chat_search_label_at(c, l), l.ch}
	}
	hi := 0 // the first match that may be on the rows drawn
	for i in c.scroll ..< min(c.scroll + g.body_rows, len(rows)) {
		row := rows[i]
		y := g.body_y + (i - c.scroll) * lh
		kind := nav.chat_line_kind(c, row[0])
		if i == trow {
			// The transcript's cursor row (Normal mode, k from the message).
			push_rect(r, g.x + pane_edge(gc), y, g.w - pane_edge(gc), lh, C_CURLINE)
			push_rect(r, g.x + pane_edge(gc), y, max(2, cw / 5), lh, C_ACCENT)
		}
		if t, k, is_table := nav.chat_row_table(c, i); is_table {
			// A pipe table's row, drawn as the code draws a Markdown file's tables.
			m := Md_Marks {
				cursor  = c.tpos if i == trow else -1,
				links   = ref_links,
				matches = hits,
				labels  = label_at,
			}
			if has_sel {
				m.sel = {sel_lo, sel_hi}
			}
			th := Md_Theme{C_CHAT_USER if kind == .User else C_FG, KIND_COLOR[.Heading], C_DIM}
			draw_md_table_row(r, t, k, g.text_x + 2 * cw, y, th, m)
			continue
		}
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
		mark, name: [2]int
		if kind == .Tool {
			mark, name = nav.chat_tool_head(c, row[0])
		}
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
				// The outcome mark, then the tool's name, then what it worked on. By
				// place in the whole line: a wrapped row of the summary keeps its color.
				switch {
				case p >= mark[0] && p < mark[1] && ch == '✓':
					color = C_ADD
				case p >= mark[0] && p < mark[1] && ch == '✗':
					color = C_ERROR
				case p >= name[0] && p < name[1]:
					color = KIND_COLOR[.Function]
				}
			}
			for hi < len(hits) && hits[hi][1] <= p {
				hi += 1
			}
			if hi < len(hits) && p >= hits[hi][0] {
				push_rect(r, x, y, cells * cw, lh, C_MATCH)
			}
			if has_sel && p >= sel_lo && p < sel_hi {
				push_rect(r, x, y, cells * cw, lh, C_VISUAL)
			}
			is_cursor := i == trow && p == c.tpos
			if is_cursor {
				push_rect(r, x, y, cw, lh, C_CURSOR)
			}
			for li < len(c.links) && c.links[li].end <= p {
				li += 1
			}
			if li < len(c.links) && p >= c.links[li].start {
				color = KIND_COLOR[.Link]
				push_rect(r, x, y + lh - max(1, lh / 14) - lh / 10, cells * cw, max(1, lh / 14), KIND_COLOR[.Link])
			}
			label: rune
			for l in label_at {
				if l.pos == p {
					label = l.ch
				}
			}
			if label != 0 {
				// A / label: the letter that goes to this match.
				push_rect(r, x, y, cw, lh, C_LABEL)
				push_rune(r, label, x, y, C_BG)
			} else if ch != ' ' && ch != '\t' {
				push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, x, y, C_BG if is_cursor else color)
			}
			col += cells
			p += max(n, 1)
		}
		// The byte after the row when no row starts there: a line break, or the space
		// where the row wraps. Selected, it shows as one cell; the cursor may be on it.
		if row[1] < len(d.text) && !(i + 1 < len(rows) && rows[i + 1][0] == row[1]) {
			x := x0 + col * cw
			if has_sel && row[1] >= sel_lo && row[1] < sel_hi {
				push_rect(r, x, y, cw, lh, C_VISUAL)
			}
			if i == trow && c.tpos == row[1] {
				push_rect(r, x, y, cw, lh, C_CURSOR)
			}
		}
	}
}

@(private = "file")
build_chat_threads :: proc(r: ^Renderer, app: ^nav.App, g: Chat_Geom) {
	gc := &r.gc
	c := &app.chat
	cw, lh := gc.cell_w, gc.line_h
	y := g.body_y
	today := nav.date_today(app)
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
		date := nav.date_relative(t.day, today)
		if len(date) == 0 {
			date = t.modified
			if len(date) >= 16 {
				date = fmt.tprintf("%s %s", date[:10], date[11:16])
			}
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
	if t, k, is_table := nav.chat_row_table(c, i); is_table {
		return nav.md_table_hit(t, k, want)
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

// The input at a point: the draft chip under it (-1 none) and the byte the cursor
// goes to there; ok is false outside the input.
chat_input_at :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout, x, y: int) -> (chip, pos: int, ok: bool) {
	c := &app.chat
	if !in_chat_pane(l, x, y) || c.tab != .Chat || c.pick != .None {
		return -1, 0, false
	}
	g := chat_geom(app, gc, l)
	if y < g.input_y || y >= g.input_y + g.input_rows * gc.line_h {
		return -1, 0, false
	}
	rows := chat_input_rows(c, chat_input_cols(g))
	i := c.input_scroll + (y - g.input_y) / gc.line_h
	if i >= len(rows) {
		return -1, len(c.input), true
	}
	row := rows[i]
	want := (x - g.text_x - 2 * gc.cell_w) / gc.cell_w
	col := 0
	k := nav.chat_chips_before(c, row[0])
	for p := row[0]; p < row[1]; {
		ch, n := utf8.decode_rune(c.input[p:row[1]])
		cells := 1
		if ch == nav.SEL_CHIP_RUNE && k < len(c.draft) {
			cells = nav.code_sel_chip_cells(c.draft[k])
			if want >= col && want < col + cells {
				return k, p, true
			}
			k += 1
		}
		if want < col + (cells + 1) / 2 {
			return -1, p, true
		}
		col += cells
		p += max(n, 1)
	}
	return -1, row[1], true
}

// On the line over the input (a little either side of it).
on_chat_split :: proc(st: ^State, x, y: int) -> bool {
	app := &st.app
	if !in_chat_pane(st.layout, x, y) || app.chat.tab != .Chat {
		return false
	}
	g := chat_geom(app, &st.r.gc, st.layout)
	slop := divider_slop(&st.r.gc)
	return y >= g.split_y - slop / 2 && y <= g.split_y + slop / 2 && x > g.x + pane_edge(&st.r.gc) * 4
}

// Dragging the line over the input to `y`: the input's height by hand.
chat_split_drag :: proc(st: ^State, y: int) {
	app := &st.app
	gc := &st.r.gc
	g := chat_geom(app, gc, st.layout)
	bottom := st.layout.text_h - gc.line_h / 4
	rows := clamp((bottom - gc.line_h / 4 - y + gc.line_h / 2) / gc.line_h, 1, g.input_max)
	if rows != app.chat.input_set {
		app.chat.input_set = rows
		st.dirty = true
	}
}

// Option-Up / Option-Down: the input one row taller or shorter (from its height now);
// Option-0: its height by its text again.
chat_input_resize :: proc(st: ^State, delta: int) {
	app := &st.app
	c := &app.chat
	g := chat_geom(app, &st.r.gc, st.layout)
	if delta == 0 {
		c.input_set = 0
		nav.chat_set_status(c, "input height: by its text", false)
		return
	}
	c.input_set = clamp(g.input_rows + delta, 1, g.input_max)
	nav.chat_set_status(c, fmt.tprintf("input height: %d %s (Option-0: by its text)", c.input_set, "row" if c.input_set == 1 else "rows"), false)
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
	if on_chat_split(st, x, y) {
		if clicks >= 2 {
			c.input_set = 0 // a double click: the height by the text again
		} else {
			mouse.drag = .Chat_Split
		}
		return true
	}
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
	if chip, pos, on := chat_input_at(app, gc, l, x, y); on {
		c.peek = 0
		nav.chat_insert_mode(c) // a click in the input: Insert mode there
		if chip >= 0 {
			sel := c.draft[chip]
			c.cur = pos + len(nav.SEL_CHIP) // after it, as Cmd-L leaves it
			nav.chat_open_link(app, {path = sel.path, line = sel.start_line, col = sel.start_col})
		} else {
			c.cur = pos
		}
		return true
	}
	switch c.tab {
	case .Chat:
		if pos := chat_pos_at(app, gc, l, x, y); pos >= 0 {
			if _, dest, is_md := nav.chat_md_link_at(c, pos); is_md {
				nav.chat_open_md_link(app, dest) // a table link's label
			} else if link, ok := nav.chat_link_at(c, pos); ok {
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
	split := inside && on_chat_split(st, x, y)
	if split != mouse.on_chat_split {
		mouse.on_chat_split = split
		st.dirty = true
	}
	if inside && in_chat_pane(l, x, y) {
		chip, _, _ = chat_input_at(app, gc, l, x, y)
		g := chat_geom(app, gc, l)
		row = chat_pick_row_at(app, gc, l, x, y) if app.chat.pick != .None else chat_thread_row_at(app, gc, l, x, y)
		if mx, mw := chat_model_button(app, gc, g); app.chat.pick == .None && mw > 0 && y >= g.status_y && y < g.status_y + gc.line_h && x >= mx && x < mx + mw {
			on_model = true
		}
		switch {
		case split || mouse.drag == .Chat_Split:
			cursor = 4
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
				_, _, on_md := nav.chat_md_link_at(&app.chat, pos)
				if _, ok := nav.chat_link_at(&app.chat, pos); ok || on_md {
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
			nav.chat_input_remove(c, from, c.cur) // chips in it go too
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
		case act == .Copy && c.focus == .Transcript && c.vim == .Normal && c.tvis != .None:
			nav.chat_tcopy(app) // the transcript's selection
		case act == .Copy && c.focus == .Draft && c.vim == .Normal && c.dvis != .None:
			nav.chat_dcopy(app) // the message's selection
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
	if c.peek > 0 && !(ctrl && (chars == "e" || chars == "g")) {
		// The chip's code shows: Esc and the scroll keys stay on it; others go back to
		// the message first.
		switch code {
		case 53:
			c.peek = 0
			return
		case 125, 126:
			c.peek_scroll += 3 if code == 125 else -3
			return
		case 116, 121:
			c.peek_scroll += max(c.view_rows - 4, 1) * (1 if code == 121 else -1)
			return
		}
		c.peek = 0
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
			c.peek_scroll = 0
			nav.chat_peek_toggle(c) // on a chip: its code; else the thread's code
		case "g":
			nav.chat_open_chip(app)
		case "r", "d", "u":
			if c.vim == .Normal && c.tab == .Chat && c.pick == .None {
				nav.chat_vim_ctrl(app, rune(chars[0])) // redo; half a page
			}
		case "n", "p":
			if c.pick != .None {
				nav.chat_pick_move(c, 1 if chars == "n" else -1)
			} else if c.refs.open {
				nav.ref_picker_move(&c.refs, 1 if chars == "n" else -1)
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
	if nav.chat_search_typing(c) {
		// The transcript's / input (navcore/chat_search.odin): it takes Esc, Enter,
		// Backspace, and text; other keys do nothing while it is typed.
		switch code {
		case 53:
			nav.chat_vim_key(app, nav.Key.Escape)
		case 36, 76:
			nav.chat_vim_key(app, nav.Key.Enter)
		case 51:
			nav.chat_vim_key(app, nav.Key.Backspace)
		case 48, 123, 124, 125, 126, 116, 121:
		case:
			for ch in ev->characters()->odinString() {
				if ch >= 32 && ch != 0x7f && !(ch >= 0xF700 && ch <= 0xF8FF) {
					nav.chat_vim_key(app, ch)
				}
			}
		}
		return
	}
	if code == 48 && shift {
		// Shift-Tab: the message and the transcript take turns (plain Tab: Threads).
		if c.tab == .Chat {
			nav.chat_view_toggle(app)
		}
		return
	}
	threads := c.tab == .Threads
	if !threads && c.vim == .Normal {
		// Normal mode (chat_vim.odin); Tab and the input's height as in Insert mode.
		switch {
		case option && (code == 125 || code == 126):
			chat_input_resize(st, 1 if code == 126 else -1)
		case option && code == 29:
			chat_input_resize(st, 0)
		case code == 48:
			c.tab = .Threads
			nav.chat_refresh_threads(app)
		case code == 53:
			nav.chat_vim_key(app, nav.Key.Escape)
		case code == 36 || code == 76:
			nav.chat_vim_key(app, nav.Key.Enter)
		case code == 51:
			nav.chat_vim_key(app, nav.Key.Backspace)
		case code == 123 || code == 124 || code == 125 || code == 126:
			arrows := [4]nav.Key{.Left, .Right, .Down, .Up}
			nav.chat_vim_key(app, arrows[code - 123])
		case code == 116 || code == 121:
			nav.chat_vim_ctrl(app, 'u' if code == 116 else 'd')
		case:
			for ch in ev->characters()->odinString() {
				if ch >= 32 && ch != 0x7f && !(ch >= 0xF700 && ch <= 0xF8FF) {
					nav.chat_vim_key(app, ch)
				}
			}
		}
		return
	}
	if c.refs.open && !threads && c.vim == .Insert {
		// The @ list (navcore/refs.odin): it takes its keys; typing goes on in the
		// message and filters it.
		switch code {
		case 53: // Esc: the list closes, the @ stays as text
			nav.ref_picker_close(&c.refs)
			return
		case 36, 76, 48: // Enter, Tab: the reference goes in
			nav.chat_ref_pick(app)
			return
		case 125, 126:
			nav.ref_picker_move(&c.refs, 1 if code == 125 else -1)
			return
		}
	}
	defer if !threads {
		nav.chat_ref_sync(app) // the list follows the text and the cursor
	}
	switch code {
	case 53: // Esc: in the message, Normal mode; in the Threads tab, the code
		if threads {
			c.keys = false
		} else {
			nav.chat_normal_mode(c)
		}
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
		if !threads {
			nav.chat_input_backspace(c, option) // a chip goes at once
		}
	case 117: // Delete (fn-Backspace)
		if !threads {
			nav.chat_input_delete(c, option)
		}
	case 123, 124:
		if !threads {
			nav.chat_input_move(c, -1 if code == 123 else 1, option)
		}
	case 125, 126: // Down, Up; with Option the input's height
		if option && !threads {
			chat_input_resize(st, 1 if code == 126 else -1)
			return
		}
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
		if option && code == 29 && !threads { // Option-0: the input's height by its text
			chat_input_resize(st, 0)
			return
		}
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
				at := c.cur
				nav.chat_input_insert(c, string(buf[:n]))
				if ch == '@' {
					nav.chat_ref_typed(app, at) // at a word's start: the @ list
				}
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
