package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file", thread_local)
clip: [dynamic]string // what app.copy received; per test thread

@(private = "file")
fake_copy :: proc(text: string) -> bool {
	append(&clip, strings.clone(text))
	return true
}

@(private = "file")
clear_clip :: proc() {
	for s in clip {
		delete(s)
	}
	delete(clip)
	clip = nil
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
last_clip :: proc() -> string {
	return clip[len(clip) - 1] if len(clip) > 0 else "<nothing>"
}

@(private = "file")
reader :: proc(app: ^App, text: string, path := "x.txt") -> ^Document {
	d := doc_from_bytes(strings.clone(path), transmute([]u8)strings.clone(text))
	app.docs[d.path] = d
	app.doc = d
	app.view = {}
	app.mode = .Normal
	app.copy = fake_copy
	set_viewport(app, 20, 80, 10)
	return d
}

@(test)
test_visual_char_and_line :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	defer clear_clip()
	//            0123456 789...
	reader(&app, "fn main() {\n    let s = \"héllo\";\n\n}\n")

	// Characterwise forward: "fn m" (w moves to "main", the end is included).
	keys(&app, "vwy")
	testing.expect_value(t, last_clip(), "fn m")
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	testing.expect_value(t, app.view.cursor, 0) // back to the start
	testing.expect_value(t, app.message, "copied 4 characters")

	// Backward selection over a UTF-8 character: from the 'o' back to 'h'.
	app.view.cursor = strings.index(string(app.doc.text), "llo") + 2 // 'o'
	keys(&app, "vhhhhy")
	testing.expect_value(t, last_clip(), "héllo")
	testing.expect_value(t, string(app.doc.text[app.view.cursor:][:1]), "h")

	// Multiline characterwise, through an empty line: includes its line break.
	app.view.cursor = 0
	keys(&app, "lvjjy")
	testing.expect_value(t, last_clip(), "n main() {\n    let s = \"héllo\";\n\n")
	testing.expect_value(t, app.message, "copied 33 characters over 3 lines")

	// Linewise: whole lines with breaks, anchor below the cursor.
	app.view.cursor = 0
	keys(&app, "jjVkky")
	testing.expect_value(t, last_clip(), "fn main() {\n    let s = \"héllo\";\n\n")
	testing.expect_value(t, app.message, "copied 3 lines")
	// V, then v switches to characterwise; v again ends it.
	keys(&app, "Vv")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	keys(&app, "v")
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	// Esc cancels and copies nothing.
	n := len(clip)
	keys(&app, "Vj")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	keys(&app, "y")
	testing.expect_value(t, len(clip), n)
	// Copy with nothing selected (Cmd-C path).
	testing.expect(t, !visual_copy(&app))
	testing.expect_value(t, len(clip), n)
}

@(test)
test_visual_motions_and_edges :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	defer clear_clip()
	// Last line without a line break, CRLF lines.
	reader(&app, "one\r\ntwo\r\n\r\nlast")

	keys(&app, "VGy") // G is a jump; the selection follows it
	testing.expect_value(t, last_clip(), "one\r\ntwo\r\n\r\nlast\n") // linewise ends with a break
	keys(&app, "G$vggy")
	testing.expect_value(t, last_clip(), "one\r\ntwo\r\n\r\nlast")
	// Empty CRLF line alone: the whole "\r\n".
	app.view.cursor = 10
	keys(&app, "vy")
	testing.expect_value(t, last_clip(), "\r\n")
	// 0 and $ extend within a line.
	app.view.cursor = 6
	keys(&app, "v0y")
	testing.expect_value(t, last_clip(), "tw")
	keys(&app, "v$y")
	testing.expect_value(t, last_clip(), "two")

	// / search extends the selection; Esc in the input keeps it.
	app.view.cursor = 0
	keys(&app, "v/")
	testing.expect_value(t, app.mode, Mode.Search)
	keys(&app, "two")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	keys(&app, "y")
	testing.expect_value(t, last_clip(), "one\r\nt")

	// Leaving the reader or Ctrl-O ends it.
	keys(&app, "vj")
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	keys(&app, "v")
	app.mode = .Tree
	handle_event(&app, 'j')
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)

	// Binary or empty files: nothing to select.
	reader(&app, "", "empty.txt")
	keys(&app, "v")
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	testing.expect_value(t, app.message, "nothing to select")
}

@(test)
test_visual_copy_failure :: proc(t: ^testing.T) {
	app: App
	defer app_destroy(&app)
	reader(&app, "abc\n")
	app.copy = proc(text: string) -> bool {return false}
	keys(&app, "vly")
	testing.expect_value(t, app.message, "cannot copy to the clipboard")
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char) // kept, so it can be retried
	app.copy = nil
	testing.expect(t, !visual_copy(&app))
}

// The selection survives an external edit of the open file and still covers the
// same text; switching to another file ends it.
@(test)
test_visual_refresh_and_switch :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-visual-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	defer clear_clip()
	path := fmt.tprintf("%s/a.rs", dir)
	_ = os.write_entire_file(path, "alpha\nbeta\ngamma\n")
	_ = os.write_entire_file(fmt.tprintf("%s/b.rs", dir), "other\n")
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	app.copy = fake_copy
	set_viewport(&app, 20, 80, 10)
	start := time.tick_now()
	for !(app.files_done && app.watch_started) && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, open_path(&app, "a.rs"))
	app.mode = .Normal
	keys(&app, "jVj") // "beta" and "gamma"
	old := app.doc

	_ = os.write_entire_file(path, "// added\nalpha\nbeta\ngamma\n")
	start = time.tick_now()
	for app.doc == old && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, app.doc != old)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect(t, app.visual.doc == app.doc)
	keys(&app, "y")
	testing.expect_value(t, last_clip(), "beta\ngamma\n")

	keys(&app, "v")
	testing.expect(t, open_path(&app, "b.rs"))
	app_tick(&app)
	handle_event(&app, 'j') // any key after the switch
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	_, _, ok := visual_range(&app)
	testing.expect(t, !ok)
}
