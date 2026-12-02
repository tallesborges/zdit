package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Folds in the reader (fold.odin), through the keys: za zo zc zM zR on a Rust file's
// declarations (nested), j / k and the scroll keys over a closed fold, a search and a
// line number into hidden lines (their folds open), a selection over a fold, another
// file and back, a change on disk, a Markdown file's sections, and a file type without
// folds.

@(private = "file")
FOLD_RS :: `mod net {
    pub struct Conn {
        fd: i32,
    }

    impl Conn {
        fn open() -> Conn {
            Conn { fd: 1 }
        }

        fn close(&self) {
            let x = 1;
            println!("{}", x);
        }
    }
}

fn main() {
    let needle = 42;
    println!("{}", needle);
}
`

@(private = "file")
fold_keys :: proc(t: ^testing.T, app: ^App, keys: string, loc := #caller_location) {
	for r in keys {
		handle_event(app, r)
	}
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if app.review.pending == .None && app.review.job == nil {
			return
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, false, "the outline did not come", loc = loc)
}

@(private = "file")
cur_line :: proc(app: ^App) -> int {
	return line_of(app.doc, app.view.cursor) + 1
}

@(private = "file")
goto_line :: proc(app: ^App, line: int) {
	app.view.cursor = first_non_blank(app.doc, line - 1)
	app.view.want_col = visual_col(app.doc, app.view.cursor)
}

@(test)
test_folds :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zfold-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/net.rs", dir), FOLD_RS)
	_ = os.write_entire_file(fmt.tprintf("%s/notes.md", dir), "# Notes\nintro\n\n## Part\nmore\n\n# End\nlast\n")
	_ = os.write_entire_file(fmt.tprintf("%s/plain.txt", dir), "a\nb\nc\n")
	app: App
	app_init_viewer(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 40, 100, 10)
	testing.expect(t, open_path(&app, "net.rs"))
	app.mode = .Normal
	d := app.doc

	// zc on `fn close`: its body hides; the cursor stays on its first line.
	goto_line(&app, 11)
	fold_keys(t, &app, "zc")
	testing.expect_value(t, fold_summary(app.doc), `["11-14"]`)
	testing.expect_value(t, cur_line(&app), 11)
	testing.expect_value(t, fold_hidden_below(d, 10), 3)
	// j and k step over it; 2j counts it as one line.
	fold_keys(t, &app, "j")
	testing.expect_value(t, cur_line(&app), 15)
	fold_keys(t, &app, "k")
	testing.expect_value(t, cur_line(&app), 11)
	fold_keys(t, &app, "k2j")
	testing.expect_value(t, cur_line(&app), 15)
	// za opens it, za closes it again.
	goto_line(&app, 11)
	fold_keys(t, &app, "za")
	testing.expect_value(t, fold_summary(app.doc), `[]`)
	fold_keys(t, &app, "za")
	testing.expect_value(t, fold_summary(app.doc), `["11-14"]`)
	// zc on a closed fold's line closes the fold around it (impl); the cursor goes to
	// its first line. zo opens only that one: `fn close` stays closed.
	fold_keys(t, &app, "zc")
	testing.expect_value(t, fold_summary(app.doc), `["11-14", "6-15"]`)
	testing.expect_value(t, cur_line(&app), 6)
	fold_keys(t, &app, "zo")
	testing.expect_value(t, fold_summary(app.doc), `["11-14"]`)
	// zo where nothing is closed says so.
	goto_line(&app, 2)
	fold_keys(t, &app, "zo")
	testing.expect(t, strings.contains(app.message, "no closed fold"), app.message)

	// zM: every fold; the file shows `mod net`, an empty line, and `fn main`.
	fold_keys(t, &app, "zM")
	testing.expect_value(t, fold_summary(app.doc), `["1-16", "2-4", "6-15", "7-9", "11-14", "18-21"]`)
	testing.expect_value(t, cur_line(&app), 1)
	testing.expect_value(t, fold_shown_count(d), 3)
	fold_keys(t, &app, "j")
	testing.expect_value(t, cur_line(&app), 17)
	fold_keys(t, &app, "j")
	testing.expect_value(t, cur_line(&app), 18)
	fold_keys(t, &app, "j") // the last shown line
	testing.expect_value(t, cur_line(&app), 18)
	// The reader's rows: a closed fold is one row; the top is a shown line.
	app.view.top = 0
	testing.expect_value(t, reader_line_at(&app, 1), 16)
	testing.expect_value(t, reader_line_at(&app, 2), 17)
	total, top := reader_rows(&app)
	testing.expect(t, total == 3 && top == 0)
	// Scrolling counts shown lines: Ctrl-D in a 2-row reader moves the top by one
	// shown line (half a page), over the closed fold.
	set_viewport(&app, 2, 100, 10)
	goto_line(&app, 1)
	app.view.top = 0
	handle_event(&app, Key.Ctrl_D)
	testing.expect_value(t, app.view.top, 16)
	testing.expect_value(t, cur_line(&app), 17)
	handle_event(&app, Key.Ctrl_U)
	testing.expect(t, app.view.top == 0 && cur_line(&app) == 1)
	set_viewport(&app, 40, 100, 10)

	// A search into hidden lines opens the folds that hide the match, no others.
	goto_line(&app, 1)
	handle_event(&app, '/')
	for r in "needle" {
		handle_event(&app, r)
	}
	handle_event(&app, Key.Enter)
	testing.expect_value(t, cur_line(&app), 19)
	testing.expect_value(t, fold_summary(app.doc), `["1-16", "2-4", "6-15", "7-9", "11-14"]`)
	// A line number in a hidden line opens its folds: the inner ones stay closed.
	fold_keys(t, &app, "5G")
	testing.expect_value(t, cur_line(&app), 5)
	testing.expect_value(t, fold_summary(app.doc), `["2-4", "6-15", "7-9", "11-14"]`)
	// A selection over a closed fold keeps the hidden lines: copy has them.
	goto_line(&app, 6)
	handle_event(&app, 'V')
	fold_keys(t, &app, "j")
	testing.expect_value(t, cur_line(&app), 16)
	buf := strings.builder_make(context.temp_allocator)
	sel, _ := visual_text(&app, &buf)
	testing.expect(t, strings.contains(sel, "let x = 1;") && strings.has_prefix(sel, "    impl Conn {"), sel)
	handle_event(&app, Key.Escape)

	// Another file and back: the folds stay with the file.
	testing.expect(t, open_path(&app, "plain.txt"))
	fold_keys(t, &app, "za")
	testing.expect(t, strings.contains(app.message, "no folds for this file type"), app.message)
	testing.expect(t, open_path(&app, "net.rs"))
	testing.expect_value(t, fold_summary(app.doc), `["2-4", "6-15", "7-9", "11-14"]`)

	// A change on disk above them: they move with their text.
	_ = os.write_entire_file(fmt.tprintf("%s/net.rs", dir), strings.concatenate({"// header\n", FOLD_RS}, context.temp_allocator))
	nd := reload_doc(&app, app.doc)
	testing.expect(t, nd != d && app.doc == nd)
	testing.expect_value(t, fold_summary(nd), `["3-5", "7-16", "8-10", "12-15"]`)
	d = nd

	// zR opens all.
	fold_keys(t, &app, "zR")
	testing.expect_value(t, fold_summary(app.doc), `[]`)
	testing.expect(t, strings.contains(app.message, "4 folds opened"), app.message)

	// Markdown: a section to the next heading of its level; empty lines at its end stay
	// shown.
	testing.expect(t, open_path(&app, "notes.md"))
	app.mode = .Normal
	fold_keys(t, &app, "zM")
	testing.expect_value(t, fold_summary(app.doc), `["1-5", "4-5", "7-8"]`)
}

// zM in a Makefile and a YAML file: a rule folds with its recipe, a YAML section with
// its nested keys; one-line rules and keys do not fold.
@(test)
test_fold_make_yaml :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-fold-my-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/Makefile", dir), "all: app\n\napp: main.c\n\tcc -o app main.c\n\tstrip app\n\nclean:\n\trm -f app\n")
	_ = os.write_entire_file(fmt.tprintf("%s/ci.yml", dir), "name: CI\njobs:\n  build:\n    runs-on: ubuntu\n    steps:\n      - run: make\nenv: prod\n")
	app: App
	app_init_viewer(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 20, 80, 10)
	shown :: proc(app: ^App) -> string {
		d := app.doc
		b := strings.builder_make(context.temp_allocator)
		for line := 0; line < line_count(d); line += 1 {
			if _, last, hidden := fold_hidden_at(d, line); hidden {
				line = last
				continue
			}
			fmt.sbprintf(&b, "%s|", string(d.text[line_start(d, line):line_end(d, line)]))
		}
		return strings.to_string(b)
	}
	testing.expect(t, open_path(&app, "Makefile"))
	app.mode = .Normal
	fold_keys(t, &app, "zM")
	testing.expect_value(t, shown(&app), "all: app||app: main.c||clean:|")
	testing.expect(t, open_path(&app, "ci.yml"))
	app.mode = .Normal
	fold_keys(t, &app, "zM")
	testing.expect_value(t, shown(&app), "name: CI|jobs:|env: prod|")
	fold_keys(t, &app, "jzo")
	testing.expect_value(t, shown(&app), "name: CI|jobs:|  build:|env: prod|")
}
