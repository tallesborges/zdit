package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// The chat message's Normal mode against the code reader (chat_vim.odin, motion.odin):
// h l w b e 0 $ f F t T ; , land where the reader's same keys land on the same text
// (multiline, Unicode); with chips a chip is one character and one word. v and V select
// as in the code (text_span): y copies to the chat's register (p puts it, chips too), d
// x delete it, c changes it, u brings it back; V takes whole lines; Esc ends the
// selection first; k on the first line keeps it; Cmd-C (chat_dcopy) copies the text with
// each chip as its reference. Sent text is not touched.

@(private = "file")
dv_copied: string

@(private = "file")
dvk :: proc(app: ^App, keys: string) {
	for r in keys {
		chat_vim_key(app, r)
	}
}

@(private = "file")
dv_at :: proc(c: ^Chat) -> string {
	s := string(c.input[:])
	return strings.concatenate({s[:c.cur], "|", s[c.cur:]}, context.temp_allocator)
}

@(private = "file")
TEXT :: "Alpha beta_gamma, (delta) epsilon\n\n  café ação naïve end.\nlast line here"

@(test)
test_chat_draft_shared_motions :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-draft-motion-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/t.md", dir), TEXT)
	reader: App
	app_init_viewer(&reader, dir)
	defer app_destroy(&reader)
	testing.expect(t, open_path(&reader, "t.md"))
	reader.mode = .Normal
	set_viewport(&reader, 40, 200, 10)
	app: App
	app_init_viewer(&app, dir)
	defer app_destroy(&app)
	c := &app.chat
	c.keys = true
	chat_input_insert(c, TEXT)
	chat_normal_mode(c)
	dvk(&app, "gg0")

	steps := []string{"w", "3w", "e", "2e", "b", "$", "0", "fe", ";", ",", "tg", "F ", "Tb", "5l", "2h", "w", "w", "w", "e", "l", "l", "h", "2w", "$", "0", "e", "w", "$"}
	for keys in steps {
		reader.view.cursor = c.cur
		for r in keys {
			handle_event(&reader, r)
		}
		dvk(&app, keys)
		text := string(reader.doc.text)
		testing.expectf(t, c.cur == reader.view.cursor, "%q: message %q, reader %q|%q", keys, dv_at(c), text[:reader.view.cursor], text[reader.view.cursor:])
	}
	testing.expect_value(t, string(c.input[:]), TEXT) // motions change nothing
}

@(test)
test_chat_draft_visual :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	defer app_destroy(&app)
	app.copy = proc(text: string) -> bool {
		dv_copied = strings.clone(text, context.temp_allocator)
		return true
	}
	c := &app.chat
	c.keys = true
	chip :: proc() -> Code_Sel {
		return {path = strings.clone("src/cart.py", runtime.heap_allocator()), start_line = 3, start_col = 1, end_line = 6, end_col = 1, text = strings.clone("def cart_total():\n", runtime.heap_allocator())}
	}
	chat_input_insert(c, "Why does ")
	chat_input_insert_chip(c, chip())
	chat_input_insert(c, " round?\nsecond line ação\nthird")
	chat_normal_mode(c)
	before := strings.clone(string(c.input[:]), context.temp_allocator)

	// v e y: the word, to the chat's register; the cursor at its start; p puts it.
	dvk(&app, "gg0")
	dvk(&app, "ve")
	testing.expect(t, c.dvis == .Char)
	dvk(&app, "y")
	testing.expect(t, c.dvis == .None && c.reg.text == "Why" && !c.reg.linewise && c.cur == 0)
	testing.expect_value(t, string(c.input[:]), before)

	// A selection over the chip and onto the next line: d takes both, u brings them
	// back (the chip's code too).
	dvk(&app, "2w") // the chip
	testing.expect_value(t, dv_at(c), "Why does |" + SEL_CHIP + " round?\nsecond line ação\nthird")
	dvk(&app, "vje")
	lo, hi, ok := chat_dselection(c)
	testing.expect(t, ok && string(c.input[lo:hi]) == SEL_CHIP + " round?\nsecond line") // j keeps the column
	dvk(&app, "d")
	testing.expect_value(t, string(c.input[:]), "Why does  ação\nthird")
	testing.expect(t, len(c.draft) == 0 && c.dvis == .None)
	dvk(&app, "u")
	testing.expect_value(t, string(c.input[:]), before)
	testing.expect(t, len(c.draft) == 1 && c.draft[0].path == "src/cart.py")
	// The register has the chip: P puts a copy.
	testing.expect_value(t, strings.count(c.reg.text, SEL_CHIP), 1)
	testing.expect_value(t, len(c.reg.chips), 1)

	// Cmd-C: the clipboard, each chip as its reference; the selection ends.
	dvk(&app, "gg0vf?")
	testing.expect(t, chat_dcopy(&app))
	testing.expect_value(t, dv_copied, "Why does src/cart.py:3:1-6:1 round?")
	testing.expect(t, c.dvis == .None && c.cur == 0)

	// V: whole lines. y keeps them linewise; d deletes them; u brings them back.
	dvk(&app, "jVjy")
	testing.expect(t, c.reg.linewise && c.reg.text == "second line ação\nthird")
	dvk(&app, "ggjVd")
	testing.expect_value(t, string(c.input[:]), "Why does " + SEL_CHIP + " round?\nthird")
	dvk(&app, "u")
	testing.expect_value(t, string(c.input[:]), before)

	// c changes the selection: Insert mode, typing goes in its place.
	dvk(&app, "G0vec")
	testing.expect(t, c.vim == .Insert && c.dvis == .None)
	chat_input_insert(c, "last")
	chat_normal_mode(c)
	testing.expect_value(t, string(c.input[:]), "Why does " + SEL_CHIP + " round?\nsecond line ação\nlast")
	dvk(&app, "u")

	// k on the first line keeps the selection (it does not go up to the transcript);
	// Esc ends the selection, the next Esc gives the keyboard to the code.
	dvk(&app, "ggv")
	dvk(&app, "k")
	testing.expect(t, c.dvis == .Char && c.focus == .Draft)
	chat_vim_key(&app, Key.Escape)
	testing.expect(t, c.dvis == .None && c.keys)
	chat_vim_key(&app, Key.Escape)
	testing.expect(t, !c.keys)
	c.keys = true

	// Insert keys end the selection; V then v switch it; v again ends it.
	dvk(&app, "vV")
	testing.expect(t, c.dvis == .Line)
	dvk(&app, "v")
	testing.expect(t, c.dvis == .Char)
	dvk(&app, "v")
	testing.expect(t, c.dvis == .None)
	dvk(&app, "vi")
	testing.expect(t, c.vim == .Insert && c.dvis == .None)
}
