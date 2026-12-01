package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The motions every text view shares (motion.odin: w b e, f F t T + a character, ; ,)
// through each view's own key handler, on the same line of text: the code reader
// (handle_event), the chat transcript (VIEW) and the chat message (Normal mode, and with
// a v selection), both through chat_vim_key. After each key the three cursors are at the
// same place in the line and say the same thing when they cannot move. Then the edges:
// ; and , go on from an f F t T typed in another view, a count before f and before ;,
// Esc after f, a chip in the message (one character and one word), and the transcript's
// table, where a find that lands on a byte the table hides goes on to the next one
// drawn.

@(private = "file")
SM_LINE :: "let total = sum(a, b) + max(c, d); done"

@(private = "file")
SM_Views :: struct {
	app:  ^App,
	code: int, // where the line starts in each view's text
	view: int,
}

@(private = "file")
sm_setup :: proc(t: ^testing.T, app: ^App, dir: string) -> SM_Views {
	_ = os.write_entire_file(fmt.tprintf("%s/line.txt", dir), SM_LINE + "\nsecond line\n")
	app_init_viewer(app, dir)
	testing.expect(t, open_path(app, "line.txt"))
	app.mode = .Normal
	set_viewport(app, 20, 120, 10)
	c := &app.chat
	c.keys, c.root = true, app.root
	it := Chat_Item{kind = .Agent, who = strings.clone("Z", runtime.heap_allocator())}
	append(&it.text, ..transmute([]u8)string(SM_LINE + "\nsecond line"))
	append(&c.items, it)
	chat_build_doc(app)
	chat_wrap(c, 200)
	c.view_rows = 20
	chat_input_insert(c, SM_LINE + "\nsecond line")
	return {app, 0, strings.index(string(c.doc.text), SM_LINE)}
}

// Sends `keys` to one view: 0 code, 1 transcript, 2 message.
@(private = "file")
sm_keys :: proc(app: ^App, view: int, keys: string) {
	c := &app.chat
	for r in keys {
		switch view {
		case 0:
			handle_event(app, r)
		case 1:
			c.focus = .Transcript
			chat_vim_key(app, r)
		case 2:
			c.focus = .Draft
			chat_vim_key(app, r)
		}
	}
}

// The cursor of a view, from the line's start.
@(private = "file")
sm_at :: proc(v: SM_Views, view: int) -> int {
	c := &v.app.chat
	switch view {
	case 0:
		return v.app.view.cursor - v.code
	case 1:
		return c.tpos - v.view
	}
	return c.cur
}

@(private = "file")
sm_message :: proc(app: ^App, view: int) -> string {
	return app.message if view == 0 else app.chat.status
}

@(private = "file")
sm_clear :: proc(app: ^App) {
	app.message = ""
	chat_set_status(&app.chat, "", false)
}

@(test)
test_shared_motions_three_views :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-motions-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	app: App
	v := sm_setup(t, &app, dir)
	defer app_destroy(&app)
	c := &app.chat
	chat_normal_mode(c)
	app.view.cursor, c.tpos, c.cur = v.code, v.view, 0

	Step :: struct {
		keys: string,
		at:   string, // the text at the cursor after the keys
		msg:  string, // what every view says ("" none)
	}
	steps := []Step {
		{"w", "total", ""},
		{"3w", "(a, b)", ""},
		{"b", "sum(a", ""},
		{"e", "m(a", ""},
		{"2e", "a, b", ""}, // ( is a word of its own
		{"0f(", "(a, b)", ""},
		{";", "(c, d)", ""},
		{",", "(a, b)", ""},
		{"t)", "b)", ""},
		{";", "d)", ""}, // ; after t skips the ) right next to it
		{"T(", "c, d)", ""},
		{",", "c, d)", "t(: not found on this line"}, // , after T is t, forward: no ( after
		{"02f,", ", d)", ""},
		{"F ", " max(", ""},
		{"fz", " max(", "fz: not found on this line"},
		{"9;", " max(", "fz: not found on this line"},
		{"2;", " max(", "fz: not found on this line"},
		{"0", "let", ""},
	}
	for s, i in steps {
		for view in 0 ..< 3 {
			sm_clear(&app)
			sm_keys(&app, view, s.keys)
			text := SM_LINE
			at := sm_at(v, view)
			got := text[at:] if at >= 0 && at <= len(text) else "?"
			testing.expectf(t, strings.has_prefix(got, s.at), "step %d %q, view %d: at %q, want %q", i, s.keys, view, got, s.at)
			testing.expectf(t, sm_message(&app, view) == s.msg, "step %d %q, view %d: says %q", i, s.keys, view, sm_message(&app, view))
		}
	}

	// ; with no f F t T yet says so in every view.
	app.last_find = {}
	for view in 0 ..< 3 {
		sm_clear(&app)
		sm_keys(&app, view, ";")
		testing.expectf(t, sm_message(&app, view) == ";: no f, F, t, or T to repeat yet", "view %d: %q", view, sm_message(&app, view))
	}

	// ; and , go on from an f typed in another view: f( in the code, ; in the others.
	app.view.cursor, c.tpos, c.cur = v.code, v.view, 0
	sm_keys(&app, 0, "f(")
	sm_keys(&app, 1, ";")
	sm_keys(&app, 2, "2;")
	line := SM_LINE
	testing.expect(t, strings.has_prefix(line[sm_at(v, 1):], "(a"))
	testing.expect(t, strings.has_prefix(line[sm_at(v, 2):], "(c"))

	// Esc after f cancels it in every view: the next key is a key again.
	app.view.cursor, c.tpos, c.cur = v.code + 4, v.view + 4, 4
	handle_event(&app, 'f')
	handle_event(&app, Key.Escape)
	c.focus = .Transcript
	chat_vim_key(&app, 'f')
	chat_vim_key(&app, Key.Escape)
	c.focus = .Draft
	chat_vim_key(&app, 'f')
	chat_vim_key(&app, Key.Escape)
	c.keys = true
	for view in 0 ..< 3 {
		sm_keys(&app, view, "0")
		testing.expectf(t, sm_at(v, view) == 0, "view %d: f Esc 0 at %d", view, sm_at(v, view))
	}

	// A selection extends with the shared motions: v f , in the message, v e in the
	// transcript.
	sm_keys(&app, 2, "vf,")
	lo, hi, ok := chat_dselection(c)
	testing.expect(t, ok && string(c.input[lo:hi]) == "let total = sum(a,", fmt.tprint(string(c.input[lo:hi])))
	sm_keys(&app, 2, "2w")
	lo, hi, ok = chat_dselection(c)
	testing.expect(t, ok && string(c.input[lo:hi]) == "let total = sum(a, b)", fmt.tprint(string(c.input[lo:hi])))
	c.dvis = .None
	sm_keys(&app, 1, "0v2e")
	lo, hi, ok = chat_tselection(c)
	testing.expect(t, ok && string(c.doc.text[lo:hi]) == "let total", fmt.tprint(string(c.doc.text[lo:hi])))
	c.tvis = .None

	// Nothing typed changed a text.
	testing.expect(t, strings.has_prefix(string(c.input[:]), SM_LINE))
	testing.expect(t, strings.has_prefix(string(app.doc.text), SM_LINE))
}

@(test)
test_shared_motions_chips_and_tables :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	defer app_destroy(&app)
	c := &app.chat
	c.keys = true
	// The message: a chip is one character and one word for w, e, and f.
	chat_input_insert(c, "fix ")
	chat_input_insert_chip(c, {path = strings.clone("src/cart.py", runtime.heap_allocator()), start_line = 3, start_col = 1, end_line = 6, end_col = 1, text = strings.clone("x\n", runtime.heap_allocator())})
	chat_input_insert(c, " then (call) it")
	chat_normal_mode(c)
	c.focus = .Draft
	under :: proc(c: ^Chat) -> string {return string(c.input[c.cur:])}
	for r in "0w" {
		chat_vim_key(&app, r)
	}
	testing.expect(t, strings.has_prefix(under(c), SEL_CHIP), under(c))
	chat_vim_key(&app, 'e') // the chip is a word of one character: e goes to the next word's end
	testing.expect(t, strings.has_prefix(under(c), "n (call"), under(c))
	for r in "0f(" {
		chat_vim_key(&app, r)
	}
	testing.expect(t, strings.has_prefix(under(c), "(call"), under(c))
	for r in "0" {
		chat_vim_key(&app, r)
	}
	chat_vim_key(&app, 'f')
	chat_vim_key(&app, SEL_CHIP_RUNE) // the chip's own character: found as one character
	testing.expect(t, strings.has_prefix(under(c), SEL_CHIP), under(c))
	// dw (an operator) keeps its own range: the chip goes as one word.
	chat_vim_key(&app, 'd')
	chat_vim_key(&app, 'w')
	testing.expect_value(t, string(c.input[:]), "fix then (call) it")
	testing.expect_value(t, len(c.draft), 0)

	// The transcript's table: f to a byte the table hides goes on to the next one drawn.
	it := Chat_Item{kind = .Agent, who = strings.clone("Z", runtime.heap_allocator())}
	append(&it.text, ..transmute([]u8)string("| Key | Who |\n|---|---|\n| sync | **Bo** and [doc](https://example.com/x) |"))
	append(&c.items, it)
	chat_build_doc(&app)
	chat_wrap(c, 80)
	c.view_rows = 10
	testing.expect_value(t, len(c.tables), 1)
	text := string(c.doc.text)
	c.focus = .Transcript
	c.tpos = strings.index(text, "sync")
	tunder :: proc(c: ^Chat) -> string {return string(c.doc.text[c.tpos:])}
	for r in "f*" {
		chat_vim_key(&app, r)
	}
	testing.expect(t, strings.has_prefix(tunder(c), "Bo**"), tunder(c)) // the ** are hidden
	for r in "f(" {
		chat_vim_key(&app, r) // the link's ( is hidden and nothing is drawn after it: the label's end
	}
	testing.expect(t, strings.has_prefix(tunder(c), "c](https"), tunder(c))
	for r in "F[" {
		chat_vim_key(&app, r) // back: the [ is hidden, the blank drawn before it
	}
	testing.expect(t, strings.has_prefix(tunder(c), " [doc"), tunder(c))
	testing.expect(t, md_table_glyph(&c.tables[0], c.tpos) >= 0)
}
