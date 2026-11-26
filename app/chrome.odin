package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// Window chrome: the native title bar in the app's dark colors, a useful title, and
// the sidebar button at the left of the status bar.
// The title bar stays native (traffic lights, dragging, double-click to zoom, full
// screen, the dimmed look of an inactive window). Only this window gets the dark
// appearance; no system setting changes.

CHROME_WAKE_EVENT :: 13 // wakes the main loop after an accessibility press

Chrome :: struct {
	title:      string, // the title last set (owned)
	ax_button:  ^NS.Object, // accessibility element for the sidebar button
	ax_shown:   bool, // the tree state its label was set for
	ax_rect:    [4]int, // the button rect its frame was set for (device pixels)
	ax_pressed: bool, // pressed through accessibility; handled by the main loop
}

chrome: Chrome

@(objc_class = "NSAppearance")
NSAppearance :: struct {
	using _: NS.Object,
}

@(objc_class = "NSArray")
NSArray :: struct {
	using _: NS.Object,
}

chrome_init :: proc(st: ^State) {
	w := st.window
	ap := msgSend(^NS.Object, NSAppearance, "appearanceNamed:", NS.AT("NSAppearanceNameDarkAqua"))
	if ap != nil {
		msgSend(nil, w, "setAppearance:", ap)
	}
	w->setTitlebarAppearsTransparent(true)
	bg := NS.Color.colorWithSRGBRed(NS.Float(C_PANEL.r) / 255, NS.Float(C_PANEL.g) / 255, NS.Float(C_PANEL.b) / 255, 1)
	w->setBackgroundColor(bg)
	chrome_title_update(st)
	if st.app.has_files {
		chrome_ax_init(st)
	}
}

// The title: the folder name, then the file shown, if any. Called after each frame; it
// only talks to AppKit when the title changed.
chrome_title_update :: proc(st: ^State) {
	app := &st.app
	root := app.root
	folder := root[strings.last_index_byte(root, '/') + 1:] if len(root) > 1 else root
	title := folder
	if app.doc != nil {
		title = fmt.tprintf("%s — %s", folder, app.doc.path)
	}
	if title == chrome.title && len(title) > 0 {
		return
	}
	delete(chrome.title)
	chrome.title = strings.clone(title)
	s := NS.String.alloc()->initWithOdinString(title)
	defer s->release()
	st.window->setTitle(s)
	// The path behind the title: Cmd-click on it shows the folders above.
	full := root
	if app.doc != nil {
		full = fmt.tprintf("%s/%s", root, app.doc.path)
	}
	f := NS.String.alloc()->initWithOdinString(full)
	defer f->release()
	msgSend(nil, st.window, "setRepresentedFilename:", f)
}

// ---------------------------------------------------------------- sidebar button

// The sidebar button at the left of the status bar (device pixels; w = 0 when the
// window has no folder tree).
sidebar_button :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (x, y, w, h: int) {
	if !app.has_files {
		return
	}
	// Clear of the window's rounded corner.
	return gc.cell_w, l.text_h, 3 * gc.cell_w, l.h - l.text_h
}

sidebar_button_label :: proc(app: ^nav.App) -> string {
	return "Hide sidebar" if app.tree_shown else "Show sidebar"
}

SIDEBAR_SHORTCUT :: "⌘B"

C_BUTTON_HOVER :: Color{58, 61, 68, 255}
C_TOOLTIP :: Color{24, 25, 28, 255}

// The icon: a window outline with its left pane filled while the sidebar is shown.
build_sidebar_button :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, bh := sidebar_button(app, gc, l)
	if bw == 0 {
		return
	}
	hover := mouse.on_sidebar
	if hover {
		inset := max(2, bh / 10)
		push_rect(r, bx, by + inset, bw, bh - 2 * inset, C_BUTTON_HOVER)
	}
	color := C_FG if hover else C_DIM
	iw := gc.cell_w * 2 - gc.cell_w / 8
	ih := min(gc.cell_w * 3 / 2, bh - 2 * max(2, bh / 5))
	ix := bx + (bw - iw) / 2
	iy := by + (bh - ih) / 2
	t := max(2, gc.cell_w / 9)
	push_frame(r, ix, iy, iw, ih, t, color)
	pane := iw * 2 / 5
	if app.tree_shown {
		push_rect(r, ix, iy, pane, ih, color)
	} else {
		push_rect(r, ix + pane - t / 2, iy, t, ih, color)
	}
}

// The tooltip above the button while the pointer is on it: what a click does, and the
// key that does the same.
build_sidebar_tooltip :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, _ := sidebar_button(app, gc, l)
	if bw == 0 || !mouse.on_sidebar {
		return
	}
	label := sidebar_button_label(app)
	cells := len(label) + 2 + 2 // label, gap, ⌘B
	pad := gc.cell_w
	tw := cells * gc.cell_w + 2 * pad
	th := gc.line_h + gc.line_h / 2
	tx := clamp(bx, 0, max(l.w - tw, 0))
	ty := by - th - gc.line_h / 4
	push_rect(r, tx - 1, ty - 1, tw + 2, th + 2, C_BORDER)
	push_rect(r, tx, ty, tw, th, C_TOOLTIP)
	top := ty + (th - gc.line_h) / 2
	n := push_str(r, label, tx + pad, top, C_FG)
	push_str(r, SIDEBAR_SHORTCUT, tx + pad + (n + 2) * gc.cell_w, top, C_DIM)
}

// Same as Cmd-B.
sidebar_button_press :: proc(st: ^State) {
	nav.handle_event(&st.app, nav.Key.Toggle_Tree)
	st.dirty = true
}

// ---------------------------------------------------------------- accessibility

// VoiceOver and other assistive apps see the sidebar button as a button with a label
// that says what it does ("Hide sidebar" / "Show sidebar") and the key in its help.
// AXPress does what a click does. The element is a subclass of NSAccessibilityElement,
// made at run time, with its frame in the content view's coordinates.
@(private = "file")
chrome_ax_init :: proc(st: ^State) {
	cls := NS.objc_lookUpClass("ZditSidebarButton")
	if cls == nil {
		base := NS.objc_lookUpClass("NSAccessibilityElement")
		if base == nil {
			return
		}
		cls = NS.objc_allocateClassPair(base, "ZditSidebarButton", 0)
		press :: proc "c" (self: NS.id, cmd: NS.SEL) -> NS.BOOL {
			context = runtime.default_context()
			chrome.ax_pressed = true
			perf.post_app_event(CHROME_WAKE_EVENT)
			return true
		}
		NS.class_addMethod(cls, NS.sel_registerName("accessibilityPerformPress"), cast(NS.IMP)press, "B@:")
		NS.objc_registerClassPair(cls)
	}
	el := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(cls, 0)), "init")
	msgSend(nil, el, "setAccessibilityRole:", NS.AT("AXButton"))
	msgSend(nil, el, "setAccessibilityParent:", st.view)
	help := NS.String.alloc()->initWithOdinString("Shortcut: Command-B")
	defer help->release()
	msgSend(nil, el, "setAccessibilityHelp:", help)
	arr := msgSend(^NS.Object, NSArray, "arrayWithObject:", el)
	msgSend(nil, st.view, "setAccessibilityChildren:", arr)
	chrome.ax_button = el
	chrome.ax_rect = {-1, -1, -1, -1}
	chrome.ax_shown = !st.app.tree_shown
}

// Applies an accessibility press. Called before the frame is drawn.
chrome_tick :: proc(st: ^State) {
	if chrome.ax_pressed {
		chrome.ax_pressed = false
		sidebar_button_press(st)
	}
}

// Keeps the title, and the accessibility label and frame, in step with the frame just
// drawn. Cheap when nothing changed.
chrome_sync :: proc(st: ^State) {
	chrome_title_update(st)
	el := chrome.ax_button
	if el == nil {
		return
	}
	app := &st.app
	if chrome.ax_shown != app.tree_shown {
		chrome.ax_shown = app.tree_shown
		s := NS.String.alloc()->initWithOdinString(sidebar_button_label(app))
		defer s->release()
		msgSend(nil, el, "setAccessibilityLabel:", s)
		msgSend(nil, el, "setAccessibilityValue:", NS.AT("shown") if app.tree_shown else NS.AT("hidden"))
	}
	x, y, w, h := sidebar_button(app, &st.r.gc, st.layout)
	rect := [4]int{x, y, w, h}
	if rect != chrome.ax_rect {
		chrome.ax_rect = rect
		// The content view is not flipped: y grows upward, in points.
		b := st.view->bounds()
		s := st.scale
		frame := NS.Rect{{NS.Float(f64(x) / s), NS.Float(f64(b.size.height) - f64(y + h) / s)}, {NS.Float(f64(w) / s), NS.Float(f64(h) / s)}}
		msgSend(nil, el, "setAccessibilityFrameInParentSpace:", frame)
	}
}
