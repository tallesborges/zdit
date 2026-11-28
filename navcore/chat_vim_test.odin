package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The chat input's modes (chat_vim.odin) through chat_vim_key: motions over lines,
// words, and chips; d c y with motions and counts, dd cc yy, x X D C s S; p P with
// chips; u and Ctrl-R; the Insert keys; Esc; and the read-only transcript (j k gg G,
// Enter, za, yy, edits refused). A typed message never changes the transcript.

@(private = "file")
vk :: proc(app: ^App, keys: string) {
	for r in keys {
		chat_vim_key(app, r)
	}
}

@(private = "file")
draft :: proc(c: ^Chat) -> string {
	return string(c.input[:])
}

// The draft with the cursor as "|" before its byte.
@(private = "file")
at :: proc(c: ^Chat) -> string {
	s := string(c.input[:])
	return strings.concatenate({s[:c.cur], "|", s[c.cur:]}, context.temp_allocator)
}

@(private = "file")
copied: string

@(test)
test_chat_vim :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	defer app_destroy(&app)
	app.copy = proc(text: string) -> bool {
		copied = strings.clone(text, context.temp_allocator)
		return true
	}
	c := &app.chat
	c.keys = true

	// Insert mode types; Esc: Normal mode on the last character.
	chat_input_insert(c, "fix the cart_total() call\nthen send it")
	chat_normal_mode(c)
	testing.expect_value(t, at(c), "fix the cart_total() call\nthen send i|t")
	vk(&app, "0")
	testing.expect_value(t, at(c), "fix the cart_total() call\n|then send it")
	vk(&app, "w")
	testing.expect_value(t, at(c), "fix the cart_total() call\nthen |send it")
	vk(&app, "k") // same column, the line above
	testing.expect_value(t, at(c), "fix t|he cart_total() call\nthen send it")
	vk(&app, "b")
	testing.expect_value(t, at(c), "fix |the cart_total() call\nthen send it")
	vk(&app, "2w") // `cart_total` is a word, `()` another
	testing.expect_value(t, at(c), "fix the cart_total|() call\nthen send it")
	vk(&app, "e")
	testing.expect_value(t, at(c), "fix the cart_total(|) call\nthen send it")
	vk(&app, "$")
	testing.expect_value(t, at(c), "fix the cart_total() cal|l\nthen send it")
	vk(&app, "j") // $ keeps the end
	testing.expect_value(t, at(c), "fix the cart_total() call\nthen send i|t")
	vk(&app, "gg")
	testing.expect_value(t, at(c), "|fix the cart_total() call\nthen send it")
	vk(&app, "G")
	testing.expect_value(t, at(c), "fix the cart_total() call\n|then send it")

	// dw, u, Ctrl-R; d2w; cw (as ce); 3x; X; D.
	vk(&app, "dw")
	testing.expect_value(t, draft(c), "fix the cart_total() call\nsend it")
	vk(&app, "u")
	testing.expect_value(t, draft(c), "fix the cart_total() call\nthen send it")
	chat_vim_ctrl(&app, 'r')
	testing.expect_value(t, draft(c), "fix the cart_total() call\nsend it")
	vk(&app, "u")
	vk(&app, "ggd2w")
	testing.expect_value(t, draft(c), "cart_total() call\nthen send it")
	vk(&app, "cw")
	testing.expect(t, c.vim == .Insert)
	chat_input_insert(c, "refund_total")
	chat_normal_mode(c)
	testing.expect_value(t, draft(c), "refund_total() call\nthen send it")
	vk(&app, "u") // the change and its typing: one step
	testing.expect_value(t, draft(c), "cart_total() call\nthen send it")
	vk(&app, "03x")
	testing.expect_value(t, at(c), "|t_total() call\nthen send it")
	vk(&app, "$X")
	testing.expect_value(t, draft(c), "t_total() cal\nthen send it")
	vk(&app, "0wD")
	testing.expect_value(t, at(c), "t_tota|l\nthen send it")

	// dd and p / P: whole lines; yy; 2dd at the end.
	vk(&app, "ggdd")
	testing.expect_value(t, at(c), "|then send it")
	vk(&app, "p")
	testing.expect_value(t, at(c), "then send it\n|t_total")
	vk(&app, "kyyjP")
	testing.expect_value(t, draft(c), "then send it\nthen send it\nt_total")
	vk(&app, "gg2dd")
	testing.expect_value(t, draft(c), "t_total")
	// Counts and Esc: a pending operator is dropped; the next Esc gives the code.
	vk(&app, "d")
	chat_vim_key(&app, Key.Escape)
	testing.expect(t, c.keys && c.vim_op == 0)
	// cc keeps the line, S too; o / O open lines in Insert mode.
	vk(&app, "cc")
	testing.expect(t, c.vim == .Insert && draft(c) == "")
	chat_input_insert(c, "one")
	chat_normal_mode(c)
	vk(&app, "o")
	chat_input_insert(c, "three")
	chat_normal_mode(c)
	vk(&app, "O")
	chat_input_insert(c, "two")
	chat_normal_mode(c)
	testing.expect_value(t, draft(c), "one\ntwo\nthree")
	vk(&app, "A")
	testing.expect_value(t, at(c), "one\ntwo|\nthree")
	chat_normal_mode(c)
	vk(&app, "I")
	testing.expect_value(t, at(c), "one\n|two\nthree")
	chat_normal_mode(c)
	vk(&app, "a")
	testing.expect_value(t, at(c), "one\nt|wo\nthree")
	chat_normal_mode(c)

	// Chips: one character and one word; x removes one, u brings it back, yl and p
	// copy one (a new chip with the same code).
	clear(&c.input)
	code_sels_free(&c.draft)
	c.cur = 0
	chat_insert_mode(c)
	chat_input_insert(c, "Why does ")
	chat_input_insert_chip(c, {path = strings.clone("src/cart.py", runtime.heap_allocator()), start_line = 3, start_col = 1, end_line = 6, end_col = 1, text = strings.clone("def cart_total():\n", runtime.heap_allocator())})
	chat_input_insert(c, " round?")
	chat_normal_mode(c)
	vk(&app, "0ww")
	testing.expect_value(t, at(c), "Why does |" + SEL_CHIP + " round?")
	testing.expect_value(t, chat_chip_at_cursor(c), 0) // Normal mode: the chip under it
	vk(&app, "w")
	testing.expect_value(t, at(c), "Why does " + SEL_CHIP + " |round?")
	vk(&app, "h") // the space, then the chip
	vk(&app, "h")
	testing.expect_value(t, at(c), "Why does |" + SEL_CHIP + " round?")
	vk(&app, "x")
	testing.expect(t, len(c.draft) == 0 && draft(c) == "Why does  round?")
	vk(&app, "u")
	testing.expect(t, len(c.draft) == 1 && c.draft[0].text == "def cart_total():\n")
	vk(&app, "ylP")
	testing.expect_value(t, len(c.draft), 2)
	testing.expect_value(t, strings.count(draft(c), SEL_CHIP), 2)
	testing.expect(t, c.draft[0].path == c.draft[1].path && raw_data(c.draft[0].text) != raw_data(c.draft[1].text))
	vk(&app, "dw") // the chip and the space after it go; the other stays
	testing.expect_value(t, len(c.draft), 1)
	testing.expect_value(t, strings.count(draft(c), SEL_CHIP), 1)

	// The transcript: k on the first line goes up to it; the transcript is read-only.
	for i in 0 ..< 3 {
		it := Chat_Item{kind = .User if i % 2 == 0 else .Agent, who = strings.clone(fmt.tprintf("w%d", i), runtime.heap_allocator())}
		append(&it.text, ..transmute([]u8)fmt.tprintf("message %d line a\nmessage %d line b", i, i))
		append(&c.items, it)
	}
	chat_build_doc(&app)
	chat_wrap(c, 40)
	c.view_rows = 4
	c.scroll = max(len(c.rows) - 4, 0)
	doc_before := strings.clone(string(c.doc.text), context.temp_allocator)
	vk(&app, "gg")
	vk(&app, "k")
	testing.expect(t, c.focus == .Transcript)
	testing.expect_value(t, chat_trow(c), len(c.rows) - 1) // the lowest row on screen
	vk(&app, "k")
	testing.expect_value(t, chat_trow(c), len(c.rows) - 2)
	vk(&app, "gg")
	testing.expect(t, chat_trow(c) == 0 && c.scroll == 0)
	vk(&app, "2j")
	testing.expect_value(t, chat_trow(c), 2)
	vk(&app, "yy")
	testing.expect_value(t, copied, "message 0 line b")
	vk(&app, "xdd")
	testing.expect(t, strings.contains(c.status, "read-only"), c.status)
	testing.expect_value(t, string(c.doc.text), doc_before)
	chat_vim_ctrl(&app, 'd')
	testing.expect_value(t, chat_trow(c), 4)
	vk(&app, "G")
	testing.expect_value(t, chat_trow(c), len(c.rows) - 1)
	vk(&app, "j") // past the last row: the message, where it was
	testing.expect(t, c.focus == .Draft && c.vim == .Normal)
	vk(&app, "ki")
	testing.expect(t, c.focus == .Draft && c.vim == .Insert)
	// Esc in Normal mode with nothing pending: the code.
	chat_normal_mode(c)
	chat_vim_key(&app, Key.Escape)
	testing.expect(t, !c.keys)
}

// Coming back from the code puts Insert mode where typing stopped, unless Normal mode
// moved the cursor or changed the message since.
@(test)
test_chat_vim_resume :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	app: App
	app_init_viewer(&app, tmp)
	defer app_destroy(&app)
	c := &app.chat
	c.keys = true
	chat_input_insert(c, "Why does ")
	chat_normal_mode(c)
	testing.expect_value(t, c.cur, len("Why does"))
	c.keys = false
	chat_resume_insert(c)
	testing.expect_value(t, c.cur, len("Why does ")) // where typing stopped
	chat_normal_mode(c)
	vk(&app, "b") // moved: the cursor is where Insert mode goes
	chat_resume_insert(c)
	testing.expect_value(t, c.cur, len("Why "))
}
