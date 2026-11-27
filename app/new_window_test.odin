package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The argv each Cmd-Shift-N asked for, recorded instead of starting a process.
@(thread_local, private = "file")
spawned: [dynamic][]string

@(private = "file")
record_spawn :: proc(argv: []string) -> string {
	copy := make([]string, len(argv))
	for a, i in argv {
		copy[i] = strings.clone(a)
	}
	append(&spawned, copy)
	return ""
}

@(private = "file")
spawned_reset :: proc() {
	for argv in spawned {
		for a in argv {
			delete(a)
		}
		delete(argv)
	}
	delete(spawned)
	spawned = nil
}

// A key event object handed to handle_key directly (not posted anywhere).
@(private = "file")
nw_key :: proc(chars, ign: string, code: u16, flags: NS.EventModifierFlags, repeat := false) -> ^NS.Event {
	c := NS.String.alloc()->initWithOdinString(chars)
	ci := NS.String.alloc()->initWithOdinString(ign)
	defer c->release()
	defer ci->release()
	return msgSend(^NS.Event, NS.Event, "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
		NS.EventType.KeyDown, NS.Point{}, flags, NS.TimeInterval(0), NS.Integer(0), NS.id(nil), c, ci, NS.BOOL(repeat), code)
}

@(private = "file")
nw_setup :: proc(t: ^testing.T, st: ^State) -> string {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-newwin-*", context.allocator)
	testing.expect(t, err == nil)
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 200 {
		fmt.sbprintf(&b, "line %d\tvalue\n", i)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), strings.to_string(b))
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", dir), "bravo\n")
	app := &st.app
	nav.app_init(app, dir)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	st.spawn = record_spawn
	return dir
}

@(private = "file")
nw_teardown :: proc(st: ^State, dir: string) {
	nav.app_destroy(&st.app)
	state_free(st)
	spawned_reset()
	_ = os.remove_all(dir)
	delete(dir)
}

// Cmd-Shift-N asks for one new window per key press: not on a key repeat, not with
// Option or Control, and Cmd-N does nothing. This window keeps its tabs, mode, place,
// and history; a g typed before it does not prefix the next key.
@(test)
test_new_window_route :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	st := state_new()
	dir := nw_setup(t, st)
	defer nw_teardown(st, dir)
	app := &st.app
	nav.set_viewport(app, 30, 80, 10)
	testing.expect(t, nav.open_path(app, "b.txt"))
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	for _ in 0 ..< 119 {
		nav.handle_event(app, 'j')
	}
	nav.handle_event(app, 'w')
	view, tabs, jumps := app.view, len(app.tabs), len(app.jumps)

	nav.handle_event(app, '5')
	nav.handle_event(app, 'g')
	handle_key(st, nw_key("N", "N", 45, {.Command, .Shift}))
	testing.expect_value(t, len(spawned), 1)
	testing.expect_value(t, app.count, 0) // a Cmd shortcut drops a count too
	handle_key(st, nw_key("N", "N", 45, {.Command, .Shift}, repeat = true))
	handle_key(st, nw_key("˜", "N", 45, {.Command, .Shift, .Option}))
	handle_key(st, nw_key("\x0e", "N", 45, {.Command, .Shift, .Control}))
	handle_key(st, nw_key("n", "n", 45, {.Command}))
	testing.expect_value(t, len(spawned), 1)

	exe, _ := os.get_executable_path(context.temp_allocator)
	want := []string{exe, "--line", "120:6", "--top", fmt.tprintf("%d", view.top + 1), "--", app.root, "a.txt"}
	if len(spawned) == 1 {
		testing.expect_value(t, len(spawned[0]), len(want))
		for a, i in want {
			if i < len(spawned[0]) {
				testing.expect_value(t, spawned[0][i], a)
			}
		}
	}
	testing.expect(t, view.top > 0)
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, len(app.tabs), tabs)
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect(t, !app.pending_g)
	nav.handle_event(app, 'g') // one g: not gg
	testing.expect_value(t, app.view, view)

	// No file shown: only the folder.
	for len(app.tabs) > 0 {
		nav.tab_close(app)
	}
	testing.expect(t, app.doc == nil)
	handle_key(st, nw_key("N", "N", 45, {.Command, .Shift}))
	testing.expect_value(t, len(spawned), 2)
	if len(spawned) == 2 {
		testing.expect_value(t, len(spawned[1]), 3)
		testing.expect_value(t, spawned[1][1], "--")
		testing.expect_value(t, spawned[1][2], app.root)
	}
}

// While a list previews a file, the new window opens the previewed place; the list here
// stays open with its query, nothing is committed (no tab, jump, or recent file), and
// Esc still goes back to the exact origin.
@(test)
test_new_window_from_preview :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	st := state_new()
	dir := nw_setup(t, st)
	defer nw_teardown(st, dir)
	app := &st.app
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	nav.handle_event(app, 'G')
	view, jumps, mru := app.view, len(app.jumps), len(app.mru)
	app.preview_on[.Files] = true
	nav.handle_event(app, nav.Key.Ctrl_P)
	nav.handle_event(app, 'b')
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect(t, app.preview.shown)

	handle_key(st, nw_key("N", "N", 45, {.Command, .Shift}))
	testing.expect_value(t, len(spawned), 1)
	if len(spawned) == 1 {
		argv := spawned[0]
		testing.expect_value(t, argv[len(argv) - 1], "b.txt")
		testing.expect_value(t, argv[2], "1:1")
	}
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	testing.expect_value(t, string(app.picker.query[:]), "b")
	testing.expect(t, app.preview.active && app.preview.shown)
	testing.expect_value(t, len(app.tabs), 1)
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect_value(t, len(app.mru), mru)

	nav.handle_event(app, nav.Key.Escape)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, app.view, view)
}

// The argv of Cmd-Shift-N, parsed as a launch, opens the same file at the same cursor
// and first line in a window of the same size. A file deleted on disk is left out.
@(test)
test_new_window_restore :: proc(t: ^testing.T) {
	st := state_new()
	dir := nw_setup(t, st)
	defer nw_teardown(st, dir)
	app := &st.app
	nav.set_viewport(app, 30, 80, 10)
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	for _ in 0 ..< 150 {
		nav.handle_event(app, 'j')
	}
	nav.handle_event(app, nav.Key.Ctrl_U) // the cursor is not at the bottom edge
	nav.handle_event(app, 'w')
	nav.handle_event(app, 'w')
	argv := new_window_args(app, "/bin/zdit", context.temp_allocator)

	opt, res, err := parse_args(argv[1:])
	testing.expect_value(t, res, Parse_Result.Run)
	testing.expect_value(t, err, "")
	testing.expect_value(t, opt.dir, app.root)
	testing.expect_value(t, opt.file, "a.txt")
	other: nav.App
	nav.app_init_viewer(&other, opt.dir)
	defer nav.app_destroy(&other)
	testing.expect(t, nav.open_path(&other, opt.file))
	nav.set_viewport(&other, 30, 80, 10)
	nav.view_restore(&other, opt.line - 1, opt.col - 1, opt.top - 1)
	testing.expect_value(t, other.view.cursor, app.view.cursor)
	testing.expect_value(t, other.view.top, app.view.top)

	// Only --line: the line is centered.
	nav.view_restore(&other, 99, 0, -1)
	testing.expect_value(t, nav.line_of(other.doc, other.view.cursor), 99)
	testing.expect_value(t, other.view.top, 99 - 15)
	// Out of range: clamped, the cursor stays on screen.
	nav.view_restore(&other, 5000, 5000, 5000)
	testing.expect_value(t, nav.line_of(other.doc, other.view.cursor), nav.line_count(other.doc) - 1)
	testing.expect(t, other.view.top <= nav.line_of(other.doc, other.view.cursor))

	app.doc.missing = true
	argv = new_window_args(app, "/bin/zdit", context.temp_allocator)
	testing.expect_value(t, len(argv), 3)
}

@(test)
test_parse_args_new_window :: proc(t: ^testing.T) {
	opt, res, _ := parse_args({"--line", "7:3", "--top", "2", "--", "/tmp/x", "-odd.txt"})
	testing.expect_value(t, res, Parse_Result.Run)
	testing.expect_value(t, opt.dir, "/tmp/x")
	testing.expect_value(t, opt.file, "-odd.txt")
	testing.expect(t, opt.line == 7 && opt.col == 3 && opt.top == 2)
	opt, res, _ = parse_args({"d", "f", "--line", "4"})
	testing.expect_value(t, res, Parse_Result.Run)
	testing.expect(t, opt.line == 4 && opt.col == 0 && opt.top == 0)
	opt, res, _ = parse_args({})
	testing.expect_value(t, res, Parse_Result.Run)
	testing.expect_value(t, opt.dir, ".")

	bad := [][]string{
		{"d", "--line", "3"}, // no file
		{"d", "f", "--top", "3"}, // --top without --line
		{"d", "f", "--line", "0"},
		{"d", "f", "--line", "3:x"},
		{"d", "f", "--line", "3:0"},
		{"d", "f", "--line"},
		{"--", "a", "b", "c"},
		{"-x"},
	}
	for args in bad {
		_, res, _ = parse_args(args)
		testing.expectf(t, res == .Error, "%v: %v", args, res)
	}
	_, res, _ = parse_args({"d", "--help"})
	testing.expect_value(t, res, Parse_Result.Help)
}

// spawn_window starts a program file by full path only and reports failures.
@(test)
test_spawn_window :: proc(t: ^testing.T) {
	testing.expect_value(t, spawn_window({"/usr/bin/true"}), "")
	testing.expect(t, len(spawn_window({"/nonexistent/zdit"})) > 0)
	testing.expect_value(t, spawn_window({"true"}), "no program file")
	testing.expect_value(t, spawn_window({}), "no program file")
}
