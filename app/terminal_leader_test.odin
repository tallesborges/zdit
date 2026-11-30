package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The leader (terminal_leader.odin) in the terminal, with real shells in views that are
// in no window: Ctrl-B then h / l moves the keyboard between the two groups (each keeps
// its shown tab; nothing is split or opened); with one group nothing moves; Ctrl-B Ctrl-B
// gives the shell exactly one Ctrl-B; the leader's keys never reach the shell (press,
// repeat, release); Esc cancels; any other key cancels and goes to the shell; a Cmd
// shortcut, a tab or group change, hiding the panel, the keyboard leaving, another
// project, and the timeout cancel it. Keys are given to terminal_leader as
// terminal_key_down does (tests run off the main thread, where NSEvent text lookups
// hang).

@(private = "file")
ld_type :: proc(p: ^Term_Pane, line: string) {
	ghostty_surface_text(p.surface, strings.clone_to_cstring(line, context.temp_allocator), uintptr(len(line)))
	ld_enter(p)
}

@(private = "file")
ld_enter :: proc(p: ^Term_Pane) {
	for action in ([]G_Key_Action{.Press, .Release}) {
		if forward_track(p, 36, action != .Release) {
			terminal_send_key(p, action, 36, 0, 0, '\r', "\r" if action != .Release else "")
		}
	}
}

@(private = "file")
ld_wait_file :: proc(st: ^State, path: string, secs: f64) -> (string, bool) {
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

KEY_B :: 11
KEY_H :: 4
KEY_L :: 37
KEY_J :: 38
KEY_K :: 40
KEY_ESC :: 53

@(test)
test_terminal_leader :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	shell_test_lock()
	defer shell_test_unlock()
	if len(terminal_resources_dir(exe_dir())) == 0 {
		fmt.eprintln("test_terminal_leader: no build/share/zdit (tools/ghostty.sh), skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	base, err := os.make_directory_temp(tmp, "zdit-term-leader-*", context.allocator)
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
	nav.app_init_viewer(&st.app, strings.clone(dir))
	st.app.mode = .Normal
	st.term.dir = st.app.root
	st.term.no_user_config = true
	st.unfocused = true
	term := &st.term
	ctrl_b :: proc(st: ^State, repeat := false) -> bool {
		return terminal_leader(st, KEY_B, "b", {.Control}, repeat)
	}
	key :: proc(st: ^State, code: u16, chars: string, repeat := false) -> bool {
		return terminal_leader(st, code, chars, {}, repeat)
	}
	up :: proc(st: ^State, code: u16) {
		leader_key_up(&st.term, code)
	}

	// Not armed: Ctrl-B is the leader's only when the terminal has the keyboard (the
	// caller); plain keys, Ctrl-H, and Ctrl-L go to the shell.
	terminal_show(st, true)
	testing.expect(t, term.keys && term.ngroups == 1)
	testing.expect(t, !key(st, KEY_H, "h") && !key(st, KEY_L, "l"))
	testing.expect(t, !terminal_leader(st, KEY_H, "h", {.Control}, false) && !terminal_leader(st, KEY_L, "l", {.Control}, false))

	// One group: Ctrl-B h does nothing but say so; h does not reach the shell.
	testing.expect(t, ctrl_b(st) && leader_waiting(st))
	testing.expect(t, ctrl_b(st, true) && leader_waiting(st)) // a held Ctrl-B repeats: still waiting
	up(st, KEY_B)
	testing.expect(t, key(st, KEY_H, "h") && !leader_waiting(st))
	testing.expect(t, key(st, KEY_H, "h", true)) // its repeats are dropped
	up(st, KEY_H)
	testing.expect(t, !key(st, KEY_H, "h", true)) // after its release, h is the shell's again
	testing.expect(t, strings.contains(st.app.message, "no pane to the left"), st.app.message)
	testing.expect(t, term.ngroups == 1 && terminal_count(term) == 1)

	// Two groups, the right one with two tabs; the right one's second tab is shown.
	run_global(st, .Terminal_Split, false)
	run_global(st, .Terminal_New_Tab, false)
	left, right0, right1 := term.groups[0].tabs[0], term.groups[1].tabs[0], term.groups[1].tabs[1]
	testing.expect(t, term.focus == 1 && terminal_active(term) == right1)
	// Ctrl-B h: the left group, its shown tab; the right keeps its shown tab.
	testing.expect(t, ctrl_b(st))
	up(st, KEY_B)
	testing.expect(t, key(st, KEY_H, "h"))
	up(st, KEY_H)
	testing.expect(t, term.focus == 0 && terminal_active(term) == left && left.focused && !right1.focused)
	testing.expect(t, term.groups[1].active == 1 && right1.visible && !right0.visible)
	testing.expect(t, term.ngroups == 2 && terminal_count(term) == 3) // nothing opened or closed
	// Ctrl-B h again at the left edge: stays. Ctrl-B l: the right group, its tab 2.
	testing.expect(t, ctrl_b(st) && key(st, KEY_H, "h"))
	up(st, KEY_B)
	up(st, KEY_H)
	testing.expect_value(t, term.focus, 0)
	testing.expect(t, ctrl_b(st) && key(st, KEY_L, "l"))
	up(st, KEY_B)
	up(st, KEY_L)
	testing.expect(t, term.focus == 1 && terminal_active(term) == right1 && right1.focused)

	// Esc cancels; another key cancels and goes on to the shell; Shift-H is another key.
	testing.expect(t, ctrl_b(st) && key(st, KEY_ESC, "\x1b") && !leader_waiting(st))
	up(st, KEY_B)
	up(st, KEY_ESC)
	testing.expect(t, ctrl_b(st) && !key(st, 7, "x") && !leader_waiting(st)) // x: not a leader key
	up(st, KEY_B)
	testing.expect(t, ctrl_b(st) && !terminal_leader(st, KEY_H, "h", {.Shift}, false) && term.focus == 1)
	up(st, KEY_B)
	// A Cmd shortcut cancels (and is the app's).
	testing.expect(t, ctrl_b(st) && !terminal_leader(st, 13, "w", {.Command}, false) && !leader_waiting(st))
	up(st, KEY_B)
	// A click on another tab, the keyboard leaving, and hiding the panel cancel.
	testing.expect(t, ctrl_b(st))
	terminal_select(st, 1, 0)
	testing.expect(t, !leader_waiting(st))
	up(st, KEY_B)
	testing.expect(t, ctrl_b(st))
	terminal_keys(st, false)
	testing.expect(t, !leader_waiting(st))
	terminal_keys(st, true)
	up(st, KEY_B)
	testing.expect(t, ctrl_b(st))
	terminal_show(st, false)
	testing.expect(t, !leader_waiting(st))
	terminal_show(st, true)
	up(st, KEY_B)
	// The timeout: h after it is the shell's.
	testing.expect(t, ctrl_b(st))
	up(st, KEY_B)
	term.leader.since = time.tick_add(time.tick_now(), -LEADER_TIMEOUT - time.Millisecond)
	_, wait_ok := leader_wait(st)
	testing.expect(t, wait_ok)
	testing.expect(t, !key(st, KEY_H, "h") && !leader_waiting(st))
	testing.expect_value(t, term.focus, 1)

	// Ctrl-B Ctrl-B: exactly one Ctrl-B reaches the shell. The shell reads two bytes
	// (canonical mode: after Enter): 02 and the line's end.
	sh := terminal_active(term)
	ld_type(sh, `dd bs=1 count=2 2>/dev/null | od -An -tx1 | tr -s ' ' | sed 's/^ //; s/ $//' > lit; echo end > lit_done`)
	time.sleep(300 * time.Millisecond)
	terminal_tick(term)
	testing.expect(t, ctrl_b(st))
	up(st, KEY_B)
	testing.expect(t, ctrl_b(st) && !leader_waiting(st)) // forwarded, not armed again
	testing.expect(t, ctrl_b(st, true)) // held: no second one
	up(st, KEY_B)
	ld_enter(sh)
	_, ok := ld_wait_file(st, file(dir, "lit_done"), 10)
	testing.expect(t, ok)
	lit, _ := ld_wait_file(st, file(dir, "lit"), 2)
	testing.expectf(t, lit == "02 0a", "the shell read %q", lit)
	// h and l typed after the leader never reached the shell: a line typed now is only
	// its own text.
	ld_type(sh, `echo "[$(cat lit)]" > clean`)
	clean, _ := ld_wait_file(st, file(dir, "clean"), 5)
	testing.expect_value(t, clean, "[02 0a]")

	// Up and down between the terminal and the panes above it: k gives the code the
	// keyboard (the terminal hides nothing), j comes back to the same group. K grows the
	// terminal (its top divider) by a step; from the code, J shrinks it.
	st.r.gc.cell_w, st.r.gc.line_h, st.r.gc.scale = 16, 32, 2
	st.px_w, st.px_h = 2000, 900
	st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	st.term_content_h = 1000
	testing.expect(t, term.keys && term.focus == 1)
	testing.expect(t, ctrl_b(st) && key(st, KEY_K, "k"))
	up(st, KEY_B)
	up(st, KEY_K)
	testing.expect(t, !term.keys && pane_current(st).kind == .Code && term.shown)
	testing.expect(t, terminal_leader(st, KEY_B, "b", {.Control}, false) && terminal_leader(st, KEY_J, "j", {}, false))
	up(st, KEY_B)
	up(st, KEY_J)
	testing.expect(t, term.keys && term.focus == 1)
	split := term.split
	testing.expect(t, ctrl_b(st) && terminal_leader(st, KEY_K, "K", {.Shift}, false))
	testing.expect(t, abs(term.split - (split + f64(RESIZE_TERM_PT) / 1000)) < 1e-9, fmt.tprintf("%v -> %v", split, term.split))
	testing.expect(t, terminal_leader(st, KEY_K, "K", {.Shift}, true)) // held
	testing.expect(t, abs(term.split - (split + 2 * f64(RESIZE_TERM_PT) / 1000)) < 1e-9)
	up(st, KEY_B)
	up(st, KEY_K)
	testing.expect(t, key(st, KEY_ESC, "\x1b") && !leader_waiting(st))
	up(st, KEY_ESC)

	// Another project shown: this panel's leader is cancelled.
	testing.expect(t, ctrl_b(st))
	up(st, KEY_B)
	project_open_here(st, other_dir)
	testing.expect(t, !leader_waiting(st))
	session_activate(st, st.sessions[0])
	testing.expect(t, !st.term.leader.armed)
}
