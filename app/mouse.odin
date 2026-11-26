package main

import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Mouse and trackpad input. Events come from the main loop (mouse_event), in window
// points; hit tests use the frame's Layout, in device pixels. Hover only redraws when
// what is under the pointer changes, so moving the pointer costs no frames otherwise.

Drag :: enum u8 {
	None,
	Divider, // resizing the sidebar
	Code, // selecting text
}

Mouse :: struct {
	drag:          Drag,
	tree_row:      int, // tree row under the pointer plus one; 0 when none
	on_button:     bool, // over the "ignored" button in the sidebar header
	on_divider:    bool,
	on_sidebar:    bool, // over the sidebar button in the status bar (chrome.odin)
	scroll_acc:    f64, // scrolled lines not applied yet (trackpads scroll by pixels)
	scroll_target: int, // 1: tree, 2: code
	cursor:        int, // 0: arrow, 1: I-beam, 2: resize; the one last set
	events:        int, // mouse events handled, except drags (for --selftest-mouse)
}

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
	#partial switch ev->type() {
	case .LeftMouseDown:
		x, y, inside := mouse_pos(st, ev)
		if inside {
			mouse_down(st, x, y, int(ev->clickCount()), .Shift in ev->modifierFlags())
		}
	case .LeftMouseDragged:
		x, y, _ := mouse_pos(st, ev)
		mouse_dragged(st, x, y)
	case .LeftMouseUp:
		mouse.drag = .None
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
			if !ev->hasPreciseScrollingDeltas() {
				dy *= 3 // a mouse wheel notch: about one line
			} else {
				dy = dy * st.scale / f64(st.r.gc.line_h) // points to lines
			}
			mouse_scroll(st, x, y, -dy)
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
	slop := max(int(4 * st.scale), st.r.gc.cell_w / 3)
	return l.side_w > 0 && y < l.text_h && x >= l.side_w - slop && x <= l.side_w + slop / 2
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
	line := app.view.top + max(y - l.text_y, 0) / gc.line_h
	col := app.view.left + max(x - l.gutter_w, 0) / gc.cell_w
	return nav.code_offset(app, line, col)
}

@(private = "file")
panel_open :: proc(app: ^nav.App) -> bool {
	#partial switch app.mode {
	case .Picker, .Grep, .Changes, .Symbols, .Locations:
		return true
	}
	return false
}

@(private = "file")
mouse_down :: proc(st: ^State, x, y, clicks: int, shift: bool) {
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	if bx, by, bw, bh := sidebar_button(app, gc, l^); bw > 0 && in_rect(x, y, {bx, by, bw, bh}) {
		sidebar_button_press(st) // as Cmd-B, from any mode
		return
	}
	if panel_open(app) {
		// Inside a panel nothing happens yet; outside, it closes as with Esc.
		if !in_rect(x, y, l.panel) {
			nav.close_panel(app)
			st.dirty = true
		}
		return
	}
	if app.mode == .Search {
		nav.close_panel(app)
		st.dirty = true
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
		s := tab_strip(app, gc, l^)
		for i in s.first ..< s.end {
			if x >= s.x[i] && x < s.x[i] + s.w[i] {
				nav.tab_click(app, i)
				st.dirty = true
				break
			}
		}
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

@(private = "file")
mouse_dragged :: proc(st: ^State, x, y: int) {
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	switch mouse.drag {
	case .None:
	case .Divider:
		// Keep room for the code: at least 30 cells.
		cols := clamp((x - gc.cell_w / 4) / gc.cell_w, 12, max(12, st.px_w / gc.cell_w - 30))
		if cols != app.tree_cols {
			app.tree_cols = cols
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
		yy := clamp(y, l.text_y, l.text_y + max(app.rows - 1, 0) * gc.line_h)
		nav.code_drag(app, code_pos(st, x, yy))
		st.dirty = true
	}
}

@(private = "file")
mouse_scroll :: proc(st: ^State, x, y: int, lines: f64) {
	app := &st.app
	l := &st.layout
	if panel_open(app) {
		return
	}
	target := 2
	if l.side_w > 0 && x < l.side_w {
		target = 1
	}
	if target != mouse.scroll_target {
		mouse.scroll_target = target
		mouse.scroll_acc = 0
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

@(private = "file")
mouse_hover :: proc(st: ^State, x, y: int, inside: bool) {
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	row := tree_row_at(st, x, y) if inside && mouse.drag == .None else -1
	divider := inside && mouse.drag == .None && on_divider(st, x, y)
	button := false
	if inside && l.side_w > 0 && y >= 0 && y < gc.line_h {
		bx, bw := ignored_button(app, gc, l^)
		button = bw > 0 && x >= bx && x < bx + bw
	}
	sidebar := false
	if bx, by, bw, bh := sidebar_button(app, gc, l^); inside && bw > 0 && mouse.drag == .None {
		sidebar = in_rect(x, y, {bx, by, bw, bh})
	}
	if row + 1 != mouse.tree_row || button != mouse.on_button || divider != mouse.on_divider || sidebar != mouse.on_sidebar {
		mouse.tree_row = row + 1
		mouse.on_button = button
		mouse.on_divider = divider
		mouse.on_sidebar = sidebar
		st.dirty = true
	}
	cursor := 0
	switch {
	case mouse.drag == .Divider || divider:
		cursor = 2
	case mouse.drag == .Code:
		cursor = 1
	case inside && app.doc != nil && !panel_open(app) && x >= l.gutter_w && y >= l.text_y && y < l.text_h:
		cursor = 1
	}
	if cursor != mouse.cursor || !inside {
		mouse.cursor = cursor
		switch cursor {
		case 1:
			NS.Cursor.IBeamCursor()->set()
		case 2:
			msgSend(^NS.Cursor, NS.Cursor, "resizeLeftRightCursor")->set()
		case:
			NS.Cursor.arrowCursor()->set()
		}
	}
}
