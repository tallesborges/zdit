package main

import "core:strings"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The terminal's leader key, as zmux's (Sources/TabController.swift, handleLeaderKey):
// with the terminal's keyboard, Ctrl-B arms it, and the next key is a command:
//   h / l      the group at the left / right gets the keyboard (focus only: no split,
//              no tab change; with one group nothing moves)
//   Ctrl-B     one Ctrl-B goes to the shell (a program that uses it: tmux, readline)
//   Esc        cancels
// Any other key cancels and goes to the shell as usual (it is not lost). The leader is
// cancelled when the keyboard leaves the terminal, the shown tab or group changes, the
// panel hides, another project is shown, a Cmd shortcut is pressed, or after
// LEADER_TIMEOUT; while it waits, the status bar says what it takes. The keys it uses
// are not seen by the shell: neither their press, their repeats, nor their release.
// Ctrl-H and Ctrl-L without the leader go to the shell as before. Only in the terminal:
// in the code Ctrl-B is unchanged.

LEADER_TIMEOUT :: 2 * time.Second

Leader :: struct {
	armed:   bool,
	since:   time.Tick,
	pane:    ^Term_Pane, // the shell it was armed in
	swallow: [256]bool, // key codes it took: their repeats and release are dropped
}

LEADER_HINT :: "⌃B  h ← group   l → group   ⌃B a Ctrl-B to the shell   Esc cancel"

// What a key does with the leader. The key is described by its code, its characters
// without modifiers, and its modifiers. True: the leader took it (nothing else may
// see it); false: it goes on as usual.
terminal_leader :: proc(st: ^State, code: u16, chars: string, flags: NS.EventModifierFlags, repeat: bool) -> bool {
	t := &st.term
	ld := &t.leader
	if repeat && int(code) < len(ld.swallow) && ld.swallow[code] {
		return true // a held leader key: its repeats are dropped
	}
	leader_check(st)
	mods := flags & {.Command, .Shift, .Option, .Control}
	ctrl_b := mods == {.Control} && strings.to_lower(chars, context.temp_allocator) == "b"
	if !ld.armed {
		if !ctrl_b || repeat || terminal_active(t) == nil {
			return false
		}
		ld.armed, ld.since, ld.pane = true, time.tick_now(), terminal_active(t)
		leader_swallow(ld, code)
		st.dirty = true
		return true
	}
	if .Command in mods || repeat {
		leader_cancel(st)
		return false
	}
	switch {
	case ctrl_b:
		// One literal Ctrl-B: press and release now. The real release is dropped.
		leader_cancel(st)
		leader_swallow(ld, code)
		if p := terminal_active(t); p != nil && p.surface != nil {
			terminal_send_key(p, .Press, code, G_MODS_CTRL, 0, 'b', "b")
			terminal_send_key(p, .Release, code, G_MODS_CTRL, 0, 'b', "")
		}
		return true
	case mods == {} && (chars == "h" || chars == "l"):
		leader_cancel(st)
		leader_swallow(ld, code)
		leader_focus(st, -1 if chars == "h" else 1)
		return true
	case code == 53: // Esc
		leader_cancel(st)
		leader_swallow(ld, code)
		return true
	}
	leader_cancel(st)
	return false // goes to the shell as usual
}

// Moves the keyboard to the group at the left (-1) or right (+1), keeping each group's
// shown tab.
@(private = "file")
leader_focus :: proc(st: ^State, dir: int) {
	t := &st.term
	gi := t.focus + dir
	if gi < 0 || gi >= t.ngroups {
		nav.set_message(&st.app, "no terminal group to the %s", "left" if dir < 0 else "right")
		st.dirty = true
		return
	}
	terminal_select(st, gi, t.groups[gi].active)
}

@(private = "file")
leader_swallow :: proc(ld: ^Leader, code: u16) {
	if int(code) < len(ld.swallow) {
		ld.swallow[code] = true
	}
}

// A key went up: its code is no longer the leader's.
leader_key_up :: proc(t: ^Terminal, code: u16) {
	if int(code) < len(t.leader.swallow) {
		t.leader.swallow[code] = false
	}
}

// Whether the leader waits, and since when (for the status bar and the loop's timer).
leader_waiting :: proc(st: ^State) -> bool {
	return st.term.leader.armed
}

// Cancels the leader when its time is over, or its shell is not the one the keyboard is
// in any more. Called before each key and each pass of the loop.
leader_check :: proc(st: ^State) {
	t := &st.term
	ld := &t.leader
	if !ld.armed {
		return
	}
	if time.tick_since(ld.since) >= LEADER_TIMEOUT || !t.keys || !t.shown || terminal_active(t) != ld.pane {
		leader_cancel(st)
	}
}

leader_cancel :: proc(st: ^State) {
	if st.term.leader.armed {
		st.term.leader.armed = false
		st.term.leader.pane = nil
		st.dirty = true
	}
}

// How long the loop may sleep before the leader times out; ok is false when none waits.
leader_wait :: proc(st: ^State) -> (time.Duration, bool) {
	ld := &st.term.leader
	if !ld.armed {
		return 0, false
	}
	return max(LEADER_TIMEOUT - time.tick_since(ld.since), 0), true
}
