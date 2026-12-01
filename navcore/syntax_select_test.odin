package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../syntax"

// vif, vaf, and the S picker through the reader's key handler (handle_event), on real
// parses: the selection each makes (linewise for whole lines), the same keys again for
// the next function out, a request made before the parse is ready (it runs when the
// cursor stayed, and is dropped when it moved), a parse of older text (read again), and
// that y, S (surround), Ctrl-Enter, and Cmd-L's check take the selection as any other.

@(private = "file")
RUST_SRC :: `struct Cart {
    items: Vec<u32>,
}

impl Cart {
    fn total(&self) -> u32 {
        let sum = self.items.iter().map(|x| {
            x * 2
        }).sum();
        sum + 1
    }
}

fn naïve() -> &'static str { "ça va 🙂" }`

@(private = "file")
PY_SRC :: `def total(items, tax=0.1, *, rounding=None):
    return round(sum(items) * (1 + tax), ndigits=2)
`

@(private = "file")
Select_Fixture :: struct {
	dir:    string,
	app:    App,
	copied: string,
}

@(private = "file", thread_local)
select_copied: ^string // the running test's fixture: tests run on several threads

@(private = "file")
select_fixture :: proc(t: ^testing.T, f: ^Select_Fixture) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-select-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return false
	}
	f.dir = dir
	_ = os.write_entire_file(fmt.tprintf("%s/cart.rs", dir), RUST_SRC)
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", dir), "plain text\n")
	_ = os.write_entire_file(fmt.tprintf("%s/data.json", dir), "{\"a\": [1, 2]}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/calc.py", dir), PY_SRC)
	app := &f.app
	app_init(app, dir)
	set_viewport(app, 30, 100, 10)
	select_copied = &f.copied
	app.copy = proc(text: string) -> bool {
		delete(select_copied^)
		select_copied^ = strings.clone(text)
		return true
	}
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(time.Millisecond)
	}
	if !testing.expect(t, open_path(app, "cart.rs")) {
		return false
	}
	app.mode = .Normal
	return true
}

@(private = "file")
select_fixture_destroy :: proc(f: ^Select_Fixture) {
	app_destroy(&f.app)
	delete(f.copied)
	_ = os.remove_all(f.dir)
	delete(f.dir)
}

@(private = "file")
type_keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// Ticks until no request waits, at most 10 s (a bound for a hang, not a delay).
@(private = "file")
settle :: proc(app: ^App) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if !app.select.pending && app.select.job == nil {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

@(private = "file")
selected :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	text, ok := visual_text(app, &b)
	return strings.clone(text, context.temp_allocator) if ok else ""
}

@(private = "file")
cursor_on :: proc(app: ^App, needle: string) {
	app.view.cursor = strings.index(string(app.doc.text), needle)
	app.view.want_col = visual_col(app.doc, app.view.cursor)
}

@(test)
test_select_function_keys :: proc(t: ^testing.T) {
	f: Select_Fixture
	defer select_fixture_destroy(&f)
	if !select_fixture(t, &f) {
		return
	}
	app := &f.app

	// vif in the closure: its body, a whole line, so linewise.
	cursor_on(app, "x * 2")
	type_keys(app, "vif")
	testing.expect(t, settle(app))
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect_value(t, selected(app), "            x * 2\n")
	testing.expectf(t, strings.has_prefix(app.message, "if: the body of closure expression, line 8"), "%q", app.message)
	// if again: the method's body; then the next function out: none.
	type_keys(app, "if")
	testing.expect_value(t, selected(app), "        let sum = self.items.iter().map(|x| {\n            x * 2\n        }).sum();\n        sum + 1\n")
	type_keys(app, "if")
	testing.expectf(t, app.message == "if: no function around the selection", "%q", app.message)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line) // the selection stays
	handle_event(app, Key.Escape)

	// vaf in the closure: characterwise (code before and after it on its lines).
	cursor_on(app, "x * 2")
	type_keys(app, "vaf")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	testing.expect_value(t, selected(app), "|x| {\n            x * 2\n        }")
	// af again: the method, its whole lines; y copies them and ends the selection.
	type_keys(app, "af")
	want_method := "    fn total(&self) -> u32 {\n        let sum = self.items.iter().map(|x| {\n            x * 2\n        }).sum();\n        sum + 1\n    }\n"
	testing.expect_value(t, selected(app), want_method)
	type_keys(app, "y")
	testing.expect_value(t, f.copied, want_method)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)

	// On the method's signature, vif still selects its body.
	cursor_on(app, "total")
	type_keys(app, "vif")
	testing.expect(t, strings.has_prefix(selected(app), "        let sum"))
	handle_event(app, Key.Escape)

	// The last line, no line break at the end, Unicode: the body is the string.
	cursor_on(app, "va 🙂")
	type_keys(app, "vif")
	testing.expect_value(t, selected(app), "\"ça va 🙂\"")
	type_keys(app, "af")
	testing.expect_value(t, selected(app), "fn naïve() -> &'static str { \"ça va 🙂\" }\n")
	handle_event(app, Key.Escape)

	// Not a function around: a message, the selection stays as it was.
	cursor_on(app, "items: Vec")
	type_keys(app, "vaf")
	testing.expectf(t, app.message == "af: no function around the selection", "%q", app.message)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	// i then another key: not a text object; Esc after i keeps the selection.
	type_keys(app, "ix")
	testing.expectf(t, app.message == "ix: not a text object (f c a w \" ' ` ( [ { b B)", "%q", app.message)
	type_keys(app, "a")
	handle_event(app, Key.Escape)
	testing.expect(t, app.visual.kind == .Char && key_pending(app) == .None)
	handle_event(app, Key.Escape)

	// Without a selection, i still starts Insert mode.
	type_keys(app, "i")
	testing.expect(t, app.edit.insert)
	handle_event(app, Key.Escape)

	// The selection works as any other: S} surrounds the body's lines (one undo step).
	cursor_on(app, "x * 2")
	type_keys(app, "vifS}")
	testing.expect(t, strings.contains(string(app.doc.text), "map(|x| {\n{\n            x * 2\n}\n        })"))
	type_keys(app, "u")
	testing.expect_value(t, string(app.doc.text), RUST_SRC)
	// Ctrl-Enter takes the function, without its last line break.
	cursor_on(app, "sum + 1")
	type_keys(app, "vaf")
	lo, hi, _ := visual_range(app)
	testing.expect(t, chat_selection_ready(app)) // what Cmd-L attaches
	handle_event(app, Key.Assist)
	testing.expect_value(t, app.assist.phase, Assist_Phase.Prompt)
	testing.expect(t, app.assist.lo == lo && app.assist.hi == hi - 1)
	assist_close(app)

	// A file without function rules, and one zdit has no syntax for.
	testing.expect(t, open_path(app, "data.json"))
	app.mode = .Normal
	type_keys(app, "vif")
	testing.expect(t, strings.has_prefix(app.message, "if: no functions known for this file type"))
	handle_event(app, Key.Escape)
	testing.expect(t, open_path(app, "notes.txt"))
	app.mode = .Normal
	type_keys(app, "S")
	testing.expectf(t, app.message == "S: no syntax for this file type", "%q", app.message)
	testing.expect(t, !app.select.open)
}

// A request before the parse is ready runs when it is, if the cursor and the selection
// stayed; it is dropped when they moved. An edit makes the parse stale: the next
// request reads the new text.
@(test)
test_select_pending_and_stale :: proc(t: ^testing.T) {
	f: Select_Fixture
	defer select_fixture_destroy(&f)
	if !select_fixture(t, &f) {
		return
	}
	app := &f.app
	cursor_on(app, "sum + 1")
	type_keys(app, "vaf")
	testing.expect(t, app.select.pending || app.visual.kind == .Line)
	// Moved before the parse was ready: nothing is selected for it.
	type_keys(app, "j")
	at := app.view.cursor
	testing.expect(t, settle(app))
	testing.expect(t, app.visual.kind == .Char && app.view.cursor == at)
	handle_event(app, Key.Escape)
	parses := app.select.parses
	// The parse is kept: the same text needs no other.
	cursor_on(app, "sum + 1")
	type_keys(app, "vaf")
	testing.expect_value(t, app.select.parses, parses)
	testing.expect(t, strings.has_prefix(selected(app), "    fn total"))
	handle_event(app, Key.Escape)
	// An edit: a new parse, and the selection follows the new text.
	cursor_on(app, "fn total")
	type_keys(app, "Opub fn added() { 1 }")
	handle_event(app, Key.Escape)
	cursor_on(app, "{ 1 }")
	type_keys(app, "vaf")
	testing.expect(t, settle(app))
	testing.expect_value(t, app.select.parses, parses + 1)
	testing.expect_value(t, selected(app), "    pub fn added() { 1 }\n")
	handle_event(app, Key.Escape)
	edit_discard(app, app.doc)
}

// S: labels on the ends of each node around the cursor, innermost first; a label
// selects its node; Esc, another letter, a click (the cursor moved), or another file
// close the labels and select nothing.
@(test)
test_select_pick :: proc(t: ^testing.T) {
	f: Select_Fixture
	defer select_fixture_destroy(&f)
	if !select_fixture(t, &f) {
		return
	}
	app := &f.app
	cursor_on(app, "items.iter")
	type_keys(app, "S")
	testing.expect(t, settle(app))
	testing.expect(t, app.select.open)
	testing.expect_value(t, key_context(app), Key_Context.Pick)
	ranges := pick_ranges(app)
	d := app.doc
	texts := make([dynamic]string, context.temp_allocator)
	for r in ranges {
		append(&texts, string(d.text[r.start:r.end]))
	}
	testing.expect(t, len(texts) >= 4)
	testing.expect_value(t, texts[0], "items")
	testing.expect_value(t, texts[1], "self.items")
	testing.expect_value(t, ranges[0].label, 'a')
	testing.expect_value(t, ranges[1].label, 's')
	// Each node has a label on an end of its own; self.items shares its end with items,
	// so its label is on its start only.
	marks := pick_marks(app)
	starts, ends := 0, 0
	for m in marks {
		if m.label == 's' {
			if m.pos == ranges[1].start {
				starts += 1
			}
			if m.pos == ranges[1].end {
				ends += 1
			}
		}
	}
	testing.expect(t, starts == 1 && ends == 0)
	for r in ranges {
		n := 0
		for m in marks {
			n += int(m.label == r.label)
		}
		testing.expectf(t, n >= 1, "%c has no label", r.label)
	}
	testing.expect(t, strings.has_prefix(pick_summary(app), "a field identifier  s field expression  d field expression"))
	// Space and the arrows do nothing; s selects self.items.
	cursor := app.view.cursor
	handle_event(app, ' ')
	handle_event(app, Key.Down)
	testing.expect(t, app.select.open && app.view.cursor == cursor)
	type_keys(app, "s")
	testing.expect(t, !app.select.open)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	testing.expect_value(t, selected(app), "self.items")
	testing.expect(t, strings.has_prefix(app.message, "S: field expression, line 7"))
	handle_event(app, Key.Escape)

	// A whole statement is selected by lines.
	cursor_on(app, "sum + 1")
	type_keys(app, "S")
	label: rune
	for r in pick_ranges(app) {
		if string(d.text[r.start:r.end]) == "sum + 1" {
			label = r.label
		}
	}
	handle_event(app, label)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect_value(t, selected(app), "        sum + 1\n")
	handle_event(app, Key.Escape)

	// Esc: nothing changes. Another letter: nothing, a message.
	cursor_on(app, "sum + 1")
	before := app.view
	type_keys(app, "S")
	handle_event(app, Key.Escape)
	testing.expect(t, !app.select.open && app.visual.kind == .None && app.view == before)
	type_keys(app, "S")
	type_keys(app, "x")
	testing.expect(t, !app.select.open && app.visual.kind == .None && app.view == before)
	testing.expectf(t, app.message == "S: x is not a label; nothing selected", "%q", app.message)
	// A click moves the cursor: the labels close at the next tick.
	type_keys(app, "S")
	testing.expect(t, app.select.open)
	app.view.cursor = 0
	app_tick(app)
	testing.expect(t, !app.select.open)
	// A shortcut (prefix_clear) and another file close them too.
	app.view = before
	type_keys(app, "S")
	prefix_clear(app)
	testing.expect(t, !app.select.open)
	type_keys(app, "S")
	testing.expect(t, open_path(app, "data.json"))
	testing.expect(t, len(pick_marks(app)) == 0)
	app_tick(app)
	testing.expect(t, !app.select.open)
}

// vic / vac and via / vaa through the key handler: a struct's fields by lines, an impl's
// body, the next one out, an argument with and without its comma (the last one: the
// comma before it), nested calls, and a selection left as it was when there is nothing
// to select or the language does not have it.
@(test)
test_select_class_and_argument_keys :: proc(t: ^testing.T) {
	f: Select_Fixture
	defer select_fixture_destroy(&f)
	if !select_fixture(t, &f) {
		return
	}
	app := &f.app
	cursor_on(app, "items: Vec")
	type_keys(app, "vic")
	testing.expect(t, settle(app))
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect_value(t, selected(app), "    items: Vec<u32>,\n")
	testing.expectf(t, strings.has_prefix(app.message, "ic: the body of struct item, line 2"), "%q", app.message)
	type_keys(app, "ac")
	testing.expect_value(t, selected(app), "struct Cart {\n    items: Vec<u32>,\n}\n")
	// Nothing out of it: the selection stays as it was.
	view, vis := app.view, app.visual
	type_keys(app, "ac")
	testing.expectf(t, app.message == "ac: no class around the selection", "%q", app.message)
	testing.expect(t, app.view == view && app.visual == vis)
	handle_event(app, Key.Escape)
	// In a method: the impl's body.
	cursor_on(app, "sum + 1")
	type_keys(app, "vic")
	testing.expect(t, strings.has_prefix(selected(app), "    fn total(&self)"))
	handle_event(app, Key.Escape)

	testing.expect(t, open_path(app, "calc.py"))
	app.mode = .Normal
	cursor_on(app, "tax=0.1")
	type_keys(app, "via")
	testing.expect(t, settle(app))
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	testing.expect_value(t, selected(app), "tax=0.1")
	testing.expectf(t, strings.has_prefix(app.message, "ia: an item of parameters, line 1"), "%q", app.message)
	type_keys(app, "aa")
	testing.expect_value(t, selected(app), "tax=0.1, ")
	handle_event(app, Key.Escape)
	cursor_on(app, "ndigits")
	type_keys(app, "vaa")
	testing.expect_value(t, selected(app), ", ndigits=2")
	testing.expectf(t, strings.has_prefix(app.message, "aa: an item of argument list with its comma"), "%q", app.message)
	handle_event(app, Key.Escape)
	// Nested: sum's argument, then round's.
	cursor_on(app, "items)")
	type_keys(app, "via")
	testing.expect_value(t, selected(app), "items")
	type_keys(app, "ia")
	testing.expect_value(t, selected(app), "sum(items) * (1 + tax)")
	// y copies it, as any selection.
	type_keys(app, "y")
	testing.expect_value(t, f.copied, "sum(items) * (1 + tax)")
	// Not in a list: the selection stays.
	cursor_on(app, "def total")
	type_keys(app, "v")
	view, vis = app.view, app.visual
	type_keys(app, "ia")
	testing.expectf(t, app.message == "ia: no list item around the selection", "%q", app.message)
	testing.expect(t, app.view == view && app.visual == vis)
	handle_event(app, Key.Escape)

	// JSON: arguments work in any grammar; classes need a textobjects query.
	testing.expect(t, open_path(app, "data.json"))
	app.mode = .Normal
	cursor_on(app, "2]")
	type_keys(app, "vaa")
	testing.expect(t, settle(app))
	testing.expect_value(t, selected(app), ", 2")
	handle_event(app, Key.Escape)
	type_keys(app, "vic")
	testing.expect(t, strings.has_prefix(app.message, "ic: no classes known for this file type"))
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	handle_event(app, Key.Escape)
	testing.expect(t, open_path(app, "notes.txt"))
	app.mode = .Normal
	type_keys(app, "via")
	testing.expectf(t, app.message == "ia: no syntax for this file type", "%q", app.message)
}

// viw / vaw by the word classes of w, b, and e, on text.
@(test)
test_word_range :: proc(t: ^testing.T) {
	pick :: proc(src: string, inner: bool) -> (string, syntax.Object_Result) {
		at := strings.index(src, "‸")
		s, _ := strings.replace(src, "‸", "", 1, context.temp_allocator)
		r, res := word_range(transmute([]u8)s, at, inner)
		return (s[r.start:r.end] if res == .Found else ""), res
	}
	Case :: struct {
		src:   string,
		inner: bool,
		want:  string,
	}
	cases := []Case {
		{"  foo_b‸ar, baz\n", true, "foo_bar"},
		{"  foo_b‸ar, baz\n", false, "foo_bar"}, // a comma after it; before it: the indentation
		{"let va‸lue = 1\n", false, "value "},
		{"a =‸= b\n", true, "=="},
		{"a  ‸ b\n", true, "   "},
		{"a  ‸ b\n", false, "   b"},
		{"x fo‸o", false, " foo"}, // no blank after: the one before
		{"ol‸á mundo\n", true, "olá"},
		{"fn naï‸ve()", true, "naïve"},
	}
	for c in cases {
		got, res := pick(c.src, c.inner)
		testing.expectf(t, res == .Found && got == c.want, "%q %s: got %v %q, want %q", c.src, "iw" if c.inner else "aw", res, got, c.want)
	}
	_, res := pick("a\n‸\nb\n", true)
	testing.expect_value(t, res, syntax.Object_Result.None) // an empty line
}

// Words, quotes, and brackets through the key handler: a word at once (no parse), a
// string and a block from the syntax, a file without a grammar by its text, the
// selection left as it was on a failure (no pair, an empty pair, <, a missing quote),
// and the selection used by S and Cmd-L as any other.
@(test)
test_select_word_quote_bracket_keys :: proc(t: ^testing.T) {
	f: Select_Fixture
	defer select_fixture_destroy(&f)
	if !select_fixture(t, &f) {
		return
	}
	app := &f.app
	parses := app.select.parses
	cursor_on(app, "ïve")
	type_keys(app, "viw")
	testing.expect_value(t, selected(app), "naïve")
	testing.expect_value(t, app.select.parses, parses) // no parse for a word
	type_keys(app, "aw")
	testing.expect_value(t, selected(app), " naïve") // ( after it: the blank before it
	handle_event(app, Key.Escape)

	cursor_on(app, "va 🙂")
	type_keys(app, "vi\"")
	testing.expect(t, settle(app))
	testing.expect_value(t, selected(app), "ça va 🙂")
	testing.expectf(t, strings.has_prefix(app.message, "i\": inside the \" \" string, line 14"), "%q", app.message)
	type_keys(app, "a\"")
	testing.expect_value(t, selected(app), "\"ça va 🙂\" ")
	handle_event(app, Key.Escape)
	// S surrounds it as any selection; one u undoes it.
	cursor_on(app, "va 🙂")
	type_keys(app, "vi\"S)")
	testing.expect(t, strings.contains(string(app.doc.text), "\"(ça va 🙂)\""))
	type_keys(app, "u")
	testing.expect_value(t, string(app.doc.text), RUST_SRC)

	// A block: its whole lines.
	cursor_on(app, "x * 2")
	type_keys(app, "vi{")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect_value(t, selected(app), "            x * 2\n")
	type_keys(app, "a)")
	testing.expect_value(t, selected(app), "(|x| {\n            x * 2\n        })")
	testing.expect(t, chat_selection_ready(app)) // what Cmd-L attaches
	handle_event(app, Key.Escape)

	// Failures leave the selection as it was.
	fails := []struct {
		at, keys, msg: string,
	} {
		{"iter()", "i(", "i(: nothing inside this ( ) pair"},
		{"struct", "i\"", "i\": no \" \" string around the selection"},
		{"Vec<", "i<", "i<: not a text object (f c a w \" ' ` ( [ { b B)"},
		{"struct", "i[", "i[: no [ ] pair around the selection"},
	}
	for c in fails {
		cursor_on(app, c.at)
		if c.at == "iter()" {
			app.view.cursor += len("iter(")
		}
		type_keys(app, "v")
		view, vis := app.view, app.visual
		type_keys(app, c.keys)
		testing.expect(t, settle(app))
		testing.expectf(t, app.message == c.msg, "%s: %q", c.keys, app.message)
		testing.expectf(t, app.view == view && app.visual == vis, "%s: the selection changed", c.keys)
		handle_event(app, Key.Escape)
	}

	// No grammar: by the text, at once.
	_ = os.write_entire_file(fmt.tprintf("%s/plain.txt", f.dir), "say (one (two) three) and \"q\"\n")
	testing.expect(t, open_path(app, "plain.txt"))
	app.mode = .Normal
	parses = app.select.parses
	cursor_on(app, "wo)")
	type_keys(app, "vi(")
	testing.expect_value(t, selected(app), "two")
	type_keys(app, "i(")
	testing.expect_value(t, selected(app), "one (two) three")
	handle_event(app, Key.Escape)
	cursor_on(app, "say")
	type_keys(app, "vi\"")
	testing.expect_value(t, selected(app), "q")
	testing.expect_value(t, app.select.parses, parses)
}

// Option-Up / Option-Down: from the cursor the smallest node, then each larger one (V
// once a node fills its lines, and on from the node, not its lines); Option-Down back the
// same way to the cursor as it was; from a selection back to that selection; a motion
// or an edit starts over.
@(test)
test_expand_selection :: proc(t: ^testing.T) {
	f: Select_Fixture
	defer select_fixture_destroy(&f)
	if !select_fixture(t, &f) {
		return
	}
	app := &f.app
	grow :: proc(app: ^App) -> string {
		handle_event(app, Key.Expand_Selection)
		settle(app)
		return selected(app)
	}
	cursor_on(app, "x * 2")
	start := app.view
	want := []string {
		"x",
		"            x * 2\n", // fills its line: V
		"{\n            x * 2\n        }",
		"|x| {\n            x * 2\n        }",
		"(|x| {\n            x * 2\n        })",
	}
	for w in want {
		testing.expect_value(t, grow(app), w)
	}
	testing.expectf(t, strings.has_prefix(app.message, "Option-Up: arguments, lines 7-9"), "%q", app.message)
	// On to the method: its whole lines (V), then past them.
	for i := 0; i < 20 && !strings.has_prefix(selected(app), "    fn total"); i += 1 {
		grow(app)
	}
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect(t, strings.has_prefix(grow(app), "{\n    fn total(&self) -> u32 {\n") && app.visual.kind == .Char) // the impl's body
	for i := 0; i < 20 && !strings.has_prefix(app.message, "Option-Up: nothing"); i += 1 {
		grow(app)
	}
	testing.expectf(t, app.message == "Option-Up: nothing larger to select", "%q", app.message)
	testing.expect(t, strings.has_prefix(selected(app), "impl Cart {"))
	// Back the same way.
	for i := 0; i < 20 && selected(app) != want[len(want) - 1]; i += 1 {
		handle_event(app, Key.Shrink_Selection)
	}
	for i := len(want) - 2; i >= 0; i -= 1 {
		handle_event(app, Key.Shrink_Selection)
		testing.expect_value(t, selected(app), want[i])
	}
	handle_event(app, Key.Shrink_Selection)
	testing.expect(t, app.visual.kind == .None && app.view == start) // where it started
	handle_event(app, Key.Shrink_Selection)
	testing.expectf(t, strings.has_prefix(app.message, "Option-Down: nothing to go back to"), "%q", app.message)

	// From a selection: back to that selection.
	cursor_on(app, "x * 2")
	type_keys(app, "vl")
	before, view := app.visual, app.view
	testing.expect_value(t, grow(app), "            x * 2\n")
	handle_event(app, Key.Shrink_Selection)
	testing.expect(t, app.visual == before && app.view == view)
	handle_event(app, Key.Escape)

	// A motion starts over: nothing to go back to.
	cursor_on(app, "x * 2")
	grow(app)
	grow(app)
	type_keys(app, "j")
	handle_event(app, Key.Shrink_Selection)
	testing.expectf(t, strings.has_prefix(app.message, "Option-Down: nothing to go back to"), "%q", app.message)
	handle_event(app, Key.Escape)
	// An edit too; Option-Up then reads the new text.
	cursor_on(app, "x * 2")
	grow(app)
	grow(app)
	type_keys(app, "x") // deletes "x * 2"
	handle_event(app, Key.Shrink_Selection)
	testing.expectf(t, strings.has_prefix(app.message, "Option-Down: nothing to go back to"), "%q", app.message)
	parses := app.select.parses
	testing.expect_value(t, grow(app), "{\n        }")
	testing.expect_value(t, app.select.parses, parses + 1)
	handle_event(app, Key.Escape)
	type_keys(app, "u")
	testing.expect_value(t, string(app.doc.text), RUST_SRC)
	// No grammar: a message, nothing selected.
	testing.expect(t, open_path(app, "notes.txt"))
	app.mode = .Normal
	handle_event(app, Key.Expand_Selection)
	testing.expectf(t, app.message == "Option-Up: no syntax for this file type" && app.visual.kind == .None, "%q", app.message)
}
