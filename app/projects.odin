package main

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:strings"
import "core:sys/posix"
import NS "core:sys/darwin/Foundation"
import "core:unicode"
import "core:unicode/utf8"

import nav "../navcore"
import "../perf"

// The project launcher: the recent projects list (navcore/projects.odin), the folder
// chooser behind its "Open Folder…" row, and the project switcher in the title bar (a
// colored badge with the project's initials, its name, and a chevron, after the traffic
// lights; a click opens the list). A chosen folder opens in a new window, a separate
// zdit process started as Cmd-Shift-N starts one (spawn_window): `exe -- folder`, no
// shell. This window, its tabs, history, and terminal stay as they are. Local folders
// only.

// $ZDIT_RECENT_PROJECTS, else ~/Library/Application Support/zdit/recent-projects.
recent_projects_path :: proc() -> string {
	if p, ok := os.lookup_env("ZDIT_RECENT_PROJECTS", context.temp_allocator); ok {
		return p
	}
	home, ok := os.lookup_env("HOME", context.temp_allocator)
	if !ok {
		return ""
	}
	return fmt.tprintf("%s/Library/Application Support/zdit/recent-projects", home)
}

// After the events of a pass: opens what the list's Enter left (a folder, or the
// chooser's folder).
projects_after :: proc(st: ^State) {
	folder, choose := nav.projects_take(&st.app)
	if choose {
		st.dirty = true
		pick := st.choose if st.choose != nil else choose_folder_panel
		start := st.app.root[:max(strings.last_index_byte(st.app.root, '/'), 1)]
		dir, ok := pick(start)
		if !ok {
			return // cancelled: nothing to say
		}
		folder = dir
	}
	if len(folder) > 0 {
		st.dirty = true
		project_launch(st, folder)
	}
}

// Opens `dir` in a new window. A folder that is gone leaves the recent list; one that
// cannot be read is reported and not opened.
project_launch :: proc(st: ^State, dir: string) {
	app := &st.app
	name := nav.project_name(dir)
	if !nav.project_is_dir(dir) {
		nav.recent_forget(app.projects.path, dir)
		nav.set_message(app, "open project: %s is gone", dir)
		return
	}
	if posix.access(strings.clone_to_cstring(dir, context.temp_allocator), {.R_OK, .X_OK}) != .OK {
		nav.set_message(app, "open project: cannot read %s", dir)
		return
	}
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		nav.set_message(app, "open project: cannot find the zdit program file")
		return
	}
	spawn := st.spawn if st.spawn != nil else spawn_window
	if reason := spawn({exe, "--", dir}); len(reason) > 0 {
		nav.set_message(app, "open project: %s", reason)
		return
	}
	nav.set_message(app, "%s opens in a new window", name)
}

// The system's folder chooser, from `start`. Returns the folder, or ok = false when it
// was cancelled.
choose_folder_panel :: proc(start: string) -> (dir: string, ok: bool) {
	p := NS.OpenPanel.openPanel()
	p->setCanChooseFiles(false)
	p->setCanChooseDirectories(true)
	p->setAllowsMultipleSelection(false)
	p->setResolvesAliases(true)
	msgSend(nil, p, "setCanCreateDirectories:", NS.BOOL(true))
	msgSend(nil, p, "setPrompt:", NS.AT("Open"))
	msgSend(nil, p, "setMessage:", NS.AT("Choose a folder to open in a new zdit window"))
	if len(start) > 0 {
		s := NS.String.alloc()->initWithOdinString(start)
		defer s->release()
		u := NS.URL.alloc()->initFileURLWithPath(s)
		defer u->release()
		msgSend(nil, p, "setDirectoryURL:", u)
	}
	if p->runModal() != .OK {
		return "", false
	}
	urls := p->URLs()
	if urls == nil || urls->count() == 0 {
		return "", false
	}
	path := urls->objectAs(0, ^NS.URL)->fileSystemRepresentation()
	if path == nil {
		return "", false
	}
	return strings.clone(string(path), context.temp_allocator), true
}

// ---------------------------------------------------------------- the badge

// Badge colors, picked by a hash of the folder's path: the same project keeps its color.
@(private = "file")
BADGE_COLORS := [?]Color {
	{142, 92, 217, 255},
	{63, 134, 224, 255},
	{46, 160, 111, 255},
	{217, 122, 43, 255},
	{208, 78, 106, 255},
	{31, 158, 168, 255},
	{176, 138, 30, 255},
	{106, 111, 216, 255},
}

project_color :: proc(root: string) -> Color {
	return BADGE_COLORS[hash.fnv32a(transmute([]u8)root) % len(BADGE_COLORS)]
}

// Two letters for the badge, upper case: the first letters of the first two words
// ("cats-effect": CE, "my_app": MA, "fooBar": FB), else the first two letters ("zdit":
// ZD); a leading dot is skipped (".zdx": ZD). "?" when the name has no letter or digit.
project_initials :: proc(name: string, allocator := context.temp_allocator) -> string {
	out: [2]rune
	n := 0
	firsts: [dynamic]rune
	firsts.allocator = context.temp_allocator
	letters: [dynamic]rune
	letters.allocator = context.temp_allocator
	prev: rune = ' '
	for r in name {
		if unicode.is_letter(r) || unicode.is_digit(r) {
			start := !(unicode.is_letter(prev) || unicode.is_digit(prev)) || (unicode.is_upper(r) && unicode.is_lower(prev))
			if start {
				append(&firsts, r)
			}
			append(&letters, r)
		}
		prev = r
	}
	src := firsts[:] if len(firsts) >= 2 else letters[:]
	for r in src {
		if n == 2 {
			break
		}
		out[n] = unicode.to_upper(r)
		n += 1
	}
	if n == 0 {
		return "?"
	}
	return utf8.runes_to_string(out[:n], allocator)
}

// ---------------------------------------------------------------- the list

// The recent projects list, in the list panel over the view: the filter line, then one
// row per folder (its badge, its name, and its path when another listed folder has the
// same name), then "Open Folder…" under a line.
build_projects_screen :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	ps := &app.projects
	if !ps.open {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	gc := &r.gc
	cw, lh := gc.cell_w, gc.line_h
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + cw
	n := push_str(r, "> ", x, py, C_ACCENT)
	n += push_str(r, string(ps.query[:]), x + n * cw, py, C_FG)
	push_rect(r, x + n * cw, py, cw, lh, C_CURSOR)
	if len(ps.query) == 0 {
		push_ui_str(r, "search recent projects; Enter opens one in a new window", x + (n + 1) * cw, py, SYM_MUTED)
	}
	info := fmt.tprintf("%d recent", len(ps.all)) if len(ps.all) > 0 else "no recent projects yet"
	push_ui_str(r, info, px + pw - cw - ui_width(gc, info), py, SYM_MUTED)
	push_rect(r, px, py + lh, pw, max(1, cw / 8), C_BORDER)

	end := min(ps.scroll + app.picker_rows, len(ps.rows))
	for i in ps.scroll ..< end {
		row := ps.rows[i]
		ry := py + (i - ps.scroll + 1) * lh + lh / 8
		selected := i == ps.sel
		if selected {
			push_rect(r, px, ry, pw, lh, C_SELECT)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		if row == nav.PROJECT_OPEN_FOLDER {
			if i > 0 {
				push_rect(r, px + cw, ry, pw - 2 * cw, max(1, cw / 8), C_BORDER)
			}
			w := push_ui_str(r, "Open Folder…", x + 3 * cw, ry, on_select(C_ACCENT) if selected else C_ACCENT)
			push_ui_str(r, "choose a folder on this Mac", x + 3 * cw + w + cw, ry, muted)
			continue
		}
		path := ps.all[row]
		name := nav.project_name(path)
		// The badge: two cells, the initials on the project's color.
		inset := max(1, lh / 10)
		push_rect(r, x, ry + inset, 2 * cw, lh - 2 * inset, project_color(path))
		ini := project_initials(name)
		push_str(r, ini, x + (2 - utf8.rune_count(ini)) * cw / 2, ry, Color{255, 255, 255, 255})
		nx := x + 3 * cw
		room := px + pw - cw - nx
		w := push_ui_clipped(r, name, nx, ry, C_FG, room)
		if nav.project_name_shared(app, row) && room - w > 2 * cw {
			push_ui_clipped(r, nav.project_display(path), nx + w + cw, ry, muted, room - w - cw)
		}
	}
}

// ---------------------------------------------------------------- the title bar

// The switcher: an NSButton in a title bar accessory at the left, after the traffic
// lights. It is native, so dragging the title bar, the traffic lights, full screen,
// and VoiceOver work as usual. Its title is shortened to fit narrow windows.
Switcher :: struct {
	button:  ^NS.Object,
	view:    ^NS.View,
	name:    string, // the folder name (owned)
	width:   f64, // the window width (points) the title was fitted for
	pressed: bool, // clicked; handled by the main loop (chrome_tick)
}

switcher: Switcher

SWITCHER_BADGE :: 18 // points
SWITCHER_H :: 22
SWITCHER_TITLEBAR_H :: 28

@(objc_class = "NSButton")
NSButton :: struct {
	using _: NS.View,
}

@(objc_class = "NSTitlebarAccessoryViewController")
NSTitlebarAccessoryViewController :: struct {
	using _: NS.Object,
}

@(objc_class = "NSBezierPath")
NSBezierPath :: struct {
	using _: NS.Object,
}

@(objc_class = "NSGraphicsContext")
NSGraphicsContext :: struct {
	using _: NS.Object,
}

@(objc_class = "NSMutableAttributedString")
NSMutableAttributedString :: struct {
	using _: NS.Object,
}

// `text` in the system font at `size` and `weight`, in `color`; the last `tail` UTF-16
// units in `tail_color`, smaller and raised (the chevron). Autoreleased.
@(private = "file")
attributed :: proc(text: string, size, weight: f64, color: ^NS.Color, tail := 0, tail_color: ^NS.Color = nil) -> ^NS.Object {
	s := NS.String.alloc()->initWithOdinString(text)
	defer s->release()
	font := msgSend(^NS.Object, NSFont, "systemFontOfSize:weight:", NS.Float(size), NS.Float(weight))
	keys := [2]^NS.Object{NS.AT("NSFont"), NS.AT("NSColor")}
	vals := [2]^NS.Object{font, color}
	attrs := NS.Dictionary.dictionaryWithObjects(raw_data(vals[:]), raw_data(keys[:]), 2)
	m := msgSend(^NS.Object, msgSend(^NS.Object, NSMutableAttributedString, "alloc"), "initWithString:attributes:", s, attrs)
	units := msgSend(NS.UInteger, s, "length")
	if tail > 0 && tail_color != nil && NS.UInteger(tail) <= units {
		r := NS.Range{units - NS.UInteger(tail), NS.UInteger(tail)}
		msgSend(nil, m, "addAttribute:value:range:", NS.AT("NSColor"), tail_color, r)
		small := msgSend(^NS.Object, NSFont, "systemFontOfSize:weight:", NS.Float(size - 2), NS.Float(weight))
		msgSend(nil, m, "addAttribute:value:range:", NS.AT("NSFont"), small, r)
		lift := msgSend(^NS.Object, NS.Number, "numberWithDouble:", f64(size / 4))
		msgSend(nil, m, "addAttribute:value:range:", NS.AT("NSBaselineOffset"), lift, r)
	}
	return msgSend(^NS.Object, m, "autorelease")
}

// The badge as an image: the initials in white on a rounded square of the project's
// color, drawn at twice the point size.
@(private = "file")
switcher_badge :: proc(root: string) -> ^NS.Image {
	S :: SWITCHER_BADGE
	rep := NS.BitmapImageRep.alloc()->initWithBitmapDataPlanes(nil, 2 * S, 2 * S, 8, 4, true, false, NS.AT("NSCalibratedRGBColorSpace"), 0, 0)
	msgSend(nil, rep, "setSize:", NS.Size{S, S})
	gctx := msgSend(^NS.Object, NSGraphicsContext, "graphicsContextWithBitmapImageRep:", rep)
	msgSend(nil, NSGraphicsContext, "saveGraphicsState")
	msgSend(nil, NSGraphicsContext, "setCurrentContext:", gctx)
	c := project_color(root)
	fill := NS.Color.colorWithSRGBRed(NS.Float(c.r) / 255, NS.Float(c.g) / 255, NS.Float(c.b) / 255, 1)
	msgSend(nil, fill, "setFill")
	path := msgSend(^NS.Object, NSBezierPath, "bezierPathWithRoundedRect:xRadius:yRadius:", NS.Rect{{0, 0}, {S, S}}, NS.Float(4), NS.Float(4))
	msgSend(nil, path, "fill")
	white := NS.Color.colorWithSRGBRed(1, 1, 1, 1)
	text := attributed(project_initials(nav.project_name(root)), 9, 0.4, white)
	size := msgSend(NS.Size, text, "size")
	msgSend(nil, text, "drawAtPoint:", NS.Point{(S - size.width) / 2, (S - size.height) / 2})
	msgSend(nil, NSGraphicsContext, "restoreGraphicsState")
	img := NS.Image.alloc()->initWithSize({S, S})
	img->addRepresentation(cast(^NS.ImageRep)rep)
	rep->release()
	return img
}

// The button's title for a name shortened to `cells` letters (-1: the whole name):
// " name ⌄", " na… ⌄", or " ⌄" alone (the space keeps the name off the badge).
@(private = "file")
switcher_title :: proc(name: string, cells: int) -> ^NS.Object {
	label := name
	if cells >= 0 && cells < utf8.rune_count(name) {
		label = ""
		if cells > 0 {
			i := 0
			for _, b in name {
				if i == cells {
					label = fmt.tprintf("%s…", name[:b])
					break
				}
				i += 1
			}
		}
	}
	text := fmt.tprintf(" %s ⌄", label) if len(label) > 0 else " ⌄"
	fg := msgSend(^NS.Color, NS.Color, "labelColor")
	dim := msgSend(^NS.Color, NS.Color, "secondaryLabelColor")
	return attributed(text, 13, 0.23, fg, 1, dim)
}

@(private = "file")
switcher_press :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) {
	context = runtime.default_context()
	switcher.pressed = true
	perf.post_app_event(CHROME_WAKE_EVENT)
}

// Adds the switcher to the window's title bar (folder windows only).
switcher_init :: proc(st: ^State) {
	if !st.app.has_files || st.window == nil {
		return
	}
	cls := NS.objc_lookUpClass("ZditProjectSwitcher")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSObject"), "ZditProjectSwitcher", 0)
		NS.class_addMethod(cls, NS.sel_registerName("press:"), cast(NS.IMP)switcher_press, "v@:@")
		NS.objc_registerClassPair(cls)
	}
	target := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(cls, 0)), "init")
	delete(switcher.name)
	switcher.name = strings.clone(nav.project_name(st.app.root))
	b := msgSend(^NS.Object, msgSend(^NSButton, NSButton, "alloc"), "initWithFrame:", NS.Rect{{0, (SWITCHER_TITLEBAR_H - SWITCHER_H) / 2}, {120, SWITCHER_H}})
	msgSend(nil, b, "setBezelStyle:", NS.UInteger(13)) // NSBezelStyleAccessoryBar (Recessed)
	msgSend(nil, b, "setShowsBorderOnlyWhileMouseInside:", NS.BOOL(true))
	img := switcher_badge(st.app.root)
	msgSend(nil, b, "setImage:", img)
	img->release()
	msgSend(nil, b, "setImagePosition:", NS.UInteger(2)) // NSImageLeft
	msgSend(nil, b, "setImageHugsTitle:", NS.BOOL(true))
	msgSend(nil, b, "setTarget:", target)
	msgSend(nil, b, "setAction:", NS.sel_registerName("press:"))
	tip := NS.String.alloc()->initWithOdinString(fmt.tprintf("%s: open a recent project (⌥⌘N)", st.app.root))
	defer tip->release()
	msgSend(nil, b, "setToolTip:", tip)
	ax := NS.String.alloc()->initWithOdinString(fmt.tprintf("Project %s, open recent project", switcher.name))
	defer ax->release()
	msgSend(nil, b, "setAccessibilityLabel:", ax)
	view := NS.View.alloc()->initWithFrame({{0, 0}, {124, SWITCHER_TITLEBAR_H}})
	view->addSubview(cast(^NS.View)b)
	vc := msgSend(^NS.Object, msgSend(^NS.Object, NSTitlebarAccessoryViewController, "alloc"), "init")
	msgSend(nil, vc, "setView:", view)
	msgSend(nil, vc, "setLayoutAttribute:", NS.Integer(1)) // NSLayoutAttributeLeft
	msgSend(nil, st.window, "addTitlebarAccessoryViewController:", vc)
	switcher.button, switcher.view = b, view
	switcher.width = -1
	switcher_sync(st)
}

// The widest the switcher may be in a window `win_w` points wide.
switcher_room :: proc(win_w: f64) -> f64 {
	return clamp(win_w * 0.3, 48, 280)
}

// Fits the title to the window's width: the whole name when it fits, else shortened
// with "…", else the badge and the chevron only. Cheap when the width did not change.
switcher_sync :: proc(st: ^State) {
	b := switcher.button
	if b == nil {
		return
	}
	win_w := f64(msgSend(NS.Rect, st.window, "frame").size.width)
	if win_w == switcher.width {
		return
	}
	switcher.width = win_w
	room := switcher_room(win_w)
	cells := utf8.rune_count(switcher.name)
	w: f64
	for c := cells; c >= 0; c -= 1 {
		msgSend(nil, b, "setAttributedTitle:", switcher_title(switcher.name, c if c < cells else -1))
		w = f64(msgSend(NS.Size, b, "fittingSize").width)
		if w <= room || c == 0 {
			break
		}
	}
	w = min(w, room)
	msgSend(nil, b, "setFrame:", NS.Rect{{2, (SWITCHER_TITLEBAR_H - SWITCHER_H) / 2}, {NS.Float(w), SWITCHER_H}})
	msgSend(nil, switcher.view, "setFrame:", NS.Rect{{0, 0}, {NS.Float(w + 6), SWITCHER_TITLEBAR_H}})
}

// A click on the switcher: the list, with the keyboard (from the terminal too). Again:
// closes it.
switcher_click :: proc(st: ^State) {
	if st.term.keys {
		terminal_keys(st, false)
	}
	nav.handle_event(&st.app, nav.Key.Projects)
	st.dirty = true
}
