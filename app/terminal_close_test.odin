package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Cmd-W in the terminal (terminal_close_tab, terminal_close.odin), with real shells in
// views that are in no window: an idle shell's tab closes at once; a shell with a
// foreground command or a background job asks first, and Cancel keeps it all running;
// "Close Tab" ends that shell only; the group's other tab is shown; an empty group
// goes and the other group stays; the last shell closes the panel and the keyboard goes
// to the code. Other tabs and another project's shells are not touched. Cmd-J only
// hides. Cmd-W in the code is unchanged.

@(private = "file")
cw_type :: proc(p: ^Term_Pane, line: string) {
	ghostty_surface_text(p.surface, strings.clone_to_cstring(line, context.temp_allocator), uintptr(len(line)))
	for action in ([]G_Key_Action{.Press, .Release}) {
		if forward_track(p, 36, action != .Release) {
			terminal_send_key(p, action, 36, 0, 0, '\r', "\r" if action != .Release else "")
		}
	}
}

@(private = "file")
cw_wait_file :: proc(st: ^State, path: string, secs: f64) -> (string, bool) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(&st.term)
		terminal_loop(st)
		sessions_background(st)
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil && strings.has_suffix(string(data), "\n") {
			return strings.trim_space(string(data)), true
		}
		time.sleep(5 * time.Millisecond)
	}
	return "", false
}

@(private = "file")
cw_alive :: proc(pid_text: string) -> bool {
	pid, ok := strconv.parse_int(pid_text)
	return ok && pid > 0 && posix.kill(posix.pid_t(pid), .NONE) == .OK
}

// Waits until pane_busy says `busy` (the shell's children and prompt settle a moment
// after a command line is typed).
@(private = "file")
cw_wait_busy :: proc(st: ^State, p: ^Term_Pane, busy: bool, secs: f64) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(&st.term)
		sessions_background(st)
		if (len(pane_busy(p)) > 0) == busy {
			return true
		}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

// Waits until the shell of `p` is at its prompt (libghostty's shell integration says
// so: closing then needs no confirmation from libghostty).
@(private = "file")
cw_wait_prompt :: proc(st: ^State, p: ^Term_Pane, secs: f64) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(&st.term)
		sessions_background(st)
		if !ghostty_surface_needs_confirm_quit(p.surface) {
			return true
		}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

@(thread_local, private = "file")
cw_asked: int
@(thread_local, private = "file")
cw_answer: bool

@(test)
test_terminal_close_tab :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	shell_test_lock()
	defer shell_test_unlock()
	if len(terminal_resources_dir(exe_dir())) == 0 {
		fmt.eprintln("test_terminal_close_tab: no build/share/zdit (tools/ghostty.sh), skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	base, err := os.make_directory_temp(tmp, "zdit-term-close-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	dir, _ := os.get_absolute_path(base, context.allocator)
	defer delete(dir)
	other_dir := fmt.aprintf("%s/other", dir)
	defer delete(other_dir)
	_ = os.make_directory_all(other_dir)
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), "one\ntwo\n")
	file :: proc(dir, name: string) -> string {
		return fmt.tprintf("%s/%s", dir, name)
	}
	st := state_new()
	defer {
		for s in st.sessions {
			terminal_destroy(&s.term)
			if s.term.divider != nil {
				s.term.divider->release()
			}
			nav.app_destroy(&s.app)
		}
		state_free(st)
	}
	cw_asked, cw_answer = 0, false
	st.ask = proc(title, info, yes: string) -> bool {
		cw_asked += 1
		return cw_answer && yes == "Close Tab"
	}
	nav.app_init(&st.app, strings.clone(dir))
	st.app.mode = .Normal
	st.term.dir = st.app.root
	st.term.no_user_config = true
	st.unfocused = true
	term := &st.term

	// Another project with its own shell: Cmd-W here never reaches it.
	project_open_here(st, other_dir)
	other := st.sess
	terminal_show(st, true)
	cw_type(terminal_active(&st.term), `echo "$$" > other_pid`)
	other_pid, ok := cw_wait_file(st, file(other_dir, "other_pid"), 10)
	if !testing.expect(t, ok) {
		return
	}
	session_activate(st, st.sessions[0])
	testing.expect(t, st.sess != other)

	// Two tabs in the left group, one in the right, each opened once the one before
	// has its shell (as typed by a person).
	pids: [3]string
	opens := []proc(st: ^State){proc(st: ^State) {terminal_show(st, true)}, proc(st: ^State) {run_global(st, .Terminal_New_Tab, false)}, proc(st: ^State) {run_global(st, .Terminal_Split, false)}}
	for open, i in opens {
		open(st)
		cw_type(terminal_active(term), fmt.tprintf(`echo "$$" > pid%d`, i))
		pids[i], _ = cw_wait_file(st, file(dir, fmt.tprintf("pid%d", i)), 10)
		testing.expect(t, cw_alive(pids[i]))
	}
	testing.expect(t, term.ngroups == 2 && terminal_count(term) == 3)
	left0, left1, right := term.groups[0].tabs[0], term.groups[0].tabs[1], term.groups[1].tabs[0]
	// Each shell is found (by when it started).
	for p, i in ([]^Term_Pane{left0, left1, right}) {
		shell := pane_shell_pid(p)
		testing.expectf(t, fmt.tprintf("%d", shell) == pids[i], "pane %d: shell %d, want %s", i, shell, pids[i])
	}

	// The right group's shell is idle: Cmd-W closes its tab without asking; its group
	// goes; the left group has the keyboard.
	testing.expect(t, cw_wait_busy(st, right, false, 5))
	testing.expect(t, terminal_active(term) == right)
	testing.expect(t, terminal_close_tab(st))
	testing.expect_value(t, cw_asked, 0)
	testing.expect(t, term.ngroups == 1 && terminal_count(term) == 2 && term.shown && term.keys)
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && cw_alive(pids[2]) {
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !cw_alive(pids[2]), "the closed tab's shell still runs")
	testing.expect(t, cw_alive(pids[0]) && cw_alive(pids[1]) && cw_alive(other_pid))

	// A foreground command in the shown tab: asked; Cancel keeps it.
	terminal_select(st, 0, 1)
	testing.expect(t, terminal_active(term) == left1)
	cw_type(left1, "sleep 30")
	testing.expect(t, cw_wait_busy(st, left1, true, 5), "a foreground command is not seen")
	cw_answer = false
	testing.expect(t, !terminal_close_tab(st))
	testing.expect_value(t, cw_asked, 1)
	testing.expect(t, terminal_count(term) == 2 && terminal_active(term) == left1 && cw_alive(pids[1]))
	testing.expect(t, strings.contains(st.app.message, "stays open"))
	// Close Tab: that shell ends; the group's other tab is shown with the keyboard.
	cw_answer = true
	testing.expect(t, terminal_close_tab(st))
	testing.expect_value(t, cw_asked, 2)
	testing.expect(t, terminal_count(term) == 1 && terminal_active(term) == left0 && left0.visible && term.keys)
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && cw_alive(pids[1]) {
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !cw_alive(pids[1]))
	testing.expect(t, cw_alive(pids[0]) && cw_alive(other_pid))

	// A job in the background, at the prompt: libghostty sees no command, the job is
	// seen; asked; Cancel keeps the job running.
	cw_type(left0, `(sleep 30; echo late > late) & echo $! > job`)
	job_pid, jok := cw_wait_file(st, file(dir, "job"), 5)
	testing.expect(t, jok && cw_alive(job_pid))
	testing.expect(t, cw_wait_busy(st, left0, true, 5), "a background job is not seen")
	cw_answer = false
	testing.expect(t, !terminal_close_tab(st))
	testing.expect_value(t, cw_asked, 3)
	testing.expect(t, terminal_count(term) == 1 && cw_alive(job_pid) && cw_alive(pids[0]))

	// Cmd-J only hides: everything runs on.
	terminal_show(st, false)
	testing.expect(t, !term.shown && terminal_count(term) == 1 && cw_alive(job_pid))
	terminal_show(st, true)

	// Two tabs opened at once: their shells cannot be told apart, so closing asks, also
	// when both wait at their prompt. Once one has closed, the other's shell is certain:
	// idle at its prompt, it closes without asking.
	run_global(st, .Terminal_New_Tab, false)
	quick := terminal_active(term)
	run_global(st, .Terminal_New_Tab, false)
	quick2 := terminal_active(term)
	cw_type(quick, `echo "$$" > quick`)
	cw_type(quick2, `echo "$$" > quick2`)
	quick_pid, qok := cw_wait_file(st, file(dir, "quick"), 10)
	quick2_pid, q2ok := cw_wait_file(st, file(dir, "quick2"), 10)
	testing.expect(t, qok && q2ok && cw_alive(quick_pid) && cw_alive(quick2_pid))
	testing.expect(t, cw_wait_prompt(st, quick, 5) && cw_wait_prompt(st, quick2, 5), "the shells are not at their prompts")
	testing.expect(t, pane_shell_pid(quick) == 0 && pane_shell_pid(quick2) == 0)
	for p in ([]^Term_Pane{quick, quick2}) {
		why := pane_busy(p)
		testing.expectf(t, strings.contains(why, "cannot tell"), "busy: %q", why)
	}
	asked := cw_asked
	cw_answer = true
	testing.expect(t, terminal_active(term) == quick2)
	testing.expect(t, terminal_close_tab(st))
	testing.expect_value(t, cw_asked, asked + 1)
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && cw_alive(quick2_pid) {
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !cw_alive(quick2_pid) && cw_alive(quick_pid))
	testing.expect_value(t, fmt.tprintf("%d", pane_shell_pid(quick)), quick_pid)
	testing.expect(t, cw_wait_busy(st, quick, false, 5), "the shell left is not idle")
	testing.expect(t, terminal_active(term) == quick)
	testing.expect(t, terminal_close_tab(st))
	testing.expect_value(t, cw_asked, asked + 1)
	testing.expect(t, terminal_count(term) == 1 && terminal_active(term) == left0 && cw_alive(pids[0]))

	// The job ends: idle again; Cmd-W as typed in the terminal closes the last tab, the
	// panel closes, and the keyboard goes to the code.
	cw_type(left0, "kill %1; wait")
	testing.expect(t, cw_wait_busy(st, left0, false, 5), "still busy after the job ended")
	asked = cw_asked
	w: u16 = 13 // W
	handle_key(st, key_event("w", "w", w, {.Command}))
	testing.expect_value(t, cw_asked, asked)
	testing.expect(t, term.ngroups == 0 && !term.shown && !term.keys)
	testing.expect(t, strings.contains(st.app.message, "the last shell"))
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && cw_alive(pids[0]) {
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, !cw_alive(pids[0]))
	// The other project's shell was never touched.
	testing.expect(t, cw_alive(other_pid) && terminal_count(&other.term) == 1)

	// Cmd-W in the code: as before (no panel open: the reader's tab).
	testing.expect(t, nav.open_path(&st.app, "a.txt"))
	st.app.mode = .Normal
	tabs := len(st.app.tabs)
	handle_key(st, key_event("w", "w", w, {.Command}))
	testing.expect_value(t, len(st.app.tabs), tabs - 1)
	testing.expect(t, !st.quit)
}

// Tests that start shells run one at a time: pane_busy matches shells to panes by when
// they started, which assumes one opener at a time (the app opens shells on its main
// thread only).
@(private = "file")
shell_tests: sync.Mutex

shell_test_lock :: proc() {
	sync.mutex_lock(&shell_tests)
}

shell_test_unlock :: proc() {
	sync.mutex_unlock(&shell_tests)
}
