package navcore

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

@(private = "file")
press :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// What the reader marks: the pattern, and "w" for whole words; "-" when nothing.
@(private = "file")
shown :: proc(app: ^App) -> string {
	pat, word := search_highlight(app)
	if len(pat) == 0 {
		return "-"
	}
	return fmt.tprintf("%s%s", pat, " w" if word else "")
}

// Esc in the reader hides the search matches without moving or forgetting the search;
// n, N, and new searches show them again. Panels, the / input, and a selection take
// Esc first.
@(test)
test_esc_hides_search_matches :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-hide-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	text := "alpha beta\nalphabet alpha\nbeta alpha\n"
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), text)
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", dir), "gamma\n")
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 2, 80, 10)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, open_path(&app, "a.txt"))
	app.mode = .Normal

	// No search yet: Esc changes nothing, and n still reports it.
	handle_event(&app, Key.Escape)
	testing.expect_value(t, shown(&app), "-")
	press(&app, "n")
	testing.expect_value(t, app.message, "no previous search")

	// * then Esc: hidden, with the cursor, scroll, pattern, and whole-word mode kept.
	press(&app, "*")
	testing.expect_value(t, shown(&app), "alpha w")
	press(&app, "j") // line 2 of 3 with 2 rows: the view scrolls
	view := app.view
	testing.expect(t, view.top > 0)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, shown(&app), "-")
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, app.last_search, "alpha")
	testing.expect(t, app.search_word)
	handle_event(&app, Key.Escape) // again: still hidden, still in place
	testing.expect_value(t, shown(&app), "-")
	testing.expect_value(t, app.view, view)

	// n resumes the whole-word search forward (past "alphabet", wrapping to the top) and
	// shows the matches.
	press(&app, "n")
	testing.expect_value(t, shown(&app), "alpha w")
	testing.expect_value(t, app.view.cursor, 0)
	testing.expect_value(t, app.message, "search wrapped")

	// N too, backward: wraps to the last whole "alpha".
	handle_event(&app, Key.Escape)
	press(&app, "N")
	testing.expect_value(t, shown(&app), "alpha w")
	testing.expect_value(t, app.view.cursor, len("alpha beta\nalphabet alpha\nbeta "))

	// / opens the input: Esc there closes it and keeps the matches; the next Esc hides.
	press(&app, "/bet")
	testing.expect_value(t, app.mode, Mode.Search)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, shown(&app), "alpha w")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, shown(&app), "-")

	// A new / search shows its matches (any text, not whole words).
	press(&app, "/bet")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, shown(&app), "bet")

	// # after Esc: a new word search, shown.
	handle_event(&app, Key.Escape)
	app.view.cursor = 0
	press(&app, "#")
	testing.expect_value(t, shown(&app), "alpha w")

	// A selection takes Esc first: it ends the selection, the matches stay.
	press(&app, "vl")
	testing.expect(t, app.visual.kind != .None)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	testing.expect_value(t, shown(&app), "alpha w")

	// So does a panel: Esc closes the file picker; the next one hides.
	handle_event(&app, Key.Ctrl_P)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, shown(&app), "alpha w")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, shown(&app), "-")

	// A jump from project search starts a new search: shown.
	if !testing.expect(t, len(find_rg(context.temp_allocator)) > 0, "this test needs rg") {
		return
	}
	handle_event(&app, Key.Grep)
	press(&app, "gamma")
	start = time.tick_now()
	for !(app.grep.done && len(app.grep.hits) > 0) && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&app)
		time.sleep(2 * time.Millisecond)
	}
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, shown(&app), "gamma")
}
