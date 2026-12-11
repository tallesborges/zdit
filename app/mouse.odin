package main

import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Mouse and trackpad input. Events come from the main loop (mouse_event), in window
// points; hit tests use the frame's Layout, in device pixels. Hover only redraws when
// what is under the pointer changes, so moving the pointer costs no frames otherwise.

Drag :: enum u8 {
	None,
	Divider, // resizing the folder tree
	Pane_Divider, // resizing the Git sidebar (its left edge)
	Chat_Divider, // resizing the chat pane (its left edge)
	Chat_Split, // resizing the chat pane's input (the line over it)
	Code, // selecting text
	Bar, // moving a scroll bar thumb (drag_bar)
}

Mouse :: struct {
	drag:          Drag,
	tree_row:      int, // tree row under the pointer plus one; 0 when none
	on_button:     bool, // over the "ignored" button in the sidebar header
	on_divider:    bool,
	on_pane_divider: bool, // over the Git sidebar's left edge
	on_chat_divider: bool, // over the chat pane's left edge
	chat_row:      int, // the chat pane's Threads or picker row under the pointer plus one; 0 when none
	chat_model:    bool, // over the chat pane's model label
	chat_chip:     int, // the chat input's chip under the pointer plus one; 0 when none
	on_chat_split: bool, // over the line over the chat input
	on_sidebar:    bool, // over the sidebar button in the status bar (chrome.odin)
	on_terminal:   bool, // over the terminal button, right of it
	on_chat_button: bool, // over the ZDX chat button, left of the Git button
	on_bar:        Bar_Kind, // scroll bar under the pointer (scrollbar.odin)
	project_row:   int, // the project list's row under the pointer plus one; 0 when none
	drag_bar:      Bar_Kind, // scroll bar being dragged
	grab:          int, // pointer offset inside the dragged thumb, in pixels
	scroll_acc_x:  f64, // scrolled columns not applied yet
	swallow:       bool, // a panel row was accepted: ignore the rest of that double click
	middle_tab:    ^nav.Document, // tab under the middle button when it went down (compared only)
	on_tab_part:   Tab_Part, // part of the tab strip under the pointer (tabs.odin)
	on_tab:        int, // with .Tab: the tab plus one
	scroll_acc:    f64, // scrolled lines not applied yet (trackpads scroll by pixels)
	scroll_target: int, // 1: tree, 2: code
	cursor:        int, // 0: arrow, 1: I-beam, 2: resize, 3: hand, 4: resize up-down; the one last set
	events:        int, // mouse events handled, except drags (for --selftest-mouse)
}

@(thread_local) // main thread only; tests drive it from several threads
mouse: Mouse

@(objc_class = "NSTrackingArea")
Tracking_Area :: struct {
	using _: NS.Object,
}

// Asks AppKit for pointer moves and exits over the content view (key window only).
mouse_init :: proc(st: ^State) {
	MOUSE_ENTERED_AND_EXITED :: 0x01
	MOUSE_MOVED :: 0x02
	ACTIVE_IN_KEY_WINDOW :: 0x20
	IN_VISIBLE_RECT :: 0x200
	opts := NS.UInteger(MOUSE_ENTERED_AND_EXITED | MOUSE_MOVED | ACTIVE_IN_KEY_WINDOW | IN_VISIBLE_RECT)
	area := msgSend(^Tracking_Area, Tracking_Area, "alloc")
	area = msgSend(^Tracking_Area, area, "initWithRect:options:owner:userInfo:", NS.Rect{}, opts, st.view, NS.id(nil))
	msgSend(nil, st.view, "addTrackingArea:", area)
}

// Pointer position in device pixels from the top-left of the content view.
@(private = "file")
mouse_pos :: proc(st: ^State, ev: ^NS.Event) -> (x, y: int, inside: bool) {
	loc := ev->locationInWindow()
	if ev->window() != st.window {
		loc = msgSend(NS.Point, st.window, "convertPointFromScreen:", loc) // no window: screen points
	}
	p := msgSend(NS.Point, st.view, "convertPoint:fromView:", loc, NS.id(nil))
	b := st.view->bounds()
	fx := f64(p.x) * st.scale
	fy := (f64(b.size.height) - f64(p.y)) * st.scale
	x, y = int(fx), int(fy)
	inside = fx >= 0 && fy >= 0 && x < st.px_w && y < st.px_h
	return
}

// Handles mouse events for the content view. The caller still passes every event to
// AppKit (window activation, title bar).
mouse_event :: proc(st: ^State, ev: ^NS.Event) {
	#partial switch ev->type() {
	case .LeftMouseDown, .LeftMouseUp, .MouseMoved, .MouseExited, .ScrollWheel:
		mouse.events += 1 // not drags: AppKit coalesces them
	}
	if st.app.projects.open {
		// The project list is over everything: a click on a row opens it, elsewhere in
		// the view closes the list. A click in the title bar is left to the switcher
		// (again: closes it). The wheel and other buttons do nothing while it is open.
		#partial switch ev->type() {
		case .LeftMouseDown:
			if x, y, inside := mouse_pos(st, ev); inside {
				projects_click(st, x, y)
			}
			return
		case .MouseMoved:
			x, y, inside := mouse_pos(st, ev)
			projects_hover(st, x, y, inside)
			return
		case .OtherMouseDown, .OtherMouseUp, .LeftMouseDragged, .ScrollWheel:
			return
		}
	}
	if st.app.keys.open {
		// The Cmd-/ list is over everything: a click closes it and does nothing else; the
		// wheel and other buttons are ignored while it is open. In the Cmd-P palette a
		// click on a command runs it (as Enter), and a click outside closes it (as Esc).
		#partial switch ev->type() {
		case .LeftMouseDown:
			if st.app.keys.run {
				x, y, _ := mouse_pos(st, ev)
				palette_click(st, x, y)
				return
			}
			nav.keys_close(&st.app)
			st.dirty = true
			return
		case .OtherMouseDown, .OtherMouseUp, .LeftMouseDragged, .ScrollWheel:
			return
		}
	}
	#partial switch ev->type() {
	case .LeftMouseDown:
		x, y, inside := mouse_pos(st, ev)
		if inside {
			mouse_down(st, x, y, int(ev->clickCount()), .Shift in ev->modifierFlags())
		}
	case .OtherMouseDown, .OtherMouseUp:
		x, y, inside := mouse_pos(st, ev)
		mouse_other(st, x, y, int(ev->buttonNumber()), ev->type() == .OtherMouseDown, inside)
	case .LeftMouseDragged:
		x, y, _ := mouse_pos(st, ev)
		mouse_dragged(st, x, y)
	case .LeftMouseUp:
		if mouse.drag == .Bar {
			st.dirty = true
		}
		mouse.drag = .None
		mouse.drag_bar = .None
		x, y, inside := mouse_pos(st, ev)
		mouse_hover(st, x, y, inside)
	case .MouseMoved:
		x, y, inside := mouse_pos(st, ev)
		mouse_hover(st, x, y, inside)
	case .MouseExited:
		mouse_hover(st, -1, -1, false)
	case .ScrollWheel:
		x, y, inside := mouse_pos(st, ev)
		if inside {
			dy := f64(ev->scrollingDeltaY())
			dx := f64(ev->scrollingDeltaX())
			if !ev->hasPreciseScrollingDeltas() {
				dy *= 3 // a mouse wheel notch: about one line, or three columns
				dx *= 3
				if .Shift in ev->modifierFlags() && dx == 0 {
					dx, dy = dy, 0 // Shift-wheel scrolls sideways
				}
			} else {
				dy = dy * st.scale / f64(st.r.gc.line_h) // points to lines
				dx = dx * st.scale / f64(st.r.gc.cell_w) // points to columns
			}
			// One axis per event, so a vertical swipe does not drift sideways.
			if abs(dx) > abs(dy) {
				dy = 0
			} else {
				dx = 0
			}
			mouse_scroll(st, x, y, -dy, -dx)
			mouse_hover(st, x, y, inside)
		}
	}
}

@(private = "file")
in_rect :: proc(x, y: int, r: [4]int) -> bool {
	return x >= r[0] && y >= r[1] && x < r[0] + r[2] && y < r[1] + r[3]
}

@(private = "file")
on_divider :: proc(st: ^State, x, y: int) -> bool {
	l := &st.layout
	slop := divider_slop(&st.r.gc)
	return l.side_w > 0 && y < l.text_h && x >= l.side_w - slop && x <= l.side_w + slop / 2
}

// The Git sidebar's left edge, as the tree's right edge: a little either side of it. Not
// over the code's scroll bar next to it, nor while a list or the / input has the
// keyboard over it.
@(private = "file")
on_pane_divider :: proc(st: ^State, x, y: int) -> bool {
	l := &st.layout
	if l.pane[2] == 0 || y < 0 || y >= l.text_h || panel_open(&st.app) {
		return false
	}
	slop := divider_slop(&st.r.gc)
	edge := l.pane[0]
	if x < edge - slop / 2 || x > edge + slop {
		return false
	}
	if x < edge {
		if kind, _ := bar_at(st, x, y); kind != .None {
			return false
		}
		if y < l.text_y {
			return false // the tab strip's end
		}
	}
	return true
}

// The tree row at a point, or -1.
@(private = "file")
tree_row_at :: proc(st: ^State, x, y: int) -> int {
	l := &st.layout
	lh := st.r.gc.line_h
	if l.side_w == 0 || x >= l.side_w || y < lh || y >= l.text_h {
		return -1
	}
	t := &st.app.tree
	row := t.scroll + y / lh - 1
	if row - t.scroll >= st.app.tree_rows || row >= len(t.rows) {
		return -1
	}
	return row
}

// Byte offset in the document at a point in the code area; y is clamped to it.
@(private = "file")
code_pos :: proc(st: ^State, x, y: int) -> int {
	l := &st.layout
	gc := &st.r.gc
	app := &st.app
	line := nav.reader_line_at(app, max(y - l.text_y, 0) / gc.line_h) // a row of the inline diff: the line below it
	if fx, ok := diff_full_row_x(gc, l^, app, line); ok {
		return nav.code_offset(app, line, max(x - fx, 0) / gc.cell_w) // a Split row across both halves, drawn unscrolled
	}
	col := app.view.left + max(x - code_text_x(l, x), 0) / gc.cell_w // a Split diff view: either half
	return nav.code_offset(app, line, col)
}

@(private = "file")
panel_open :: proc(app: ^nav.App) -> bool {
	#partial switch app.mode {
	case .Picker, .Grep, .Symbols, .Locations, .Project_Symbols, .Project_Uses:
		return true
	}
	return false
}

@(private) // package: app tests drive it without a window
mouse_down :: proc(st: ^State, x, y, clicks: int, shift: bool) {
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	if clicks > 1 && mouse.swallow {
		return // the panel closed on the first click; the second must not select text
	}
	mouse.swallow = false
	if bx, by, bw, bh := sidebar_button(app, gc, l^); bw > 0 && in_rect(x, y, {bx, by, bw, bh}) {
		sidebar_button_press(st) // as Cmd-B, from any mode
		return
	}
	if bx, by, bw, bh := terminal_button(app, gc, l^); bw > 0 && in_rect(x, y, {bx, by, bw, bh}) {
		terminal_button_press(st) // as Cmd-J, from any mode
		return
	}
	if bx, by, bw, bh := chat_button(app, gc, l^); bw > 0 && in_rect(x, y, {bx, by, bw, bh}) {
		chat_button_press(st) // as Cmd-L without a selection, from any mode
		return
	}
	if on_chat_divider(st, x, y) {
		mouse.drag = .Chat_Divider
		st.dirty = true
		return
	}
	if chat_mouse_down(st, x, y, clicks) {
		return
	}
	if on_pane_divider(st, x, y) {
		mouse.drag = .Pane_Divider
		st.dirty = true
		return
	}
	if changes_pane_mouse_down(st, x, y, clicks) {
		return
	}
	if panel_open(app) {
		// The Preview button: as Cmd-Option-P. On a result row: open it, as Enter.
		// Elsewhere inside (the Preview bar too): nothing. Outside: close the panel, as Esc.
		if in_rect(x, y, l.pbutton) {
			nav.preview_toggle(app)
			mouse.swallow = true
			st.dirty = true
		} else if in_rect(x, y, l.strip) {
		} else if !in_rect(x, y, l.panel) {
			nav.close_panel(app)
			st.dirty = true
		} else if row := panel_row_at(st, x, y); row >= 0 && nav.panel_click(app, row) {
			mouse.swallow = true
			st.dirty = true
		}
		return
	}
	if app.mode == .Search {
		nav.close_panel(app)
		st.dirty = true
	}
	if kind, b := bar_at(st, x, y); kind != .None {
		bar_press(st, kind, b, x, y)
		return
	}
	switch {
	case on_divider(st, x, y):
		mouse.drag = .Divider
	case l.side_w > 0 && x < l.side_w && y < l.text_h:
		if y < gc.line_h {
			if bx, bw := ignored_button(app, gc, l^); bw > 0 && x >= bx && x < bx + bw {
				nav.toggle_ignored(app)
				st.dirty = true
			}
			return
		}
		if row := tree_row_at(st, x, y); row >= 0 {
			nav.tree_click(app, row)
			st.dirty = true
		}
	case y < l.text_y && x >= l.code_x:
		// A tab shows it; a cue shows the nearest hidden tab on its side.
		s := tab_strip(app, gc, l^)
		part, i := tab_part_at(s, x, y)
		#partial switch part {
		case .Tab:
			nav.tab_click(app, i)
		case .Left:
			if s.first > 0 {
				nav.tab_click(app, s.first - 1)
			}
		case .Right:
			if s.end < len(app.tabs) {
				nav.tab_click(app, s.end)
			}
		}
		st.dirty = true
	case app.doc != nil && x >= l.code_x && y >= l.text_y && y < l.text_h:
		pos := code_pos(st, x, y)
		if shift && app.mode == .Normal {
			nav.code_drag(app, pos)
		} else {
			nav.code_click(app, pos, clicks)
		}
		mouse.drag = .Code
		st.dirty = true
	}
}

@(private) // package: app tests drive it without a window
mouse_dragged :: proc(st: ^State, x, y: int) {
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	switch mouse.drag {
	case .None:
	case .Bar:
		if mouse.grab < 0 {
			return
		}
		b := bar_of(st, mouse.drag_bar)
		bar_scroll_to(app, mouse.drag_bar, bar_pos_at(b, bar_offset(b, x, y) - mouse.grab))
		st.dirty = true
	case .Divider:
		// Keep room for the code: at least 30 cells.
		cols := clamp((x - gc.cell_w / 4) / gc.cell_w, 12, max(12, st.px_w / gc.cell_w - 30))
		if cols != app.tree_cols {
			app.tree_cols = cols
			st.dirty = true
		}
	case .Chat_Split:
		chat_split_drag(st, y)
	case .Chat_Divider:
		tree_cols := l.side_cols if l.side_w > 0 else 0
		cols := nav.chat_drag_cols(st.px_w / gc.cell_w, tree_cols, (st.px_w - x - gc.cell_w / 4) / gc.cell_w)
		if cols != app.chat.cols {
			app.chat.cols = cols
			st.dirty = true
		}
	case .Pane_Divider:
		// The width from the right edge (the chat pane's left edge when it is open) to the
		// pointer, as for the tree.
		tree_cols := l.side_cols if l.side_w > 0 else 0
		right := l.chat[0] if l.chat[2] > 0 else st.px_w
		cols := nav.changes_drag_cols(right / gc.cell_w, tree_cols, (right - x - gc.cell_w / 4) / gc.cell_w)
		if cols != app.changes.cols {
			app.changes.cols = cols
			st.dirty = true
		}
	case .Code:
		if app.doc == nil {
			return
		}
		// Past the top or bottom edge: scroll one line per event.
		if y < l.text_y {
			nav.scroll_view(app, -1)
		} else if y >= l.text_y + app.rows * gc.line_h {
			nav.scroll_view(app, 1)
		}
		if tx := code_text_x(l, x); x < tx && app.view.left > 0 {
			nav.scroll_columns(app, -1)
		} else if x >= tx + app.cols * gc.cell_w {
			nav.scroll_columns(app, 1)
		}
		yy := clamp(y, l.text_y, l.text_y + max(app.rows - 1, 0) * gc.line_h)
		nav.code_drag(app, code_pos(st, x, yy))
		st.dirty = true
	}
}

@(private = "file")
mouse_scroll :: proc(st: ^State, x, y: int, lines, columns: f64) {
	app := &st.app
	l := &st.layout
	if chat_scroll_at(st, x, y, lines) {
		return
	}
	if changes_pane_scroll(st, x, y, lines) {
		return
	}
	if panel_open(app) {
		// The list under the pointer scrolls; outside the panel nothing does.
		if !in_rect(x, y, l.panel) {
			return
		}
		if mouse.scroll_target != 3 {
			mouse.scroll_target = 3
			mouse.scroll_acc = 0
		}
		mouse.scroll_acc += lines
		if n := int(mouse.scroll_acc); n != 0 {
			mouse.scroll_acc -= f64(n)
			nav.panel_scroll(app, n)
			st.dirty = true
		}
		return
	}
	target := 2
	if l.side_w > 0 && x < l.side_w {
		target = 1
	}
	if target != mouse.scroll_target {
		mouse.scroll_target = target
		mouse.scroll_acc = 0
		mouse.scroll_acc_x = 0
	}
	if target == 2 && columns != 0 && y >= l.text_y {
		mouse.scroll_acc_x += columns
		if n := int(mouse.scroll_acc_x); n != 0 {
			mouse.scroll_acc_x -= f64(n)
			nav.scroll_columns(app, n)
			st.dirty = true
		}
	}
	mouse.scroll_acc += lines
	n := int(mouse.scroll_acc) // toward zero
	if n == 0 {
		return
	}
	mouse.scroll_acc -= f64(n)
	if target == 1 {
		nav.tree_scroll(app, n)
	} else if y >= l.text_y {
		nav.scroll_view(app, n)
	}
	st.dirty = true
}

// The pointer left the navigator's view for the terminal (terminal.odin): no hover.
mouse_leave :: proc(st: ^State) {
	mouse_hover(st, -1, -1, false)
}

@(private) // package: app tests drive it without a window
mouse_hover :: proc(st: ^State, x, y: int, inside: bool) {
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	chat_divider := inside && mouse.drag == .None && on_chat_divider(st, x, y)
	if chat_divider != mouse.on_chat_divider {
		mouse.on_chat_divider = chat_divider
		st.dirty = true
	}
	chat_cursor := chat_hover(st, x, y, inside && mouse.drag == .None && !chat_divider)
	pane_divider := inside && mouse.drag == .None && !chat_divider && on_pane_divider(st, x, y)
	changes_pane_hover(st, x, y, inside && mouse.drag == .None && !pane_divider)
	in_panel := inside && panel_open(app) && in_rect(x, y, l.panel)
	row := tree_row_at(st, x, y) if inside && !in_panel && mouse.drag == .None else -1
	divider := inside && !in_panel && mouse.drag == .None && on_divider(st, x, y)
	if pane_divider != mouse.on_pane_divider {
		mouse.on_pane_divider = pane_divider
		st.dirty = true
	}
	button := false
	if inside && l.side_w > 0 && y >= 0 && y < gc.line_h {
		bx, bw := ignored_button(app, gc, l^)
		button = bw > 0 && x >= bx && x < bx + bw
	}
	sidebar, term, chat := false, false, false
	if bx, by, bw, bh := sidebar_button(app, gc, l^); inside && bw > 0 && mouse.drag == .None {
		sidebar = in_rect(x, y, {bx, by, bw, bh})
	}
	if bx, by, bw, bh := terminal_button(app, gc, l^); inside && bw > 0 && mouse.drag == .None {
		term = in_rect(x, y, {bx, by, bw, bh})
	}
	if bx, by, bw, bh := chat_button(app, gc, l^); inside && bw > 0 && mouse.drag == .None {
		chat = in_rect(x, y, {bx, by, bw, bh})
	}
	bar := Bar_Kind.None
	if inside && !in_panel && mouse.drag == .None {
		bar, _ = bar_at(st, x, y)
	}
	if bar != .None || pane_divider {
		row = -1
	}
	if bar != mouse.on_bar {
		mouse.on_bar = bar
		st.dirty = true
	}
	tpart, ttab := Tab_Part.None, -1
	if inside && !in_panel && mouse.drag == .None && !divider && !pane_divider && y >= 0 && y < l.text_y && x >= l.code_x {
		tpart, ttab = tab_part_at(tab_strip(app, gc, l^), x, y)
	}
	if tpart != mouse.on_tab_part || ttab + 1 != mouse.on_tab {
		mouse.on_tab_part = tpart
		mouse.on_tab = ttab + 1
		st.dirty = true
	}
	if row + 1 != mouse.tree_row || button != mouse.on_button || divider != mouse.on_divider || sidebar != mouse.on_sidebar || term != mouse.on_terminal || chat != mouse.on_chat_button {
		mouse.tree_row = row + 1
		mouse.on_button = button
		mouse.on_divider = divider
		mouse.on_sidebar = sidebar
		mouse.on_terminal = term
		mouse.on_chat_button = chat
		st.dirty = true
	}
	cursor := 0
	switch {
	case mouse.drag == .Divider || divider || mouse.drag == .Pane_Divider || pane_divider || mouse.drag == .Chat_Divider || chat_divider:
		cursor = 2
	case chat_cursor != 0:
		cursor = chat_cursor
	case in_chat_pane(l^, x, y):
		cursor = 0
	case mouse.drag == .Code:
		cursor = 1
	case bar != .None || mouse.drag == .Bar:
		cursor = 0
	case in_panel:
		pr := panel_row_at(st, x, y)
		cursor = 3 if pr >= 0 && nav.panel_row_valid(app, pr) else 0
	case inside && app.doc != nil && !panel_open(app) && x >= l.gutter_w && y >= l.text_y && y < l.text_h && !in_changes_pane(l^, x, y):
		cursor = 1
	}
	if cursor != mouse.cursor || !inside {
		mouse.cursor = cursor
		switch cursor {
		case 1:
			NS.Cursor.IBeamCursor()->set()
		case 2:
			msgSend(^NS.Cursor, NS.Cursor, "resizeLeftRightCursor")->set()
		case 3:
			NS.Cursor.pointingHandCursor()->set()
		case 4:
			msgSend(^NS.Cursor, NS.Cursor, "resizeUpDownCursor")->set()
		case:
			NS.Cursor.arrowCursor()->set()
		}
	}
}

// A press on a scroll bar. On the thumb: drag it. On the track: one page toward the
// pointer (no drag).
@(private) // package: app tests drive it without a window
bar_press :: proc(st: ^State, kind: Bar_Kind, b: Bar, x, y: int) {
	start, length := bar_thumb(b)
	off := bar_offset(b, x, y)
	if off >= start && off < start + length {
		mouse.grab = off - start
	} else {
		page := max(b.visible - 1, 1)
		bar_scroll_to(&st.app, kind, b.pos + (page if off >= start + length else -page))
		mouse.grab = -1 // track click: no drag
	}
	mouse.drag = .Bar
	mouse.drag_bar = kind
	st.dirty = true
}

// The scroll bar under a point (code bars first, then the tree's, then the Git
// sidebar's).
@(private = "file")
bar_at :: proc(st: ^State, x, y: int) -> (Bar_Kind, Bar) {
	over_pane := in_changes_pane(st.layout, x, y) // a narrow window: the sidebar covers the code
	for kind in ([]Bar_Kind{.Code_V, .Code_H, .Tree_V, .Pane_V}) {
		if over_pane && (kind == .Code_V || kind == .Code_H) {
			continue
		}
		if b := bar_of(st, kind); bar_hit(b, x, y) {
			return kind, b
		}
	}
	return .None, {}
}

@(private = "file")
bar_of :: proc(st: ^State, kind: Bar_Kind) -> Bar {
	switch kind {
	case .Code_V:
		return code_vbar(&st.app, st.layout)
	case .Code_H:
		return code_hbar(&st.app, st.layout)
	case .Tree_V:
		return tree_vbar(&st.app, st.layout)
	case .Pane_V:
		return pane_vbar(&st.app, st.layout)
	case .None:
	}
	return {}
}

@(private) // package: app tests drive it without a window
palette_click :: proc(st: ^State, x, y: int) {
	ks := &st.app.keys
	st.dirty = true
	if !in_rect(x, y, st.layout.panel) {
		nav.handle_event(&st.app, nav.Key.Escape)
		return
	}
	if row := panel_row_at(st, x, y); row >= 0 {
		if i := ks.scroll + row; i < len(ks.rows) && ks.rows[i].binding >= 0 {
			ks.sel = i
			nav.handle_event(&st.app, nav.Key.Enter)
		}
	}
}

// A click while the list is open: on a row it opens it (as Enter), outside the panel it
// closes the list (as Esc).
@(private) // package: app tests drive it without a window
projects_click :: proc(st: ^State, x, y: int) {
	ps := &st.app.projects
	st.dirty = true
	if !in_rect(x, y, st.layout.panel) {
		nav.handle_event(&st.app, nav.Key.Escape)
		return
	}
	row := panel_row_at(st, x, y)
	i := ps.scroll + row
	if row < 0 || i >= len(ps.rows) || ps.rows[i].kind == .Heading {
		return
	}
	ps.sel = i
	b := project_buttons(&st.r.gc, st.layout, ps.rows[i])
	switch {
	case ps.rows[i].kind != .Open_Folder && x >= b.new_x && x < b.new_x + b.new_w:
		nav.projects_pick(&st.app, true) // ↗: a new window
	case b.close_w > 0 && x >= b.close_x && x < b.close_x + b.close_w:
		nav.projects_close_selected(&st.app) // ×
	case:
		nav.handle_event(&st.app, nav.Key.Enter)
	}
}

// The pointer over the project list: the row under it (its buttons show).
projects_hover :: proc(st: ^State, x, y: int, inside: bool) {
	ps := &st.app.projects
	row := -1
	if inside && ps.open && in_rect(x, y, st.layout.panel) {
		if r := panel_row_at(st, x, y); r >= 0 && ps.scroll + r < len(ps.rows) {
			row = ps.scroll + r
		}
	}
	if row + 1 != mouse.project_row {
		mouse.project_row = row + 1
		st.dirty = true
	}
}

// The visible result row of the open panel at a point, or -1 (the query line, the
// border, or outside the panel). Rows start under the query line, as the panels draw
// them: py + (row + 1) * line_h + line_h / 8.
panel_row_at :: proc(st: ^State, x, y: int) -> int {
	l := &st.layout
	lh := st.r.gc.line_h
	top := l.panel[1] + lh + lh / 8
	if !in_rect(x, y, l.panel) || y < top {
		return -1
	}
	return (y - top) / lh
}

// The tab under a point, or -1 (outside the strip, the cues, or the count).
@(private)
tab_at :: proc(st: ^State, x, y: int) -> int {
	l := &st.layout
	if y < 0 || y >= l.text_y || x < l.code_x {
		return -1
	}
	part, i := tab_part_at(tab_strip(&st.app, &st.r.gc, l^), x, y)
	return i if part == .Tab else -1
}

// The middle button (the wheel pressed): closes the tab it was pressed and released on.
// Other buttons, points outside a tab, and clicks while a panel or the `/` input is open
// do nothing.
@(private) // package: app tests drive it without a window
mouse_other :: proc(st: ^State, x, y, button: int, down, inside: bool) {
	MIDDLE :: 2
	if button != MIDDLE {
		return
	}
	app := &st.app
	usable := inside && mouse.drag == .None && !panel_open(app) && app.mode != .Search
	i := tab_at(st, x, y) if usable else -1
	under := app.tabs[i] if i >= 0 else nil
	if down {
		mouse.middle_tab = under
		return
	}
	pressed := mouse.middle_tab
	mouse.middle_tab = nil
	if under != nil && under == pressed && confirm_drop_doc(st, app, under) && nav.tab_close_at(app, i) {
		st.dirty = true
	}
}
