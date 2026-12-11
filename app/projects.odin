package main

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:strings"
import "core:sys/posix"
import NS "core:sys/darwin/Foundation"
import "core:unicode"
import "core:unicode/utf8"

import nav "../navcore"
import "../perf"

// The project list's app side (navcore/projects.odin): the choices it leaves are run
// here. Open here shows or adds a session in this window (sessions.odin); open in a new
// window starts a separate zdit process as Cmd-Shift-N does (spawn_window): `exe --
// folder`, no shell, and that window gets its own terminal (nothing moves to it). The
// folder chooser is behind "Open Folder…". The project switcher in the title bar (a
// colored badge with the project's initials, its name, and a chevron, after the
// traffic lights) opens the list. Local folders only.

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

// After the events of a pass: runs what the list left (open here, open in a new window,
// the chooser first, or close a project of this window).
projects_after :: proc(st: ^State) {
	action, folder := nav.projects_take(&st.app)
	if action == .None {
		return
	}
	st.dirty = true
	if action == .Choose_Here || action == .Choose_New_Window {
		pick := st.choose if st.choose != nil else choose_folder_panel
		start := st.app.root[:max(strings.last_index_byte(st.app.root, '/'), 1)]
		dir, ok := pick(start)
		if !ok {
			return // cancelled: nothing to say
		}
		folder = dir
		action = .Open_Here if action == .Choose_Here else .Open_New_Window
	}
	#partial switch action {
	case .Open_Here:
		project_open_here(st, folder)
	case .Open_New_Window:
		project_launch(st, folder)
	case .Close:
		project_close(st, folder)
	}
}

// Whether `dir` can be opened: a folder this user can read. A folder that is gone
// leaves the recent list. Says why not.
project_launchable :: proc(st: ^State, dir: string) -> bool {
	app := &st.app
	if !nav.project_is_dir(dir) {
		nav.recent_forget(app.projects.path, dir)
		nav.set_message(app, "open project: %s is gone", dir)
		return false
	}
	if posix.access(strings.clone_to_cstring(dir, context.temp_allocator), {.R_OK, .X_OK}) != .OK {
		nav.set_message(app, "open project: cannot read %s", dir)
		return false
	}
	return true
}

// Opens `dir` in a new window (a new zdit process; this window stays as it is).
project_launch :: proc(st: ^State, dir: string) {
	app := &st.app
	if !project_launchable(st, dir) {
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
	nav.set_message(app, "%s opens in a new window", nav.project_name(dir))
}

// Cmd-O: a file or a folder from the system's chooser. A folder opens as a project of
// this window (shown as it was left when it is open here; else added, with its README).
// A file opens in the project of this window that holds it, else in the recent project
// that holds it (added here), else in its folder (added here). Cancel changes nothing.
// Other projects, their edits, and their terminals are not touched.
open_chooser :: proc(st: ^State) {
	pick := st.choose_open if st.choose_open != nil else choose_open_panel
	path, ok := pick(st.app.root)
	if !ok {
		return
	}
	path = strings.trim_right(path, "/") if len(path) > 1 else path
	if nav.project_is_dir(path) {
		project_open_here(st, path)
		return
	}
	if !os.is_file(path) {
		nav.set_message(&st.app, "open: %s is gone", path)
		return
	}
	// The deepest project root above the file: this window's first, then the recent ones.
	under :: proc(root, path: string) -> bool {
		return len(root) > 0 && strings.has_prefix(path, root) && len(path) > len(root) && path[len(root)] == '/'
	}
	best := ""
	for s in st.sessions {
		if under(s.app.root, path) && len(s.app.root) > len(best) {
			best = s.app.root
		}
	}
	if len(best) == 0 {
		for r in nav.recent_read(st.app.projects.path, context.temp_allocator) {
			if under(r, path) && len(r) > len(best) {
				best = r
			}
		}
	}
	if len(best) == 0 {
		best = path[:max(strings.last_index_byte(path, '/'), 1)]
	}
	best = strings.clone(best, context.temp_allocator)
	project_open_here(st, best, path[len(best) + 1:] if len(best) > 1 else path[1:])
}

// The system's chooser for Cmd-O: one file or folder, from `start`.
choose_open_panel :: proc(start: string) -> (path: string, ok: bool) {
	p := NS.OpenPanel.openPanel()
	p->setCanChooseFiles(true)
	p->setCanChooseDirectories(true)
	p->setAllowsMultipleSelection(false)
	p->setResolvesAliases(true)
	msgSend(nil, p, "setPrompt:", NS.AT("Open"))
	msgSend(nil, p, "setMessage:", NS.AT("Choose a file or a folder to open in this window"))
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
	cpath := urls->objectAs(0, ^NS.URL)->fileSystemRepresentation()
	if cpath == nil {
		return "", false
	}
	return strings.clone(string(cpath), context.temp_allocator), true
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

// A project's badge color, from a hash of its full path (without a trailing slash): the
// same folder always gets the same color. There are BADGE_HUES hues, 30 degrees apart,
// each in two shades, so two folders with the same name get colors that are clearly
// apart, except one time in BADGE_HUES * 2. Muted: medium saturation and lightness,
// made darker where needed so the white initials read at BADGE_CONTRAST or more.
BADGE_CONTRAST :: 4.8
BADGE_TEXT :: Color{250, 250, 250, 255}
BADGE_HUES :: 12

project_color :: proc(root: string) -> Color {
	p := strings.trim_right(root, "/") if len(root) > 1 else root
	h := hash.fnv32a(transmute([]u8)p)
	// Mixed (MurmurHash3's finalizer): paths that differ in a few letters land on
	// unrelated hues.
	h ~= h >> 16
	h *= 0x85ebca6b
	h ~= h >> 13
	h *= 0xc2b2ae35
	h ~= h >> 16
	hue := f64(h % BADGE_HUES) * (360.0 / BADGE_HUES) + 10
	sat := 0.42
	// The lighter shade: as light as the initials allow, at most 0.46. The darker one:
	// 0.09 below it.
	light := 0.46
	c := hsl_color(hue, sat, light)
	for contrast_ratio(BADGE_TEXT, c) < BADGE_CONTRAST && light > 0.1 {
		light -= 0.01
		c = hsl_color(hue, sat, light)
	}
	if (h / BADGE_HUES) % 2 == 1 {
		c = hsl_color(hue, sat, light - 0.09)
	}
	return c
}

@(private = "file")
hsl_color :: proc(hue, s, l: f64) -> Color {
	c := (1 - abs(2 * l - 1)) * s
	hp := hue / 60
	x := c * (1 - abs(math.mod(hp, 2) - 1))
	r, g, b: f64
	switch {
	case hp < 1:
		r, g, b = c, x, 0
	case hp < 2:
		r, g, b = x, c, 0
	case hp < 3:
		r, g, b = 0, c, x
	case hp < 4:
		r, g, b = 0, x, c
	case hp < 5:
		r, g, b = x, 0, c
	case:
		r, g, b = c, 0, x
	}
	m := l - c / 2
	to :: proc(v: f64) -> u8 {return u8(clamp(math.round(v * 255), 0, 255))}
	return {to(r + m), to(g + m), to(b + m), 255}
}

// The WCAG contrast ratio of two colors.
contrast_ratio :: proc(a, b: Color) -> f64 {
	lum :: proc(c: Color) -> f64 {
		ch :: proc(v: u8) -> f64 {
			x := f64(v) / 255
			return x / 12.92 if x <= 0.03928 else math.pow((x + 0.055) / 1.055, 2.4)
		}
		return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b)
	}
	la, lb := lum(a), lum(b)
	return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}

// Where a list row's badge goes, in device pixels, for a row at (x, y): two and a third
// cells wide and 72% of the line high, centered in the row, leaving two thirds of a cell
// before the name (which starts three cells in, as before).
project_badge_rect :: proc(gc: ^Glyph_Cache, x, y: int) -> [4]int {
	cw, lh := gc.cell_w, gc.line_h
	w := 2 * cw + cw / 3
	h := lh * 18 / 25
	return {x, y + (lh - h) / 2, w, h}
}

// The badge of a list row: the initials in a small semibold font, centered both ways on
// the project's color, with rounded corners (as the title bar's badge).
push_project_badge :: proc(r: ^Renderer, root: string, x, y: int) {
	gc := &r.gc
	b := project_badge_rect(gc, x, y)
	push_round_rect(r, b[0], b[1], b[2], b[3], max(2, b[3] * 2 / 9), project_color(root))
	ini := project_initials(nav.project_name(root))
	// The ink box of the initials: its width and its top and bottom from the baseline.
	w := 0.0
	top, bot := max(i32), min(i32)
	for ch in ini {
		g := badge_glyph(gc, ch)
		w += f64(g.adv)
		if g.w > 0 {
			top, bot = min(top, g.oy), max(bot, g.oy + g.h)
		}
	}
	if top > bot {
		return
	}
	// Pen and baseline that put the box in the badge's middle.
	pen := f64(b[0]) + (f64(b[2]) - w) / 2
	base := b[1] + b[3] / 2 - int(top + bot) / 2
	for ch in ini {
		g := badge_glyph(gc, ch)
		if g.w > 0 {
			append(&r.insts, Inst{pos = {f32(int(math.round(pen)) + int(g.ox)), f32(base + int(g.oy))}, size = {f32(g.w), f32(g.h)}, uv = {f32(g.u), f32(g.v)}, uv_size = {f32(g.w), f32(g.h)}, color = BADGE_TEXT})
		}
		pen += f64(g.adv)
	}
}

// A filled rectangle with corners rounded by `rad` pixels: one rect for the middle and
// one row of pixels per line of each corner.
push_round_rect :: proc(r: ^Renderer, x, y, w, h, radius: int, color: Color) {
	rad := min(radius, w / 2, h / 2)
	if rad <= 0 {
		push_rect(r, x, y, w, h, color)
		return
	}
	push_rect(r, x, y + rad, w, h - 2 * rad, color)
	for i in 0 ..< rad {
		d := f64(rad) - f64(i) - 0.5
		inset := rad - int(math.round(math.sqrt(max(f64(rad * rad) - d * d, 0))))
		push_rect(r, x + inset, y + i, w - 2 * inset, 1, color)
		push_rect(r, x + inset, y + h - 1 - i, w - 2 * inset, 1, color)
	}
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

// The project list, in the list panel over the view: the filter line, then This Window
// (the shown project with a check mark) and Recent Projects under their headings, each
// row with the project's badge, its name, and its path when another listed project has
// the same name; then "Open Folder…" under a line. The selected row shows its keys and
// buttons at the right: ↗ (Cmd-Enter, a new window) and, in This Window, × (Cmd-
// Backspace, close).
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
	push_caret(r, x + n * cw, py, cw, lh)
	if len(ps.query) == 0 {
		push_ui_str(r, "search projects; Enter shows or adds one here, Cmd-Enter: new window", x + (n + 1) * cw, py, SYM_MUTED)
	}
	push_rect(r, px, py + lh, pw, max(1, cw / 8), C_BORDER)

	end := min(ps.scroll + app.picker_rows, len(ps.rows))
	for i in ps.scroll ..< end {
		row := ps.rows[i]
		ry := py + (i - ps.scroll + 1) * lh + lh / 8
		selected := i == ps.sel
		hover := mouse.project_row == i + 1
		if selected {
			push_rect(r, px, ry, pw, lh, C_SELECT)
		} else if hover && row.kind != .Heading {
			push_rect(r, px, ry, pw, lh, C_TREE_HOVER)
		}
		muted := on_select(SYM_MUTED) if selected else SYM_MUTED
		switch row.kind {
		case .Heading:
			if i > 0 {
				push_rect(r, px + cw, ry, pw - 2 * cw, max(1, cw / 8), C_BORDER)
			}
			push_ui_str(r, "This Window" if row.index == 0 else "Recent Projects", x, ry, SYM_MUTED)
			continue
		case .Open_Folder:
			if i > 0 {
				push_rect(r, px + cw, ry, pw - 2 * cw, max(1, cw / 8), C_BORDER)
			}
			w := push_ui_str(r, "Open Folder…", x + 3 * cw, ry, on_select(C_ACCENT) if selected else C_ACCENT)
			push_ui_str(r, "choose a folder on this Mac; Cmd-Enter: in a new window", x + 3 * cw + w + cw, ry, muted)
			continue
		case .Window, .Recent:
		}
		path := nav.project_row_path(app, row)
		name := nav.project_name(path)
		push_project_badge(r, path, x, ry)
		nx := x + 3 * cw
		right := px + pw - cw
		if selected || hover {
			b := project_buttons(gc, l, row)
			right = b.left - cw
			push_str(r, "↗", b.new_x, ry, on_select(C_FG) if selected else C_DIM)
			if b.close_w > 0 {
				push_str(r, "×", b.close_x, ry, on_select(C_FG) if selected else C_DIM)
			}
		}
		room := right - nx
		w := push_ui_clipped(r, name, nx, ry, C_FG, room)
		if row.kind == .Window && row.index == ps.active && room - w > 2 * cw {
			w += cw / 2 + push_ui_str(r, "✓", nx + w + cw / 2, ry, on_select(C_ACCENT) if selected else C_ACCENT)
		}
		if nav.project_name_shared(app, path) && room - w > 2 * cw {
			push_ui_clipped(r, nav.project_display(path), nx + w + cw, ry, muted, room - w - cw)
		}
	}
}

// The buttons at the right of a project row (device pixels): ↗ (a new window) and, on a
// project of this window, × (close; close_w 0 otherwise). Each is two cells wide.
Project_Buttons :: struct {
	new_x, new_w:     int,
	close_x, close_w: int,
	left:             int, // where the buttons start
}

project_buttons :: proc(gc: ^Glyph_Cache, l: Layout, row: nav.Project_Row) -> (b: Project_Buttons) {
	cw := gc.cell_w
	right := l.panel[0] + l.panel[2] - cw
	if row.kind == .Window {
		b.close_x, b.close_w = right - 2 * cw, 2 * cw
		right = b.close_x - cw
	}
	b.new_x, b.new_w = right - 2 * cw, 2 * cw
	b.left = b.new_x
	return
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
	white := NS.Color.colorWithSRGBRed(NS.Float(BADGE_TEXT.r) / 255, NS.Float(BADGE_TEXT.g) / 255, NS.Float(BADGE_TEXT.b) / 255, 1)
	text := attributed(project_initials(nav.project_name(root)), 9.5, 0.3, white) // semibold, as the list's badge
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
	b := msgSend(^NS.Object, msgSend(^NSButton, NSButton, "alloc"), "initWithFrame:", NS.Rect{{0, (SWITCHER_TITLEBAR_H - SWITCHER_H) / 2}, {120, SWITCHER_H}})
	msgSend(nil, b, "setBezelStyle:", NS.UInteger(13)) // NSBezelStyleAccessoryBar (Recessed)
	msgSend(nil, b, "setShowsBorderOnlyWhileMouseInside:", NS.BOOL(true))
	msgSend(nil, b, "setImagePosition:", NS.UInteger(2)) // NSImageLeft
	msgSend(nil, b, "setImageHugsTitle:", NS.BOOL(true))
	msgSend(nil, b, "setTarget:", target)
	msgSend(nil, b, "setAction:", NS.sel_registerName("press:"))
	switcher.button = b
	switcher_update(st)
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

// The shown project on the switcher: its badge, name, tooltip, and label. Called when
// the shown project changes.
switcher_update :: proc(st: ^State) {
	b := switcher.button
	if b == nil {
		return
	}
	delete(switcher.name)
	switcher.name = strings.clone(nav.prs_session_title(&st.app))
	img := switcher_badge(st.app.root)
	msgSend(nil, b, "setImage:", img)
	img->release()
	n := len(st.sessions)
	open := fmt.tprintf(" (%d open here)", n) if n > 1 else ""
	tip := NS.String.alloc()->initWithOdinString(fmt.tprintf("%s: projects in this window and recent ones%s (⇧⌘O)", st.app.root, open))
	defer tip->release()
	msgSend(nil, b, "setToolTip:", tip)
	ax := NS.String.alloc()->initWithOdinString(fmt.tprintf("Project %s, switch or open projects%s", switcher.name, open))
	defer ax->release()
	msgSend(nil, b, "setAccessibilityLabel:", ax)
	switcher.width = -1 // fit the new name
	if switcher.view != nil {
		switcher_sync(st)
	}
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
