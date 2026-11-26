package navcore

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// A middle click closes one tab: a background tab leaves the strip without moving the
// reader, the focus, the selection, or the jump history; the active tab closes as Cmd-W.
@(test)
test_tab_close_at :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tabclose-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for name in ([]string{"a.txt", "b.txt", "c.txt"}) {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, name), "one\ntwo\nthree\nfour\n")
	}
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 20, 80, 10)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(time.Millisecond)
	}
	for name in ([]string{"a.txt", "b.txt", "c.txt"}) {
		testing.expect(t, open_path(&app, name))
	}
	app.mode = .Normal
	handle_event(&app, 'j')
	handle_event(&app, 'v')
	handle_event(&app, 'l')
	testing.expect_value(t, len(app.tabs), 3)
	testing.expect_value(t, app.doc.path, "c.txt")
	view, jumps, pos := app.view, len(app.jumps), app.jump_pos
	tab_label_of :: proc(app: ^App) -> string {
		s := ""
		for d in app.tabs {
			s = fmt.tprintf("%s%s ", s, d.path)
		}
		return s
	}

	// Not a tab: nothing.
	testing.expect(t, !tab_close_at(&app, -1))
	testing.expect(t, !tab_close_at(&app, 3))
	testing.expect_value(t, len(app.tabs), 3)

	// A background tab.
	testing.expect(t, tab_close_at(&app, 0))
	testing.expect_value(t, tab_label_of(&app), "b.txt c.txt ")
	testing.expect_value(t, app.doc.path, "c.txt")
	testing.expect_value(t, app.view, view)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect_value(t, app.jump_pos, pos)
	testing.expect_value(t, app.message, "closed a.txt")
	handle_event(&app, Key.Escape) // ends the selection

	// From the tree: the tree keeps focus.
	app.mode = .Tree
	testing.expect(t, tab_close_at(&app, 0))
	testing.expect_value(t, tab_label_of(&app), "c.txt ")
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect_value(t, app.doc.path, "c.txt")
	app.mode = .Normal

	// Ctrl-O into a closed file opens it again, as after Cmd-W.
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, tab_label_of(&app), "c.txt b.txt ")

	// The active tab: as Cmd-W, the tab used before it is shown.
	testing.expect(t, tab_close_at(&app, 1))
	testing.expect_value(t, tab_label_of(&app), "c.txt ")
	testing.expect_value(t, app.doc.path, "c.txt")
	testing.expect_value(t, app.message, "closed b.txt")
	// The last tab: the tree gets focus, as Cmd-W.
	testing.expect(t, tab_close_at(&app, 0))
	testing.expect_value(t, len(app.tabs), 0)
	testing.expect(t, app.doc == nil)
	testing.expect_value(t, app.mode, Mode.Tree)
}
