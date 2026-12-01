package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// / in the chat transcript (chat_search.odin), through the VIEW keys: the whole
// transcript is searched (rows off screen, hidden link targets), the view follows the
// typing while the cursor stays, Esc puts both back, Enter and n / N go from match to
// match (two links with the same label are two matches), labels jump, the positions stay
// on their text when a reply streams in or the width changes, and the message being
// typed is never read or changed.

@(private = "file")
CS_REPLY :: "Alpha opens the report.\n" +
	"filler one\nfiller two\nfiller three\nfiller four\nfiller five\nfiller six\nfiller seven\n" +
	"\n" +
	"| Name | Link |\n" +
	"|---|---|\n" +
	"| one | [same](https://example.com/a) |\n" +
	"| two | [same](https://example.com/b) |\n" +
	"\n" +
	"Alpha closes it. The words wrap across rows in the narrow pane here."

@(private = "file")
csk :: proc(app: ^App, keys: string) {
	for r in keys {
		chat_vim_key(app, r)
	}
}

@(private = "file")
cs_under :: proc(c: ^Chat) -> string {
	d := c.doc
	return string(d.text[c.tpos:line_end(d, line_of(d, c.tpos))])
}

@(private = "file")
cs_setup :: proc(t: ^testing.T, app: ^App) -> string {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-chat-search-*", context.allocator)
	testing.expect(t, err == nil)
	app_init_viewer(app, dir)
	c := &app.chat
	c.keys, c.root = true, app.root
	it := Chat_Item{kind = .Agent, who = strings.clone("Z", runtime.heap_allocator())}
	append(&it.text, ..transmute([]u8)string(CS_REPLY))
	append(&c.items, it)
	chat_build_doc(app)
	chat_wrap(c, 40)
	c.view_rows = 4 // most of the transcript is off screen
	chat_input_insert(c, "draft text")
	return dir
}

@(test)
test_chat_search_keys :: proc(t: ^testing.T) {
	app: App
	dir := cs_setup(t, &app)
	defer {
		app_destroy(&app)
		_ = os.remove_all(dir)
		delete(dir)
	}
	c := &app.chat
	text := string(c.doc.text)
	chat_normal_mode(c)
	csk(&app, "k")
	testing.expect(t, c.focus == .Transcript)
	csk(&app, "gg")
	start, scroll := c.tpos, c.scroll

	// Typing: the matches are marked, the view shows the next one, the cursor stays.
	csk(&app, "/example.com/")
	testing.expect(t, chat_search_typing(c))
	testing.expect_value(t, len(chat_search_hits(c)), 2) // both hidden targets
	testing.expect_value(t, c.tpos, start)
	row := chat_row_of(c, strings.index(text, "example.com/a"))
	testing.expect(t, row >= c.scroll && row < c.scroll + c.view_rows, fmt.tprint(row, c.scroll))
	testing.expect(t, c.scroll != scroll)
	testing.expect(t, strings.contains(chat_search_status(c), "2 matches"), chat_search_status(c))
	// Esc: the cursor and the view as before; no query kept.
	chat_vim_key(&app, Key.Escape)
	testing.expect(t, !chat_search_typing(c))
	testing.expect_value(t, c.tpos, start)
	testing.expect_value(t, c.scroll, scroll)
	testing.expect_value(t, c.search.query, "")

	// Enter: the first link's label (its target matched); n: the second link, though the
	// labels are the same; n again wraps to the first.
	csk(&app, "/example.com/")
	chat_vim_key(&app, Key.Enter)
	t1 := c.tables[0] if len(c.tables) > 0 else Md_Table{}
	testing.expect_value(t, len(c.tables), 1)
	la := md_table_link_at(&t1, c.tpos)
	testing.expect(t, la >= 0 && strings.has_prefix(cs_under(c), "same](https://example.com/a)"), cs_under(c))
	testing.expect(t, strings.contains(chat_link_hint(c), "https://example.com/a"), chat_link_hint(c))
	testing.expect(t, strings.contains(c.status, "1/2"), c.status)
	csk(&app, "n")
	lb := md_table_link_at(&c.tables[0], c.tpos)
	testing.expect(t, lb >= 0 && lb != la, fmt.tprint(la, lb))
	testing.expect(t, strings.contains(chat_link_hint(c), "https://example.com/b"), chat_link_hint(c))
	testing.expect(t, strings.contains(c.status, "2/2"), c.status)
	csk(&app, "n")
	testing.expect_value(t, md_table_link_at(&c.tables[0], c.tpos), la)
	testing.expect(t, strings.contains(c.status, "wrapped"), c.status)
	csk(&app, "N")
	testing.expect_value(t, md_table_link_at(&c.tables[0], c.tpos), lb)
	// Only the second target: the second link.
	csk(&app, "gg/com/b")
	chat_vim_key(&app, Key.Enter)
	testing.expect(t, strings.contains(chat_link_hint(c), "https://example.com/b"), chat_link_hint(c))
	// The label text is visible: matched as is, both labels.
	csk(&app, "gg/same")
	chat_vim_key(&app, Key.Enter)
	testing.expect(t, strings.has_prefix(cs_under(c), "same](https://example.com/a)"), cs_under(c))
	csk(&app, "n")
	testing.expect(t, strings.has_prefix(cs_under(c), "same](https://example.com/b)"), cs_under(c))

	// Prose off screen: Alpha's second line, at the end; the view follows.
	csk(&app, "gg/Alpha")
	chat_vim_key(&app, Key.Enter)
	testing.expect(t, strings.has_prefix(cs_under(c), "Alpha opens"), cs_under(c))
	csk(&app, "n")
	testing.expect(t, strings.has_prefix(cs_under(c), "Alpha closes"), cs_under(c))
	r := chat_trow(c)
	testing.expect(t, r >= c.scroll && r < c.scroll + c.view_rows)
	// The width changes: n still goes from the source text.
	chat_wrap(c, 24)
	csk(&app, "n")
	testing.expect(t, strings.has_prefix(cs_under(c), "Alpha opens"), cs_under(c))

	// Esc hides the marks first, then gives the keyboard away; n shows them again.
	chat_vim_key(&app, Key.Escape)
	testing.expect_value(t, len(chat_search_hits(c)), 0)
	testing.expect(t, c.keys)
	csk(&app, "n")
	testing.expect(t, len(chat_search_hits(c)) == 2 && strings.has_prefix(cs_under(c), "Alpha closes"), cs_under(c))

	// Backspace on the empty query ends the typing; a query with no match says so.
	csk(&app, "/")
	chat_vim_key(&app, Key.Backspace)
	testing.expect(t, !chat_search_typing(c))
	csk(&app, "/zzz")
	testing.expect(t, strings.contains(chat_search_status(c), "no match"))
	chat_vim_key(&app, Key.Enter)
	testing.expect(t, strings.contains(c.status, "pattern not found"), c.status)
	testing.expect(t, strings.has_prefix(cs_under(c), "Alpha closes"))

	// The message being typed was never read or changed; the transcript neither.
	testing.expect_value(t, string(c.input[:]), "draft text")
	testing.expect_value(t, string(c.doc.text), text)
}

@(test)
test_chat_search_labels_and_stream :: proc(t: ^testing.T) {
	app: App
	dir := cs_setup(t, &app)
	defer {
		app_destroy(&app)
		_ = os.remove_all(dir)
		delete(dir)
	}
	c := &app.chat
	c.view_rows = 40 // everything on screen
	chat_normal_mode(c)
	csk(&app, "kgg")
	csk(&app, "/filler")
	labels := chat_search_labels(c)
	testing.expect_value(t, len(labels), 7)
	// A label is never a character that follows a match (" " here), nor what extends
	// the query: the letters are free.
	for l in labels {
		testing.expect(t, l.ch != ' ')
	}
	// The third filler's label goes there and keeps the query.
	target := strings.index(string(c.doc.text), "filler three")
	ch: rune
	for l in labels {
		if l.pos == target {
			ch = l.ch
		}
	}
	testing.expect(t, ch != 0)
	chat_vim_key(&app, ch)
	testing.expect(t, !chat_search_typing(c))
	testing.expect(t, strings.has_prefix(cs_under(c), "filler three"), cs_under(c))
	testing.expect_value(t, c.search.query, "filler")
	csk(&app, "n")
	testing.expect(t, strings.has_prefix(cs_under(c), "filler four"), cs_under(c))

	// A reply streams in while / is typed: Esc puts the cursor back on its text.
	csk(&app, "/Alpha")
	before := cs_under(c)
	inject_at(&c.items[0].text, 0, ..transmute([]u8)string("New first line.\n"))
	chat_build_doc(&app)
	chat_wrap(c, 40)
	testing.expect_value(t, len(chat_search_hits(c)), 2) // found again in the new text
	chat_vim_key(&app, Key.Escape)
	testing.expect_value(t, cs_under(c), before)
	// And after it: n goes on from the match the cursor is on.
	csk(&app, "n")
	testing.expect(t, strings.has_prefix(cs_under(c), "filler five"), cs_under(c))
}
