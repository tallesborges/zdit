package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// One table renderer for both hosts (md_table.odin): the chat transcript and the table
// preview (Space t) lay out the same Markdown at the same width alike, cell for cell. In
// the transcript, the VIEW keys move over what the table draws (hidden pipes, blanks, and
// link targets are skipped), copy gives the Markdown source, and Enter opens a link (a
// project file, an http or https address through app.open_url, never another scheme);
// the link's target shows while the cursor is on it. A narrow pane shows the table as
// text; a streamed row joins the table and the cursor stays on its text. In the code,
// Space t shows the table under the cursor without touching the file or the cursor;
// a / match in a hidden target puts the cursor there and the panel names that target.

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
	app.view.cursor = strings.index(string(app.doc.text), "Sync")
	handle_event(&app, ' ')
	handle_event(&app, 't')
	testing.expect(t, table_preview_on(&app), app.message)
	c := &app.chat
	for width in ([]int{80, 40, 30, 21}) {
		chat_wrap(c, width)
		testing.expectf(t, len(c.tables) == 1, "width %d: %d tables in the transcript", width, len(c.tables))
		if len(c.tables) != 1 {
			continue
		}
		a := &c.tables[0]
		b, ok := table_preview_layout(&app, width, context.temp_allocator)
		testing.expect(t, ok)
		// The same rows and cells; bytes the same distance from each table's start.
		a0, b0 := a.lines[0][0], b.lines[0][0]
		testing.expect_value(t, a.width, b.width)
		testing.expect_value(t, len(a.rows), len(b.rows))
		testing.expect_value(t, len(a.glyphs), len(b.glyphs))
		same := len(a.glyphs) == len(b.glyphs)
		for g, i in a.glyphs {
			if !same {
				break
			}
			h := b.glyphs[i]
			ap := g.pos - a0 if g.pos >= 0 else -1
			bp := h.pos - b0 if h.pos >= 0 else -1
			if g.ch != h.ch || g.col != h.col || g.row != h.row || g.style != h.style || g.link != h.link || ap != bp {
				testing.expectf(t, false, "width %d, glyph %d: %v / %v", width, i, g, h)
				same = false
			}
		}
		testing.expect_value(t, len(a.links), len(b.links))
	}
	// Too narrow for three columns: text in the transcript, no layout in the preview.
	chat_wrap(c, 14)
	testing.expect_value(t, len(c.tables), 0)
	_, ok := table_preview_layout(&app, 14, context.temp_allocator)
	testing.expect(t, !ok)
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

@(test)
test_table_preview_keys :: proc(t: ^testing.T) {
	app: App
	dir := ht_setup(t, &app)
	defer {
		app_destroy(&app)
		_ = os.remove_all(dir)
		delete(dir)
	}
	// Another file type: a message, nothing shown.
	testing.expect(t, open_path(&app, "main.rs"))
	app.mode = .Normal
	set_viewport(&app, 40, 120, 10)
	handle_event(&app, ' ')
	handle_event(&app, 't')
	testing.expect(t, !table_preview_on(&app))
	testing.expect(t, strings.contains(app.message, "Markdown"), app.message)
	// Not in a table: a message.
	testing.expect(t, open_path(&app, "notes.md"))
	app.mode = .Normal
	handle_event(&app, ' ')
	handle_event(&app, 't')
	testing.expect(t, !table_preview_on(&app))
	testing.expect(t, strings.contains(app.message, "no Markdown table"), app.message)
	// In the table: on; the file and the cursor stay.
	text := strings.clone(string(app.doc.text), context.temp_allocator)
	at := strings.index(text, "Sync")
	app.view.cursor = at
	handle_event(&app, ' ')
	handle_event(&app, 't')
	testing.expect(t, table_preview_on(&app), app.message)
	testing.expect_value(t, app.view.cursor, at)
	tb, ok := table_preview_layout(&app, 80, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect(t, strings.has_prefix(table_preview_title(&app, &tb), "table preview"))

	// / finds text in a hidden link target: the cursor goes there (the source), the panel
	// shows it on the label and names the target in its title.
	handle_event(&app, '/')
	for r in "com/guide" {
		handle_event(&app, r)
	}
	handle_event(&app, Key.Enter)
	pos := app.view.cursor
	testing.expect_value(t, pos, strings.index(text, "com/guide"))
	testing.expect(t, table_preview_on(&app))
	tb, ok = table_preview_layout(&app, 80, context.temp_allocator)
	shown := md_table_show(&tb, pos, 1)
	testing.expect(t, strings.has_prefix(text[shown:], " first"), text[shown:]) // the next character drawn
	back := md_table_show(&tb, pos, -1)
	testing.expect_value(t, md_table_link_at(&tb, back), md_table_link_at(&tb, pos))
	testing.expect(t, strings.contains(table_preview_title(&app, &tb), "https://example.com/guide"), table_preview_title(&app, &tb))
	hits := search_hits_in(&app, tb.lines[0][0], tb.lines[len(tb.lines) - 1][1])
	testing.expect_value(t, len(hits), 1)
	marked := 0
	for g in tb.glyphs {
		if md_glyph_marked(&tb, g, hits) {
			marked += 1
			testing.expect_value(t, g.link, md_table_link_at(&tb, pos))
		}
	}
	testing.expect_value(t, marked, len("the guide"))
	// Enter opens the link at the cursor with the stub; the file stays as it was.
	handle_event(&app, Key.Enter)
	testing.expect_value(t, ht_opened, "https://example.com/guide")
	testing.expect_value(t, string(app.doc.text), text)

	// Esc hides it; the cursor stays.
	handle_event(&app, Key.Escape) // the search highlights stay: the panel goes first
	testing.expect(t, !table_preview_on(&app))
	testing.expect_value(t, app.view.cursor, pos)
	// Space t again, then out of the table: it goes.
	handle_event(&app, ' ')
	handle_event(&app, 't')
	testing.expect(t, table_preview_on(&app), app.message)
	handle_event(&app, 'G')
	testing.expect(t, !table_preview_on(&app))

	// Enter on a relative link in the source opens the file.
	app.view.cursor = strings.index(text, "design notes")
	handle_event(&app, Key.Enter)
	testing.expect(t, app.doc.path == "docs/design.md", app.message)
}
