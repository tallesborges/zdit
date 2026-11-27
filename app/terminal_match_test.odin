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

// Which pane a shell belongs to (shells_assign, terminal_close.odin): a shell is given
// to a pane only when no other pane can own it, also when shells start in another order
// than their panes asked for them.

@(test)
test_shells_assign :: proc(t: ^testing.T) {
	MS :: i64(1_000_000)
	Case :: struct {
		name:   string,
		asked:  []i64,
		shells: []Started_Shell,
		want:   []int,
	}
	cases := []Case {
		// B asked before A's shell started: that shell may be B's too.
		{"one of two started", {0, 10 * MS}, {{101, 200 * MS}}, {-1, -1}},
		{"started the other way round", {0, 10 * MS}, {{102, 200 * MS}, {101, 205 * MS}}, {-1, -1}},
		// One at a time: each shell started before the next pane asked.
		{"one at a time", {0, 500 * MS}, {{102, 700 * MS}, {101, 200 * MS}}, {1, 0}},
		// A's shell is certain; then B's (C's has not started).
		{"each match makes the next certain", {0, 100 * MS, 400 * MS}, {{102, 300 * MS}, {101, 50 * MS}}, {1, 0, -1}},
		// B and C asked before either shell started.
		{"two left that cannot be told apart", {0, 150 * MS, 160 * MS}, {{101, 100 * MS}, {102, 300 * MS}, {103, 310 * MS}}, {0, -1, -1}},
		// The other pane closed (its shell ended): the one left is certain.
		{"the other closed", {0}, {{101, 205 * MS}}, {0}},
		{"not started yet", {0}, {}, {-1}},
		// A process start time a moment before the request (clock steps) still counts.
		{"same instant", {10 * MS}, {{101, 10 * MS - MS}}, {0}},
	}
	for c in cases {
		got := shells_assign(c.asked, c.shells)
		testing.expectf(t, fmt.tprint(got) == fmt.tprint(c.want), "%s: got %v, want %v", c.name, got, c.want)
	}
}

@(private = "file")
tm_type :: proc(p: ^Term_Pane, line: string) {
	ghostty_surface_text(p.surface, strings.clone_to_cstring(line, context.temp_allocator), uintptr(len(line)))
	for action in ([]G_Key_Action{.Press, .Release}) {
		if forward_track(p, 36, action != .Release) {
			terminal_send_key(p, action, 36, 0, 0, '\r', "\r" if action != .Release else "")
		}
	}
}

@(private = "file")
tm_spin :: proc(st: ^State) {
	terminal_tick(&st.term)
	terminal_loop(st)
	sessions_background(st)
}

@(private = "file")
tm_wait_pid :: proc(st: ^State, path: string, secs: f64) -> posix.pid_t {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < secs {
		tm_spin(st)
		if data, err := os.read_entire_file(path, context.temp_allocator); err == nil && strings.has_suffix(string(data), "\n") {
			n, _ := strconv.parse_int(strings.trim_space(string(data)))
			return posix.pid_t(n)
		}
		time.sleep(5 * time.Millisecond)
	}
	return 0
}

@(thread_local, private = "file")
tm_asked: int

// Two tabs opened at once, with real shells: while both are open neither is matched,
// whenever Cmd-W looks (also before the shells started, and in any order they start),
// so a background job in either asks. Once one closes, the other's shell is certain.
@(test)
test_terminal_match_two_at_once :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	shell_test_lock()
	defer shell_test_unlock()
	if len(terminal_resources_dir(exe_dir())) == 0 {
		fmt.eprintln("test_terminal_match_two_at_once: no build/share/zdit (tools/ghostty.sh), skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	base, err := os.make_directory_temp(tmp, "zdit-term-match-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return
	}
	dir, _ := os.get_absolute_path(base, context.allocator)
	defer {
		_ = os.remove_all(base)
		delete(base)
		delete(dir)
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
	tm_asked = 0
	st.ask = proc(title, info, yes: string) -> bool {
		tm_asked += 1
		return yes == "Close Tab"
	}
	nav.app_init(&st.app, dir)
	st.app.mode = .Normal
	st.term.dir = st.app.root
	st.term.no_user_config = true
	st.unfocused = true
	term := &st.term
	file :: proc(dir, name: string) -> string {return fmt.tprintf("%s/%s", dir, name)}

	terminal_show(st, true)
	first := terminal_active(term)
	tm_type(first, `echo "$$" > first`)
	first_pid := tm_wait_pid(st, file(dir, "first"), 10)
	testing.expect(t, first_pid > 0 && pane_shell_pid(first) == first_pid)

	for round in 0 ..< 3 {
		run_global(st, .Terminal_New_Tab, false)
		a := terminal_active(term)
		run_global(st, .Terminal_New_Tab, false)
		b := terminal_active(term)
		// What Cmd-W sees while the shells start.
		start := time.tick_now()
		seen_a, seen_b: posix.pid_t
		for time.duration_seconds(time.tick_since(start)) < 1 {
			tm_spin(st)
			seen_a, seen_b = max(seen_a, pane_shell_pid(a)), max(seen_b, pane_shell_pid(b))
			time.sleep(5 * time.Millisecond)
		}
		tm_type(a, fmt.tprintf(`echo "$$" > a%d`, round))
		tm_type(b, fmt.tprintf(`sleep 30 & echo $! > job%d; echo "$$" > b%d`, round, round))
		a_pid := tm_wait_pid(st, file(dir, fmt.tprintf("a%d", round)), 10)
		b_pid := tm_wait_pid(st, file(dir, fmt.tprintf("b%d", round)), 10)
		job := tm_wait_pid(st, file(dir, fmt.tprintf("job%d", round)), 10)
		if !testing.expectf(t, a_pid > 0 && b_pid > 0 && job > 0, "round %d: the shells did not start: a %d, b %d, job %d", round, a_pid, b_pid, job) {
			return
		}
		testing.expectf(t, seen_a == 0 && seen_b == 0, "round %d: matched while both start: a %d, b %d", round, seen_a, seen_b)
		testing.expect(t, pane_shell_pid(a) == 0 && pane_shell_pid(b) == 0)
		testing.expect(t, len(pane_busy(b)) > 0, "a job runs in b: closing it must ask")
		testing.expect(t, len(pane_busy(a)) > 0, "a's shell is not known: closing it must ask")

		// b closes (asked: it is not known); now a's shell is certain.
		testing.expect(t, terminal_active(term) == b)
		asked := tm_asked
		testing.expect(t, terminal_close_tab(st))
		testing.expect_value(t, tm_asked, asked + 1)
		testing.expect_value(t, pane_shell_pid(a), a_pid)
		_ = posix.kill(job, .SIGKILL)
		// a closes (also when it asks: its shell may still be busy starting).
		testing.expect(t, terminal_active(term) == a)
		testing.expect(t, terminal_close_tab(st))
		testing.expect(t, terminal_count(term) == 1 && terminal_active(term) == first)
	}
	testing.expect(t, posix.kill(first_pid, .NONE) == .OK && pane_shell_pid(first) == first_pid)
}
