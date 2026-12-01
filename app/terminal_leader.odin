package main

import "core:strings"
import "core:time"
import NS "core:sys/darwin/Foundation"


// The window's leader key, as zmux's (Sources/TabController.swift, handleLeaderKey):
// Ctrl-B arms it, in the code, the tree, the Git sidebar, the chat pane, or the terminal,
// and the next key is a command (panes.odin):
//   h j k l    the pane at the left / below / above / right gets the keyboard (in the
//              terminal its groups are panes side by side; the chat comes back as it
//              was left: the message or the transcript with its cursor)
//   p          the pane that had the keyboard before (back to the chat after Enter on a
//              file reference there)
//   H J K L    resize: the focused pane's divider at that side moves a step so the pane
//              grows that way (the tree and the chat move their one edge either way: H
//              and L move it left and right). Resizing stays on: H J K L again, or held (the system's
//              key repeat), go on without Ctrl-B; any other key ends it and goes on as
//              usual, and so does a pause (leader_resize_timeout: longer than the
//              system's delay before a held key repeats)
//   Ctrl-B     in the terminal: one Ctrl-B goes to the shell (tmux, readline)
//   Esc        cancels
// Any other key cancels and goes on as usual (it is not lost). The leader is cancelled
// when the keyboard moves (a click, a shortcut), the shown tab or group changes, the
// terminal hides, another project is shown, a Cmd shortcut is pressed, or after
// LEADER_TIMEOUT; while it waits, the status bar says what it takes. The keys it uses
// are not seen by the shell or the views: neither their press, their repeats, nor their
// release. Ctrl-H and Ctrl-L without the leader go to the shell as before. In lists and
// text inputs of the code (Space f, /, ...) Ctrl-B is not the leader.

LEADER_TIMEOUT :: 2 * time.Second
LEADER_RESIZE_MIN :: 500 * time.Millisecond

Leader :: struct {
	armed:    bool,
	since:    time.Tick,
	from:     Pane_Id, // the pane it was armed in
	pane:     ^Term_Pane, // in the terminal: the shell it was armed in
	resizing: bool, // after H J K L: those keys go on resizing
	rcode:    u16, // the resize key held
	swallow:  [256]bool, // key codes it took: their repeats and release are dropped
}

LEADER_HINT :: "⌃B  h j k l pane   p back   H J K L resize   ⌃B a Ctrl-B to the shell   Esc cancel"
LEADER_RESIZE_HINT :: "⌃B RESIZE  H J K L again (or hold) to go on   any other key ends it"

// What the status bar shows while the leader waits.
leader_hint :: proc(st: ^State) -> string {
	ld := &st.term.leader
	if !ld.armed {
		return ""
	}
	return LEADER_RESIZE_HINT if ld.resizing else LEADER_HINT
}

// Whether Ctrl-B arms the leader here: the terminal, the chat pane, and the code, the
// tree, or the Git sidebar without a list or input open over them.
@(private = "file")
leader_can_arm :: proc(st: ^State) -> bool {
	app := &st.app
	switch {
	case st.term.keys:
		return terminal_active(&st.term) != nil
	case app.chat.keys && app.chat.shown:
		return true
	case app.keys.open || app.projects.open:
		return false
	}
	return app.mode == .Normal || app.mode == .Tree || app.mode == .Changes
}

// How long resizing waits for the next H J K L: past the system's delay before a held
// key repeats, so holding one goes on.
leader_resize_timeout :: proc(st: ^State) -> time.Duration {
	if st.window == nil {
		return LEADER_RESIZE_MIN
	}
	delay := f64(msgSend(NS.TimeInterval, NS.Event, "keyRepeatDelay"))
	return max(LEADER_RESIZE_MIN, time.Duration((delay + 0.25) * f64(time.Second)))
}

// What a key does with the leader. The key is described by its code, its characters
// without modifiers (Shift kept: "H"), and its modifiers. True: the leader took it
// (nothing else may see it); false: it goes on as usual.
terminal_leader :: proc(st: ^State, code: u16, chars: string, flags: NS.EventModifierFlags, repeat: bool) -> bool {
	t := &st.term
	ld := &t.leader
	mods := flags & {.Command, .Shift, .Option, .Control}
	dir, resize_key := resize_dir(chars, mods)
	if ld.armed && ld.resizing && resize_key && !(.Command in mods) {
		// H J K L again, pressed or held: one more step; resizing stays on.
		leader_check(st)
		if ld.armed {
			pane_resize(st, dir)
			ld.since, ld.rcode = time.tick_now(), code
			leader_swallow(ld, code)
			return true
		}
	}
	if repeat && int(code) < len(ld.swallow) && ld.swallow[code] {
		return true // a held leader key: its repeats are dropped
	}
	leader_check(st)
	ctrl_b := mods == {.Control} && strings.to_lower(chars, context.temp_allocator) == "b"
	if !ld.armed {
		if !ctrl_b || repeat || !leader_can_arm(st) {
			return false
		}
		ld.armed, ld.resizing, ld.since = true, false, time.tick_now()
		ld.from = pane_current(st)
		ld.pane = terminal_active(t) if ld.from.kind == .Term else nil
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
		from := ld.from
		leader_cancel(st)
		leader_swallow(ld, code)
		if from.kind == .Term {
			// One literal Ctrl-B: press and release now. The real release is dropped.
			if p := terminal_active(t); p != nil && p.surface != nil {
				terminal_send_key(p, .Press, code, G_MODS_CTRL, 0, 'b', "b")
				terminal_send_key(p, .Release, code, G_MODS_CTRL, 0, 'b', "")
			}
		}
		return true
	case mods == {} && (chars == "h" || chars == "j" || chars == "k" || chars == "l"):
		leader_cancel(st)
		leader_swallow(ld, code)
		pane_move(st, .Left if chars == "h" else .Down if chars == "j" else .Up if chars == "k" else .Right)
		return true
	case resize_key:
		pane_resize(st, dir)
		ld.resizing, ld.since, ld.rcode = true, time.tick_now(), code
		leader_swallow(ld, code)
		st.dirty = true
		return true
	case mods == {} && chars == "p":
		leader_cancel(st)
		leader_swallow(ld, code)
		pane_back(st)
		return true
	case code == 53: // Esc
		leader_cancel(st)
		leader_swallow(ld, code)
		return true
	}
	leader_cancel(st)
	return false // goes on as usual
}

// H J K L (Shift and the letter): a resize key, and its side.
@(private = "file")
resize_dir :: proc(chars: string, mods: NS.EventModifierFlags) -> (Pane_Dir, bool) {
	if mods != {.Shift} && mods != {} {
		return .Left, false
	}
	switch chars {
	case "H":
		return .Left, true
	case "J":
		return .Down, true
	case "K":
		return .Up, true
	case "L":
		return .Right, true
	}
	return .Left, false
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

// Cancels the leader when its time is over, or the keyboard is not where it was armed
// any more. Called before each key and each pass of the loop.
leader_check :: proc(st: ^State) {
	t := &st.term
	ld := &t.leader
	if !ld.armed {
		return
	}
	limit := leader_resize_timeout(st) if ld.resizing else LEADER_TIMEOUT
	moved := pane_current(st) != ld.from
	if ld.from.kind == .Term {
		moved |= !t.keys || !t.shown || terminal_active(t) != ld.pane
	}
	if time.tick_since(ld.since) >= limit || moved {
		leader_cancel(st)
	}
}

leader_cancel :: proc(st: ^State) {
	ld := &st.term.leader
	if ld.armed {
		ld.armed, ld.resizing, ld.pane = false, false, nil
		st.dirty = true
	}
}

// How long the loop may sleep before the leader times out; ok is false when none waits.
leader_wait :: proc(st: ^State) -> (time.Duration, bool) {
	ld := &st.term.leader
	if !ld.armed {
		return 0, false
	}
	limit := leader_resize_timeout(st) if ld.resizing else LEADER_TIMEOUT
	return max(limit - time.tick_since(ld.since), 0), true
}
