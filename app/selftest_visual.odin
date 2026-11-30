package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// --selftest-visual: writes a sample file into an empty folder, opens it, and drives
// v / V selection, y and Cmd-C with key events posted to the app's own queue (they go
// through handle_key like typed keys), then / search, Esc to hide its matches, and n. Copies go to a private named pasteboard
// (ZDIT_PASTEBOARD), and the test checks that the system clipboard did not change.
// Each step checks the state, the copied text, and the selection pixels in a frame.

VISUAL_TEST_EVENT :: 9
VISUAL_FILE :: "src/sample.rs"
VISUAL_OTHER :: "notes.md"

// Line 1 is "fn main() {", line 3 is empty, line 2 has a 2-byte character.
VISUAL_TEXT :: "fn main() {\n    let s = \"héllo\";\n\n    println!(\"{}\", s);\n}\n"

V_Check :: enum {
	Opened,
	Char_Shown, // v w w: selection drawn, label shown
	Char_Copied, // y
	Back_Utf8_Copied, // / o" Enter, v h h h h, Cmd-C
	Line_Shown, // gg V j j: three lines incl. the empty one
	Line_Copied, // y
	Refresh_Kept, // V j, then an external write adds two lines above
	Refresh_Copied, // y
	Esc_Cancel, // v l Esc, then Cmd-C copies nothing
	Search_Shown, // / added Enter: every match drawn
	Search_Hidden, // Esc: no match drawn; cursor, scroll, and search kept
	Search_Resumed, // n: the next match, all drawn again
	Search_Visual_Esc, // v l Esc: Esc ends the selection first, the matches stay
	Switch_Cancel, // v, Space f notes Enter: another file ends the selection
}

V_Step :: struct {
	keys:     [dynamic]Key_Post,
	check:    V_Check,
	shot:     string,
	shell:    string,
	retry:    bool,
	deadline: f64,
}

Visual_Test :: struct {
	root:          string,
	shots:         string,
	steps:         [dynamic]V_Step,
	started:       bool,
	failed:        bool, // atomic
	retry:         bool, // atomic
	ack:           sync.Sema,
	window:        int,
	worker:        ^thread.Thread,
	general_count: int, // system clipboard changeCount at start
	pb_count:      int, // private pasteboard changeCount before the current step
	search_view:   nav.View_State, // the view when the search matches were shown
	t0:            f64,
}

@(private = "file")
vkey :: proc(chars: string, code: u16, flags := NS.EventModifierFlags{}, ign := "") -> Key_Post {
	return {chars, ign if len(ign) > 0 else chars, code, flags}
}

@(private = "file")
add :: proc(t: ^Visual_Test, check: V_Check, shot: string, keys: ..Key_Post) -> ^V_Step {
	append(&t.steps, V_Step{check = check, shot = shot})
	s := &t.steps[len(t.steps) - 1]
	append(&s.keys, ..keys)
	return s
}

@(private = "file")
add_chars :: proc(s: ^V_Step, text: string) {
	for r in text {
		append(&s.keys, vkey(fmt.aprint(r), 0))
	}
}

visual_setup :: proc(dir: string) -> bool {
	if os.exists(dir) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil || len(entries) > 0 {
			fmt.eprintfln("zdit: --selftest-visual needs an empty or new folder: %s", dir)
			return false
		}
	}
	if os.make_directory_all(fmt.tprintf("%s/src", dir)) != nil {
		fmt.eprintfln("zdit: cannot create %s/src", dir)
		return false
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, VISUAL_FILE), VISUAL_TEXT)
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, VISUAL_OTHER), "# Notes\n")
	// A private pasteboard, so the test never replaces the user's clipboard.
	if _, ok := os.lookup_env("ZDIT_PASTEBOARD", context.temp_allocator); !ok {
		_ = os.set_env("ZDIT_PASTEBOARD", fmt.tprintf("zdit-selftest-%d", os.get_pid()))
	}
	return true
}

vtest_make :: proc(root, shots: string) -> ^Visual_Test {
	t := new(Visual_Test)
	t.root = root
	t.shots = shots
	t.t0 = perf.now()
	t.general_count = clipboard_change_count(true)
	return t
}

vtest_start :: proc(st: ^State) {
	t := st.vtest
	t.started = true
	t.window = perf.window_number(st.window)
	if !nav.open_path(&st.app, VISUAL_FILE) {
		fmt.eprintfln("selftest-visual FAIL: cannot open %s", VISUAL_FILE)
		sync.atomic_store(&t.failed, true)
		st.quit = true
		return
	}
	st.app.mode = .Normal
	st.dirty = true

	j := vkey("j", 38)
	h := vkey("h", 4)
	l := vkey("l", 37)
	w := vkey("w", 13)
	v := vkey("v", 9)
	V := vkey("V", 9, {.Shift}, "v")
	y := vkey("y", 16)
	g := vkey("g", 5)
	esc := Key_Post{"\x1b", "\x1b", 53, {}}
	enter := Key_Post{"\r", "\r", 36, {}}
	cmd_c := Key_Post{"c", "c", 8, {.Command}}
	space := Key_Post{" ", " ", 49, {}}
	f_key := Key_Post{"f", "f", 3, {}}

	add(t, .Opened, "")
	add(t, .Char_Shown, "20-visual-char.png", v, w, w)
	add(t, .Char_Copied, "", y)
	s := add(t, .Back_Utf8_Copied, "", vkey("/", 44))
	add_chars(s, "o\"")
	append(&s.keys, enter, v, h, h, h, h, cmd_c)
	add(t, .Line_Shown, "21-visual-line.png", g, g, V, j, j)
	add(t, .Line_Copied, "", y)
	s = add(t, .Refresh_Kept, "22-visual-refresh.png", V, j)
	s.shell = "{ printf '// added 1\\n// added 2\\n'; cat src/sample.rs; } > .t && mv .t src/sample.rs"
	s.retry = true
	add(t, .Refresh_Copied, "", y)
	add(t, .Esc_Cancel, "", v, l, esc, cmd_c)
	s = add(t, .Search_Shown, "23-search-shown.png", g, g, vkey("/", 44))
	add_chars(s, "added")
	append(&s.keys, enter)
	add(t, .Search_Hidden, "24-search-hidden.png", esc)
	add(t, .Search_Resumed, "", vkey("n", 45))
	add(t, .Search_Visual_Esc, "", v, l, esc)
	s = add(t, .Switch_Cancel, "", v, space, f_key)
	add_chars(s, "notes")
	append(&s.keys, enter)
	t.worker = thread.create_and_start_with_poly_data(t, vtest_worker)
}

@(private = "file")
vtest_worker :: proc(t: ^Visual_Test) {
	for s, i in t.steps {
		for k in s.keys {
			perf.post_key_event(k.chars, k.ign, k.code, k.flags, true, perf.now(), t.window)
			perf.post_key_event(k.chars, k.ign, k.code, k.flags, false, perf.now(), t.window)
		}
		if len(s.shell) > 0 {
			// Let the keys land first, so the edit happens while the selection is shown.
			time.sleep(100 * time.Millisecond)
			state, out, errout, err := nav.process_exec({working_dir = t.root, command = {"/bin/sh", "-c", s.shell}}, context.allocator)
			if err != nil || state.exit_code != 0 {
				fmt.eprintfln("selftest-visual: shell step failed: %s\n%s", s.shell, string(errout))
			}
			delete(out)
			delete(errout)
		}
		for {
			perf.post_app_event(VISUAL_TEST_EVENT, i)
			sync.sema_wait(&t.ack)
			if !sync.atomic_load(&t.retry) {
				break
			}
			sync.atomic_store(&t.retry, false)
			time.sleep(20 * time.Millisecond)
		}
		if sync.atomic_load(&t.failed) {
			break
		}
	}
}

// Checks the selection pixels in a frame: every selected cell that is not the cursor
// has the selection color, and the cell after the selection does not.
@(private = "file")
selection_drawn :: proc(st: ^State, c: ^Capture, l: Layout) -> (ok: bool, why: string) {
	app := &st.app
	d := app.doc
	lo, hi, has := nav.visual_range(app)
	if !has {
		return false, "no selection"
	}
	px := c.buffer->contentsAsSlice([]u8)[:c.w * c.h * 4]
	gc := &st.r.gc
	cells := 0
	for b := lo; b < hi; b = nav.next_cp(d.text, b) {
		line := nav.line_of(d, b)
		if line < app.view.top || line >= app.view.top + app.rows || b == app.view.cursor {
			continue
		}
		x := l.gutter_w + (nav.visual_col(d, b) - app.view.left) * gc.cell_w
		y := l.text_y + (line - app.view.top) * gc.line_h
		if !rect_has(px, c.w, c.h, x, y, gc.cell_w, gc.line_h, C_VISUAL) {
			return false, fmt.tprintf("byte %d (line %d) is not drawn selected", b, line + 1)
		}
		cells += 1
	}
	if hi < len(d.text) && hi != app.view.cursor {
		line := nav.line_of(d, hi)
		if line >= app.view.top && line < app.view.top + app.rows {
			x := l.gutter_w + (nav.visual_col(d, hi) - app.view.left) * gc.cell_w
			y := l.text_y + (line - app.view.top) * gc.line_h
			if rect_has(px, c.w, c.h, x, y, gc.cell_w, gc.line_h, C_VISUAL) {
				return false, "the cell after the selection is drawn selected"
			}
		}
	}
	return true, fmt.tprintf("%d selected cells drawn", cells)
}

@(private = "file")
rect_has :: proc(px: []u8, w, h, x, y, rw, rh: int, want: Color) -> bool {
	for yy in max(y, 0) ..< min(y + rh, h) {
		for xx in max(x, 0) ..< min(x + rw, w) {
			i := (yy * w + xx) * 4 // BGRA
			if int(px[i + 2]) == int(want.r) && int(px[i + 1]) == int(want.g) && int(px[i]) == int(want.b) {
				return true
			}
		}
	}
	return false
}

// Checks the search match pixels in the code area: with `want`, every visible cell of
// every match of the last search (but the cursor's) has the match color; without, no
// cell in the code area has it.
@(private = "file")
matches_drawn :: proc(st: ^State, c: ^Capture, l: Layout, want: bool) -> (ok: bool, why: string) {
	app := &st.app
	d := app.doc
	px := c.buffer->contentsAsSlice([]u8)[:c.w * c.h * 4]
	gc := &st.r.gc
	if !want {
		if rect_has(px, c.w, c.h, l.gutter_w, l.text_y, l.w - l.gutter_w, l.text_h - l.text_y, C_MATCH) {
			return false, "a match is drawn in the code"
		}
		return true, "no match drawn"
	}
	pat := app.last_search
	text := string(d.text)
	cells := 0
	for off := 0; len(pat) > 0; {
		i := strings.index(text[off:], pat)
		if i < 0 {
			break
		}
		for b := off + i; b < off + i + len(pat); b = nav.next_cp(d.text, b) {
			line := nav.line_of(d, b)
			if line < app.view.top || line >= app.view.top + app.rows || b == app.view.cursor {
				continue
			}
			x := l.gutter_w + (nav.visual_col(d, b) - app.view.left) * gc.cell_w
			y := l.text_y + (line - app.view.top) * gc.line_h
			if !rect_has(px, c.w, c.h, x, y, gc.cell_w, gc.line_h, C_MATCH) {
				return false, fmt.tprintf("byte %d (line %d) of a match is not drawn", b, line + 1)
			}
			cells += 1
		}
		off += i + len(pat)
	}
	if cells == 0 {
		return false, "no match cell on screen"
	}
	return true, fmt.tprintf("%d match cells drawn", cells)
}

@(private = "file")
any_selection_pixels :: proc(c: ^Capture) -> bool {
	px := c.buffer->contentsAsSlice([]u8)[:c.w * c.h * 4]
	return rect_has(px, c.w, c.h, 0, 0, c.w, c.h, C_VISUAL)
}

@(private = "file")
copied :: proc(t: ^Visual_Test, want: string) -> (ok: bool, why: string) {
	got, has := clipboard_read(context.temp_allocator)
	if !has {
		return false, "the pasteboard has no text"
	}
	if got != want {
		return false, fmt.tprintf("pasteboard has %q, want %q", got, want)
	}
	return true, ""
}

vtest_check :: proc(st: ^State, i: int) {
	t := st.vtest
	defer sync.sema_post(&t.ack)
	if i < 0 || i >= len(t.steps) {
		return
	}
	s := &t.steps[i]
	app := &st.app
	nav.app_tick(app)
	l := layout(app, &st.r.gc, st.px_w, st.px_h)
	st.layout = l
	capture: Capture
	render(&st.r, st.layer, app, l, 0, 0, &capture)
	st.dirty = false
	defer capture.buffer->release()

	vk := app.visual.kind
	doc_text := string(app.doc.text) if app.doc != nil else ""
	ok := false
	what, why: string
	switch s.check {
	case .Opened:
		ok = app.doc != nil && app.doc.path == VISUAL_FILE && app.mode == .Normal && vk == .None
		what = "the sample file is open in the reader"
	case .Char_Shown:
		ok, why = selection_drawn(st, &capture, l)
		ok = ok && vk == .Char
		what = fmt.tprintf("v w w: characterwise selection drawn (%s)", why)
	case .Char_Copied:
		ok, why = copied(t, "fn main(") // w w stops on "(", which is included
		ok = ok && vk == .None && !any_selection_pixels(&capture) && app.view.cursor == 0
		what = "y copies \"fn main(\", ends the selection, cursor back to its start"
	case .Back_Utf8_Copied:
		ok, why = copied(t, "héllo")
		ok = ok && vk == .None && strings.has_prefix(doc_text[app.view.cursor:], "héllo")
		what = "/o\" Enter, v h h h h, Cmd-C: backward selection over é copies \"héllo\""
	case .Line_Shown:
		ok, why = selection_drawn(st, &capture, l)
		ok = ok && vk == .Line
		what = fmt.tprintf("gg V j j: three lines selected, the empty one too (%s)", why)
	case .Line_Copied:
		ok, why = copied(t, "fn main() {\n    let s = \"héllo\";\n\n")
		ok = ok && vk == .None && app.message == "copied 3 lines"
		what = "y copies the three lines with their line breaks"
	case .Refresh_Kept:
		ok = strings.has_prefix(doc_text, "// added 1") && vk == .Line && app.visual.doc == app.doc
		if ok {
			ok, why = selection_drawn(st, &capture, l)
		}
		what = "an external rename-over adds 2 lines above: the selection stays on the same lines"
	case .Refresh_Copied:
		ok, why = copied(t, "fn main() {\n    let s = \"héllo\";\n")
		ok = ok && vk == .None
		what = "y copies the same two lines from the new text"
	case .Esc_Cancel:
		// Cmd-C with no selection must not touch the pasteboard.
		unchanged := clipboard_change_count(false) == t.pb_count
		ok = unchanged && vk == .None && !any_selection_pixels(&capture) && strings.has_prefix(app.message, "nothing selected")
		what = "v l Esc cancels; Cmd-C then copies nothing (pasteboard unchanged)"
	case .Search_Shown:
		ok, why = matches_drawn(st, &capture, l, true)
		ok = ok && app.mode == .Normal && app.last_search == "added" && !app.search_word && strings.has_prefix(doc_text[app.view.cursor:], "added 1")
		t.search_view = app.view
		what = fmt.tprintf("gg / added Enter: the cursor on the first match, all matches drawn (%s)", why)
	case .Search_Hidden:
		ok, why = matches_drawn(st, &capture, l, false)
		ok = ok && app.mode == .Normal && app.view == t.search_view && app.last_search == "added" && !app.search_word
		what = "Esc hides the matches; cursor, scroll, and the search stay"
	case .Search_Resumed:
		ok, why = matches_drawn(st, &capture, l, true)
		ok = ok && strings.has_prefix(doc_text[app.view.cursor:], "added 2") && app.message == "/added"
		what = fmt.tprintf("n goes to the next match and draws the matches again (%s)", why)
	case .Search_Visual_Esc:
		ok, why = matches_drawn(st, &capture, l, true)
		ok = ok && vk == .None && !any_selection_pixels(&capture)
		what = fmt.tprintf("v l Esc: Esc ends the selection, the matches stay drawn (%s)", why)
	case .Switch_Cancel:
		ok = app.doc != nil && app.doc.path == VISUAL_OTHER && vk == .None && !any_selection_pixels(&capture)
		what = "v, then Space f to another file: the selection ends"
	}
	if !ok && s.retry {
		if s.deadline == 0 {
			s.deadline = perf.now() + 5
		}
		if perf.now() < s.deadline {
			sync.atomic_store(&t.retry, true)
			return
		}
	}
	t.pb_count = clipboard_change_count(false)
	if ok && len(s.shot) > 0 && len(t.shots) > 0 {
		save_capture(&capture, fmt.tprintf("%s/%s", t.shots, s.shot))
	}
	fmt.printfln("  %s step %d: %s", "ok  " if ok else "FAIL", i, what)
	if !ok {
		fmt.printfln("       %s; mode %v, visual %v, message %q", why, app.mode, vk, app.message)
		sync.atomic_store(&t.failed, true)
	}
	if !ok || i == len(t.steps) - 1 {
		st.quit = true
	}
}

vtest_finish :: proc(st: ^State) -> int {
	t := st.vtest
	if t.worker != nil {
		if !st.quit {
			sync.atomic_store(&t.failed, true)
		}
		sync.sema_post(&t.ack, len(t.steps))
		thread.join(t.worker)
	}
	general := clipboard_change_count(true)
	if general != t.general_count {
		fmt.println("  FAIL the system clipboard changed during the test")
		sync.atomic_store(&t.failed, true)
	} else {
		fmt.println("  ok   the system clipboard was not touched (private pasteboard)")
	}
	failed := sync.atomic_load(&t.failed)
	fmt.printfln("selftest-visual: %s (%.0f ms)", "FAIL" if failed else "PASS", (perf.now() - t.t0) * 1000)
	return 1 if failed else 0
}
