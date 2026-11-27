package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Terminal tabs and the split (terminal.odin), with real shells in views that are in no
// window: Cmd-N adds a shell in a new tab of the focused group and Cmd-D a group at the
// right (two at most); each shell starts in the project folder; keys reach only the
// focused group's shown shell, and libghostty draws only the shown ones; a click on a
// tab selects it; Cmd-J hides the panel with every shell and job alive; a shell that
// exits closes its tab, then its group, the other one taking its place; the last one
// closes the panel. Cmd-D and Cmd-N need the panel shown.

@(private = "file")
tabs_type :: proc(p: ^Term_Pane, line: string) {
	ghostty_surface_text(p.surface, strings.clone_to_cstring(line, context.temp_allocator), uintptr(len(line)))
	for action in ([]G_Key_Action{.Press, .Release}) {
		if forward_track(p, 36, action != .Release) {
			terminal_send_key(p, action, 36, 0, 0, '\r', "\r" if action != .Release else "")
		}
	}
}

// Runs the main loop's terminal part until `path` has a line; its text.
@(private = "file")
tabs_wait_file :: proc(st: ^State, path: string, secs: f64) -> (string, bool) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(&st.term)
		terminal_loop(st)
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil && strings.has_suffix(string(data), "\n") {
			return strings.trim_space(string(data)), true
		}
		time.sleep(5 * time.Millisecond)
	}
	return "", false
}

@(private = "file")
alive :: proc(pid_text: string) -> bool {
	pid, ok := strconv.parse_int(pid_text)
	return ok && pid > 0 && posix.kill(posix.pid_t(pid), .NONE) == .OK
}

@(test)
test_terminal_tabs :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	shell_test_lock()
	defer shell_test_unlock()
	if len(terminal_resources_dir(exe_dir())) == 0 {
		fmt.eprintln("test_terminal_tabs: no build/share/zdit (tools/ghostty.sh), skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	base, err := os.make_directory_temp(tmp, "zdit-term-tabs-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	dir, _ := os.get_absolute_path(base, context.allocator)
	defer delete(dir)
	file :: proc(dir, name: string) -> string {
		return fmt.tprintf("%s/%s", dir, name)
	}
	st := state_new()
	defer {
		terminal_destroy(&st.term)
		if st.term.divider != nil {
			st.term.divider->release()
		}
		nav.app_destroy(&st.app)
		state_free(st)
	}
	nav.app_init_viewer(&st.app, dir)
	st.app.mode = .Normal
	st.term.dir = dir
	st.term.no_user_config = true
	st.unfocused = true // libghostty focus without a key window
	term := &st.term

	// Cmd-N and Cmd-D with the panel hidden: nothing starts.
	run_global(st, .Terminal_New_Tab, false)
	run_global(st, .Terminal_Split, false)
	testing.expect(t, term.app == nil && term.ngroups == 0 && strings.contains(st.app.message, "Cmd-J shows the terminal first"))

	// Cmd-J: the first shell, in the project folder; no tab bar with one shell.
	terminal_show(st, true)
	testing.expect(t, term.shown && term.keys && term.ngroups == 1 && terminal_count(term) == 1)
	one := terminal_active(term)
	tabs_type(one, `echo "$$" > one; pwd -P > one_pwd`)
	one_pid, ok := tabs_wait_file(st, file(dir, "one"), 10)
	if !testing.expect(t, ok) {
		return
	}
	pwd, _ := tabs_wait_file(st, file(dir, "one_pwd"), 2)
	testing.expect_value(t, pwd, dir)

	// Cmd-N: a second tab in the same group, shown and focused; the first one keeps
	// running, hidden.
	run_global(st, .Terminal_New_Tab, false)
	testing.expect(t, term.ngroups == 1 && len(term.groups[0].tabs) == 2 && term.groups[0].active == 1)
	two := terminal_active(term)
	testing.expect(t, two != one && two.number == 2 && term_tab_name(two) == "Terminal 2")
	testing.expect(t, two.visible && two.focused && !one.visible && !one.focused)
	testing.expect(t, term.groups[0].bar != nil)
	tabs_type(two, `echo "$$" > two; pwd -P > two_pwd`)
	two_pid, _ := tabs_wait_file(st, file(dir, "two"), 10)
	pwd, _ = tabs_wait_file(st, file(dir, "two_pwd"), 2)
	testing.expect_value(t, pwd, dir)
	testing.expect(t, two_pid != one_pid && alive(one_pid))

	// Cmd-D: a group at the right with a third shell; then no more splits.
	run_global(st, .Terminal_Split, false)
	testing.expect(t, term.ngroups == 2 && term.focus == 1 && len(term.groups[1].tabs) == 1)
	three := terminal_active(term)
	testing.expect(t, three.visible && three.focused && two.visible && !two.focused && !one.visible)
	tabs_type(three, `echo "$$" > three`)
	three_pid, _ := tabs_wait_file(st, file(dir, "three"), 10)
	run_global(st, .Terminal_Split, false)
	testing.expect(t, term.ngroups == 2 && strings.contains(st.app.message, "split in two already"))
	// Cmd-N in the right group: a tab there.
	run_global(st, .Terminal_New_Tab, false)
	four := terminal_active(term)
	testing.expect(t, len(term.groups[1].tabs) == 2 && term.focus == 1 && four != three && four.focused)

	// Keys go to the focused shell only: typed text in the right group's shown tab.
	tabs_type(terminal_active(term), "echo typed-four > typed")
	typed, _ := tabs_wait_file(st, file(dir, "typed"), 5)
	testing.expect_value(t, typed, "typed-four")
	// A click on the left group's first tab: it is shown and gets the keyboard.
	terminal_select(st, 0, 0)
	testing.expect(t, term.focus == 0 && terminal_active(term) == one && one.visible && one.focused && !two.visible && !four.focused)
	tabs_type(terminal_active(term), `echo "$$" > who`)
	who, _ := tabs_wait_file(st, file(dir, "who"), 5)
	testing.expect_value(t, who, one_pid)

	// Cmd-J hides the panel: every shell keeps running, and a job finishes meanwhile.
	tabs_type(one, "(sleep 0.3; echo done > job) &")
	time.sleep(50 * time.Millisecond)
	terminal_show(st, false)
	testing.expect(t, !term.shown && !term.keys && !one.visible && !three.visible)
	job, jok := tabs_wait_file(st, file(dir, "job"), 8)
	testing.expect(t, jok && job == "done")
	for pid in ([]string{one_pid, two_pid, three_pid}) {
		testing.expect(t, alive(pid), pid)
	}
	terminal_show(st, true)
	testing.expect(t, term.shown && terminal_count(term) == 4 && terminal_active(term) == one && one.visible)

	// The right group's tabs exit: it goes, and the left group is the only one.
	tabs_type(three, "exit")
	tabs_type(four, "exit")
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 8 && term.ngroups > 1 {
		terminal_tick(term)
		terminal_loop(st)
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, term.ngroups == 1 && term.focus == 0 && terminal_count(term) == 2 && term.shown)
	testing.expect(t, !alive(three_pid))
	// The shown tab exits: the other tab of the group is shown.
	tabs_type(one, "exit")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 8 && terminal_count(term) > 1 {
		terminal_tick(term)
		terminal_loop(st)
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, terminal_count(term) == 1 && terminal_active(term) == two && two.visible && term.shown)
	// The last one exits: the panel closes.
	tabs_type(two, "exit")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 8 && term.ngroups > 0 {
		terminal_tick(term)
		terminal_loop(st)
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, term.ngroups == 0 && !term.shown && !term.keys)
	testing.expect(t, strings.contains(st.app.message, "Cmd-J starts a new one"))
	// Cmd-J again: a new first shell.
	terminal_show(st, true)
	testing.expect(t, term.ngroups == 1 && terminal_active(term).number == 5)
}
