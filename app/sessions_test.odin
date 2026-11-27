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

// The terminals of a window's projects (sessions.odin), with real shells in views that
// are in no window: each project has its own shell in its own folder; a job started in
// one goes on while another project is shown (its terminal is ticked in the background)
// and the same shell is there when it is shown again; keys reach only the shown
// project's shell. Closing a project whose shell runs asks first: "Cancel" keeps it
// (shell and job alive), "Close Project" ends that shell only. A shell that exits in a
// hidden project is freed there.

@(private = "file")
sess_type :: proc(term: ^Term_Pane, line: string) {
	ghostty_surface_text(term.surface, strings.clone_to_cstring(line, context.temp_allocator), uintptr(len(line)))
	for action in ([]G_Key_Action{.Press, .Release}) {
		if forward_track(term, 36, action != .Release) {
			terminal_send_key(term, action, 36, 0, 0, '\r', "\r" if action != .Release else "")
		}
	}
}

// Ticks every terminal (the shown one as the loop does, the others in the background)
// until `path` has a line; its text.
@(private = "file")
sess_wait_file :: proc(st: ^State, path: string, secs: f64) -> (string, bool) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		terminal_tick(&st.term)
		sessions_background(st)
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil && strings.has_suffix(string(data), "\n") {
			return strings.trim_space(string(data)), true
		}
		time.sleep(5 * time.Millisecond)
	}
	return "", false
}

@(private = "file")
sess_start_shell :: proc(t: ^testing.T, st: ^State) -> bool {
	term := &st.term
	term.no_user_config = true
	if why := terminal_start(term); !testing.expectf(t, why == "", "start: %s", why) {
		return false
	}
	term.divider = NS.View.alloc()->initWithFrame({})
	p := pane_new(term) // its view is in no window
	if why := terminal_open(term, p, 2, "/bin/sh"); !testing.expectf(t, why == "", "open: %s", why) {
		return false
	}
	terminal_add_pane(term, 0, p)
	term.shown, term.keys = true, true
	terminal_set_visible(p, true)
	terminal_set_size(p, 800, 400, 2)
	return true
}

@(private = "file")
Ask_Log :: struct {
	asked:  int,
	answer: bool,
	title:  string,
}

@(thread_local, private = "file")
ask_log: Ask_Log

@(test)
test_session_terminals :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	shell_test_lock()
	defer shell_test_unlock()
	if len(terminal_resources_dir(exe_dir())) == 0 {
		fmt.eprintln("test_session_terminals: no build/share/zdit (tools/ghostty.sh), skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	base, err := os.make_directory_temp(tmp, "zdit-sess-term-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	real, _ := os.get_absolute_path(base, context.temp_allocator)
	a_dir := fmt.tprintf("%s/alpha", real)
	b_dir := fmt.tprintf("%s/beta", real)
	_ = os.make_directory_all(a_dir)
	_ = os.make_directory_all(b_dir)
	_ = os.write_entire_file(fmt.tprintf("%s/x.txt", a_dir), "x\n")
	_ = os.write_entire_file(fmt.tprintf("%s/y.txt", b_dir), "y\n")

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
	ask_log = {}
	st.ask = proc(title, info, yes: string) -> bool {
		ask_log.asked += 1
		delete(ask_log.title)
		ask_log.title = strings.clone(title)
		return ask_log.answer && yes == "Close Project"
	}
	defer delete(ask_log.title)
	nav.app_init(&st.app, strings.clone(a_dir))
	st.term.dir = st.app.root
	alpha := st.sess
	if !sess_start_shell(t, st) {
		return
	}
	file :: proc(dir, name: string) -> string {
		return fmt.tprintf("%s/%s", dir, name)
	}
	sess_type(terminal_active(&st.term), `echo "$$" > pid; pwd -P > pwd`)
	a_pid_text, ok := sess_wait_file(st, file(a_dir, "pid"), 10)
	if !testing.expect(t, ok) {
		return
	}
	a_pwd, _ := sess_wait_file(st, file(a_dir, "pwd"), 2)
	testing.expect_value(t, a_pwd, a_dir)

	// A second project with its own shell, in its own folder.
	project_open_here(st, b_dir)
	beta := st.sess
	testing.expect(t, beta != alpha && len(st.sessions) == 2)
	a_sh := terminal_active(&alpha.term)
	testing.expect(t, !a_sh.visible && !a_sh.focused && alpha.term.shown) // hidden, remembered
	if !sess_start_shell(t, st) {
		return
	}
	testing.expect(t, beta.term.app != alpha.term.app && terminal_active(&beta.term) != a_sh)
	sess_type(terminal_active(&st.term), `echo "$$" > pid; pwd -P > pwd`)
	b_pid_text, _ := sess_wait_file(st, file(b_dir, "pid"), 10)
	b_pwd, _ := sess_wait_file(st, file(b_dir, "pwd"), 2)
	testing.expect_value(t, b_pwd, b_dir)
	testing.expect(t, b_pid_text != a_pid_text)

	// A job in alpha goes on while beta is shown.
	session_activate(st, alpha)
	testing.expect(t, terminal_active(&st.term).visible && st.term.shown && !terminal_active(&beta.term).visible)
	sess_type(terminal_active(&st.term), "(sleep 0.4; echo done > job) &")
	time.sleep(50 * time.Millisecond)
	terminal_tick(&st.term)
	session_activate(st, beta)
	job, jok := sess_wait_file(st, file(a_dir, "job"), 8)
	testing.expect(t, jok && job == "done")
	// Typed text reaches beta's shell only.
	sess_type(terminal_active(&st.term), "echo beta-only > typed")
	typed, _ := sess_wait_file(st, file(b_dir, "typed"), 5)
	testing.expect_value(t, typed, "beta-only")
	testing.expect(t, !os.exists(file(a_dir, "typed")))
	// Back to alpha: the same shell.
	for _ in 0 ..< 10 {
		session_activate(st, alpha)
		session_activate(st, beta)
	}
	session_activate(st, alpha)
	sess_type(terminal_active(&st.term), `echo "$$" > pid2`)
	a_pid2, _ := sess_wait_file(st, file(a_dir, "pid2"), 5)
	testing.expect_value(t, a_pid2, a_pid_text)

	// Closing alpha (shown, shell running): asked; Cancel keeps it all.
	ask_log.answer = false
	testing.expect(t, !project_close(st, a_dir))
	testing.expect_value(t, ask_log.asked, 1)
	testing.expect(t, strings.contains(ask_log.title, "alpha") && strings.contains(ask_log.title, "terminal"))
	testing.expect(t, len(st.sessions) == 2 && st.sess == alpha && terminal_active(&alpha.term) != nil)
	a_pid, _ := strconv.parse_int(a_pid_text)
	b_pid, _ := strconv.parse_int(b_pid_text)
	testing.expect(t, posix.kill(posix.pid_t(a_pid), .NONE) == .OK)
	// Close Project: alpha's shell ends; beta is shown, its shell untouched.
	ask_log.answer = true
	testing.expect(t, project_close(st, a_dir))
	testing.expect(t, len(st.sessions) == 1 && st.sess == beta && terminal_active(&st.term).visible)
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && posix.kill(posix.pid_t(a_pid), .NONE) == .OK {
		terminal_tick(&st.term)
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, posix.kill(posix.pid_t(a_pid), .NONE) != .OK, "alpha's shell still runs")
	testing.expect(t, posix.kill(posix.pid_t(b_pid), .NONE) == .OK, "beta's shell stopped")
	testing.expect(t, os.exists(file(a_dir, "x.txt")))

	// A shell that exits in a hidden project is freed there; showing it has no panel.
	project_open_here(st, a_dir)
	gamma := st.sess
	if !sess_start_shell(t, st) {
		return
	}
	session_activate(st, beta)
	sess_type(terminal_active(&beta.term), "true")
	sess_type(terminal_active(&gamma.term), "exit")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && gamma.term.ngroups > 0 {
		terminal_tick(&st.term)
		sessions_background(st)
		time.sleep(10 * time.Millisecond)
	}
	testing.expect(t, gamma.term.ngroups == 0 && !gamma.term.shown)
	session_activate(st, gamma)
	testing.expect(t, !st.term.shown && !st.term.keys)
	// No shell left there: closing it asks nothing.
	asked := ask_log.asked
	testing.expect(t, project_close(st, a_dir))
	testing.expect_value(t, ask_log.asked, asked)
}
