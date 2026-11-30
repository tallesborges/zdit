package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

// The transcript's VIEW cursor (chat_vim.odin) on wrapped text: h l w b e 0 ^ $ f t ; ,
// land where the code reader's same keys land on the same text (the reader opens the
// transcript's text as a file); j k move by the rows shown and keep the column; v and V
// select across wrapped rows and y copies; Enter opens the reference under the cursor,
// else the next one on its row; the cursor stays on its text when the width changes or
// the reply streams on; the cursor is always on a character; nothing edits the text.

@(private = "file")
tv_copied: string

@(private = "file")
tvk :: proc(app: ^App, keys: string) {
	for r in keys {
		chat_vim_key(app, r)
	}
}

// The text at the cursor (up to the line's end).
@(private = "file")
under :: proc(c: ^Chat) -> string {
	d := c.doc
	return string(d.text[c.tpos:line_end(d, line_of(d, c.tpos))])
}

// From the first row, w until the cursor is on `word` (at most 100 times).
@(private = "file")
to_word :: proc(app: ^App, word: string) -> bool {
	tvk(app, "gg")
	for _ in 0 ..< 100 {
		if strings.has_prefix(under(&app.chat), word) {
			return true
		}
		tvk(app, "w")
	}
	return false
}

@(private = "file")
REPLY :: "Alpha beta gamma delta epsilon zeta eta theta iota kappa lambda\n\nCafé ação naïve, (x) end.\nsee a.txt and b.txt here"

@(test)
test_chat_view_cursor :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-chat-view-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), "a\n")
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", dir), "b\n")
	app: App
	app_init_viewer(&app, dir)
	defer app_destroy(&app)
	app.copy = proc(text: string) -> bool {
		tv_copied = strings.clone(text, context.temp_allocator)
		return true
	}
	c := &app.chat
	c.keys, c.root = true, app.root
	it := Chat_Item{kind = .Agent, who = strings.clone("Z", runtime.heap_allocator())}
	append(&it.text, ..transmute([]u8)string(REPLY))
	append(&c.items, it)
	chat_build_doc(&app)
	testing.expect_value(t, len(c.links), 2)
	WIDTH :: 20
	chat_wrap(c, WIDTH)
	c.view_rows = 40
	before := strings.clone(string(c.doc.text), context.temp_allocator)

	// The reader, on the same text.
	_ = os.write_entire_file(fmt.tprintf("%s/t.md", dir), c.doc.text)
	reader: App
	app_init_viewer(&reader, dir)
	defer app_destroy(&reader)
	testing.expect(t, open_path(&reader, "t.md"))
	reader.mode = .Normal
	set_viewport(&reader, 40, 200, 10)

	// Into the transcript (k from the message), then to the reply's first word.
	chat_normal_mode(c)
	tvk(&app, "k")
	testing.expect(t, c.focus == .Transcript)
	tvk(&app, "ggj")
	testing.expect(t, strings.has_prefix(under(c), "Alpha"), under(c))

	// The shared motions, key by key from the same place: the same byte in both.
	Step :: struct {
		keys, at: string, // `at`: the text that starts at the cursor after them
	}
	steps := []Step {
		{"w", "beta"},
		{"3w", "epsilon"}, // across a wrapped row
		{"b", "delta"},
		{"e", "a epsilon"}, // the a of delta
		{"2e", "a eta"}, // the a of zeta
		{"$", "a"}, // lambda's last a
		{"0", "Alpha"},
		{"fz", "zeta"},
		{";", "zeta"}, // no other z on the line: it stays
		{"tk", " kappa"},
		{"F ", " iota"},
		{"5l", " kappa"},
		{"2h", "ta kappa"},
		{"2w", "lambda"},
		{"w", ""}, // the empty line
		{"w", "Café"},
		{"w", "ação"},
		{"l", "ção"}, // a whole character, not a byte
		{"e", "o naïve"},
		{"w", "naïve"},
		{"w", ", (x)"},
		{"b", "naïve"},
		{"$", "."},
		{"0", "Café"},
	}
	for s in steps {
		reader.view.cursor = c.tpos
		for r in s.keys {
			handle_event(&reader, r)
		}
		tvk(&app, s.keys)
		testing.expectf(t, c.tpos == reader.view.cursor, "%q: view %d %q, reader %d %q", s.keys, c.tpos, under(c), reader.view.cursor, string(reader.doc.text[reader.view.cursor:]))
		testing.expectf(t, strings.has_prefix(under(c), s.at), "%q: at %q, want %q", s.keys, under(c), s.at)
		testing.expectf(t, c.tpos == 0 || utf8.rune_start(c.doc.text[c.tpos]), "%q: inside a character", s.keys)
	}
	// ^ (the reader has none): the line's first non-blank.
	tvk(&app, "$^")
	testing.expect(t, strings.has_prefix(under(c), "Café"), under(c))

	// j and k: by the rows shown, at the same column; a shorter row takes its end.
	testing.expect(t, to_word(&app, "gamma"))
	row, col := chat_trow(c), chat_row_col(c, chat_trow(c), c.tpos)
	testing.expect_value(t, col, len("Alpha beta "))
	tvk(&app, "j")
	testing.expect_value(t, chat_trow(c), row + 1)
	testing.expect_value(t, chat_row_col(c, row + 1, c.tpos), col)
	tvk(&app, "k")
	testing.expect(t, chat_trow(c) == row && strings.has_prefix(under(c), "gamma"), under(c))

	// v across the wrap, y: the phrase, the cursor at its start; the text unchanged.
	tvk(&app, "ve2e")
	testing.expect(t, c.tvis == .Char)
	lo, hi, ok := chat_tselection(c)
	testing.expect(t, ok && line_of(c.doc, lo) == line_of(c.doc, hi) && chat_trow(c) == row + 1)
	tvk(&app, "y")
	testing.expect_value(t, tv_copied, "gamma delta epsilon")
	testing.expect(t, c.tvis == .None && strings.has_prefix(under(c), "gamma"))
	testing.expect(t, strings.contains(c.status, "copied 19 characters"), c.status)
	// V: the whole line, with its break; Esc cancels a selection first.
	tvk(&app, "Vj")
	chat_vim_key(&app, Key.Escape)
	testing.expect(t, c.tvis == .None && c.keys && c.focus == .Transcript)
	tvk(&app, "Vy")
	testing.expect_value(t, tv_copied, "Alpha beta gamma delta epsilon zeta eta theta iota kappa lambda\n")
	// v over real line breaks: they are copied as they are.
	tvk(&app, "$bv2w")
	tvk(&app, "y")
	testing.expect_value(t, tv_copied, "lambda\n\nC")
	tvk(&app, "x")
	testing.expect(t, strings.contains(c.status, "read-only"), c.status)
	testing.expect_value(t, string(c.doc.text), before)

	// The width changes: the cursor stays on its text.
	testing.expect(t, to_word(&app, "epsilon"))
	pos := c.tpos
	chat_wrap(c, 30)
	chat_trow_show(c)
	testing.expect(t, c.tpos == pos && strings.has_prefix(under(c), "epsilon"))
	testing.expect(t, c.rows[chat_trow(c)][0] <= pos && pos < c.rows[chat_trow(c)][1])
	// The reply streams on: the cursor and a selection stay on their text.
	tvk(&app, "v")
	tvk(&app, "e")
	append(&c.items[0].text, ..transmute([]u8)string(" and more words that stream in"))
	chat_build_doc(&app)
	chat_wrap(c, 30)
	testing.expect(t, strings.has_prefix(under(c), "n zeta"), under(c)) // the end of epsilon
	lo, hi, ok = chat_tselection(c)
	testing.expect(t, ok && string(c.doc.text[lo:hi]) == "epsilon", string(c.doc.text[lo:hi]))
	chat_vim_key(&app, Key.Escape)

	// Enter: the reference under the cursor, else the next one on the row.
	chat_wrap(c, 80)
	tvk(&app, "G0")
	testing.expect(t, strings.has_prefix(under(c), "see"), under(c))
	chat_vim_key(&app, Key.Enter)
	testing.expect(t, reader_path(&app) == "a.txt" && !c.keys, reader_path(&app))
	c.keys = true
	tvk(&app, "fb")
	testing.expect(t, strings.has_prefix(under(c), "b.txt"), under(c))
	chat_vim_key(&app, Key.Enter)
	testing.expect_value(t, reader_path(&app), "b.txt")
	c.keys = true
	tvk(&app, "e") // still on b.txt: its last character
	chat_vim_key(&app, Key.Enter)
	testing.expect_value(t, reader_path(&app), "b.txt")
	testing.expect_value(t, string(c.doc.text), strings.concatenate({before, " and more words that stream in"}, context.temp_allocator))

	// j past the last row: the message; the selection there ends.
	c.keys = true
	tvk(&app, "vG")
	tvk(&app, "j")
	testing.expect(t, c.focus == .Draft && c.tvis == .None)
}

@(private = "file")
reader_path :: proc(app: ^App) -> string {
	return app.doc.path if app.doc != nil else ""
}
