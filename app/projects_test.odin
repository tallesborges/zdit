package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"

import nav "../navcore"

// The argv each launch asked for, recorded instead of starting a process.
@(thread_local, private = "file")
launched: [dynamic][]string

@(private = "file")
record_launch :: proc(argv: []string) -> string {
	c := make([]string, len(argv))
	for a, i in argv {
		c[i] = strings.clone(a)
	}
	append(&launched, c)
	return ""
}

@(private = "file")
launched_reset :: proc() {
	for argv in launched {
		for a in argv {
			delete(a)
		}
		delete(argv)
	}
	delete(launched)
	launched = nil
}

// What the folder chooser answers in a test, and how often it was asked.
@(thread_local, private = "file")
chooser_answer: string
@(thread_local, private = "file")
chooser_asked: int

@(private = "file")
fake_chooser :: proc(start: string) -> (string, bool) {
	chooser_asked += 1
	return chooser_answer, len(chooser_answer) > 0
}

// A folder for the projects and the list file, outside the system's temporary folders
// (they are not recorded): in build/, removed after.
@(private = "file")
Proj_Env :: struct {
	dir, here, other, spaced, file: string,
	st:                             ^State,
}

@(private = "file")
proj_setup :: proc(t: ^testing.T, env: ^Proj_Env) {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	base := fmt.tprintf("%s/build", cwd)
	_ = os.make_directory_all(base)
	dir, err := os.make_directory_temp(base, "zdit-app-projects-*", context.allocator)
	testing.expect(t, err == nil)
	env.dir = dir
	env.here = fmt.aprintf("%s/here", dir)
	env.other = fmt.aprintf("%s/other", dir)
	env.spaced = fmt.aprintf("%s/my project; $(rm -rf x)", dir) // never seen by a shell
	env.file = fmt.aprintf("%s/recent-projects", dir)
	for p in ([]string{env.here, env.other, env.spaced}) {
		_ = os.make_directory_all(p)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", env.here), "alpha\nbeta\ngamma\ndelta\n")
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", env.other), "one\ntwo\nthree\nfour\nfive\n")
	for p in ([]string{env.other, env.spaced, env.here}) {
		testing.expect(t, nav.recent_add(env.file, p))
	}
	env.st = state_new()
	app := &env.st.app
	nav.app_init(app, env.here)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	nav.projects_init(app, env.file)
	env.st.spawn = record_launch
	env.st.choose = fake_chooser
	chooser_answer, chooser_asked = "", 0
}

@(private = "file")
proj_teardown :: proc(env: ^Proj_Env) {
	for s in env.st.sessions {
		terminal_destroy(&s.term)
		if len(s.app.root) > 0 {
			nav.app_destroy(&s.app)
		}
	}
	state_free(env.st)
	launched_reset()
	_ = os.remove_all(env.dir)
	delete(env.dir)
	delete(env.here)
	delete(env.other)
	delete(env.spaced)
	delete(env.file)
}

// Initials and colors: two letters from the name's words, a stable color per path.
@(test)
test_project_badge :: proc(t: ^testing.T) {
	testing.expect_value(t, project_initials("cats-effect"), "CE")
	testing.expect_value(t, project_initials("zdit"), "ZD")
	testing.expect_value(t, project_initials(".zdx"), "ZD")
	testing.expect_value(t, project_initials("my_app"), "MA")
	testing.expect_value(t, project_initials("fooBar"), "FB")
	testing.expect_value(t, project_initials("infinite-tiles-odin"), "IT")
	testing.expect_value(t, project_initials("ação"), "AÇ")
	testing.expect_value(t, project_initials("x"), "X")
	testing.expect_value(t, project_initials("---"), "?")
	// The color: the same for the same folder (a trailing slash too), from the full
	// path (two folders named "web" differ), muted, and the initials readable on it.
	testing.expect_value(t, project_color("/a/zdit"), project_color("/a/zdit"))
	testing.expect_value(t, project_color("/a/zdit/"), project_color("/a/zdit"))
	testing.expect(t, project_color("/work/apps/web") != project_color("/work/libs/web"))
	testing.expect(t, project_color("/Users/me/code/web") != project_color("/Users/me/code/web2"))
	colors: map[Color]bool
	defer delete(colors)
	for i in 0 ..< 200 {
		c := project_color(fmt.tprintf("/projects/p%d", i))
		colors[c] = true
		testing.expectf(t, contrast_ratio(BADGE_TEXT, c) >= BADGE_CONTRAST, "%v: %.2f", c, contrast_ratio(BADGE_TEXT, c))
		hi, lo := max(c.r, c.g, c.b), min(c.r, c.g, c.b)
		testing.expectf(t, int(hi) - int(lo) <= 110 && hi >= 70, "%v: not muted", c) // no neon, no black
	}
	testing.expect_value(t, len(colors), BADGE_HUES * 2) // every hue and shade is used
	testing.expect(t, abs(contrast_ratio({255, 255, 255, 255}, {0, 0, 0, 255}) - 21) < 0.01)
	// The switcher's room follows the window, within bounds.
	testing.expect_value(t, switcher_room(100), 48)
	testing.expect_value(t, switcher_room(600), 180)
	testing.expect_value(t, switcher_room(3000), 280)
}

// Cmd-Option-N opens the list from the code and from the terminal's routing;
// Cmd-Enter on a recent folder starts `exe -- folder` (spaces and shell characters as
// one argument) and leaves this window as it was. Open Folder… with Cmd-Enter asks the
// chooser: a cancel does nothing, a folder opens in a new window. A folder that is gone
// is reported and leaves the list; one that cannot be read is reported. Cmd-Shift-O
// opens the list too; Cmd-O is the file and folder chooser.
@(test)
test_project_launch :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	env: Proj_Env
	proj_setup(t, &env)
	defer proj_teardown(&env)
	st := env.st
	app := &st.app
	nav.set_viewport(app, 30, 80, 10)
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	nav.handle_event(app, 'j')
	view, tabs, jumps := app.view, len(app.tabs), len(app.jumps)
	exe, _ := os.get_executable_path(context.temp_allocator)

	n: u16 = 45 // N on a US keyboard
	buf: [48]u8
	testing.expect_value(t, global_spec(true, false, true, false, n, "˜", buf[:]), "Cmd-Option-N")
	testing.expect_value(t, terminal_route(.Projects_Open), Terminal_Route.Navigator)
	o: u16 = 31 // O
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, false, o, "o", buf[:])), nav.Key_Action.Open_Chooser)
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, true, o, "O", buf[:])), nav.Key_Action.Projects_Open)
	// Cmd-Enter and Cmd-Backspace as typed (Return and Delete type control characters);
	// in the terminal they stay the shell's.
	testing.expect_value(t, global_spec(true, false, false, false, KEY_RETURN, "\r", buf[:]), "Cmd-Enter")
	testing.expect_value(t, global_spec(true, false, false, false, KEY_KEYPAD_ENTER, "\x03", buf[:]), "Cmd-Enter")
	testing.expect_value(t, global_spec(true, false, false, false, KEY_DELETE, "\x7f", buf[:]), "Cmd-Backspace")
	testing.expect_value(t, terminal_route(.Project_New_Window), Terminal_Route.Shell)
	testing.expect_value(t, terminal_route(.Project_Close), Terminal_Route.Shell)

	handle_key(st, key_event("˜", "n", n, {.Command, .Option}))
	testing.expect(t, app.projects.open)
	testing.expect_value(t, len(app.projects.all), 2) // not this folder
	testing.expect_value(t, nav.project_row_path(app, app.projects.rows[app.projects.sel]), env.spaced)
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {.Command}))
	projects_after(st)
	testing.expect_value(t, len(launched), 1)
	if len(launched) == 1 {
		want := []string{exe, "--", env.spaced}
		testing.expect_value(t, len(launched[0]), 3)
		for a, i in want {
			if i < len(launched[0]) {
				testing.expect_value(t, launched[0][i], a)
			}
		}
	}
	testing.expect(t, strings.contains(app.message, "opens in a new window"))
	testing.expect_value(t, len(st.sessions), 1)
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, len(app.tabs), tabs)
	testing.expect_value(t, len(app.jumps), jumps)
	projects_after(st) // read once
	testing.expect_value(t, len(launched), 1)
	// Cmd-Enter and Cmd-Backspace with the list closed: nothing.
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {.Command}))
	handle_key(st, key_event("\x7f", "\x7f", KEY_DELETE, {.Command}))
	projects_after(st)
	testing.expect(t, len(launched) == 1 && len(st.sessions) == 1)

	// Open Folder… in a new window: cancelled, then a folder.
	open_folder :: proc(st: ^State) {
		nav.handle_event(&st.app, nav.Key.Projects)
		nav.handle_event(&st.app, nav.Key.Page_Down)
		handle_key(st, key_event("\r", "\r", KEY_RETURN, {.Command}))
		projects_after(st)
	}
	app.message = ""
	open_folder(st)
	testing.expect_value(t, chooser_asked, 1)
	testing.expect_value(t, len(launched), 1)
	testing.expect_value(t, app.message, "")
	chooser_answer = env.other
	open_folder(st)
	testing.expect_value(t, chooser_asked, 2)
	testing.expect_value(t, len(launched), 2)
	if len(launched) == 2 {
		testing.expect_value(t, launched[1][2], env.other)
	}
	testing.expect_value(t, len(st.sessions), 1)

	// Gone: reported, not started, and out of the file.
	_ = os.remove_all(env.other)
	project_launch(st, env.other)
	testing.expect_value(t, len(launched), 2)
	testing.expect(t, strings.contains(app.message, "is gone"))
	for p in nav.recent_read(env.file, context.temp_allocator) {
		testing.expect(t, p != env.other)
	}
	project_open_here(st, env.other) // the same for this window
	testing.expect(t, len(st.sessions) == 1 && strings.contains(app.message, "is gone"))
	// Cannot be read.
	locked := fmt.tprintf("%s/locked", env.dir)
	_ = os.make_directory_all(locked)
	_ = os.chmod(locked, {})
	defer _ = os.chmod(locked, {.Read_User, .Write_User, .Execute_User})
	project_launch(st, locked)
	testing.expect_value(t, len(launched), 2)
	testing.expectf(t, strings.contains(app.message, "cannot read"), "message: %q", app.message)
	project_open_here(st, locked)
	testing.expect_value(t, len(st.sessions), 1)
}

// Projects in one window: Enter on a recent folder adds it as a session and shows it;
// each session keeps its file, place, tabs, and tree; keys go to the shown one only;
// Enter on a project of this window (or the chooser's folder that is open here) shows
// it again as it was; switching many times starts no Git work for hidden sessions and
// reads the shown one's changes at most once per change; Cmd-Backspace closes a hidden
// project without asking when it has no shell; the last project cannot be closed.
@(test)
test_project_sessions :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	env: Proj_Env
	proj_setup(t, &env)
	defer proj_teardown(&env)
	for p in ([]string{env.here, env.other}) {
		state, _, _, _ := nav.process_exec({working_dir = p, command = {"/bin/sh", "-c", "git init -q . && git add -A && git -c user.email=a@b.c -c user.name=a -c commit.gpgsign=false commit -q -m base"}}, context.temp_allocator)
		testing.expect(t, state.exit_code == 0)
	}
	st := env.st
	asked := 0
	st.ask = proc(title, info, yes: string) -> bool {return false}
	_ = asked
	here := st.sess
	nav.set_viewport(&st.app, 30, 80, 10)
	testing.expect(t, nav.open_path(&st.app, "a.txt"))
	st.app.mode = .Normal
	nav.handle_event(&st.app, 'j')
	nav.handle_event(&st.app, 'j')
	here_view := st.app.view
	settle :: proc(st: ^State) {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(&st.app)
			c := &st.app.changes
			if st.app.files_done && c.job == nil && !c.dirty && (c.result != nil || st.app.files.walked) {
				return
			}
			time.sleep(2 * time.Millisecond)
		}
	}
	settle(st)

	// Enter on the recent "other": added and shown; "here" is as it was.
	nav.handle_event(&st.app, nav.Key.Projects)
	ps := &st.app.projects
	for row, i in ps.rows {
		if nav.project_row_path(&st.app, row) == env.other {
			ps.sel = i
		}
	}
	nav.handle_event(&st.app, nav.Key.Enter)
	projects_after(st)
	testing.expect_value(t, len(st.sessions), 2)
	other := st.sess
	testing.expect(t, other != here && st.app.root == env.other)
	testing.expect(t, strings.contains(st.app.message, "added to this window (2 projects)"))
	testing.expect_value(t, nav.recent_read(env.file, context.temp_allocator)[0], env.other)
	settle(st)
	nav.set_viewport(&st.app, 30, 80, 10)
	testing.expect(t, nav.open_path(&st.app, "b.txt"))
	st.app.mode = .Normal
	// Keys go to the shown project only.
	for r in "jjj" {
		handle_key(st, key_event(fmt.tprintf("%c", r), fmt.tprintf("%c", r), 0, {}))
	}
	testing.expect_value(t, nav.line_of(st.app.doc, st.app.view.cursor), 3)
	testing.expect(t, here.app.doc.path == "a.txt" && here.app.view == here_view)
	other_view := st.app.view
	// The list: This Window has both, the shown one marked; here is not recent.
	nav.handle_event(&st.app, nav.Key.Projects)
	ps = &st.app.projects
	testing.expect_value(t, len(ps.window), 2)
	testing.expect_value(t, ps.active, 1)
	for p in ps.all {
		testing.expect(t, p != env.here && p != env.other)
	}
	// Enter on the selected row (the first one not shown: here) shows it as it was.
	testing.expect_value(t, ps.rows[ps.sel], nav.Project_Row{.Window, 0})
	nav.handle_event(&st.app, nav.Key.Enter)
	projects_after(st)
	testing.expect(t, st.sess == here && len(st.sessions) == 2)
	testing.expect(t, st.app.doc.path == "a.txt" && st.app.view == here_view && st.app.mode == .Normal)
	testing.expect(t, other.app.doc.path == "b.txt" && other.app.view == other_view)
	// The chooser's folder that is open here: shown, not added again.
	chooser_answer = env.other
	nav.handle_event(&st.app, nav.Key.Projects)
	nav.handle_event(&st.app, nav.Key.Page_Down)
	nav.handle_event(&st.app, nav.Key.Enter)
	projects_after(st)
	testing.expect(t, st.sess == other && len(st.sessions) == 2)
	project_open_here(st, fmt.tprintf("%s/", env.here)) // a trailing slash too
	testing.expect(t, st.sess == here && len(st.sessions) == 2)

	// Many switches: hidden sessions start no Git read; the shown one reads at most once.
	settle(st)
	r_here, r_other := here.app.changes.refreshes, other.app.changes.refreshes
	for k in 0 ..< 60 {
		session_activate(st, other if k % 2 == 0 else here)
		for _ in 0 ..< 3 {
			nav.app_tick(&st.app)
		}
	}
	settle(st)
	testing.expect(t, here.app.changes.refreshes <= r_here + 1, fmt.tprintf("here: %d -> %d", r_here, here.app.changes.refreshes))
	testing.expect(t, other.app.changes.refreshes <= r_other + 1, fmt.tprintf("other: %d -> %d", r_other, other.app.changes.refreshes))
	testing.expect(t, st.sess == here && st.app.view == here_view)

	// A file changed in a hidden project: applied when it is shown again.
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", env.other), "one\ntwo\nthree\nfour\nfive\nsix\n")
	time.sleep(300 * time.Millisecond)
	testing.expect_value(t, len(other.app.doc.text), len("one\ntwo\nthree\nfour\nfive\n")) // not read while hidden
	session_activate(st, other)
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && !strings.has_suffix(string(st.app.doc.text), "six\n") {
		nav.app_tick(&st.app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, strings.has_suffix(string(st.app.doc.text), "six\n"))
	testing.expect_value(t, nav.line_of(st.app.doc, st.app.view.cursor), 3)

	// Cmd-Enter on a project of this window: a new window; this one keeps both.
	nav.handle_event(&st.app, nav.Key.Projects)
	ps = &st.app.projects
	testing.expect_value(t, ps.rows[ps.sel], nav.Project_Row{.Window, 0}) // here
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {.Command}))
	projects_after(st)
	testing.expect(t, len(launched) == 1 && launched[0][2] == env.here && len(st.sessions) == 2)

	// Cmd-Backspace on the hidden "here" (no shell): closed, no question; the list stays.
	nav.handle_event(&st.app, nav.Key.Projects)
	handle_key(st, key_event("\x7f", "\x7f", KEY_DELETE, {.Command}))
	projects_after(st)
	testing.expect_value(t, len(st.sessions), 1)
	testing.expect(t, st.sess == other && st.app.projects.open)
	testing.expect_value(t, len(st.app.projects.window), 1)
	testing.expect(t, os.exists(fmt.tprintf("%s/a.txt", env.here))) // no file touched
	// The last project: kept, with the reason.
	ps = &st.app.projects
	testing.expect_value(t, ps.rows[1], nav.Project_Row{.Window, 0})
	ps.sel = 1
	handle_key(st, key_event("\x7f", "\x7f", KEY_DELETE, {.Command}))
	projects_after(st)
	testing.expect_value(t, len(st.sessions), 1)
	testing.expect(t, strings.contains(st.app.message, "only project in this window"))
}

// Renders the list offscreen (Metal, no window), with two projects in this window: the
// headings, each project's badge in its color, the name in the text color, the shown
// project's check mark, the selected row's ↗ and × buttons, a shared name's path, and
// Open Folder… in the accent color. A click on ↗ opens a new window; on a recent row it
// adds the project here; a click outside closes the list. With
// ZDIT_PROJECTS_PREVIEW=<dir>, the frame is saved there as PNG.
@(test)
test_projects_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_projects_render: no Metal device, skipped")
		return
	}
	env: Proj_Env
	proj_setup(t, &env)
	defer proj_teardown(&env)
	st := env.st
	// Two folders named "web" (their paths show) and the others.
	for p in ([]string{"apps/web", "libs/web"}) {
		full := fmt.tprintf("%s/%s", env.dir, p)
		_ = os.make_directory_all(full)
		nav.recent_add(env.file, full)
	}
	project_open_here(st, env.other) // two in this window: other is shown
	session_activate(st, st.sessions[0])
	app := &st.app
	testing.expect(t, renderer_init(&st.r, device))
	glyph_cache_init(&st.r.gc, device, 15, 2, DEFAULT_FONT_SET) // the app's fonts
	st.scale = 2
	st.px_w, st.px_h = 2000, 1200
	nav.handle_event(app, nav.Key.Projects)
	ps := &app.projects
	// H here other H libs/web apps/web spaced O (the shown project first in the window)
	testing.expect_value(t, len(ps.rows), 8)
	testing.expect_value(t, ps.rows[ps.sel], nav.Project_Row{.Window, 1})
	st.layout = layout(app, &st.r.gc, st.px_w, st.px_h)
	layer := CA.MetalLayer.layer()
	layer->setDevice(device)
	layer->setPixelFormat(.BGRA8Unorm)
	layer->setFramebufferOnly(false)
	layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
	capture: Capture
	if render(&st.r, layer, app, st.layout, 0, 0, &capture) < 0 || capture.buffer == nil {
		fmt.eprintln("test_projects_render: no offscreen drawable, skipped")
		return
	}
	defer capture.buffer->release()
	px := capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
	colors_in :: proc(px: []u8, w, x0, y0, cw, lh: int) -> map[Color]bool {
		m := make(map[Color]bool, 16, context.temp_allocator)
		for y in y0 ..< y0 + lh {
			for x in x0 ..< x0 + cw {
				i := (y * w + x) * 4
				m[{px[i + 2], px[i + 1], px[i], 255}] = true
			}
		}
		return m
	}
	gc := &st.r.gc
	p := st.layout.panel
	x := p[0] + gc.cell_w
	row_y :: proc(p: [4]int, gc: ^Glyph_Cache, i: int) -> int {
		return p[1] + (i + 1) * gc.line_h + gc.line_h / 8
	}
	for row, i in ps.rows {
		if row.kind != .Window && row.kind != .Recent {
			continue
		}
		path := nav.project_row_path(app, row)
		b := project_badge_rect(gc, x, row_y(p, gc, i))
		// The badge: its color inside, the row's background at a corner (rounded) and
		// above and below it (room to breathe); white initials in its middle.
		mid := colors_in(px, capture.w, b[0] + 1, b[1] + b[3] / 2, b[2] - 2, 1)
		testing.expect(t, mid[project_color(path)], fmt.tprintf("row %d: badge color", i))
		testing.expect(t, mid[BADGE_TEXT], fmt.tprintf("row %d: initials", i))
		row_bg := C_SELECT if i == ps.sel else C_PANEL
		corner := colors_in(px, capture.w, b[0], b[1], 1, 1)
		testing.expect(t, !corner[project_color(path)], fmt.tprintf("row %d: square corner", i))
		above := colors_in(px, capture.w, b[0] + b[2] / 2, row_y(p, gc, i) + 1, 1, 1)
		testing.expect(t, above[row_bg], fmt.tprintf("row %d: no room above the badge", i))
		// The initials are centered: as much badge color left of the text as right.
		left, right := -1, -1
		for xx in b[0] ..< b[0] + b[2] {
			col := colors_in(px, capture.w, xx, b[1], 1, b[3])
			if col[BADGE_TEXT] || len(col) > 2 {
				if left < 0 {
					left = xx
				}
				right = xx
			}
		}
		testing.expect(t, left > b[0] && right < b[0] + b[2] - 1, fmt.tprintf("row %d: initials reach the edge", i))
		testing.expectf(t, abs((left - b[0]) - (b[0] + b[2] - 1 - right)) <= gc.cell_w / 2, "row %d: initials off center (%d left, %d right)", i, left - b[0], b[0] + b[2] - 1 - right)
		name := colors_in(px, capture.w, x + 3 * gc.cell_w, row_y(p, gc, i), 2 * gc.cell_w, gc.line_h)
		testing.expect(t, name[C_FG], fmt.tprintf("row %d: name in the text color", i))
	}
	// The two folders named "web" (their colors come from their paths: test_project_badge).
	web := 0
	for row in ps.rows {
		if row.kind == .Recent && nav.project_name(nav.project_row_path(app, row)) == "web" {
			web += 1
		}
	}
	testing.expect_value(t, web, 2)
	// The shown project (here, row 1): the check mark after its name.
	mark := colors_in(px, capture.w, x + 3 * gc.cell_w, row_y(p, gc, 1), p[2] / 3, gc.line_h)
	testing.expect(t, mark[C_ACCENT], "the shown project's check mark")
	// The selected row (other, row 2): ↗ and × in its buttons.
	b := project_buttons(gc, st.layout, ps.rows[2])
	testing.expect(t, b.close_w > 0 && b.new_x < b.close_x)
	btn := colors_in(px, capture.w, b.close_x, row_y(p, gc, 2), b.close_w, gc.line_h)
	testing.expect(t, btn[on_select(C_FG)], "× drawn")
	recent_b := project_buttons(gc, st.layout, ps.rows[4])
	testing.expect_value(t, recent_b.close_w, 0) // a recent row cannot be closed
	testing.expect(t, nav.project_name(nav.project_row_path(app, ps.rows[4])) == "web" && nav.project_name_shared(app, nav.project_row_path(app, ps.rows[4])))
	last := colors_in(px, capture.w, x + 3 * gc.cell_w, row_y(p, gc, 7), 2 * gc.cell_w, gc.line_h)
	testing.expect(t, last[C_ACCENT], "Open Folder… in the accent color")
	out, _ := os.lookup_env("ZDIT_PROJECTS_PREVIEW", context.temp_allocator)
	if len(out) > 0 {
		save_capture(&capture, fmt.tprintf("%s/projects-list.png", out))
	}

	// ↗ on the recent libs/web: a new window, nothing added here.
	projects_click(st, recent_b.new_x + 1, row_y(p, gc, 4) + gc.line_h / 2)
	testing.expect(t, !ps.open)
	projects_after(st)
	testing.expect(t, len(launched) == 1 && len(st.sessions) == 2)
	// A click on a recent row: added here and shown. A click outside closes the list.
	nav.handle_event(app, nav.Key.Projects)
	projects_click(st, x + 4 * gc.cell_w, row_y(p, gc, 6) + gc.line_h / 2) // spaced
	projects_after(st)
	testing.expect(t, len(st.sessions) == 3 && st.app.root == env.spaced)
	nav.handle_event(&st.app, nav.Key.Projects)
	projects_click(st, p[0] + p[2] + 4, p[1] + p[3] + 4)
	testing.expect(t, !st.app.projects.open)
	projects_after(st)
	testing.expect(t, len(launched) == 1 && len(st.sessions) == 3)
}
