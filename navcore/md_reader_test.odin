package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Markdown tables drawn in place in the code reader (md_reader.odin), through the keys:
// every table of the file is drawn (one row a line), a table with too many cells stays
// source; the cursor moves over what is drawn and does not switch layouts; j and k keep
// the cell's column; Insert mode shows the table's source and Esc draws it again; Space t
// switches only the current table; edits, undo, and a change of width keep it coherent;
// / finds text in a hidden link target and n goes on to the next link with the same
// label; V y copies the source; Enter opens a link (stub).

@(private = "file")
MR_TEXT :: "# Notes\n" +
	"\n" +
	"| Key | Value |\n" +
	"|:----|:------|\n" +
	"| alpha | `a \\| b` |\n" +
	"| beta | [same](https://example.com/one) |\n" +
	"| gamma | [same](https://example.com/two) |\n" +
	"\n" +
	"Text between.\n" +
	"\n" +
	"| Name | Owner |\n" +
	"|---|---|\n" +
	"| sync | **Bo** |\n" +
	"\n" +
	"| A | B |\n" +
	"|---|---|\n" +
	"| 1 | 2 | 3 |\n"

@(private = "file", thread_local)
mr_opened: string

@(private = "file", thread_local)
mr_copied: string

@(private = "file")
mrk :: proc(app: ^App, keys: string) {
	for r in keys {
		handle_event(app, r)
	}
}

@(private = "file")
mr_under :: proc(app: ^App) -> string {
	d := app.doc
	return string(d.text[app.view.cursor:line_end(d, line_of(d, app.view.cursor))])
}

@(private = "file")
mr_line :: proc(app: ^App, s: string) -> int {
	return line_of(app.doc, strings.index(string(app.doc.text), s))
}

@(test)
test_md_reader_tables :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-md-reader-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), MR_TEXT)
	app: App
	app_init_viewer(&app, dir)
	defer app_destroy(&app)
	app.open_url = proc(url: string) -> bool {
		mr_opened = strings.clone(url, context.temp_allocator)
		return true
	}
	app.copy = proc(text: string) -> bool {
		mr_copied = strings.clone(text, context.temp_allocator)
		return true
	}
	mr_opened, mr_copied = "", ""
	testing.expect(t, open_path(&app, "notes.md"))
	app.mode = .Normal
	set_viewport(&app, 40, 120, 10)

	// Every table is drawn, but the one with a row of three cells under two.
	alpha, sync, extra := mr_line(&app, "| alpha"), mr_line(&app, "| sync"), mr_line(&app, "| 1 | 2")
	_, _, a_drawn := md_reader_line(&app, alpha)
	_, _, s_drawn := md_reader_line(&app, sync)
	_, _, x_drawn := md_reader_line(&app, extra)
	testing.expect(t, a_drawn && s_drawn && !x_drawn)
	_, _, prose := md_reader_line(&app, mr_line(&app, "Text between"))
	testing.expect(t, !prose)
	testing.expect_value(t, len(app.md.ranges), 3)
	born := app.md.born

	// Motions land on what is drawn: 0 skips the pipe and the blank; l over a cell's end
	// goes to the next cell's first character; the code span's backtick is hidden.
	app.view.cursor = line_start(app.doc, alpha)
	mrk(&app, "0")
	testing.expect(t, strings.has_prefix(mr_under(&app), "alpha"), mr_under(&app))
	mrk(&app, "4l")
	testing.expect(t, strings.has_prefix(mr_under(&app), "a |"), mr_under(&app))
	mrk(&app, "l") // the blank is hidden: the │ (the pipe's byte)
	testing.expect(t, strings.has_prefix(mr_under(&app), "| `a"), mr_under(&app))
	mrk(&app, "l") // the blank and the backtick are hidden
	testing.expect(t, strings.has_prefix(mr_under(&app), "a \\|"), mr_under(&app))
	// j keeps the column on screen: from "a" of the code span to the link's label below.
	col := reader_col(&app, app.view.cursor)
	mrk(&app, "j")
	testing.expect_value(t, reader_col(&app, app.view.cursor), col)
	testing.expect(t, strings.has_prefix(mr_under(&app), "same](https://example.com/one)"), mr_under(&app))
	testing.expect(t, strings.contains(reader_link_hint(&app), "https://example.com/one"), reader_link_hint(&app))
	_, _, still := md_reader_line(&app, alpha)
	testing.expect(t, still) // moving never switches the layout
	mrk(&app, "$")
	testing.expect(t, strings.has_prefix(mr_under(&app), "e](https://example.com/one)"), mr_under(&app))

	// Enter opens the link (the stub); V y copies the source line.
	handle_event(&app, Key.Enter)
	testing.expect_value(t, mr_opened, "https://example.com/one")
	mrk(&app, "Vy")
	testing.expect_value(t, strings.trim_right(mr_copied, "\n"), "| beta | [same](https://example.com/one) |")

	// / in a hidden target: the cursor on that link's label; n: the next link with the
	// same label (not the same match again); n wraps.
	app.view.cursor = 0
	mrk(&app, "/example.com/")
	handle_event(&app, Key.Enter)
	testing.expect(t, strings.has_prefix(mr_under(&app), "same](https://example.com/one)"), mr_under(&app))
	mrk(&app, "n")
	testing.expect(t, strings.has_prefix(mr_under(&app), "same](https://example.com/two)"), mr_under(&app))
	mrk(&app, "n")
	testing.expect(t, strings.has_prefix(mr_under(&app), "same](https://example.com/one)"), mr_under(&app))
	testing.expect(t, strings.contains(app.message, "wrapped"), app.message)
	mrk(&app, "N")
	testing.expect(t, strings.has_prefix(mr_under(&app), "same](https://example.com/two)"), mr_under(&app))

	// Insert mode shows this table's source; the others stay drawn. Esc draws it again.
	app.view.cursor = strings.index(string(app.doc.text), "sync") + 3
	mrk(&app, "a")
	testing.expect(t, app.edit.insert)
	_, _, s_drawn = md_reader_line(&app, sync)
	_, _, a_drawn = md_reader_line(&app, alpha)
	testing.expect(t, !s_drawn && a_drawn)
	mrk(&app, "ed")
	handle_event(&app, Key.Escape)
	testing.expect(t, !app.edit.insert)
	testing.expect(t, strings.contains(string(app.doc.text), "| synced | **Bo** |"))
	_, _, s_drawn = md_reader_line(&app, sync)
	testing.expect(t, s_drawn)
	testing.expect(t, app.md.born != born) // laid out again for the new text
	// The edit's cell is wider now: the layout follows; u undoes it.
	st, _, _ := md_reader_line(&app, sync)
	testing.expect_value(t, st.widths[0], len("synced"))
	mrk(&app, "u")
	testing.expect(t, strings.contains(string(app.doc.text), "| sync | **Bo** |"))
	st, _, _ = md_reader_line(&app, sync)
	testing.expect_value(t, st.widths[0], len("Name"))
	// x in Normal mode on a drawn cell deletes the character drawn there.
	app.view.cursor = strings.index(string(app.doc.text), "Bo**")
	mrk(&app, "x")
	testing.expect(t, strings.contains(string(app.doc.text), "| sync | **o** |"), string(app.doc.text))
	mrk(&app, "u")

	// Space t: this table's source only; again: cells.
	app.view.cursor = strings.index(string(app.doc.text), "sync")
	mrk(&app, " t")
	_, _, s_drawn = md_reader_line(&app, sync)
	_, _, a_drawn = md_reader_line(&app, alpha)
	testing.expect(t, !s_drawn && a_drawn)
	// The source stays switched across an edit elsewhere (positions follow the text).
	app.view.cursor = 0
	mrk(&app, "A!")
	handle_event(&app, Key.Escape)
	_, _, s_drawn = md_reader_line(&app, sync)
	testing.expect(t, !s_drawn)
	mrk(&app, "u")
	app.view.cursor = strings.index(string(app.doc.text), "sync")
	mrk(&app, " t")
	_, _, s_drawn = md_reader_line(&app, sync)
	testing.expect(t, s_drawn)
	// Space t on the table shown as source: says why.
	app.view.cursor = strings.index(string(app.doc.text), "| 1 |")
	mrk(&app, " t")
	testing.expect(t, strings.contains(app.message, "more cells"), app.message)

	// A narrow window: the layout stays (no wrapping in the reader); the view scrolls
	// sideways to keep the cursor's cell in view.
	at := strings.index(string(app.doc.text), "same](https://example.com/two)")
	app.view.cursor = at
	app.view.want_col = reader_col(&app, at)
	set_viewport(&app, 40, 12, 10)
	ensure_visible(&app, false)
	gt, _, _ := md_reader_line(&app, mr_line(&app, "| gamma"))
	testing.expect_value(t, gt.widths[0], len("gamma"))
	c := reader_col(&app, app.view.cursor)
	testing.expect(t, c >= app.view.left && c < app.view.left + app.cols, fmt.tprint(c, app.view.left))
	testing.expect_value(t, app.view.cursor, at)
	// The file on disk is as it was: nothing was saved.
	disk, _ := os.read_entire_file(fmt.tprintf("%s/notes.md", dir), context.temp_allocator)
	testing.expect_value(t, string(disk), MR_TEXT)
}
