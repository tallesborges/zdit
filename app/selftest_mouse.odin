package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// --selftest-mouse: makes a small Git folder in an empty folder and drives the mouse
// UI with Core Graphics events posted to this process at global screen points
// (CGEventPostToPid: the real cursor does not move). AppKit turns them into NSEvents for
// the window, so the test covers the conversion from screen points to device pixels on
// Retina. Each step computes its points from the current layout, then checks the state
// and pixels in a rendered frame.

MOUSE_TEST_EVENT :: 12
MOUSE_MAIN :: "src/main.odin"
MOUSE_OTHER :: "notes.md"
MOUSE_MANY :: 60
MOUSE_WIDE :: 400

Mouse_Step :: enum {
	Start,
	Expand_Folder, // click a folder row
	Open_File, // click a file row
	Open_Second,
	Tab_Click, // click the first tab
	Scroll_Code, // trackpad scroll over the code, 5 lines
	Scroll_Tree, // click "many", wheel over the tree
	Hover_Row, // pointer over a tree row
	Code_Click,
	Drag_Select,
	Copy, // Cmd-C copies the dragged selection
	Double_Click, // selects a word
	Shift_Click, // extends the selection
	Resize, // drag the sidebar edge 8 cells right
	Ignored_On, // click the "ignored" button
	Ignored_Expand, // click the ignored folder: read from disk
	Sidebar_Hover, // pointer on the status bar's sidebar button: tooltip
	Sidebar_Hide, // click it: the tree hides, as with Cmd-B
	Sidebar_Leave, // pointer away: no tooltip
	Sidebar_Hover_Hidden, // back on it: the tooltip says "Show sidebar"
	Sidebar_Show_Resized, // smaller window, click the button: the tree is back
	Bars_Shown, // code (both axes) and tree scroll bars, the corner between them
	V_Thumb_Drag, // drag the code's vertical thumb to the end
	V_Track_Click, // click the track above the thumb: one page up
	Trackpad_H, // a sideways trackpad swipe of 10 columns
	H_Thumb_Drag, // drag the horizontal thumb to the end: line numbers stay
	Wheel_H, // a sideways mouse wheel (or Shift-wheel, which macOS turns into one) scrolls back
	Key_Returns, // j: the view goes back to the cursor
	Tree_Thumb_Drag, // drag the tree's thumb to the end; the code does not move
	Short_Doc, // a short file: no code bars
}

Mouse_Test :: struct {
	root:     string,
	shots:    string,
	started:  bool,
	failed:   bool,
	expect:   int, // mouse events that must have arrived before the check
	deadline: f64,
	t0:       f64,
	pid:      i32,
	// Values recorded when a step's events were posted.
	before:   int,
	want:     string,
}

foreign import cg "system:CoreGraphics.framework"

@(default_calling_convention = "c")
foreign cg {
	CGEventCreateMouseEvent :: proc(source: rawptr, type: u32, pos: CGPoint, button: u32) -> rawptr ---
	CGEventCreateScrollWheelEvent2 :: proc(source: rawptr, units: u32, wheel_count: u32, wheel1, wheel2, wheel3: i32) -> rawptr ---
	CGEventSetIntegerValueField :: proc(ev: rawptr, field: u32, value: i64) ---
	CGEventSetLocation :: proc(ev: rawptr, pos: CGPoint) ---
	CGEventSetFlags :: proc(ev: rawptr, flags: u64) ---
	CGEventPostToPid :: proc(pid: i32, ev: rawptr) ---
	CGMainDisplayID :: proc() -> u32 ---
	CGDisplayBounds :: proc(display: u32) -> CGRect ---
}

CG_LEFT_DOWN :: 1
CG_LEFT_UP :: 2
CG_MOVED :: 5
CG_LEFT_DRAGGED :: 6
CG_FIELD_CLICK_STATE :: 1
CG_FIELD_SCROLL_CONTINUOUS :: 88
CG_FIELD_WINDOW_UNDER_POINTER :: 91
CG_FIELD_WINDOW_FOR_EVENT :: 92
CG_FLAG_SHIFT :: 0x20000

mouse_setup :: proc(dir: string) -> bool {
	if os.exists(dir) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil || len(entries) > 0 {
			fmt.eprintfln("zdit: --selftest-mouse needs an empty or new folder: %s", dir)
			return false
		}
	}
	for sub in ([]string{"src", "many", "target/debug"}) {
		if os.make_directory_all(fmt.tprintf("%s/%s", dir, sub)) != nil {
			fmt.eprintfln("zdit: cannot create %s/%s", dir, sub)
			return false
		}
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package demo\n")
	for i in 1 ..< 300 {
		fmt.sbprintf(&b, "line %03d: value := compute(%d)\n", i, i)
		if i == 200 {
			// One long line, with a tab, for the horizontal scroll bar.
			strings.write_string(&b, "\t// wide:")
			for k in 0 ..< MOUSE_WIDE {
				strings.write_byte(&b, 'a' + u8(k % 26))
			}
			strings.write_byte(&b, '\n')
		}
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, MOUSE_MAIN), strings.to_string(b))
	_ = os.write_entire_file(fmt.tprintf("%s/src/util.odin", dir), "package demo\n")
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, MOUSE_OTHER), "# Notes\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.gitignore", dir), "target/\n")
	_ = os.write_entire_file(fmt.tprintf("%s/target/debug/out.txt", dir), "build output\n")
	for i in 0 ..< MOUSE_MANY {
		_ = os.write_entire_file(fmt.tprintf("%s/many/f%02d.txt", dir, i), "x\n")
	}
	for cmd in ([][]string{{"git", "init", "-q"}, {"git", "add", ".gitignore", "src", MOUSE_OTHER}}) {
		state, out, errout, err := nav.process_exec({working_dir = dir, command = cmd}, context.temp_allocator)
		if err != nil || state.exit_code != 0 {
			fmt.eprintfln("zdit: %v failed: %s", cmd, string(errout))
			return false
		}
		_ = out
	}
	if _, ok := os.lookup_env("ZDIT_PASTEBOARD", context.temp_allocator); !ok {
		_ = os.set_env("ZDIT_PASTEBOARD", fmt.tprintf("zdit-selftest-%d", os.get_pid()))
	}
	return true
}

mstest_make :: proc(root, shots: string) -> ^Mouse_Test {
	t := new(Mouse_Test)
	t.root = root
	t.shots = shots
	t.t0 = perf.now()
	t.pid = i32(os.get_pid())
	return t
}

mstest_start :: proc(st: ^State) {
	st.mstest.started = true
	st.dirty = true
	perf.post_app_event(MOUSE_TEST_EVENT, int(Mouse_Step.Start))
}

// Device pixels in the content view -> global screen points (top-left origin).
@(private = "file")
to_global :: proc(st: ^State, x, y: int) -> CGPoint {
	b := st.view->bounds()
	vp := NS.Point{NS.Float(f64(x) / st.scale), NS.Float(f64(b.size.height) - f64(y) / st.scale)}
	wp := msgSend(NS.Point, st.view, "convertPoint:toView:", vp, NS.id(nil))
	sp := msgSend(NS.Point, st.window, "convertPointToScreen:", wp)
	main := CGDisplayBounds(CGMainDisplayID())
	return {f64(sp.x), main.size.height - f64(sp.y)}
}

@(private = "file")
post_mouse :: proc(st: ^State, type: u32, x, y: int, clicks: i64 = 1, flags: u64 = 0) {
	t := st.mstest
	ev := CGEventCreateMouseEvent(nil, type, to_global(st, x, y), 0)
	CGEventSetIntegerValueField(ev, CG_FIELD_CLICK_STATE, clicks)
	win := i64(perf.window_number(st.window))
	CGEventSetIntegerValueField(ev, CG_FIELD_WINDOW_UNDER_POINTER, win)
	CGEventSetIntegerValueField(ev, CG_FIELD_WINDOW_FOR_EVENT, win)
	if flags != 0 {
		CGEventSetFlags(ev, flags)
	}
	CGEventPostToPid(t.pid, ev)
	CFRelease(ev)
	if type != CG_LEFT_DRAGGED {
		t.expect += 1 // AppKit may coalesce drags
	}
}

@(private = "file")
click :: proc(st: ^State, x, y: int, clicks: i64 = 1, flags: u64 = 0) {
	post_mouse(st, CG_LEFT_DOWN, x, y, clicks, flags)
	post_mouse(st, CG_LEFT_UP, x, y, clicks, flags)
}

// Pixel-unit, continuous (trackpad) when `precise`; otherwise wheel lines.
@(private = "file")
post_scroll :: proc(st: ^State, x, y: int, amount: i32, precise: bool, sideways: i32 = 0) {
	t := st.mstest
	ev := CGEventCreateScrollWheelEvent2(nil, 0 if precise else 1, 2, amount, sideways, 0)
	CGEventSetLocation(ev, to_global(st, x, y))
	if precise {
		CGEventSetIntegerValueField(ev, CG_FIELD_SCROLL_CONTINUOUS, 1)
	}
	win := i64(perf.window_number(st.window))
	CGEventSetIntegerValueField(ev, CG_FIELD_WINDOW_UNDER_POINTER, win)
	CGEventSetIntegerValueField(ev, CG_FIELD_WINDOW_FOR_EVENT, win)
	CGEventPostToPid(t.pid, ev)
	CFRelease(ev)
	t.expect += 1
}

// Center of tree row `path`, or ok = false when it is not visible.
@(private = "file")
row_point :: proc(st: ^State, path: string) -> (x, y: int, ok: bool) {
	t := &st.app.tree
	lh := st.r.gc.line_h
	for r, i in t.rows {
		if t.nodes[r].path == path && i >= t.scroll && i - t.scroll < st.app.tree_rows {
			return st.layout.side_w / 3, (i - t.scroll + 1) * lh + lh / 2, true
		}
	}
	return 0, 0, false
}

// Center of the character at document `line` and `col` (on screen).
@(private = "file")
cell_point :: proc(st: ^State, line, col: int) -> (x, y: int) {
	gc := &st.r.gc
	l := &st.layout
	v := &st.app.view
	return l.gutter_w + (col - v.left) * gc.cell_w + gc.cell_w / 2, l.text_y + (line - v.top) * gc.line_h + gc.line_h / 2
}

@(private = "file")
line_text :: proc(app: ^nav.App, line: int) -> string {
	d := app.doc
	return string(d.text[nav.line_start(d, line):nav.line_end(d, line)])
}

// Posts the events of `step`. Returns false when its target is not on screen.
@(private = "file")
act :: proc(st: ^State, step: Mouse_Step) -> bool {
	t := st.mstest
	app := &st.app
	l := &st.layout
	gc := &st.r.gc
	#partial switch step {
	case .Expand_Folder:
		x, y := row_point(st, "src") or_return
		click(st, x, y)
	case .Open_File:
		x, y := row_point(st, MOUSE_MAIN) or_return
		click(st, x, y)
	case .Open_Second:
		x, y := row_point(st, MOUSE_OTHER) or_return
		click(st, x, y)
	case .Tab_Click:
		s := tab_strip(app, gc, l^)
		if s.end < 1 {
			return false
		}
		click(st, s.x[0] + s.w[0] / 2, gc.line_h / 2)
	case .Scroll_Code:
		t.before = app.view.top
		x, y := cell_point(st, app.view.top + 10, 10)
		// Five lines, in points (negative: toward the end of the file).
		post_scroll(st, x, y, -i32(5 * f64(gc.line_h) / st.scale + 0.5), true)
	case .Scroll_Tree:
		x, y := row_point(st, "many") or_return
		click(st, x, y)
		post_scroll(st, x, y, -2, false)
	case .Hover_Row:
		row := app.tree.scroll + 3
		y := 4 * gc.line_h + gc.line_h / 2
		t.before = row
		post_mouse(st, CG_MOVED, l.side_w / 2, y)
	case .Code_Click:
		line := app.view.top + 4
		x, y := cell_point(st, line, 6)
		t.before = nav.line_start(app.doc, line) + 6
		click(st, x, y)
	case .Drag_Select:
		line := app.view.top + 6
		x0, y0 := cell_point(st, line, 0)
		x1, y1 := cell_point(st, line, 9)
		xm, ym := cell_point(st, line, 4)
		t.want = line_text(app, line)[:10]
		post_mouse(st, CG_LEFT_DOWN, x0, y0)
		post_mouse(st, CG_LEFT_DRAGGED, xm, ym)
		post_mouse(st, CG_LEFT_DRAGGED, x1, y1)
		post_mouse(st, CG_LEFT_UP, x1, y1)
	case .Copy:
		perf.post_key_event("c", "c", 8, {.Command}, true, perf.now(), perf.window_number(st.window))
		perf.post_key_event("c", "c", 8, {.Command}, false, perf.now(), perf.window_number(st.window))
	case .Double_Click:
		line := app.view.top + 8
		x, y := cell_point(st, line, 12) // in "value"
		click(st, x, y, 1)
		click(st, x, y, 2)
	case .Shift_Click:
		// From a click at column 0, Shift-click at column 3 of the next line.
		line := app.view.top + 10
		x0, y0 := cell_point(st, line, 0)
		x1, y1 := cell_point(st, line + 1, 3)
		t.want = strings.concatenate({line_text(app, line), "\n", line_text(app, line + 1)[:4]}, context.temp_allocator)
		click(st, x0, y0)
		click(st, x1, y1, 1, CG_FLAG_SHIFT)
	case .Resize:
		t.before = l.side_cols
		y := l.text_h / 2
		post_mouse(st, CG_LEFT_DOWN, l.side_w - 1, y)
		post_mouse(st, CG_LEFT_DRAGGED, l.side_w + 3 * gc.cell_w, y)
		post_mouse(st, CG_LEFT_DRAGGED, l.side_w + 8 * gc.cell_w, y)
		post_mouse(st, CG_LEFT_UP, l.side_w + 8 * gc.cell_w, y)
	case .Ignored_On:
		bx, bw := ignored_button(app, gc, l^)
		if bw == 0 {
			return false
		}
		post_mouse(st, CG_MOVED, bx + bw / 2, gc.line_h / 2)
		click(st, bx + bw / 2, gc.line_h / 2)
	case .Ignored_Expand:
		// Scrolling was tested above: bring the row into view directly.
		for r, i in app.tree.rows {
			if app.tree.nodes[r].path == "target" {
				nav.tree_scroll(app, i - app.tree.scroll - 2)
			}
		}
		x, y := row_point(st, "target") or_return
		click(st, x, y)
	case .Sidebar_Hover:
		bx, by, bw, bh := sidebar_button(app, gc, l^)
		if bw == 0 {
			return false
		}
		post_mouse(st, CG_MOVED, bx + bw / 2, by + bh / 2)
	case .Sidebar_Hide:
		bx, by, bw, bh := sidebar_button(app, gc, l^)
		nav.set_message(app, "status message kept")
		click(st, bx + bw / 2, by + bh / 2)
	case .Sidebar_Leave:
		post_mouse(st, CG_MOVED, l.w / 2, l.text_h / 2)
	case .Sidebar_Hover_Hidden:
		bx, by, bw, bh := sidebar_button(app, gc, l^)
		post_mouse(st, CG_MOVED, bx + bw / 2, by + bh / 2)
	case .Sidebar_Show_Resized:
		t.before = st.px_w
		msgSend(nil, st.window, "setContentSize:", NS.Size{900, 600})
		update_size(st)
		st.layout = layout(app, gc, st.px_w, st.px_h)
		bx, by, bw, bh := sidebar_button(app, gc, st.layout)
		click(st, bx + bw / 2, by + bh / 2)
	case .Bars_Shown:
		post_mouse(st, CG_MOVED, l.w / 2, l.text_h / 2)
	case .V_Thumb_Drag:
		drag_thumb(st, code_vbar(app, l^), l.vbar[3] + gc.line_h)
	case .V_Track_Click:
		b := code_vbar(app, l^)
		start, _ := bar_thumb(b)
		t.before = app.view.top
		click(st, b.track[0] + b.track[2] / 2, b.track[1] + start / 2)
	case .Trackpad_H:
		t.before = app.view.left
		t.want = fmt.tprint(app.view.top)
		x, y := l.gutter_w + 10 * gc.cell_w, l.text_y + 3 * gc.line_h
		post_scroll(st, x, y, 0, true, -i32(10 * f64(gc.cell_w) / st.scale + 0.5))
	case .H_Thumb_Drag:
		drag_thumb(st, code_hbar(app, l^), l.hbar[2] + gc.cell_w)
	case .Wheel_H:
		// A sideways wheel; Shift with a vertical wheel arrives the same way (macOS
		// converts it).
		t.before = app.view.left
		post_scroll(st, l.gutter_w + 10 * gc.cell_w, l.text_y + 3 * gc.line_h, 0, false, 2)
	case .Key_Returns:
		perf.post_key_event("j", "j", 38, {}, true, perf.now(), perf.window_number(st.window))
		perf.post_key_event("j", "j", 38, {}, false, perf.now(), perf.window_number(st.window))
	case .Tree_Thumb_Drag:
		t.want = fmt.tprintf("%d/%d", app.view.top, app.view.left)
		b := tree_vbar(app, l^)
		start, length := bar_thumb(b)
		post_mouse(st, CG_MOVED, b.track[0] + b.track[2] / 2, b.track[1] + start + length / 2)
		drag_thumb(st, b, b.track[3] + gc.line_h)
	case .Short_Doc:
		s := tab_strip(app, gc, l^)
		for d, k in app.tabs {
			if d.path == MOUSE_OTHER && k >= s.first && k < s.end {
				click(st, s.x[k] + s.w[k] / 2, gc.line_h / 2)
				return true
			}
		}
		return false
	}
	return true
}

// Drags a thumb from its middle by `by` pixels along its bar.
@(private = "file")
drag_thumb :: proc(st: ^State, b: Bar, by: int) {
	start, length := bar_thumb(b)
	x0, y0 := b.track[0] + start + length / 2, b.track[1] + b.track[3] / 2
	if b.vertical {
		x0, y0 = b.track[0] + b.track[2] / 2, b.track[1] + start + length / 2
	}
	x1, y1 := x0 + (0 if b.vertical else by), y0 + (by if b.vertical else 0)
	post_mouse(st, CG_LEFT_DOWN, x0, y0)
	post_mouse(st, CG_LEFT_DRAGGED, (x0 + x1) / 2, (y0 + y1) / 2)
	post_mouse(st, CG_LEFT_DRAGGED, x1, y1)
	post_mouse(st, CG_LEFT_UP, x1, y1)
}

// The tooltip's background left of its text, or the status bar color when it is not drawn.
@(private = "file")
tooltip_pixel :: proc(st: ^State, c: ^Capture, l: Layout) -> Color {
	gc := &st.r.gc
	bx, by, _, _ := sidebar_button(&st.app, gc, l)
	th := gc.line_h + gc.line_h / 2
	ty := by - th - gc.line_h / 4
	return pixel(c, bx + gc.cell_w / 2, ty + th / 2)
}

@(private = "file")
pixel :: proc(c: ^Capture, x, y: int) -> Color {
	if x < 0 || y < 0 || x >= c.w || y >= c.h {
		return {}
	}
	px := c.buffer->contentsAsSlice([]u8)[(y * c.w + x) * 4:]
	return {px[2], px[1], px[0], px[3]} // BGRA
}

@(private = "file")
has_row :: proc(app: ^nav.App, path: string, ignored: bool) -> bool {
	t := &app.tree
	for r in t.rows {
		if t.nodes[r].path == path {
			return t.nodes[r].ignored == ignored
		}
	}
	return false
}

mstest_check :: proc(st: ^State, i: int) {
	t := st.mstest
	app := &st.app
	step := Mouse_Step(i)
	// Wait up to 5 s for the posted events and for background results.
	if t.deadline == 0 {
		t.deadline = perf.now() + 5
	}
	nav.app_tick(app)
	l := layout(app, &st.r.gc, st.px_w, st.px_h)
	st.layout = l
	gc := &st.r.gc
	ok := false
	what, why: string
	vtext := ""
	{
		b := strings.builder_make(context.temp_allocator)
		vtext, _ = nav.visual_text(app, &b)
	}
	arrived := mouse.events >= t.expect
	switch step {
	case .Start:
		ok = app.files_done && app.mode == .Tree && has_row(app, "src", false) && !has_row(app, "target", false) && !has_row(app, "target", true)
		what = "folder listed, tree focused, the ignored target/ hidden"
	case .Expand_Folder:
		ok = arrived && has_row(app, MOUSE_MAIN, false) && app.mode == .Tree
		what = "click on a folder row expands it; the tree keeps focus"
	case .Open_File:
		ok = arrived && app.doc != nil && app.doc.path == MOUSE_MAIN && app.mode == .Normal
		what = "click on a file row opens it and focuses the code"
	case .Open_Second:
		ok = arrived && app.doc != nil && app.doc.path == MOUSE_OTHER && len(app.tabs) == 2
		what = "click on a second file opens a second tab"
	case .Tab_Click:
		ok = arrived && app.doc != nil && app.doc.path == MOUSE_MAIN && app.mode == .Normal
		what = "click on the first tab shows it"
	case .Scroll_Code:
		ok = arrived && app.view.top == t.before + 5
		what = fmt.tprintf("trackpad scroll of 5 lines (in points) over the code: top %d -> %d", t.before, app.view.top)
	case .Scroll_Tree:
		ok = arrived && app.tree.scroll > 0 && has_row(app, "many/f00.txt", false)
		what = fmt.tprintf("wheel over the tree scrolls it (scroll %d), the code stays", app.tree.scroll)
	case .Hover_Row:
		ok = arrived && mouse.tree_row == t.before + 1
		why = fmt.tprintf("hover row %d, want %d", mouse.tree_row - 1, t.before)
		what = "pointer over a tree row marks it"
	case .Code_Click:
		ok = arrived && app.mode == .Normal && app.view.cursor == t.before && app.visual.kind == .None
		what = "click in the code moves the cursor to that character and focuses the code"
	case .Drag_Select:
		ok = arrived && app.visual.kind == .Char && vtext == t.want
		why = fmt.tprintf("selected %q, want %q", vtext, t.want)
		what = "drag over 10 characters selects them (v selection)"
	case .Copy:
		got, _ := clipboard_read(context.temp_allocator)
		ok = got == t.want && app.visual.kind == .None
		why = fmt.tprintf("pasteboard %q, want %q", got, t.want)
		what = "Cmd-C copies the dragged selection"
	case .Double_Click:
		ok = arrived && vtext == "value"
		why = fmt.tprintf("selected %q", vtext)
		what = "double-click selects the word"
	case .Shift_Click:
		ok = arrived && vtext == t.want
		why = fmt.tprintf("selected %q, want %q", vtext, t.want)
		what = "Shift-click extends from the cursor"
	case .Resize:
		ok = arrived && l.side_cols == t.before + 8 && mouse.drag == .None
		why = fmt.tprintf("sidebar %d -> %d cells", t.before, l.side_cols)
		what = "dragging the sidebar edge 8 cells right widens it by 8 cells"
	case .Ignored_On:
		ok = arrived && app.tree.ign.shown && has_row(app, "target", true) && len(app.snap.paths) == 2 + 1 + MOUSE_MANY + 1
		what = "the ignored button shows target/ (dimmed); the file list is unchanged"
	case .Ignored_Expand:
		ok = arrived && has_row(app, "target/debug", true)
		what = "click on the ignored folder reads its entries"
	case .Sidebar_Hover:
		ok = arrived && mouse.on_sidebar && sidebar_button_label(app) == "Hide sidebar"
		what = "pointer on the sidebar button: tooltip \"Hide sidebar ⌘B\""
	case .Sidebar_Hide:
		ok = arrived && !app.tree_shown && l.side_w == 0 && app.mode == .Normal && app.message == "status message kept" && mouse.on_sidebar
		why = fmt.tprintf("tree shown %v, side_w %d", app.tree_shown, l.side_w)
		what = "click hides the tree (from tree focus to the code, as Cmd-B); the status message and the tooltip stay"
	case .Sidebar_Leave:
		ok = arrived && !mouse.on_sidebar
		what = "pointer away from the button: the tooltip goes"
	case .Sidebar_Hover_Hidden:
		ok = arrived && mouse.on_sidebar && sidebar_button_label(app) == "Show sidebar"
		_, _, bw, _ := sidebar_button(app, gc, l)
		ok = ok && bw > 0
		what = "with the tree hidden the button stays; tooltip \"Show sidebar ⌘B\""
	case .Sidebar_Show_Resized:
		ok = arrived && app.tree_shown && l.side_w > 0 && app.mode == .Normal && st.px_w == int(900 * st.scale) && st.px_w != t.before
		why = fmt.tprintf("tree shown %v, width %d -> %d px", app.tree_shown, t.before, st.px_w)
		what = fmt.tprintf("window resized to 900x600 points (%dx%d px): click shows the tree, the code keeps focus", st.px_w, st.px_h)
	case .Bars_Shown:
		ok = arrived && l.vbar[2] > 0 && l.hbar[2] > 0 && l.tbar[2] > 0 && l.hbar[0] == l.gutter_w && l.vbar[1] + l.vbar[3] == l.hbar[1]
		why = fmt.tprintf("vbar %v hbar %v tbar %v", l.vbar, l.hbar, l.tbar)
		what = "long file, long line, long tree: three scroll bars; the code bars stop at the corner"
	case .V_Thumb_Drag:
		ok = arrived && app.view.top == nav.line_count(app.doc) - app.rows && mouse.drag == .None
		why = fmt.tprintf("top %d, want %d", app.view.top, nav.line_count(app.doc) - app.rows)
		what = "dragging the vertical thumb to the end shows the last line"
	case .V_Track_Click:
		ok = arrived && app.view.top == t.before - (app.rows - 1)
		why = fmt.tprintf("top %d -> %d", t.before, app.view.top)
		what = "a click on the track above the thumb goes one page up"
	case .Trackpad_H:
		ok = arrived && abs(app.view.left - (t.before + 10)) <= 1 && fmt.tprint(app.view.top) == t.want
		why = fmt.tprintf("left %d -> %d, top %s -> %d", t.before, app.view.left, t.want, app.view.top)
		what = "a sideways trackpad swipe of 10 columns (in points) scrolls 10 columns, not lines"
	case .H_Thumb_Drag:
		ok = arrived && app.view.left == nav.doc_max_cols(app.doc) - app.cols
		why = fmt.tprintf("left %d, want %d", app.view.left, nav.doc_max_cols(app.doc) - app.cols)
		what = "dragging the horizontal thumb to the end shows the end of the long line"
	case .Wheel_H:
		ok = arrived && app.view.left < t.before
		why = fmt.tprintf("left %d -> %d", t.before, app.view.left)
		what = "a sideways wheel (line units) scrolls back left"
	case .Key_Returns:
		ok = app.view.left == 0
		why = fmt.tprintf("left %d", app.view.left)
		what = "j moves the cursor and the view goes back to it"
	case .Tree_Thumb_Drag:
		ok = arrived && app.tree.scroll == len(app.tree.rows) - app.tree_rows && fmt.tprintf("%d/%d", app.view.top, app.view.left) == t.want
		why = fmt.tprintf("tree scroll %d, want %d", app.tree.scroll, len(app.tree.rows) - app.tree_rows)
		what = "dragging the tree's thumb to the end scrolls the tree only"
	case .Short_Doc:
		ok = arrived && app.doc != nil && app.doc.path == MOUSE_OTHER && l.vbar[2] == 0 && l.hbar[2] == 0
		what = "a short file has no code scroll bars"
	}
	if !ok && t.deadline > 0 && perf.now() < t.deadline {
		time.sleep(2 * time.Millisecond)
		perf.post_app_event(MOUSE_TEST_EVENT, i)
		return
	}
	t.deadline = 0
	capture: Capture
	render(&st.r, st.layer, app, l, 0, 0, &capture)
	st.dirty = false
	defer capture.buffer->release()
	// Pixel checks on the rendered frame.
	if ok && step == .Hover_Row {
		c := pixel(&capture, l.side_w - 3 * gc.cell_w, 4 * gc.line_h + gc.line_h / 2)
		ok = c == C_TREE_HOVER
		why = fmt.tprintf("hover pixel %v, want %v", c, C_TREE_HOVER)
	}
	if ok && step == .Sidebar_Leave {
		c := tooltip_pixel(st, &capture, l)
		ok = c != C_TOOLTIP
		why = "the tooltip is still drawn"
	}
	if ok && (step == .Sidebar_Hover || step == .Sidebar_Hide || step == .Sidebar_Hover_Hidden) {
		c := tooltip_pixel(st, &capture, l)
		ok = c == C_TOOLTIP
		why = fmt.tprintf("tooltip pixel %v, want %v", c, C_TOOLTIP)
	}
	if ok && step == .Bars_Shown {
		// The thumbs and the corner, in the frame.
		vb, hb := code_vbar(app, l), code_hbar(app, l)
		vs, _ := bar_thumb(vb)
		hs, _ := bar_thumb(hb)
		cv := pixel(&capture, vb.track[0] + vb.track[2] / 2, vb.track[1] + vs + 2)
		ch := pixel(&capture, hb.track[0] + hs + 2, hb.track[1] + hb.track[3] / 2)
		cc := pixel(&capture, l.vbar[0] + 1, l.hbar[1] + 1)
		ok = cv == C_BAR_THUMB && ch == C_BAR_THUMB && cc == C_BAR_TRACK
		why = fmt.tprintf("thumbs %v %v, corner %v", cv, ch, cc)
	}
	if ok && step == .H_Thumb_Drag {
		// The line numbers do not move sideways: "201" is still drawn in the gutter.
		row := 201 - 1 - app.view.top
		if row >= 0 && row < app.rows {
			y := l.text_y + row * gc.line_h + gc.line_h / 2
			lit := false
			for x in l.code_x ..< l.gutter_w {
				if c := pixel(&capture, x, y); c != C_BG && c != C_CURLINE {
					lit = true
					break
				}
			}
			ok = lit
			why = "no line number drawn"
		}
	}
	if ok && step == .Drag_Select {
		x, y := cell_point(st, app.view.top + 6, 2)
		c := pixel(&capture, x, y - gc.line_h / 3)
		ok = c == C_VISUAL
		why = fmt.tprintf("selection pixel %v, want %v", c, C_VISUAL)
	}
	shot := ""
	#partial switch step {
	case .Expand_Folder:
		shot = "30-mouse-expand.png"
	case .Hover_Row:
		shot = "31-mouse-hover.png"
	case .Drag_Select:
		shot = "32-mouse-select.png"
	case .Resize:
		shot = "33-mouse-resize.png"
	case .Ignored_Expand:
		shot = "34-mouse-ignored.png"
	case .Sidebar_Hover:
		shot = "35-sidebar-hover.png"
	case .Sidebar_Hover_Hidden:
		shot = "36-sidebar-hidden-hover.png"
	case .Sidebar_Show_Resized:
		shot = "37-sidebar-shown-resized.png"
	case .Bars_Shown:
		shot = "40-scrollbars.png"
	case .H_Thumb_Drag:
		shot = "41-scrolled-right.png"
	case .Tree_Thumb_Drag:
		shot = "42-tree-scrolled.png"
	}
	if ok && len(shot) > 0 && len(t.shots) > 0 {
		save_capture(&capture, fmt.tprintf("%s/%s", t.shots, shot))
	}
	fmt.printfln("  %s step %d: %s", "ok  " if ok else "FAIL", i, what)
	if !ok {
		fmt.printfln("       %s; events %d/%d, mode %v, doc %s, message %q", why, mouse.events, t.expect, app.mode, app.doc.path if app.doc != nil else "-", app.message)
		t.failed = true
		st.quit = true
		return
	}
	if step == max(Mouse_Step) {
		st.quit = true
		return
	}
	next := Mouse_Step(i + 1)
	if !act(st, next) {
		fmt.printfln("  FAIL step %d: its target is not on screen", i + 1)
		t.failed = true
		st.quit = true
		return
	}
	perf.post_app_event(MOUSE_TEST_EVENT, i + 1)
}

mstest_finish :: proc(st: ^State) -> int {
	t := st.mstest
	if !st.quit {
		t.failed = true
	}
	fmt.printfln("display scale %.1f, window %dx%d device pixels", st.scale, st.px_w, st.px_h)
	fmt.printfln("selftest-mouse: %s (%.0f ms)", "FAIL" if t.failed else "PASS", (perf.now() - t.t0) * 1000)
	return 1 if t.failed else 0
}
