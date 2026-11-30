package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The text caret's blink (caret.odin), on a clock the test sets (no sleeps): the phase
// math; the code in Insert mode blinks and a key shows the caret at once; Normal mode's
// block stays; the chat message blinks in Insert mode, not in Normal mode or the
// transcript; a list's query (Space f) blinks and its opening shows the caret at once;
// the terminal and a window that is not the key window do not blink; off when disabled.
// Drawn: in the off phase the Insert bar is left out, the Normal block is not.

@(test)
test_caret_phase :: proc(t: ^testing.T) {
	b := Caret_Blink{enabled = true, on_s = 0.5, off_s = 0.4, since = 10}
	Case :: struct {
		now:  f64,
		on:   bool,
		next: f64,
	}
	for c in ([]Case{{10, true, 0.5}, {10.3, true, 0.2}, {10.5, false, 0.4}, {10.8, false, 0.1}, {10.9, true, 0.5}, {11.4, false, 0.4}, {9, true, 0.5}}) {
		on, next := caret_phase(&b, c.now, true)
		testing.expectf(t, on == c.on && abs(next - c.next) < 1e-9, "%v: %v %v", c.now, on, next)
	}
	on, next := caret_phase(&b, 10.6, false) // not blinking: on, no change due
	testing.expect(t, on && next < 0)
}

@(test)
test_caret_blink_focus :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zcaret-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), "alpha\nbeta\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	st.caret = {enabled = true, on_s = 0.5, off_s = 0.5}
	key :: proc(st: ^State, s: string, code: u16) {handle_key(st, key_event(s, s, code, {}))}
	off_at :: proc(st: ^State, dt: f64, key := true) -> bool {
		caret_update(st, st.caret.since + dt, key)
		return st.r.caret_off
	}

	// Normal mode: a block, steady; no wake-up due.
	caret_update(st, 100, true)
	testing.expect(t, !off_at(st, 0.7) && st.caret.next < 0)

	// Insert mode: shown at once, off after the on period, on again; the next change is
	// what the loop waits for.
	key(st, "i", 34)
	testing.expect(t, app.edit.insert)
	caret_update(st, st.caret.since, true)
	testing.expect(t, !st.r.caret_off && abs(st.caret.next - 0.5) < 1e-6)
	testing.expect(t, caret_update(st, st.caret.since + 0.7, true)) // the phase changed
	testing.expect(t, st.r.caret_off && abs(st.caret.next - 0.3) < 1e-6)
	testing.expect(t, !off_at(st, 1.1))
	// A key shows it at once.
	testing.expect(t, off_at(st, 0.7))
	key(st, "x", 7)
	testing.expect(t, !off_at(st, 0.1))
	// Another window or app has the keyboard: steady.
	testing.expect(t, !off_at(st, 0.7, false) && st.caret.next < 0)

	// Drawn: in the off phase the Insert bar is left out; Normal's block is not.
	device := MTL.CreateSystemDefaultDevice()
	if device != nil && renderer_init(&st.r, device) {
		glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
		defer delete(st.r.insts)
		carets :: proc(st: ^State) -> int {
			st.layout = layout(&st.app, &st.r.gc, 1600, 900)
			build_frame(&st.r, &st.app, st.layout)
			n := 0
			for i in st.r.insts {
				if i.uv_size.x == 0 && i.color == C_CURSOR {
					n += 1
				}
			}
			return n
		}
		testing.expect(t, !off_at(st, 0.2))
		testing.expect_value(t, carets(st), 1)
		testing.expect(t, off_at(st, 0.7))
		testing.expect_value(t, carets(st), 0)
		key(st, "\x1b", 53) // Normal mode: the block, also in an off phase
		testing.expect(t, !app.edit.insert)
		st.r.caret_off = true
		testing.expect_value(t, carets(st), 1)
	}

	// A list's query: opening it shows the caret at once (a new focus), then it blinks.
	nav.handle_event(app, nav.Key.Files)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	st.caret.since = 0
	caret_update(st, 500, true)
	testing.expect(t, st.caret.since == 500 && !st.r.caret_off)
	testing.expect(t, off_at(st, 0.7))
	key(st, "\x1b", 53)

	// The chat message: blinks in Insert mode; Normal mode and the transcript do not.
	c := &app.chat
	c.shown, c.keys, c.tab, c.vim, c.focus = true, true, .Chat, .Insert, .Draft
	caret_update(st, 600, true) // the keyboard moved: shown at once
	testing.expect(t, st.caret.since == 600 && !st.r.caret_off)
	testing.expect(t, off_at(st, 0.7))
	c.vim = .Normal
	caret_update(st, 700, true)
	testing.expect(t, !off_at(st, 0.7) && st.caret.next < 0)
	c.focus = .Transcript
	testing.expect(t, !off_at(st, 0.7))
	c.vim, c.focus = .Insert, .Draft
	// The terminal draws its own caret: zdit's does not blink there.
	st.term.keys = true
	testing.expect(t, !off_at(st, 0.7) && st.caret.next < 0)
	st.term.keys = false
	c.keys = false

	// Disabled (the system prefers a steady caret, or a self-test): steady.
	st.caret.enabled = false
	key(st, "i", 34)
	testing.expect(t, !off_at(st, 0.7) && st.caret.next < 0)
}
