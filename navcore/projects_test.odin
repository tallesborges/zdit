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

// The list: this window's folder and folders that are gone are left out, the filter
// takes words (Space is a letter), "Open Folder…" is always last, a shared name shows
// the path, Enter leaves the choice for the app once, Esc and the own key close it, and
// a global shortcut closes it and runs.
@(test)
test_projects_list :: proc(t: ^testing.T) {
	dir := proj_dir(t)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	here := fmt.tprintf("%s/here", dir)
	one := fmt.tprintf("%s/apps/web", dir)
	two := fmt.tprintf("%s/libs/web", dir)
	three := fmt.tprintf("%s/my notes", dir)
	for p in ([]string{here, one, two, three}) {
		_ = os.make_directory_all(p)
	}
	file := fmt.tprintf("%s/recent", dir)
	for p in ([]string{three, two, one, here}) {
		testing.expect(t, recent_add(file, p))
	}
	_ = os.write_entire_file(file, fmt.tprintf("%s\n%s\n%s/gone\n%s\n%s\n", here, one, dir, two, three))

	app: App
	app_init_viewer(&app, here)
	defer app_destroy(&app)
	projects_init(&app, file)
	app.mode = .Normal
	handle_event(&app, Key.Projects)
	ps := &app.projects
	testing.expect(t, ps.open)
	testing.expect_value(t, key_context(&app), Key_Context.Projects)
	testing.expect_value(t, len(ps.all), 3) // not here, not gone
	testing.expect_value(t, len(ps.rows), 4)
	testing.expect_value(t, ps.rows[3], PROJECT_OPEN_FOLDER)
	testing.expect_value(t, ps.all[0], one)
	testing.expect(t, project_name_shared(&app, 0) && project_name_shared(&app, 1) && !project_name_shared(&app, 2))

	for r in "my n" {
		handle_event(&app, r)
	}
	testing.expect_value(t, len(ps.rows), 2)
	testing.expect_value(t, ps.all[ps.rows[0]], three)
	testing.expect_value(t, app.mode, Mode.Normal)
	handle_event(&app, Key.Enter)
	testing.expect(t, !ps.open)
	folder, choose := projects_take(&app)
	testing.expect_value(t, folder, three)
	testing.expect(t, !choose)
	folder, choose = projects_take(&app)
	testing.expect(t, folder == "" && !choose)

	// "libs web" by words; Down to Open Folder….
	handle_event(&app, Key.Projects)
	testing.expect_value(t, len(ps.query), 0)
	for r in "libs web" {
		handle_event(&app, r)
	}
	testing.expect_value(t, len(ps.rows), 2)
	handle_event(&app, Key.Down)
	handle_event(&app, Key.Down) // stays on the last row
	handle_event(&app, Key.Enter)
	folder, choose = projects_take(&app)
	testing.expect(t, folder == "" && choose)

	// Esc, the own key, and Cmd-W close it; nothing is left for the app.
	handle_event(&app, Key.Projects)
	handle_event(&app, Key.Escape)
	testing.expect(t, !ps.open)
	handle_event(&app, Key.Projects)
	handle_event(&app, Key.Projects)
	testing.expect(t, !ps.open)
	handle_event(&app, Key.Projects)
	testing.expect(t, close_panel(&app) && !ps.open)
	folder, choose = projects_take(&app)
	testing.expect(t, folder == "" && !choose)

	// From the palette: "open a recent project" opens it; from the list, Cmd-P closes it
	// and opens the palette.
	handle_event(&app, Key.Palette)
	set_text(&app.keys.query, "recent project")
	keys_refilter(&app)
	testing.expect_value(t, BINDINGS[app.keys.rows[app.keys.sel].binding].act, Key_Action.Projects_Open)
	handle_event(&app, Key.Enter)
	testing.expect(t, ps.open && !app.keys.open)
	handle_event(&app, Key.Palette)
	testing.expect(t, !ps.open && app.keys.open)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, global_action("Cmd-Option-N"), Key_Action.Projects_Open)
}

@(private = "file")
set_text :: proc(buf: ^[dynamic]u8, s: string) {
	clear(buf)
	append(buf, ..transmute([]u8)s)
}
