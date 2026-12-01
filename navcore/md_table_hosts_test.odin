package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// One table renderer for both hosts (md_table.odin): the chat transcript and a Markdown
// file in the code reader lay out the same Markdown at the same width alike, cell for
// cell (the reader at the table's natural width: it does not wrap lines). In
// the transcript, the VIEW keys move over what the table draws (hidden pipes, blanks, and
// link targets are skipped), copy gives the Markdown source, and Enter opens a link (a
// project file, an http or https address through app.open_url, never another scheme);
// the link's target shows while the cursor is on it. A narrow pane shows the table as
// text; a streamed row joins the table and the cursor stays on its text. The reader's
// own keys are in md_reader_test.odin.

@(private = "file")
HT_TABLE :: "| Area | Owner | Notes |\n" +
	"|:-----|:-----:|------:|\n" +
	"| `cache \\| store` | **Ana** | see [design notes](docs/design.md) |\n" +
	"| Sync | Bo | read [the guide](https://example.com/guide) first |\n" +
	"| Mail | Cy | [write](mailto:team@example.com) |"

@(private = "file")
HT_TEXT :: "Intro line.\n\n" + HT_TABLE + "\n\nAfter the table."

@(private = "file", thread_local)
ht_copied: string

@(private = "file", thread_local)
ht_opened: string

@(private = "file")
ht_setup :: proc(t: ^testing.T, app: ^App) -> (dir: string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	err: os.Error
	dir, err = os.make_directory_temp(tmp, "zdit-md-table-*", context.allocator)
	testing.expect(t, err == nil)
	_ = os.make_directory_all(fmt.tprintf("%s/docs", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/docs/design.md", dir), "# Design\n")
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), HT_TEXT + "\n")
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), "fn main() {}\n")
	app_init_viewer(app, dir)
	app.copy = proc(text: string) -> bool {
		ht_copied = strings.clone(text, context.temp_allocator)
		return true
	}
	app.open_url = proc(url: string) -> bool {
		ht_opened = strings.clone(url, context.temp_allocator)
		return true
	}
	ht_copied, ht_opened = "", ""
	c := &app.chat
	c.keys, c.root = true, app.root
	it := Chat_Item{kind = .Agent, who = strings.clone("Z", runtime.heap_allocator())}
	append(&it.text, ..transmute([]u8)string(HT_TEXT))
	append(&c.items, it)
	chat_build_doc(app)
	return
}

@(test)
test_md_table_same_layout_both_hosts :: proc(t: ^testing.T) {
	app: App
	dir := ht_setup(t, &app)
	defer {
		app_destroy(&app)
		_ = os.remove_all(dir)
		delete(dir)
	}
	testing.expect(t, open_path(&app, "notes.md"))
	app.mode = .Normal
	set_viewport(&app, 40, 120, 10)
	fd := app.doc
	first, last, found := md_table_lines_at(fd, line_of(fd, strings.index(string(fd.text), "Sync")))
	testing.expect(t, found)
	c := &app.chat
	same :: proc(t: ^testing.T, a, b: ^Md_Table, what: string) {
		a0, b0 := a.lines[0][0], b.lines[0][0]
		testing.expectf(t, a.width == b.width && len(a.rows) == len(b.rows) && len(a.glyphs) == len(b.glyphs), "%s: %d/%d wide, %d/%d rows", what, a.width, b.width, len(a.rows), len(b.rows))
		if len(a.glyphs) != len(b.glyphs) {
			return
		}
		for g, i in a.glyphs {
			h := b.glyphs[i]
			ap := g.pos - a0 if g.pos >= 0 else -1
			bp := h.pos - b0 if h.pos >= 0 else -1
			if g.ch != h.ch || g.col != h.col || g.row != h.row || g.style != h.style || g.link != h.link || ap != bp {
				testing.expectf(t, false, "%s, glyph %d: %v / %v", what, i, g, h)
				return
			}
		}
		testing.expect_value(t, len(a.links), len(b.links))
	}
	// Any width: the chat's layout is the shared one of the same Markdown in the file.
	for width in ([]int{80, 40, 30, 21}) {
		chat_wrap(c, width)
		testing.expectf(t, len(c.tables) == 1, "width %d: %d tables in the transcript", width, len(c.tables))
		if len(c.tables) != 1 {
			continue
		}
		b, ok := md_table_layout(fd, first, last, width, context.temp_allocator)
		testing.expect(t, ok)
		same(t, &c.tables[0], &b, fmt.tprintf("width %d", width))
	}
	// The reader draws the table in place at its natural width: as the chat at a width
	// that holds it.
	rt, _, drawn := md_reader_line(&app, first)
	testing.expect(t, drawn)
	chat_wrap(c, 80)
	if drawn && len(c.tables) == 1 {
		testing.expect(t, rt.width <= 80)
		same(t, &c.tables[0], rt, "reader")
	}
	// Too narrow for three columns: text in the transcript.
	chat_wrap(c, 14)
	testing.expect_value(t, len(c.tables), 0)
	for r in c.row_table {
		testing.expect_value(t, r[0], -1)
	}
}

@(private = "file")
htk :: proc(app: ^App, keys: string) {
	for r in keys {
		chat_vim_key(app, r)
	}
}

@(private = "file")
ht_under :: proc(c: ^Chat) -> string {
	d := c.doc
	return string(d.text[c.tpos:line_end(d, line_of(d, c.tpos))])
}

@(test)
test_chat_table_view :: proc(t: ^testing.T) {
	app: App
	dir := ht_setup(t, &app)
	defer {
		app_destroy(&app)
		_ = os.remove_all(dir)
		delete(dir)
	}
	c := &app.chat
	chat_wrap(c, 60)
	c.view_rows = 40
	testing.expect_value(t, len(c.tables), 1)
	chat_normal_mode(c)
	htk(&app, "k")
	testing.expect(t, c.focus == .Transcript)
	text := string(c.doc.text)
	c.tpos = strings.index(text, "Area")
	htk(&app, "jj") // over the rule to the first row: its first character (in the code span)
	testing.expect(t, strings.has_prefix(ht_under(c), "cache"), ht_under(c))
	htk(&app, "0") // the hidden pipe and backtick: the first character drawn
	testing.expect(t, strings.has_prefix(ht_under(c), "cache"), ht_under(c))
	c.tpos = strings.index(text, "store")
	htk(&app, "4l")
	testing.expect(t, strings.has_prefix(ht_under(c), "e`"), ht_under(c))
	htk(&app, "l") // the backtick and blank are hidden: the │ (its pipe)
	testing.expect(t, strings.has_prefix(ht_under(c), "| **Ana"), ht_under(c))
	htk(&app, "l") // the blank and ** are hidden: the name
	testing.expect(t, strings.has_prefix(ht_under(c), "Ana**"), ht_under(c))
	htk(&app, "h")
	testing.expect(t, strings.has_prefix(ht_under(c), "| **Ana"), ht_under(c))
	htk(&app, "$") // the outer pipe and the link's target are hidden: the label's end
	testing.expect(t, strings.has_prefix(ht_under(c), "s](docs/design.md)"), ht_under(c))
	// On a link: its target in the hint, from the label or a hidden byte of it.
	testing.expect(t, strings.contains(chat_link_hint(c), "docs/design.md"), chat_link_hint(c))
	// Each row on screen shows the cursor once; j and k keep the column.
	row := chat_trow(c)
	tb, k, is_table := chat_row_table(c, row)
	testing.expect(t, is_table && tb.rows[k].kind == .Body)
	htk(&app, "j")
	testing.expect_value(t, chat_trow(c), row + 1)
	testing.expect(t, line_of(c.doc, c.tpos) == line_of(c.doc, strings.index(text, "Sync")), ht_under(c))

	// Copy gives the Markdown source: V y the whole row, v over two cells.
	c.tpos = strings.index(text, "Sync")
	htk(&app, "Vy")
	testing.expect_value(t, strings.trim_right(ht_copied, "\n"), "| Sync | Bo | read [the guide](https://example.com/guide) first |")
	c.tpos = strings.index(text, "Bo |")
	htk(&app, "v")
	c.tpos = strings.index(text, "guide](") + 4
	htk(&app, "y")
	testing.expect_value(t, ht_copied, "Bo | read [the guide")

	// Enter on a web link: the stub opener gets it; the hint names it while there.
	c.tpos = strings.index(text, "the guide")
	testing.expect(t, strings.contains(chat_link_hint(c), "https://example.com/guide"))
	chat_vim_key(&app, Key.Enter)
	testing.expect_value(t, ht_opened, "https://example.com/guide")
	// Another scheme is never opened.
	ht_opened = ""
	c.tpos = strings.index(text, "write")
	chat_vim_key(&app, Key.Enter)
	testing.expect_value(t, ht_opened, "")
	testing.expect(t, strings.contains(c.status, "not opened"), c.status)
	// A project file opens in the code.
	c.tpos = strings.index(text, "design notes")
	chat_vim_key(&app, Key.Enter)
	testing.expect(t, app.doc != nil && app.doc.path == "docs/design.md")
	testing.expect_value(t, string(c.doc.text), text) // nothing changed the transcript

	// The reply streams on: a new row joins the table; the cursor stays on its text.
	c.keys, c.focus, c.vim = true, .Transcript, .Normal
	clear(&c.items[0].text)
	append(&c.items[0].text, ..transmute([]u8)string("Intro line.\n\n" + HT_TABLE))
	chat_build_doc(&app)
	chat_wrap(c, 60)
	c.tpos = strings.index(string(c.doc.text), "Bo |")
	append(&c.items[0].text, ..transmute([]u8)string("\n| Docs | Di | `x` |"))
	before_rows := len(c.tables[0].rows)
	chat_build_doc(&app)
	chat_wrap(c, 60)
	testing.expect_value(t, len(c.tables), 1)
	testing.expect_value(t, len(c.tables[0].rows), before_rows + 1)
	testing.expect(t, strings.has_prefix(ht_under(c), "Bo |"), ht_under(c))
}

// The same Markdown through both hosts, with each host's own keys: the chat transcript
// (VIEW) and the code reader. / to a match in a hidden link target, n to the next link,
// 0 and $ on a table row, and j to the row below land on the same source byte (counted
// from the table's start) in both.
@(test)
test_md_table_hosts_same_behavior :: proc(t: ^testing.T) {
	app: App
	dir := ht_setup(t, &app)
	defer {
		app_destroy(&app)
		_ = os.remove_all(dir)
		delete(dir)
	}
	c := &app.chat
	chat_wrap(c, 80)
	c.view_rows = 40
	chat_normal_mode(c)
	htk(&app, "k")
	testing.expect(t, open_path(&app, "notes.md"))
	app.mode = .Normal
	set_viewport(&app, 40, 120, 10)
	c0 := strings.index(string(c.doc.text), "| Area")
	r0 := strings.index(string(app.doc.text), "| Area")
	Step :: struct {
		keys:  string,
		enter: bool, // then Enter (a / query)
	}
	steps := []Step{{"/example.com", true}, {"n", false}, {"N", false}, {"0", false}, {"$", false}, {"0j", false}, {"$k", false}, {"/Bo", true}}
	app.view.cursor = r0
	c.tpos = c0
	for s, i in steps {
		for r in s.keys {
			chat_vim_key(&app, r)
			handle_event(&app, r)
		}
		if s.enter {
			chat_vim_key(&app, Key.Enter)
			handle_event(&app, Key.Enter)
		}
		cr, rr := c.tpos - c0, app.view.cursor - r0
		testing.expectf(t, cr == rr, "step %d (%s): transcript at %q, code at %q", i, s.keys, string(c.doc.text[c.tpos:][:min(12, len(c.doc.text) - c.tpos)]), string(app.doc.text[app.view.cursor:][:min(12, len(app.doc.text) - app.view.cursor)]))
	}
}
