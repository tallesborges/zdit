package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Option-Up and Option-Down through the window's key handler: in the code they extend
// and shrink the selection by syntax nodes (navcore/expand.odin); without Option, Up and
// Down still move; in Insert mode and in a list (the file list) Option-Up is Up as
// before, never a selection.
@(test)
test_option_up_down_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zexp-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	src := "fn main() {\n    let total = add(1, 2);\n    print(total);\n}\n"
	_ = os.write_entire_file(fmt.tprintf("%s/a.rs", dir), src)
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "a.rs"))
	app.mode = .Normal
	key :: proc(st: ^State, code: u16, flags: NS.EventModifierFlags) {
		handle_key(st, key_event("", "", code, flags))
		start := time.tick_now()
		for (st.app.select.pending || st.app.select.job != nil) && time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			time.sleep(time.Millisecond)
		}
	}
	UP, DOWN :: 126, 125
	selected :: proc(app: ^nav.App) -> string {
		lo, hi, ok := nav.visual_range(app)
		return string(app.doc.text[lo:hi]) if ok else ""
	}
	at := strings.index(src, "1, 2")
	app.view.cursor = at
	key(st, UP, {.Option})
	testing.expect_value(t, selected(app), "1")
	key(st, UP, {.Option})
	testing.expect_value(t, selected(app), "(1, 2)")
	key(st, UP, {.Option})
	testing.expect_value(t, selected(app), "add(1, 2)")
	key(st, DOWN, {.Option})
	testing.expect_value(t, selected(app), "(1, 2)")
	key(st, DOWN, {.Option})
	key(st, DOWN, {.Option})
	testing.expect(t, app.visual.kind == .None && app.view.cursor == at) // where it started
	// Without Option: Up moves the cursor; no selection.
	key(st, UP, {})
	testing.expect(t, nav.line_of(app.doc, app.view.cursor) == 0 && app.visual.kind == .None)
	// Insert mode: Option-Up moves as Up.
	app.view.cursor = at
	handle_key(st, key_event("i", "i", 34, {}))
	testing.expect(t, app.edit.insert)
	key(st, UP, {.Option})
	testing.expect(t, app.edit.insert && app.visual.kind == .None && nav.line_of(app.doc, app.view.cursor) == 0)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	// The file list: Option-Up moves its selection as Up, the code keeps no selection.
	handle_key(st, key_event(" ", " ", 49, {}))
	handle_key(st, key_event("f", "f", 3, {}))
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	app.picker.sel = 1
	key(st, UP, {.Option})
	testing.expect(t, app.mode == .Picker && app.picker.sel == 0 && app.visual.kind == .None)
}
