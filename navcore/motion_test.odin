package navcore

import "base:runtime"
import "core:strings"
import "core:testing"

// The shared word motions (motion.odin) through both callers' key handlers: the code
// reader (handle_event in Normal mode) and the chat input's Normal mode (chat_vim_key).
// "|" in a case marks the cursor, before its byte. Then the chat's own cases: chips
// (written "@"), and operators, whose range ends where Normal mode's cursor does not.

@(private = "file")
Motion_Case :: struct {
	from, keys, want: string,
}

@(private = "file")
MOTION_CASES := [?]Motion_Case {
	// Words and punctuation runs, counts.
	{"|foo.bar(baz)  qux", "w", "foo|.bar(baz)  qux"},
	{"|foo.bar(baz)  qux", "3w", "foo.bar|(baz)  qux"},
	{"foo.bar(baz)  |qux", "b", "foo.bar(baz|)  qux"},
	{"foo.bar(baz)  qu|x", "2b", "foo.bar(baz|)  qux"},
	{"a|++b c", "w", "a++|b c"},
	// Across lines: indentation is skipped.
	{"foo |bar\n  baz", "w", "foo bar\n  |baz"},
	{"foo bar\n  |baz", "b", "foo |bar\n  baz"},
	// An empty line is a word for w and b; a line of blanks is not.
	{"|foo\n\nbar", "w", "foo\n|\nbar"},
	{"foo\n|\nbar", "w", "foo\n\n|bar"},
	{"foo\n|\n\nbar", "w", "foo\n\n|\nbar"},
	{"|a\n\n\nb", "3w", "a\n\n\n|b"},
	{"foo\n\n|bar", "b", "foo\n|\nbar"},
	{"foo\n|\nbar", "b", "|foo\n\nbar"},
	{"|foo\n  \nbar", "w", "foo\n  \n|bar"},
	{"|\nfoo", "w", "\n|foo"},
	{"\n|foo", "b", "|\nfoo"},
	// Unicode: letters and combining marks are word characters, other symbols are
	// punctuation, a no-break space is blank; the cursor stays on code point starts.
	{"|café→naïve x", "w", "café|→naïve x"},
	{"café|→naïve x", "w", "café→|naïve x"},
	{"café→naïve |x", "2b", "café|→naïve x"},
	{"|cafe\u0301 x", "w", "cafe\u0301 |x"},
	{"|日本語 x", "w", "日本語 |x"},
	{"|a\u00a0b", "w", "a\u00a0|b"},
	// The ends: w with no word after it stops on the last character; b at the start
	// stays.
	{"foo |bar", "w", "foo ba|r"},
	{"foo b|ar", "5w", "foo ba|r"},
	{"|foo", "b", "|foo"},
	{"  |foo", "b", "|  foo"},
}

@(private = "file")
split_cursor :: proc(spec: string) -> (text: string, cur: int) {
	cur = strings.index_byte(spec, '|')
	text, _ = strings.remove(spec, "|", 1, context.temp_allocator)
	return
}

@(private = "file")
reader_motion :: proc(spec, keys: string) -> string {
	text, cur := split_cursor(spec)
	app: App
	defer app_destroy(&app)
	d := doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone(text))
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	app.mode = .Normal
	set_viewport(&app, 20, 80, 10)
	app.view.cursor = cur
	for r in keys {
		handle_event(&app, r)
	}
	assert(string(d.text) == text) // read-only
	return strings.concatenate({text[:app.view.cursor], "|", text[app.view.cursor:]}, context.temp_allocator)
}

// The message from a spec ("@" a chip, "|" the cursor), in Normal mode.
@(private = "file")
chat_set :: proc(app: ^App, spec: string) {
	c := &app.chat
	clear(&c.input)
	code_sels_free(&c.draft)
	c.cur = 0
	c.keys = true
	chat_insert_mode(c)
	at := 0
	rest := spec
	for len(rest) > 0 {
		i := strings.index_any(rest, "@|")
		if i < 0 {
			chat_input_insert(c, rest)
			break
		}
		chat_input_insert(c, rest[:i])
		switch rest[i] {
		case '@':
			chat_input_insert_chip(c, {path = strings.clone("src/a.py", runtime.heap_allocator()), start_line = 1, start_col = 1, end_line = 1, end_col = 3, text = strings.clone("ab", runtime.heap_allocator())})
		case '|':
			at = c.cur
		}
		rest = rest[i + 1:]
	}
	c.vim, c.focus = .Normal, .Draft
	c.cur = at
}

// The message with "@" for chips and "|" at the cursor.
@(private = "file")
chat_spec :: proc(c: ^Chat) -> string {
	s := string(c.input[:])
	out := strings.concatenate({s[:c.cur], "|", s[c.cur:]}, context.temp_allocator)
	out, _ = strings.replace_all(out, SEL_CHIP, "@", context.temp_allocator)
	return out
}

@(private = "file")
chat_keys :: proc(app: ^App, keys: string) {
	for r in keys {
		chat_vim_key(app, r)
	}
}

@(test)
test_shared_word_motions :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	defer app_destroy(&app)
	for tc in MOTION_CASES {
		testing.expectf(t, reader_motion(tc.from, tc.keys) == tc.want, "reader %q %s: got %q, want %q", tc.from, tc.keys, reader_motion(tc.from, tc.keys), tc.want)
		chat_set(&app, tc.from)
		chat_keys(&app, tc.keys)
		testing.expectf(t, chat_spec(&app.chat) == tc.want, "chat %q %s: got %q, want %q", tc.from, tc.keys, chat_spec(&app.chat), tc.want)
	}
}

// The reader alone: an empty line in CRLF text; a binary file does not move.
@(test)
test_reader_word_motion_bounds :: proc(t: ^testing.T) {
	d := doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone("foo\r\n\r\nbar"))
	defer doc_destroy(d)
	testing.expect_value(t, word_forward(d, 0), 5)
	testing.expect_value(t, word_forward(d, 5), 7)
	testing.expect_value(t, word_backward(d, 7), 5)
	d.binary = true
	testing.expect_value(t, word_forward(d, 0), 0)
	testing.expect_value(t, word_backward(d, 7), 0)
}

// Chips are one-character words; operators end their range where Normal mode's
// cursor would not go (the end of the line or of the message), and an empty line is
// handled as in Vim.
@(test)
test_chat_word_motions :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	defer app_destroy(&app)
	c := &app.chat
	Op :: struct {
		from, keys, want: string,
		insert:           bool, // Insert mode after (c)
	}
	cases := [?]Op {
		// A chip: a word of its own, next to a word or not.
		{"|ab@cd", "w", "ab|@cd", false},
		{"|ab@cd", "2w", "ab@|cd", false},
		{"ab@|cd", "b", "ab|@cd", false},
		{"ab@|cd", "2b", "|ab@cd", false},
		{"|ab@cd", "e", "a|b@cd", false},
		{"|ab@cd", "2e", "ab|@cd", false},
		{"|ab@cd", "3e", "ab@c|d", false},
		{"x |@ @ y", "w", "x @ |@ y", false},
		{"ab|@ cd", "dw", "ab|cd", false}, // the chip and the blank after it
		{"ab|@ cd", "cw", "ab| cd", true}, // the chip only
		{"ab|@cd", "de", "a|b", false}, // e from a chip: the next word's end
		// w at the end of the message: Normal mode stays on the last character; dw
		// takes the rest of the word.
		{"foo b|ar", "w", "foo ba|r", false},
		{"foo b|ar", "dw", "foo |b", false},
		{"foo |bar\nbaz", "dw", "foo| \nbaz", false}, // the line's last word: to its end
		{"fo|o bar", "cw", "fo| bar", true}, // cw is ce: not the blank after it
		{"foo |  bar", "cw", "foo |bar", true}, // on blanks: to the next word
		// Empty lines.
		{"|foo\n\nbar", "dw", "|\n\nbar", false},
		{"foo\n|\nbar", "dw", "foo\n|bar", false},
		{"foo\n|\nbar", "cw", "foo\n|\nbar", true}, // nothing to change
		{"|a\n\nb", "de", "|", false}, // e passes over empty lines
		{"foo\n\n|bar", "db", "foo\n|bar", false},
		// Unicode: whole code points.
		{"x |café→y", "dw", "x |→y", false},
		{"x |café→y", "de", "x |→y", false},
		{"x café|→y", "db", "x |→y", false},
	}
	for tc in cases {
		chat_set(&app, tc.from)
		chat_keys(&app, tc.keys)
		got := chat_spec(c)
		testing.expectf(t, got == tc.want, "%q %s: got %q, want %q", tc.from, tc.keys, got, tc.want)
		testing.expectf(t, (c.vim == .Insert) == tc.insert, "%q %s: mode %v", tc.from, tc.keys, c.vim)
		testing.expectf(t, len(c.draft) == strings.count(string(c.input[:]), SEL_CHIP), "%q %s: %d chips for %q", tc.from, tc.keys, len(c.draft), string(c.input[:]))
	}
}
