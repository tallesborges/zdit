package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import NS "core:sys/darwin/Foundation"
import "core:unicode/utf8"

import nav "../navcore"
import "../perf"

// Window chrome: the native title bar in the app's dark colors, a useful title, the
// sidebar and terminal buttons at the left of the status bar, the ZDX chat button at its
// right, and accessibility for them, the tab count, and the Git changes button at the
// far right (render_changes.odin).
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
	ax_tabs:    ^NS.Object, // accessibility element for the tab count (tabs.odin)
	tabs_text:  string, // its label as last set (owned); "" while it is not listed
	tabs_rect:  [4]int,
	// The Git changes button at the right of the status bar (render_changes.odin).
	ax_changes:         ^NS.Object,
	ax_changes_shown:   bool,
	ax_changes_rect:    [4]int,
	ax_changes_pressed: bool,
	// The terminal button, right of the sidebar button (Cmd-J).
	ax_term:         ^NS.Object,
	ax_term_shown:   bool,
	ax_term_rect:    [4]int,
	ax_term_pressed: bool,
	// The ZDX chat button, left of the Git changes button (Cmd-L).
	ax_chat:         ^NS.Object,
	ax_chat_shown:   bool,
	ax_chat_rect:    [4]int,
	ax_chat_pressed: bool,
}

@(thread_local) // main thread only; tests drive it from several threads
chrome: Chrome

// Held while chrome_ax_init looks up and registers its Objective-C classes: tests run it
// on several threads at once, and a class pair must be allocated only once.
@(private = "file")
ax_class_lock: sync.Mutex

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
		switcher_init(st)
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
		title = fmt.tprintf("%s — %s%s", folder, app.doc.path, " ● modified" if nav.doc_dirty(app, app.doc) else "")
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
	if !app.has_files && !app.lone { // file-first: a press opens the project and its tree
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

// ---------------------------------------------------------------- terminal button

// The terminal button, right of the sidebar button (device pixels; w = 0 when the window
// has no folder tree, or when it would reach the chat or Git changes button).
terminal_button :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (x, y, w, h: int) {
	sx, _, sw, _ := sidebar_button(app, gc, l)
	if sw == 0 {
		return
	}
	x, w = sx + sw, 3 * gc.cell_w
	if cx, _, cw, _ := chat_button(app, gc, l); cw > 0 && x + w > cx - gc.cell_w {
		return 0, 0, 0, 0
	}
	if cx, _, cw, _ := changes_button(app, gc, l); cw > 0 && x + w > cx - gc.cell_w {
		return 0, 0, 0, 0
	}
	return x, l.text_h, w, l.h - l.text_h
}

terminal_button_label :: proc(shown: bool) -> string {
	return "Hide terminal (⌘J)" if shown else "Show terminal (⌘J)"
}

// The icon: ">_" in the text color while the panel is open, with an accent line under
// it; dimmed while it is hidden.
build_terminal_button :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, bh := terminal_button(app, gc, l)
	if bw == 0 {
		return
	}
	inset := max(2, bh / 10)
	if mouse.on_terminal {
		push_rect(r, bx, by + inset, bw, bh - 2 * inset, C_BUTTON_HOVER)
	}
	color := C_FG if r.term_shown || mouse.on_terminal else C_DIM
	tx := bx + (bw - 2 * gc.cell_w) / 2
	push_str(r, ">_", tx, by + (bh - gc.line_h) / 2, color)
	if r.term_shown {
		t := max(2, gc.cell_w / 9)
		push_rect(r, tx, by + bh - inset - t, 2 * gc.cell_w, t, C_ACCENT)
	}
}

// The tooltip above the button while the pointer is on it: "Show terminal (⌘J)".
build_terminal_tooltip :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, _ := terminal_button(app, gc, l)
	if bw == 0 || !mouse.on_terminal {
		return
	}
	label := terminal_button_label(r.term_shown)
	key := strings.index_byte(label, '(')
	pad := gc.cell_w
	tw := utf8.rune_count(label) * gc.cell_w + 2 * pad
	th := gc.line_h + gc.line_h / 2
	tx := clamp(bx, 0, max(l.w - tw, 0))
	ty := by - th - gc.line_h / 4
	push_rect(r, tx - 1, ty - 1, tw + 2, th + 2, C_BORDER)
	push_rect(r, tx, ty, tw, th, C_TOOLTIP)
	top := ty + (th - gc.line_h) / 2
	n := push_str(r, label[:key], tx + pad, top, C_FG)
	push_str(r, label[key:], tx + pad + n * gc.cell_w, top, C_DIM)
}

// Same as Cmd-J.
terminal_button_press :: proc(st: ^State) {
	terminal_toggle(st)
	st.dirty = true
}

// ---------------------------------------------------------------- chat button

// The ZDX chat button, left of the Git changes button at the right of the status bar
// (device pixels; w = 0 when the window has no folder, or when it would reach the
// sidebar button).
chat_button :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (x, y, w, h: int) {
	cx, _, cw, _ := changes_button(app, gc, l)
	if cw == 0 {
		return
	}
	w = 3 * gc.cell_w
	x = cx - w
	if sx, _, sw, _ := sidebar_button(app, gc, l); x < sx + sw + gc.cell_w {
		return 0, 0, 0, 0
	}
	return x, l.text_h, w, l.h - l.text_h
}

chat_button_label :: proc(shown: bool) -> string {
	return "Hide ZDX chat (⌘L)" if shown else "Show ZDX chat (⌘L)"
}

// The icon: a speech bubble with three dots; filled, in the text color, with an accent
// line under it while the pane is shown; an outline, dimmed, while it is hidden.
build_chat_button :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, bh := chat_button(app, gc, l)
	if bw == 0 {
		return
	}
	inset := max(2, bh / 10)
	if mouse.on_chat_button {
		push_rect(r, bx, by + inset, bw, bh - 2 * inset, C_BUTTON_HOVER)
	}
	shown := app.chat.shown
	color := C_FG if shown || mouse.on_chat_button else C_DIM
	t := max(2, gc.cell_w / 9)
	iw := gc.cell_w * 2 - gc.cell_w / 8
	full := min(gc.cell_w * 3 / 2, bh - 2 * max(2, bh / 5))
	tail := max(t, full / 4)
	ih := full - tail
	ix := bx + (bw - iw) / 2
	iy := by + (bh - full) / 2
	if shown {
		push_rect(r, ix, iy, iw, ih, color)
	} else {
		push_frame(r, ix, iy, iw, ih, t, color)
	}
	// The tail: a small triangle down and to the left, under the bubble's left part.
	tx := ix + iw / 4
	tw := max(tail, 2 * t)
	for k in 0 ..< tail {
		w := max(t, tw * (tail - k) / tail)
		push_rect(r, tx + tw - w, iy + ih - t + k, w, 1, color)
	}
	// Three dots in the middle: cut out of the filled bubble, or drawn in the outline.
	dot := t
	gap := max(dot, (iw - 2 * t - 3 * dot) / 4)
	dx := ix + (iw - 3 * dot - 2 * gap) / 2
	dy := iy + (ih - dot) / 2
	for i in 0 ..< 3 {
		push_rect(r, dx + i * (dot + gap), dy, dot, dot, C_STATUS if shown else color)
	}
	if shown {
		push_rect(r, ix, by + bh - inset - t, iw, t, C_ACCENT)
	}
}

// The tooltip above the button while the pointer is on it: "Show ZDX chat (⌘L)", kept
// inside the window at its right edge.
build_chat_tooltip :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	bx, by, bw, _ := chat_button(app, gc, l)
	if bw == 0 || !mouse.on_chat_button {
		return
	}
	label := chat_button_label(app.chat.shown)
	key := strings.index_byte(label, '(')
	pad := gc.cell_w
	tw := utf8.rune_count(label) * gc.cell_w + 2 * pad
	th := gc.line_h + gc.line_h / 2
	tx := clamp(bx + bw - tw, 0, max(l.w - tw, 0))
	ty := by - th - gc.line_h / 4
	push_rect(r, tx - 1, ty - 1, tw + 2, th + 2, C_BORDER)
	push_rect(r, tx, ty, tw, th, C_TOOLTIP)
	top := ty + (th - gc.line_h) / 2
	n := push_str(r, label[:key], tx + pad, top, C_FG)
	push_str(r, label[key:], tx + pad + n * gc.cell_w, top, C_DIM)
}

// Shows the pane with the keyboard, as Cmd-L without a code selection; hides it while it
// is shown, also when the keyboard is elsewhere. Code selected stays where it is: a
// click attaches nothing.
chat_button_press :: proc(st: ^State) {
	app := &st.app
	if app.chat.shown {
		nav.chat_hide(app)
	} else {
		nav.chat_toggle(app)
		if app.chat.keys {
			chat_take_keys(st)
		}
	}
	st.dirty = true
}

// ---------------------------------------------------------------- accessibility

// VoiceOver and other assistive apps see the sidebar button as a button with a label
// that says what it does ("Hide sidebar" / "Show sidebar") and the key in its help.
// AXPress does what a click does. The element is a subclass of NSAccessibilityElement,
// made at run time, with its frame in the content view's coordinates.
@(private = "file")
chrome_ax_init :: proc(st: ^State) {
	sync.mutex_lock(&ax_class_lock)
	defer sync.mutex_unlock(&ax_class_lock)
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
	// The Git changes button: a button the same way, with its own press.
	ccls := NS.objc_lookUpClass("ZditChangesButton")
	if ccls == nil {
		ccls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSAccessibilityElement"), "ZditChangesButton", 0)
		press_changes :: proc "c" (self: NS.id, cmd: NS.SEL) -> NS.BOOL {
			context = runtime.default_context()
			chrome.ax_changes_pressed = true
			perf.post_app_event(CHROME_WAKE_EVENT)
			return true
		}
		NS.class_addMethod(ccls, NS.sel_registerName("accessibilityPerformPress"), cast(NS.IMP)press_changes, "B@:")
		NS.objc_registerClassPair(ccls)
	}
	ch := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(ccls, 0)), "init")
	msgSend(nil, ch, "setAccessibilityRole:", NS.AT("AXButton"))
	msgSend(nil, ch, "setAccessibilityParent:", st.view)
	chelp := NS.String.alloc()->initWithOdinString("Shortcut: Control-Shift-G")
	defer chelp->release()
	msgSend(nil, ch, "setAccessibilityHelp:", chelp)
	chrome.ax_changes = ch
	chrome.ax_changes_rect = {-1, -1, -1, -1}
	chrome.ax_changes_shown = !st.app.changes.shown
	// The terminal button: a button the same way, with its own press.
	tcls := NS.objc_lookUpClass("ZditTerminalButton")
	if tcls == nil {
		tcls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSAccessibilityElement"), "ZditTerminalButton", 0)
		press_term :: proc "c" (self: NS.id, cmd: NS.SEL) -> NS.BOOL {
			context = runtime.default_context()
			chrome.ax_term_pressed = true
			perf.post_app_event(CHROME_WAKE_EVENT)
			return true
		}
		NS.class_addMethod(tcls, NS.sel_registerName("accessibilityPerformPress"), cast(NS.IMP)press_term, "B@:")
		NS.objc_registerClassPair(tcls)
	}
	te := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(tcls, 0)), "init")
	msgSend(nil, te, "setAccessibilityRole:", NS.AT("AXButton"))
	msgSend(nil, te, "setAccessibilityParent:", st.view)
	thelp := NS.String.alloc()->initWithOdinString("Shortcut: Command-J")
	defer thelp->release()
	msgSend(nil, te, "setAccessibilityHelp:", thelp)
	chrome.ax_term = te
	chrome.ax_term_rect = {-1, -1, -1, -1}
	chrome.ax_term_shown = !st.term.shown
	// The ZDX chat button: a button the same way, with its own press.
	acls := NS.objc_lookUpClass("ZditChatButton")
	if acls == nil {
		acls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSAccessibilityElement"), "ZditChatButton", 0)
		press_chat :: proc "c" (self: NS.id, cmd: NS.SEL) -> NS.BOOL {
			context = runtime.default_context()
			chrome.ax_chat_pressed = true
			perf.post_app_event(CHROME_WAKE_EVENT)
			return true
		}
		NS.class_addMethod(acls, NS.sel_registerName("accessibilityPerformPress"), cast(NS.IMP)press_chat, "B@:")
		NS.objc_registerClassPair(acls)
	}
	ae := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(acls, 0)), "init")
	msgSend(nil, ae, "setAccessibilityRole:", NS.AT("AXButton"))
	msgSend(nil, ae, "setAccessibilityParent:", st.view)
	ahelp := NS.String.alloc()->initWithOdinString("Shortcut: Command-L")
	defer ahelp->release()
	msgSend(nil, ae, "setAccessibilityHelp:", ahelp)
	chrome.ax_chat = ae
	chrome.ax_chat_rect = {-1, -1, -1, -1}
	chrome.ax_chat_shown = !st.app.chat.shown
	// The tab count: static text that reads "Tab 7 of 14 open files (...)". Listed only
	// while the count is drawn.
	tabs := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(NS.objc_lookUpClass("NSAccessibilityElement"), 0)), "init")
	msgSend(nil, tabs, "setAccessibilityRole:", NS.AT("AXStaticText"))
	msgSend(nil, tabs, "setAccessibilityParent:", st.view)
	chrome.ax_tabs = tabs
	chrome.ax_button = el
	chrome.ax_rect = {-1, -1, -1, -1}
	chrome.ax_shown = !st.app.tree_shown
	chrome_ax_children(st, false)
}

// The view's accessibility children: the sidebar, terminal, chat, and changes buttons,
// and the tab count while it is drawn.
@(private = "file")
chrome_ax_children :: proc(st: ^State, tabs: bool) {
	objs := [5]^NS.Object{chrome.ax_button, chrome.ax_term, chrome.ax_chat, chrome.ax_changes, chrome.ax_tabs}
	arr := msgSend(^NS.Object, NSArray, "arrayWithObjects:count:", &objs[0], NS.UInteger(5 if tabs else 4))
	msgSend(nil, st.view, "setAccessibilityChildren:", arr)
}

// Applies an accessibility press. Called before the frame is drawn.
chrome_tick :: proc(st: ^State) {
	if chrome.ax_pressed {
		chrome.ax_pressed = false
		sidebar_button_press(st)
	}
	if chrome.ax_changes_pressed {
		chrome.ax_changes_pressed = false
		nav.toggle_changes_pane(&st.app)
		st.dirty = true
	}
	if chrome.ax_term_pressed {
		chrome.ax_term_pressed = false
		terminal_button_press(st)
	}
	if chrome.ax_chat_pressed {
		chrome.ax_chat_pressed = false
		chat_button_press(st)
	}
	if switcher.pressed {
		switcher.pressed = false
		switcher_click(st)
	}
}

// Keeps the title, and the accessibility label and frame, in step with the frame just
// drawn. Cheap when nothing changed.
chrome_sync :: proc(st: ^State) {
	if st.app.project_opened {
		// A file-first window's project opened (nav.project_activate): its folder chrome.
		st.app.project_opened = false
		chrome_ax_init(st)
		switcher_init(st)
	}
	chrome_title_update(st)
	switcher_sync(st)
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
		msgSend(nil, el, "setAccessibilityFrameInParentSpace:", ax_frame(st, rect))
	}
	if ch := chrome.ax_changes; ch != nil {
		if chrome.ax_changes_shown != app.changes.shown {
			chrome.ax_changes_shown = app.changes.shown
			s := NS.String.alloc()->initWithOdinString(changes_button_label(app))
			defer s->release()
			msgSend(nil, ch, "setAccessibilityLabel:", s)
			msgSend(nil, ch, "setAccessibilityValue:", NS.AT("shown") if app.changes.shown else NS.AT("hidden"))
		}
		cx, cy, cw, chh := changes_button(app, &st.r.gc, st.layout)
		crect := [4]int{cx, cy, cw, chh}
		if crect != chrome.ax_changes_rect {
			chrome.ax_changes_rect = crect
			msgSend(nil, ch, "setAccessibilityFrameInParentSpace:", ax_frame(st, crect))
		}
	}
	if te := chrome.ax_term; te != nil {
		if chrome.ax_term_shown != st.term.shown {
			chrome.ax_term_shown = st.term.shown
			s := NS.String.alloc()->initWithOdinString(terminal_button_label(st.term.shown))
			defer s->release()
			msgSend(nil, te, "setAccessibilityLabel:", s)
			msgSend(nil, te, "setAccessibilityValue:", NS.AT("shown") if st.term.shown else NS.AT("hidden"))
		}
		tx, ty, tw, th := terminal_button(app, &st.r.gc, st.layout)
		trect := [4]int{tx, ty, tw, th}
		if trect != chrome.ax_term_rect {
			chrome.ax_term_rect = trect
			msgSend(nil, te, "setAccessibilityFrameInParentSpace:", ax_frame(st, trect))
			msgSend(nil, te, "setAccessibilityHidden:", NS.BOOL(tw == 0))
		}
	}
	if ae := chrome.ax_chat; ae != nil {
		if chrome.ax_chat_shown != app.chat.shown {
			chrome.ax_chat_shown = app.chat.shown
			s := NS.String.alloc()->initWithOdinString(chat_button_label(app.chat.shown))
			defer s->release()
			msgSend(nil, ae, "setAccessibilityLabel:", s)
			msgSend(nil, ae, "setAccessibilityValue:", NS.AT("shown") if app.chat.shown else NS.AT("hidden"))
		}
		ax, ay, aw, ah := chat_button(app, &st.r.gc, st.layout)
		arect := [4]int{ax, ay, aw, ah}
		if arect != chrome.ax_chat_rect {
			chrome.ax_chat_rect = arect
			msgSend(nil, ae, "setAccessibilityFrameInParentSpace:", ax_frame(st, arect))
			msgSend(nil, ae, "setAccessibilityHidden:", NS.BOOL(aw == 0))
		}
	}
	chrome_tabs_sync(st)
}

// Device-pixel rect (top-left origin) -> the content view's frame space (points,
// y upward: the view is not flipped).
@(private = "file")
ax_frame :: proc(st: ^State, r: [4]int) -> NS.Rect {
	b := st.view->bounds()
	s := st.scale
	return {{NS.Float(f64(r[0]) / s), NS.Float(f64(b.size.height) - f64(r[1] + r[3]) / s)}, {NS.Float(f64(r[2]) / s), NS.Float(f64(r[3]) / s)}}
}

@(private = "file")
chrome_tabs_sync :: proc(st: ^State) {
	el := chrome.ax_tabs
	if el == nil {
		return
	}
	s := tab_strip(&st.app, &st.r.gc, st.layout)
	text := tab_count_help(s) if s.count[2] > 0 else ""
	if text != chrome.tabs_text {
		was_listed := len(chrome.tabs_text) > 0
		delete(chrome.tabs_text)
		chrome.tabs_text = strings.clone(text)
		if len(text) > 0 {
			ns := NS.String.alloc()->initWithOdinString(text)
			defer ns->release()
			msgSend(nil, el, "setAccessibilityLabel:", ns)
		}
		if was_listed != (len(text) > 0) {
			chrome_ax_children(st, len(text) > 0)
		}
	}
	if len(text) > 0 && s.count != chrome.tabs_rect {
		chrome.tabs_rect = s.count
		msgSend(nil, el, "setAccessibilityFrameInParentSpace:", ax_frame(st, s.count))
	}
}
