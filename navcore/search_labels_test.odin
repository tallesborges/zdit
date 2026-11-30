package navcore

import "core:fmt"
import "core:strings"
import "core:testing"

// Labels on the / search, through the reader's keys (handle_event): the matches shown
// get letters, a letter that could extend the query anywhere in the file (also off
// screen) is never a label and stays text, a label goes to its match and keeps the
// search for n and N, Esc and Backspace cancel as before, : has none, and only the
// matches on screen get one (not under a closed fold, not off the left or right edge).

@(private = "file")
reader :: proc(app: ^App, text: string, rows := 10, cols := 60) -> ^Document {
	d := doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone(text))
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	app.mode = .Normal
	set_viewport(app, rows, cols, 10)
	return d
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// "line:col=label" for each label, by position.
@(private = "file")
shown :: proc(app: ^App) -> string {
	d := app.doc
	labels := search_labels(app)
	b := strings.builder_make(context.temp_allocator)
	for p in 0 ..< len(d.text) {
		for l in labels {
			if l.pos == p {
				fmt.sbprintf(&b, "%d:%d=%c ", line_of(d, p) + 1, visual_col(d, p), l.ch)
			}
		}
	}
	return strings.trim_space(strings.to_string(b))
}

@(test)
test_search_labels :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	// "foo" is followed by " ", "(", "b", and (off screen, line 30) "s".
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "start\nfoo bar\nx = foo(1)\nfoobar\n")
	for _ in 0 ..< 25 {
		strings.write_string(&b, "filler\n")
	}
	strings.write_string(&b, "foos far down\n")
	text := strings.to_string(b)
	d := reader(&app, text)

	keys(&app, "/foo")
	testing.expect_value(t, app.mode, Mode.Search)
	// Three on screen; not b or s (they follow foo somewhere); nearest first.
	testing.expect_value(t, shown(&app), "2:0=a 3:4=d 4:0=f")
	for l in search_labels(&app) {
		testing.expect(t, l.ch != 'b' && l.ch != 's')
	}
	// The labels are kept, not worked out again, while nothing changes.
	first := raw_data(search_labels(&app))
	testing.expect(t, raw_data(search_labels(&app)) == first)

	// "s" is no label (foos, line 30): typed, it refines the query.
	keys(&app, "s")
	testing.expect_value(t, string(app.search_input[:]), "foos")
	testing.expect_value(t, app.mode, Mode.Search)
	testing.expect_value(t, shown(&app), "") // its only match is off screen
	handle_event(&app, Key.Backspace)
	testing.expect_value(t, string(app.search_input[:]), "foo")
	// "b" too (foo bar, foobar): the query goes on.
	keys(&app, "b")
	testing.expect_value(t, string(app.search_input[:]), "foob")
	handle_event(&app, Key.Backspace)

	// A label: the match, Normal mode, the search kept for n and N.
	keys(&app, "d")
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, line_of(d, app.view.cursor), 2)
	testing.expect_value(t, visual_col(d, app.view.cursor), 4)
	testing.expect_value(t, app.last_search, "foo")
	keys(&app, "n")
	testing.expect_value(t, line_of(d, app.view.cursor), 3)
	keys(&app, "n")
	testing.expect_value(t, line_of(d, app.view.cursor), 29) // off screen: n still finds it
	keys(&app, "N")
	testing.expect_value(t, line_of(d, app.view.cursor), 3)
	// Ctrl-O goes back over the jumps, the label's too: where / started.
	for _ in 0 ..< 4 {
		handle_event(&app, Key.Ctrl_O)
	}
	testing.expect_value(t, app.view.cursor, 0)

	// Esc: no jump, the last search stays; Enter: the next match, as before.
	app.view = {}
	keys(&app, "/fo")
	testing.expect(t, len(search_labels(&app)) > 0)
	handle_event(&app, Key.Escape)
	testing.expect(t, app.mode == .Normal && app.view.cursor == 0)
	testing.expect_value(t, app.last_search, "foo")
	testing.expect_value(t, len(search_labels(&app)), 0)
	keys(&app, "/x =")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, line_of(d, app.view.cursor), 2)
	testing.expect_value(t, app.last_search, "x =")
	// : (a line number) has no labels; its digits stay text.
	keys(&app, ":2")
	testing.expect_value(t, len(search_labels(&app)), 0)
	handle_event(&app, Key.Enter)
	testing.expect_value(t, line_of(d, app.view.cursor), 1)
	// ; and , (f F t T) are not changed by a search.
	keys(&app, "0fa;")
	testing.expect_value(t, visual_col(d, app.view.cursor), 5)
	// A query with no match: no labels; its letters are text.
	keys(&app, "/zzz")
	testing.expect_value(t, len(search_labels(&app)), 0)
	keys(&app, "d")
	testing.expect_value(t, string(app.search_input[:]), "zzzd")
	handle_event(&app, Key.Escape)
}

// Every letter follows a match somewhere: no label at all, every key is text.
@(test)
test_search_labels_none_free :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	b := strings.builder_make(context.temp_allocator)
	for r in SEARCH_LABEL_CHARS {
		fmt.sbprintf(&b, "q%c\n", r)
	}
	reader(&app, strings.to_string(b), rows = 40)
	keys(&app, "/q")
	testing.expect_value(t, len(search_labels(&app)), 0)
	keys(&app, "a")
	testing.expect_value(t, string(app.search_input[:]), "qa")
	handle_event(&app, Key.Escape)
}

// Only matches on screen: below the last row, under a closed fold, past the right edge,
// or left of the view after zl get no label.
@(test)
test_search_labels_visible_only :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	text := "hit one\nhit two\nhit three\nhit four\n      long line with a hit far right\n"
	d := reader(&app, text, rows = 3, cols = 20)
	keys(&app, "/hit")
	testing.expect_value(t, shown(&app), "1:0=a 2:0=s 3:0=d") // rows 1-3
	handle_event(&app, Key.Escape)
	// Lines 2-3 folded into line 1: lines 1, 4, 5 shown; line 5's hit is past column 20.
	append(&d.folds, [2]int{0, 2})
	fold_changed(d)
	keys(&app, "/hit")
	testing.expect_value(t, shown(&app), "1:0=a 4:0=s")
	handle_event(&app, Key.Escape)
	// Scrolled right: the hits at column 0 are off screen, the one at column 23 shown.
	app.view.left = 10
	keys(&app, "/hit")
	testing.expect_value(t, shown(&app), "5:23=a")
	handle_event(&app, Key.Escape)
}
