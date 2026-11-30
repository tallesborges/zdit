package navcore

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// S with a v / V selection surrounds it (edit.odin), with the reader's keys: the cases
// of Zed's test_add_surrounds_visual (an opening bracket adds spaces, a closing one or
// an alias does not, a quote on both sides, V on lines of their own), one undo step,
// nothing written until Cmd-S, Esc after S cancels, S without a selection does nothing,
// a selection that ends on a line break closes before it, a CRLF file keeps its line
// breaks, and a file that cannot be edited is refused.

@(private = "file")
SAMPLE :: "The quick brown\nfox jumps over\nthe lazy dog.\n"

@(test)
test_edit_surround :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-surround-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), SAMPLE)
	_ = os.write_entire_file(fmt.tprintf("%s/crlf.txt", dir), "one\r\ntwo\r\n")
	_ = os.symlink("a.txt", fmt.tprintf("%s/link.txt", dir))
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 20, 80, 10)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&app)
		time.sleep(2 * time.Millisecond)
	}
	keys :: proc(app: ^App, s: string) {
		for r in s {
			handle_event(app, r)
		}
	}
	text :: proc(app: ^App) -> string {return string(app.doc.text)}
	testing.expect(t, open_path(&app, "a.txt"))
	app.mode = .Normal

	Case :: struct {
		keys, want: string,
		cursor:     int, // where the cursor goes: the opening character
	}
	cases := []Case {
		{"wveS{", "The { quick } brown\nfox jumps over\nthe lazy dog.\n", 4},
		{"wveS}", "The {quick} brown\nfox jumps over\nthe lazy dog.\n", 4},
		{"wveSb", "The (quick) brown\nfox jumps over\nthe lazy dog.\n", 4},
		{"wveS'", "The 'quick' brown\nfox jumps over\nthe lazy dog.\n", 4},
		{"wlveS)", "The q(uick) brown\nfox jumps over\nthe lazy dog.\n", 5}, // as Zed's "v e"
		{"jVS'", "The quick brown\n'\nfox jumps over\n'\nthe lazy dog.\n", 16},
		{"wv$S\"", "The \"quick brown\"\nfox jumps over\nthe lazy dog.\n", 4}, // closes before the break
		{"wvjS*", "The *quick brown\nfox j*umps over\nthe lazy dog.\n", 4}, // any character
	}
	for c in cases {
		app.view.cursor = 0
		keys(&app, c.keys)
		testing.expectf(t, text(&app) == c.want, "%q: %q", c.keys, text(&app))
		testing.expectf(t, app.view.cursor == c.cursor, "%q: cursor %d, want %d", c.keys, app.view.cursor, c.cursor)
		testing.expectf(t, app.visual.kind == .None && app.pending_find == 0, "%q: still selecting", c.keys)
		testing.expect(t, doc_dirty(&app, app.doc))
		// One undo step back; nothing on disk.
		keys(&app, "u")
		testing.expectf(t, text(&app) == SAMPLE, "%q undone: %q", c.keys, text(&app))
		testing.expectf(t, app.view.cursor == c.cursor, "%q undone: cursor %d", c.keys, app.view.cursor)
		data, _ := os.read_entire_file(fmt.tprintf("%s/a.txt", dir), context.temp_allocator)
		testing.expect_value(t, string(data), SAMPLE)
	}
	// Ctrl-R redoes it.
	app.view.cursor = 0
	keys(&app, "wveS(")
	keys(&app, "u")
	handle_event(&app, Key.Ctrl_R)
	testing.expect_value(t, text(&app), "The ( quick ) brown\nfox jumps over\nthe lazy dog.\n")
	keys(&app, "u")

	// Esc after S: nothing changes, the selection stays; S without one does nothing.
	app.view.cursor = 0
	keys(&app, "wveS")
	handle_event(&app, Key.Escape)
	testing.expect(t, text(&app) == SAMPLE && app.visual.kind == .Char)
	handle_event(&app, Key.Escape)
	keys(&app, "S(")
	testing.expect(t, text(&app) == SAMPLE && app.visual.kind == .None)

	// A CRLF file: V puts the pair on lines of their own with its line breaks.
	testing.expect(t, open_path(&app, "crlf.txt"))
	app.view.cursor = 0
	keys(&app, "VS]")
	testing.expect_value(t, text(&app), "[\r\none\r\n]\r\ntwo\r\n")

	// A link is not edited: refused, nothing changes.
	testing.expect(t, open_path(&app, "link.txt"))
	app.view.cursor = 0
	keys(&app, "veS(")
	testing.expect_value(t, text(&app), SAMPLE)
	testing.expectf(t, app.message == "a link: zdit edits only regular files", "%q", app.message)
}
