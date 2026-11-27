package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// A private folder for the list file and the project folders. It is not under the
// system's temporary folders (recent_add skips those), so it is made in the build
// folder next to the tests, and removed after.
@(private = "file")
proj_dir :: proc(t: ^testing.T) -> string {
	cwd, _ := os.get_working_directory(context.temp_allocator)
	base := fmt.tprintf("%s/build", cwd)
	_ = os.make_directory_all(base)
	dir, err := os.make_directory_temp(base, "zdit-projects-test-*", context.allocator)
	testing.expect(t, err == nil)
	return dir
}

// The list file: newest first, each folder once, folders that are gone dropped on the
// next launch, at most RECENT_MAX; temporary folders, relative paths, and "" are not
// recorded; a list without a file records nothing.
@(test)
test_recent_store :: proc(t: ^testing.T) {
	dir := proj_dir(t)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	file := fmt.tprintf("%s/state/recent-projects", dir) // the folder is made on write
	a := fmt.tprintf("%s/alpha", dir)
	b := fmt.tprintf("%s/with space", dir)
	c := fmt.tprintf("%s/gone", dir)
	for p in ([]string{a, b, c}) {
		_ = os.make_directory_all(p)
	}
	testing.expect(t, recent_add(file, a))
	testing.expect(t, recent_add(file, b))
	testing.expect(t, recent_add(file, c))
	testing.expect(t, recent_add(file, fmt.tprintf("%s/", a))) // a again, with a slash
	list := recent_read(file, context.temp_allocator)
	testing.expect_value(t, len(list), 3)
	if len(list) == 3 {
		testing.expect_value(t, list[0], a)
		testing.expect_value(t, list[1], c)
		testing.expect_value(t, list[2], b)
	}
	_ = os.remove(c)
	testing.expect(t, recent_add(file, b))
	list = recent_read(file, context.temp_allocator)
	testing.expect_value(t, len(list), 2)
	if len(list) == 2 {
		testing.expect_value(t, list[0], b)
		testing.expect_value(t, list[1], a)
	}
	recent_forget(file, a)
	list = recent_read(file, context.temp_allocator)
	testing.expect_value(t, len(list), 1)

	tmp, _ := os.temp_directory(context.temp_allocator)
	testing.expect(t, !recent_add(file, fmt.tprintf("%s/fixture", strings.trim_right(tmp, "/"))))
	testing.expect(t, !recent_add(file, "/private/var/folders/x/T/zdit-keys-1"))
	testing.expect(t, !recent_add(file, "/tmp/x"))
	testing.expect(t, !recent_add(file, "relative/dir"))
	testing.expect(t, !recent_add(file, "/a\nb"))
	testing.expect(t, !recent_add("", a))
	testing.expect(t, recent_is_temp("/tmp") && !recent_is_temp("/tmpfoo"))
	testing.expect_value(t, len(recent_read(file, context.temp_allocator)), 1)

	// Bounded; a hand-edited file with junk lines and repeats still reads.
	for i in 0 ..< RECENT_MAX + 5 {
		p := fmt.tprintf("%s/p%02d", dir, i)
		_ = os.make_directory_all(p)
		recent_add(file, p)
	}
	list = recent_read(file, context.temp_allocator)
	testing.expect_value(t, len(list), RECENT_MAX)
	testing.expect_value(t, list[0], fmt.tprintf("%s/p%02d", dir, RECENT_MAX + 4))
	_ = os.write_entire_file(file, fmt.tprintf("# note\n\nrelative\n%s\n%s/\n  %s  \n", a, a, b))
	list = recent_read(file, context.temp_allocator)
	testing.expect_value(t, len(list), 2)
	testing.expect_value(t, len(recent_read(fmt.tprintf("%s/none", dir), context.temp_allocator)), 0)
	testing.expect_value(t, len(recent_read("", context.temp_allocator)), 0)
}

// The list: This Window (the shown project marked, selection on the next one) and
// Recent Projects (not those open here, not those that are gone), each under its
// heading; the filter takes words (Space is a letter) and keeps headings only over
// rows; "Open Folder…" is always last; a shared name shows the path. Enter, Cmd-Enter,
// and Cmd-Backspace leave their choice for the app once; Esc and the own key close the
// list; a global shortcut closes it and runs.
@(test)
test_projects_list :: proc(t: ^testing.T) {
	dir := proj_dir(t)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	here := fmt.tprintf("%s/here", dir)
	side := fmt.tprintf("%s/side", dir)
	one := fmt.tprintf("%s/apps/web", dir)
	two := fmt.tprintf("%s/libs/web", dir)
	three := fmt.tprintf("%s/my notes", dir)
	for p in ([]string{here, side, one, two, three}) {
		_ = os.make_directory_all(p)
	}
	file := fmt.tprintf("%s/recent", dir)
	_ = os.write_entire_file(file, fmt.tprintf("%s\n%s\n%s\n%s/gone\n%s\n%s\n", here, side, one, dir, two, three))

	app: App
	app_init_viewer(&app, here)
	defer app_destroy(&app)
	projects_init(&app, file)
	app.mode = .Normal
	ps := &app.projects
	kinds :: proc(ps: ^Projects) -> string {
		b := strings.builder_make(context.temp_allocator)
		for r in ps.rows {
			letters := "HWRO"
			strings.write_byte(&b, letters[int(r.kind)])
		}
		return strings.to_string(b)
	}

	// Alone in the window (no projects_set_window): this folder is This Window.
	handle_event(&app, Key.Projects)
	testing.expect(t, ps.open)
	testing.expect_value(t, key_context(&app), Key_Context.Projects)
	testing.expect_value(t, len(ps.window), 1)
	testing.expect_value(t, len(ps.all), 4) // side, one, two, three: not here, not gone
	testing.expect_value(t, kinds(ps), "HWHRRRRO")
	testing.expect_value(t, ps.sel, 3) // not the shown project: the first recent one
	handle_event(&app, Key.Escape)

	// Two projects in the window: side is not recent any more; the shown one is marked.
	projects_set_window(&app, {here, side}, 0)
	handle_event(&app, Key.Projects)
	testing.expect_value(t, kinds(ps), "HWWHRRRO")
	testing.expect_value(t, ps.active, 0)
	testing.expect_value(t, ps.rows[ps.sel], Project_Row{.Window, 1}) // side
	testing.expect_value(t, ps.all[0], one)
	testing.expect(t, project_name_shared(&app, one) && project_name_shared(&app, two) && !project_name_shared(&app, three))
	// Up stays on the first project (over the heading); Enter: show it.
	handle_event(&app, Key.Up)
	handle_event(&app, Key.Up)
	testing.expect_value(t, ps.rows[ps.sel], Project_Row{.Window, 0})
	handle_event(&app, Key.Down)
	handle_event(&app, Key.Enter)
	testing.expect(t, !ps.open)
	action, folder := projects_take(&app)
	testing.expect(t, action == .Open_Here && folder == side)
	action, folder = projects_take(&app)
	testing.expect(t, action == .None && folder == "")

	// The filter: words over both parts; a part without rows has no heading.
	handle_event(&app, Key.Projects)
	for r in "my n" {
		handle_event(&app, r)
	}
	testing.expect_value(t, kinds(ps), "HRO")
	testing.expect_value(t, project_row_path(&app, ps.rows[ps.sel]), three)
	testing.expect_value(t, app.mode, Mode.Normal)
	projects_pick(&app, true) // Cmd-Enter: a new window
	action, folder = projects_take(&app)
	testing.expect(t, action == .Open_New_Window && folder == three)
	handle_event(&app, Key.Projects)
	for r in "sid" {
		handle_event(&app, r)
	}
	testing.expect_value(t, kinds(ps), "HWO")
	testing.expect_value(t, ps.rows[ps.sel], Project_Row{.Window, 1}) // with a query, the match
	handle_event(&app, Key.Escape)

	// Open Folder…: Enter chooses one for here, Cmd-Enter for a new window.
	handle_event(&app, Key.Projects)
	for r in "libs web" {
		handle_event(&app, r)
	}
	testing.expect_value(t, kinds(ps), "HRO")
	handle_event(&app, Key.Down)
	handle_event(&app, Key.Down) // stays on the last row
	handle_event(&app, Key.Enter)
	action, folder = projects_take(&app)
	testing.expect(t, action == .Choose_Here && folder == "")
	handle_event(&app, Key.Projects)
	handle_event(&app, Key.Page_Down)
	projects_pick(&app, true)
	action, _ = projects_take(&app)
	testing.expect_value(t, action, Project_Action.Choose_New_Window)

	// Cmd-Backspace: only a project of this window; the list stays open.
	handle_event(&app, Key.Projects)
	projects_close_selected(&app) // side
	testing.expect(t, ps.open)
	action, folder = projects_take(&app)
	testing.expect(t, action == .Close && folder == side)
	handle_event(&app, Key.Down) // a recent one
	projects_close_selected(&app)
	action, _ = projects_take(&app)
	testing.expect(t, action == .None && strings.contains(app.message, "only a project of this window"))
	// The app closed it: the list follows.
	projects_set_window(&app, {here}, 0)
	testing.expect(t, ps.open)
	testing.expect_value(t, kinds(ps), "HWHRRRO")

	// Esc, the own key, and Cmd-W close it; nothing is left for the app.
	handle_event(&app, Key.Escape)
	testing.expect(t, !ps.open)
	handle_event(&app, Key.Projects)
	handle_event(&app, Key.Projects)
	testing.expect(t, !ps.open)
	handle_event(&app, Key.Projects)
	testing.expect(t, close_panel(&app) && !ps.open)
	action, folder = projects_take(&app)
	testing.expect(t, action == .None && folder == "")

	// From the palette: "projects" opens it; from the list, Cmd-P closes it and opens the
	// palette.
	handle_event(&app, Key.Palette)
	set_text(&app.keys.query, "projects: switch")
	keys_refilter(&app)
	testing.expect_value(t, BINDINGS[app.keys.rows[app.keys.sel].binding].act, Key_Action.Projects_Open)
	handle_event(&app, Key.Enter)
	testing.expect(t, ps.open && !app.keys.open)
	handle_event(&app, Key.Palette)
	testing.expect(t, !ps.open && app.keys.open)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, global_action("Cmd-Option-N"), Key_Action.Projects_Open)
	testing.expect_value(t, global_action("Cmd-Enter"), Key_Action.Project_New_Window)
	testing.expect_value(t, global_action("Cmd-Backspace"), Key_Action.Project_Close)
}

@(private = "file")
set_text :: proc(buf: ^[dynamic]u8, s: string) {
	clear(buf)
	append(buf, ..transmute([]u8)s)
}
