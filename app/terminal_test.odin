package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The terminal pane without a window: key routing, the pane sizes, modifier keys, the
// resources lookup, and a real libghostty shell driven by hand (test_terminal_shell).

@(test)
test_terminal_route :: proc(t: ^testing.T) {
	testing.expect_value(t, terminal_route(.None), Terminal_Route.Shell) // plain keys, Ctrl-C, ...
	testing.expect_value(t, terminal_route(.Copy), Terminal_Route.Shell) // Cmd-C: the shell's selection
	testing.expect_value(t, terminal_route(.Preview_Toggle), Terminal_Route.Shell)
	testing.expect_value(t, terminal_route(.Close), Terminal_Route.Hide)
	for act in ([]nav.Key_Action{.Terminal_Toggle, .Terminal_Focus, .Quit, .New_Window, .Tree_Toggle, .Tab_Next_Global, .Tab_Prev_Global}) {
		testing.expectf(t, terminal_route(act) == .App, "%v", act)
	}
	for act in ([]nav.Key_Action{.Palette_Toggle, .Files_Open, .Project_Types, .Symbols, .Project_Symbols, .Grep_Open, .Changes_Open, .Reveal_Toggle, .Keys_Toggle}) {
		testing.expectf(t, terminal_route(act) == .Navigator, "%v", act)
	}
	// The keys as typed: Cmd-J and Ctrl-` are the table's; Cmd-K, Cmd-V, and Ctrl-C are not.
	buf: [48]u8
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, false, 38, "j", buf[:])), nav.Key_Action.Terminal_Toggle)
	testing.expect_value(t, nav.global_action(global_spec(false, true, false, false, KEY_GRAVE, "`", buf[:])), nav.Key_Action.Terminal_Focus)
	// By key position: a layout where that key types something else, or a dead key.
	testing.expect_value(t, nav.global_action(global_spec(false, true, false, false, KEY_GRAVE, "", buf[:])), nav.Key_Action.Terminal_Focus)
	testing.expect_value(t, global_spec(false, true, true, false, KEY_GRAVE, "`", buf[:]), "") // Ctrl-Option-`
	testing.expect_value(t, global_spec(false, true, false, false, 8, "c", buf[:]), "") // Ctrl-C
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, false, 40, "k", buf[:])), nav.Key_Action.None)
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, false, 15, "r", buf[:])), nav.Key_Action.None) // Cmd-R: the shell's
	testing.expect_value(t, nav.global_action(global_spec(true, false, false, false, 9, "v", buf[:])), nav.Key_Action.None)
}

@(test)
test_terminal_height :: proc(t: ^testing.T) {
	testing.expect_value(t, terminal_height(0.4, 800), 320.0)
	testing.expect_value(t, terminal_height(0.01, 800), TERM_MIN)
	testing.expect_value(t, terminal_height(0.99, 800), 800 - TERM_DIVIDER - NAV_MIN)
	// Too short for both minimums: the terminal keeps its minimum.
	testing.expect_value(t, terminal_height(0.4, 150), TERM_MIN)
}

@(test)
test_modifier_press :: proc(t: ^testing.T) {
	SHIFT :: 1 << 17
	CMD :: 1 << 20
	press, ok := modifier_press(0x38, SHIFT | DEVICE_LSHIFT)
	testing.expect(t, ok && press)
	press, ok = modifier_press(0x38, 0)
	testing.expect(t, ok && !press)
	// Left Shift goes up while right Shift is held: a release of the left key.
	press, ok = modifier_press(0x38, SHIFT | DEVICE_RSHIFT)
	testing.expect(t, ok && !press)
	press, ok = modifier_press(0x3C, SHIFT | DEVICE_RSHIFT)
	testing.expect(t, ok && press)
	press, ok = modifier_press(0x36, CMD | DEVICE_RCMD)
	testing.expect(t, ok && press)
	_, ok = modifier_press(0, SHIFT) // a letter
	testing.expect(t, !ok)
	testing.expect_value(t, sided_mods(SHIFT | DEVICE_RSHIFT | CMD | DEVICE_RCMD), G_Mods(1 << 6 | 1 << 9))
}

// A release goes to the shell only after its press did, once.
@(test)
test_terminal_forward_track :: proc(t: ^testing.T) {
	term: Terminal
	testing.expect(t, !forward_track(&term, 38, false)) // a release without a press there
	testing.expect(t, forward_track(&term, 38, true))
	testing.expect(t, forward_track(&term, 38, true)) // a repeat
	testing.expect(t, forward_track(&term, 38, false))
	testing.expect(t, !forward_track(&term, 38, false))
	testing.expect(t, forward_track(&term, 300, true)) // out of the table: presses only
	testing.expect(t, !forward_track(&term, 300, false))
}

@(test)
test_terminal_resources_dir :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-term-res-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	make_res :: proc(base: string) {
		_ = os.make_directory_all(fmt.tprintf("%s/terminfo/78", base))
		_ = os.make_directory_all(fmt.tprintf("%s/ghostty/shell-integration", base))
		_ = os.write_entire_file(fmt.tprintf("%s/terminfo/78/xterm-ghostty", base), "x")
	}
	bin := fmt.tprintf("%s/bin", dir)
	_ = os.make_directory_all(bin)
	testing.expect_value(t, terminal_resources_dir(bin), "")
	make_res(fmt.tprintf("%s/share/zdit", dir)) // installed: <bin>/../share/zdit
	testing.expect_value(t, terminal_resources_dir(bin), fmt.tprintf("%s/../share/zdit", bin))
	build := fmt.tprintf("%s/repo/build", dir)
	make_res(fmt.tprintf("%s/share/zdit", build)) // the build tree: build/share/zdit
	testing.expect_value(t, terminal_resources_dir(build), fmt.tprintf("%s/share/zdit", build))
}

// ---------------------------------------------------------------- a real shell

// Types a line: the text as libghostty's committed text, then Return as a key press and
// release (the key codes terminal_key sends; it needs the main thread, tests run on
// others).
@(private = "file")
type_line :: proc(term: ^Terminal, line: string) {
	ghostty_surface_text(term.surface, strings.clone_to_cstring(line, context.temp_allocator), uintptr(len(line)))
	testing_enter(term, .Press)
	testing_enter(term, .Release)
}

@(private = "file")
testing_enter :: proc(term: ^Terminal, action: G_Key_Action) {
	if forward_track(term, 36, action != .Release) {
		terminal_send_key(term, action, 36, 0, 0, '\r', "\r" if action != .Release else "")
	}
}

// Ticks libghostty until `path` exists with a line in it, for up to `secs`; its text.
@(private = "file")
wait_file :: proc(term: ^Terminal, path: string, secs: f64) -> (string, bool) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(term)
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil && strings.has_suffix(string(data), "\n") {
			return strings.trim_space(string(data)), true
		}
		time.sleep(5 * time.Millisecond)
	}
	return "", false
}

@(private = "file")
wait_closed :: proc(term: ^Terminal, secs: f64) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(term)
		if term.closed {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}
	return false
}

// libghostty with an NSView that is in no window (nothing is shown): the shell starts in
// the folder with zdit's resources (TERM, terminfo, GHOSTTY_RESOURCES_DIR), Return goes
// through terminal_key, `stty size` matches the grid and a new size, a job ends while the
// surface is hidden and the same shell is there after, copy and paste go through the
// clipboard callbacks (a private pasteboard), and `exit` closes the surface; a new one
// is a new shell.
@(test)
test_terminal_shell :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	if len(terminal_resources_dir(exe_dir())) == 0 {
		fmt.eprintln("test_terminal_shell: no build/share/zdit (tools/ghostty.sh), skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-term-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	real_dir, _ := os.get_absolute_path(dir, context.temp_allocator)
	_ = os.set_env("ZDIT_PASTEBOARD", fmt.tprintf("zdit-test-%d", os.get_pid()))
	defer {
		msgSend(nil, pasteboard(), "releaseGlobally")
		_ = os.unset_env("ZDIT_PASTEBOARD")
	}

	term := new(Terminal)
	defer free(term)
	term.dir = dir
	term.no_user_config = true
	if why := terminal_start(term); !testing.expectf(t, why == "", "start: %s", why) {
		return
	}
	defer terminal_destroy(term)
	new_view :: proc(term: ^Terminal) {
		term.view = msgSend(^NS.View, NS.View.alloc(), "initWithFrame:", NS.Rect{{0, 0}, {400, 200}})
	}
	new_view(term) // terminal_free releases it
	if why := terminal_open(term, 2, "/bin/sh"); !testing.expectf(t, why == "", "open: %s", why) {
		return
	}
	terminal_set_visible(term, true)
	terminal_set_size(term, 800, 400, 2)
	path :: proc(dir, name: string) -> string {
		return fmt.tprintf("%s/%s", dir, name)
	}

	type_line(term, `echo "$$" > pid; pwd -P > pwd; stty size > size; echo "$TERM $TERMINFO $GHOSTTY_RESOURCES_DIR" > env`)
	_, ok := wait_file(term, path(dir, "env"), 10)
	if !testing.expect(t, ok) {
		return
	}
	pid, _ := wait_file(term, path(dir, "pid"), 1)
	wd, _ := wait_file(term, path(dir, "pwd"), 1)
	testing.expect_value(t, wd, real_dir)
	env, _ := wait_file(term, path(dir, "env"), 1)
	res := terminal_resources_dir(exe_dir())
	testing.expect_value(t, env, fmt.tprintf("xterm-ghostty %s/terminfo %s/ghostty", res, res))
	size, _ := wait_file(term, path(dir, "size"), 1)
	g := ghostty_surface_size(term.surface)
	testing.expect_value(t, size, fmt.tprintf("%d %d", g.rows, g.columns))
	testing.expect(t, g.rows > 3 && g.columns > 10)

	// A new size: the shell sees the new grid.
	terminal_set_size(term, 1200, 600, 2)
	g2 := ghostty_surface_size(term.surface)
	for _ in 0 ..< 20 { // libghostty sends the new size to the PTY a moment later
		terminal_tick(term)
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, g2.columns > g.columns && g2.rows > g.rows)
	type_line(term, "stty size > size2")
	size2, _ := wait_file(term, path(dir, "size2"), 5)
	testing.expect_value(t, size2, fmt.tprintf("%d %d", g2.rows, g2.columns))

	// Hidden: the job goes on, and the same shell is there after.
	type_line(term, "(sleep 0.3; echo done > job) &")
	time.sleep(50 * time.Millisecond)
	terminal_set_visible(term, false)
	job, jok := wait_file(term, path(dir, "job"), 5)
	testing.expect(t, jok && job == "done")
	terminal_set_visible(term, true)
	type_line(term, `echo "$$" > pid2`)
	pid2, _ := wait_file(term, path(dir, "pid2"), 5)
	testing.expect_value(t, pid2, pid)

	// Copy: the screen to the (private) pasteboard. Paste: a command from it runs.
	type_line(term, "clear; echo marker-copy")
	time.sleep(200 * time.Millisecond)
	terminal_tick(term)
	action :: proc(term: ^Terminal, a: string) -> bool {
		return ghostty_surface_binding_action(term.surface, strings.clone_to_cstring(a, context.temp_allocator), uintptr(len(a)))
	}
	testing.expect(t, action(term, "select_all"))
	testing.expect(t, action(term, "copy_to_clipboard"))
	copied, cok := clipboard_read(context.temp_allocator)
	testing.expectf(t, cok && strings.contains(copied, "marker-copy"), "copied %q", copied)
	// sh has no bracketed paste, so a line break makes it an unsafe paste: it waits for
	// the user (terminal_confirm), here answered by hand.
	clipboard_copy("echo pasted > paste\n")
	testing.expect(t, action(term, "paste_from_clipboard"))
	testing.expect(t, term.confirm.state != nil && term.confirm.req == G_CLIPBOARD_REQUEST_PASTE)
	testing.expect_value(t, term.confirm.text, "echo pasted > paste\n")
	terminal_confirm_done(term, true)
	pasted, _ := wait_file(term, path(dir, "paste"), 5)
	testing.expect_value(t, pasted, "pasted")
	// A program's clipboard read (OSC 52) waits for the user too; denied, it gets nothing.
	type_line(term, `printf '\033]52;c;?\007'; echo asked > asked`)
	_, _ = wait_file(term, path(dir, "asked"), 5)
	for _ in 0 ..< 20 {
		terminal_tick(term)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, term.confirm.state != nil && term.confirm.req == G_CLIPBOARD_REQUEST_OSC_52_READ)
	terminal_confirm_done(term, false)
	testing.expect(t, term.confirm.state == nil)

	// exit: libghostty asks to close the surface; a new one is a new shell.
	// With a command, libghostty waits after it ends ("Press any key"); the login shell
	// of a real session closes at once.
	type_line(term, "exit")
	start := time.tick_now()
	for !ghostty_surface_process_exited(term.surface) && time.duration_seconds(time.tick_since(start)) < 5 {
		terminal_tick(term)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, ghostty_surface_process_exited(term.surface))
	testing_enter(term, .Press)
	testing_enter(term, .Release)
	testing.expect(t, wait_closed(term, 5))
	terminal_free(term)
	testing.expect(t, term.view == nil)
	new_view(term)
	if why := terminal_open(term, 2, "/bin/sh"); !testing.expectf(t, why == "", "reopen: %s", why) {
		return
	}
	terminal_set_visible(term, true)
	terminal_set_size(term, 800, 400, 2)
	type_line(term, `echo "$$" > pid3`)
	pid3, _ := wait_file(term, path(dir, "pid3"), 10)
	testing.expect(t, len(pid3) > 0 && pid3 != pid)
	if n, nok := strconv.parse_int(pid3); nok {
		testing.expect(t, n > 0)
	}
}
