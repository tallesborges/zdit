package main

import "core:dynlib"
import "core:math"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// The text caret blinks in the input that has the keyboard, as macOS text fields do:
// the chat message in Insert mode, the code in Insert mode, and the typing lines of the
// lists, the search, and the tree. Block cursors (Normal mode, the transcript's VIEW)
// stay, and the terminal's caret is libghostty's own. The caret shows at once after a
// key, and when the input with the keyboard or its cursor changes (a click, a focus
// change, the window taking the keyboard); it blinks only while zdit's window is the
// key window of the active app.
// No timer runs without a caret to blink: the event loop waits until the next phase
// change (caret_update gives it), so an idle window draws two frames a second at most.
// Off in self-tests and timings, and when the system's "Prefer non-blinking cursor" is
// on (macOS 15 and later, read at launch). The periods are the system's
// NSTextInsertionPointBlinkPeriodOn and ...Off defaults (milliseconds) when set, else
// CARET_PERIOD each.

CARET_PERIOD :: 0.5 // seconds on, then off

Caret_Blink :: struct {
	enabled: bool,
	on_s:    f64,
	off_s:   f64,
	since:   f64, // when the caret was last shown at once (a key, a focus change)
	focus:   Caret_Focus, // what had the keyboard at the last update
	next:    f64, // seconds to the next phase change after the last update; < 0: none
}

// What has the keyboard and where its cursor is: a change shows the caret at once.
Caret_Focus :: struct {
	input:  bool, // a text input with a caret has the keyboard
	ctx:    nav.Key_Context,
	chat:   bool,
	draft:  bool,
	cur:    int, // the chat message's cursor
	pick:   nav.Chat_Pick,
	doc:    rawptr,
	cursor: int, // the code's cursor
	term:   bool,
	key:    bool, // zdit's window is the key window of the active app
}

// The system's settings, once (a normal session; the defaults else).
caret_init :: proc(b: ^Caret_Blink) {
	b.enabled = true
	b.on_s, b.off_s = CARET_PERIOD, CARET_PERIOD
	defaults := NS.UserDefaults_standardUserDefaults()
	if defaults != nil {
		if ms := msgSend(NS.Integer, defaults, "integerForKey:", NS.AT("NSTextInsertionPointBlinkPeriodOn")); ms > 0 {
			b.on_s = f64(ms) / 1000
		}
		if ms := msgSend(NS.Integer, defaults, "integerForKey:", NS.AT("NSTextInsertionPointBlinkPeriodOff")); ms > 0 {
			b.off_s = f64(ms) / 1000
		}
	}
	if caret_prefers_steady() {
		b.enabled = false
	}
}

// AXPrefersNonBlinkingTextInsertionIndicator (Accessibility.framework, macOS 15+),
// looked up at run time: false where it does not exist.
@(private = "file")
caret_prefers_steady :: proc() -> bool {
	lib, ok := dynlib.load_library("/System/Library/Frameworks/Accessibility.framework/Accessibility")
	if !ok {
		return false
	}
	sym, found := dynlib.symbol_address(lib, "AXPrefersNonBlinkingTextInsertionIndicator")
	if !found || sym == nil {
		return false
	}
	prefers := cast(proc "c" () -> NS.BOOL)sym
	return bool(prefers())
}

// Whether a text input with a caret has the keyboard, and where.
caret_focus :: proc(st: ^State) -> (f: Caret_Focus) {
	app := &st.app
	c := &app.chat
	f.term = st.term.keys
	if f.term {
		return // libghostty draws the terminal's caret
	}
	if c.shown && c.keys {
		f.chat, f.pick, f.cur = true, c.pick, c.cur
		f.draft = c.tab == .Chat && c.focus == .Draft && c.vim == .Insert && c.peek == 0
		f.input = f.draft || c.pick != .None
		return
	}
	f.ctx = nav.key_context(app)
	f.doc, f.cursor = app.doc, app.view.cursor
	f.input = nav.key_context_types(f.ctx)
	if app.assist.phase == .Prompt {
		f.input, f.cursor = true, app.assist.cur // the inline assistant's prompt
	}
	if c := &app.prs.rs.compose; c.kind != .None && c.open {
		f.input, f.cursor = true, c.cur // a PR review's box
	}
	return
}

// The blink at `now` (seconds): whether the caret shows, and the seconds to its next
// change (< 0: it does not change by itself).
caret_phase :: proc(b: ^Caret_Blink, now: f64, blinking: bool) -> (on: bool, next: f64) {
	if !blinking || b.on_s <= 0 || b.off_s <= 0 {
		return true, -1
	}
	t := max(now - b.since, 0)
	m := math.mod(t, b.on_s + b.off_s)
	if m < b.on_s {
		return true, b.on_s - m
	}
	return false, b.on_s + b.off_s - m
}

// Updates the renderer's caret for `now`; `key`: zdit's window is the key window of
// the active app. Returns true when the caret's phase changed (draw a frame).
caret_update :: proc(st: ^State, now: f64, key: bool) -> bool {
	b := &st.caret
	f := caret_focus(st)
	f.key = key
	if f != b.focus {
		b.focus = f
		b.since = now // a new place: the caret shows at once
	}
	on, next := caret_phase(b, now, b.enabled && key && f.input)
	b.next = next
	changed := st.r.caret_off == on
	st.r.caret_off = !on
	return changed
}

// A key: the caret shows at once (also when the key changed nothing).
caret_show :: proc(st: ^State) {
	st.caret.since = perf.now()
}

// Whether zdit's window is the key window of the active app.
caret_window_key :: proc(st: ^State) -> bool {
	if st.window == nil {
		return false
	}
	active := bool(msgSend(NS.BOOL, NS.Application_sharedApplication(), "isActive"))
	return active && bool(msgSend(NS.BOOL, st.window, "isKeyWindow"))
}
