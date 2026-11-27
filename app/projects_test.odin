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
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", env.here), "alpha\nbeta\n")
	for p in ([]string{env.other, env.spaced, env.here}) {
		testing.expect(t, nav.recent_add(env.file, p))
	}
	env.st = new(State)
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
	nav.app_destroy(&env.st.app)
	free(env.st)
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
	testing.expect_value(t, project_color("/a/zdit"), project_color("/a/zdit"))
	colors: map[Color]bool
	defer delete(colors)
	for i in 0 ..< 32 {
		colors[project_color(fmt.tprintf("/p/%d", i))] = true
	}
	testing.expect(t, len(colors) > 3)
	// The switcher's room follows the window, within bounds.
	testing.expect_value(t, switcher_room(100), 48)
	testing.expect_value(t, switcher_room(600), 180)
	testing.expect_value(t, switcher_room(3000), 280)
}

// Cmd-Option-N opens the list from the code and from the terminal's routing; Enter on a
// folder starts `exe -- folder` (spaces and shell characters as one argument) and
// leaves this window as it was. Open Folder… asks the chooser: a cancel does nothing,
// a folder opens. A folder that is gone is reported and leaves the list; one that
// cannot be read is reported. Cmd-O is still Go to Type.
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
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, false, o, "o", buf[:])), nav.Key_Action.Project_Types)

	handle_key(st, key_event("˜", "n", n, {.Command, .Option}))
	testing.expect(t, app.projects.open)
	testing.expect_value(t, len(app.projects.all), 2) // not this folder
	testing.expect_value(t, app.projects.all[0], env.spaced)
	nav.handle_event(app, nav.Key.Enter)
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
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, len(app.tabs), tabs)
	testing.expect_value(t, len(app.jumps), jumps)
	projects_after(st) // read once
	testing.expect_value(t, len(launched), 1)

	// Open Folder…: cancelled, then a folder.
	open_folder :: proc(st: ^State) {
		nav.handle_event(&st.app, nav.Key.Projects)
		nav.handle_event(&st.app, nav.Key.Page_Down)
		nav.handle_event(&st.app, nav.Key.Enter)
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

	// Gone: reported, not started, and out of the file.
	_ = os.remove_all(env.other)
	project_launch(st, env.other)
	testing.expect_value(t, len(launched), 2)
	testing.expect(t, strings.contains(app.message, "is gone"))
	for p in nav.recent_read(env.file, context.temp_allocator) {
		testing.expect(t, p != env.other)
	}
	// Cannot be read.
	locked := fmt.tprintf("%s/locked", env.dir)
	_ = os.make_directory_all(locked)
	_ = os.chmod(locked, {})
	defer _ = os.chmod(locked, {.Read_User, .Write_User, .Execute_User})
	project_launch(st, locked)
	testing.expect_value(t, len(launched), 2)
	testing.expectf(t, strings.contains(app.message, "cannot read"), "message: %q", app.message)
}

// Renders the list offscreen (Metal, no window): the badge in the project's color, the
// names, a shared name's path, and Open Folder… in the accent color; a click on a row
// opens it, a click outside closes the list. With ZDIT_PROJECTS_PREVIEW=<dir>, the
// frame is saved there as PNG.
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
	app := &st.app
	// Two folders named "web" (their paths show) and the others.
	for p in ([]string{"apps/web", "libs/web"}) {
		full := fmt.tprintf("%s/%s", env.dir, p)
		_ = os.make_directory_all(full)
		nav.recent_add(env.file, full)
	}
	testing.expect(t, renderer_init(&st.r, device))
	glyph_cache_init(&st.r.gc, device, 15, 2)
	st.scale = 2
	st.px_w, st.px_h = 2000, 1200
	nav.handle_event(app, nav.Key.Projects)
	testing.expect_value(t, len(app.projects.rows), 5)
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
	ps := &app.projects
	for i in 0 ..< 4 {
		path := ps.all[ps.rows[i]]
		badge := colors_in(px, capture.w, x, row_y(p, gc, i), 2 * gc.cell_w, gc.line_h)
		testing.expect(t, badge[project_color(path)], fmt.tprintf("row %d: badge color", i))
		name := colors_in(px, capture.w, x + 3 * gc.cell_w, row_y(p, gc, i), 2 * gc.cell_w, gc.line_h)
		testing.expect(t, name[C_FG], fmt.tprintf("row %d: name in the text color", i))
	}
	testing.expect(t, nav.project_name(ps.all[ps.rows[0]]) == "web" && nav.project_name_shared(app, ps.rows[0]))
	last := colors_in(px, capture.w, x + 3 * gc.cell_w, row_y(p, gc, 4), 2 * gc.cell_w, gc.line_h)
	testing.expect(t, last[C_ACCENT], "Open Folder… in the accent color")
	out, _ := os.lookup_env("ZDIT_PROJECTS_PREVIEW", context.temp_allocator)
	if len(out) > 0 {
		save_capture(&capture, fmt.tprintf("%s/projects-list.png", out))
	}

	// A click on the third row opens it; a click outside the panel closes the list.
	projects_click(st, x + 4 * gc.cell_w, row_y(p, gc, 2) + gc.line_h / 2)
	testing.expect(t, !ps.open)
	projects_after(st)
	testing.expect_value(t, len(launched), 1)
	nav.handle_event(app, nav.Key.Projects)
	projects_click(st, p[0] + p[2] + 4, p[1] + p[3] + 4)
	testing.expect(t, !ps.open)
	projects_after(st)
	testing.expect_value(t, len(launched), 1)
}
