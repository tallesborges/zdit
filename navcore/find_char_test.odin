package navcore

import "core:strings"
import "core:testing"

// f, F, t, T, ;, , and e through the reader's keys (handle_event): counts, the line's
// ends, Unicode characters, Esc, a v selection that extends (f then y finds y, it does
// not copy), and the text that never changes.

@(private = "file")
reader :: proc(app: ^App, text: string) -> ^Document {
	d := doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone(text))
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	app.mode = .Normal
	set_viewport(app, 20, 80, 10)
	return d
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// The line with "|" before the cursor's byte.
@(private = "file")
at :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	ls, le := line_start(d, l), line_end(d, l)
	s := string(d.text[ls:le])
	k := app.view.cursor - ls
	return strings.concatenate({s[:k], "|", s[k:]}, context.temp_allocator)
}

@(test)
test_find_char_motions :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	text := "let a = foo(b, c), bar(d);\nnext line (x)\n"
	d := reader(&app, text)

	keys(&app, "f(")
	testing.expect_value(t, at(&app), "let a = foo|(b, c), bar(d);")
	keys(&app, ";")
	testing.expect_value(t, at(&app), "let a = foo(b, c), bar|(d);")
	keys(&app, ",")
	testing.expect_value(t, at(&app), "let a = foo|(b, c), bar(d);")
	keys(&app, "0")
	keys(&app, "2f,") // the second comma
	testing.expect_value(t, at(&app), "let a = foo(b, c)|, bar(d);")
	keys(&app, "F ")
	testing.expect_value(t, at(&app), "let a = foo(b,| c), bar(d);")
	// t stops before the character; ; skips the one right next to it, as in Vim.
	keys(&app, "0tb")
	testing.expect_value(t, at(&app), "let a = foo|(b, c), bar(d);")
	keys(&app, ";")
	testing.expect_value(t, at(&app), "let a = foo(b, c),| bar(d);")
	keys(&app, "T(")
	testing.expect_value(t, at(&app), "let a = foo(|b, c), bar(d);")
	keys(&app, ",") // , after T: forward, as t
	testing.expect_value(t, at(&app), "let a = foo(b, c), ba|r(d);")
	// Not on this line: the cursor stays (the next line has an x), and it says so.
	keys(&app, "fx")
	testing.expect_value(t, at(&app), "let a = foo(b, c), ba|r(d);")
	testing.expect_value(t, app.message, "fx: not found on this line")
	keys(&app, "9f(")
	testing.expect_value(t, at(&app), "let a = foo(b, c), ba|r(d);")
	// Esc after f cancels it; the next key is a key again.
	handle_event(&app, 'f')
	handle_event(&app, Key.Escape)
	keys(&app, "0")
	testing.expect_value(t, at(&app), "|let a = foo(b, c), bar(d);")
	// A selection extends; f then y finds y, and nothing is copied.
	keys(&app, "vf=")
	lo, hi, ok := visual_range(&app)
	testing.expect(t, ok && string(d.text[lo:hi]) == "let a =")
	keys(&app, "fy") // no y on the line
	testing.expect(t, app.visual.kind == .Char)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, string(d.text), text) // read-only

	// Unicode: whole code points.
	reader(&app, "a→b→c ñ\n")
	keys(&app, "f→;")
	testing.expect_value(t, at(&app), "a→b|→c ñ")
	keys(&app, "fñ")
	testing.expect_value(t, at(&app), "a→b→c |ñ")
	keys(&app, "T→")
	testing.expect_value(t, at(&app), "a→b→|c ñ")
}

@(test)
test_word_end_motion :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	reader(&app, "foo.bar(baz)\n\n  end ok\n")
	keys(&app, "e")
	testing.expect_value(t, at(&app), "fo|o.bar(baz)")
	keys(&app, "e") // punctuation is a word
	testing.expect_value(t, at(&app), "foo|.bar(baz)")
	keys(&app, "3e")
	testing.expect_value(t, at(&app), "foo.bar(ba|z)")
	keys(&app, "ee") // ")", then over the empty line
	testing.expect_value(t, at(&app), "  en|d ok")
	keys(&app, "99e") // the end of the text: the last character
	testing.expect_value(t, at(&app), "  end o|k")
}
