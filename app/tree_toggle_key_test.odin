package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// Cmd-1 is another key for Cmd-B (show or hide the folder tree), through the window's
// key handler: the same action and the same result each time, also mixed (Cmd-1 hides
// what Cmd-B showed); the terminal routes it as Cmd-B; one row in the key list and the
// palette, with both keys.

@(test)
test_tree_toggle_cmd_1 :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "ztt-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", dir), "alpha\n")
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
	testing.expect(t, nav.open_path(app, "a.txt"))
	app.mode = .Normal
	cmd1 :: proc(st: ^State) {handle_key(st, key_event("1", "1", 18, {.Command}))}
	cmdb :: proc(st: ^State) {handle_key(st, key_event("b", "b", 11, {.Command}))}
	buf: [48]u8
	testing.expect_value(t, global_spec(true, false, false, false, 18, "1", buf[:]), "Cmd-1")
	testing.expect_value(t, nav.global_action("Cmd-1"), nav.Key_Action.Tree_Toggle)
	testing.expect_value(t, nav.global_action("Cmd-1"), nav.global_action("Cmd-B"))
	testing.expect_value(t, terminal_route(nav.global_action("Cmd-1")), terminal_route(nav.global_action("Cmd-B")))

	// The same result as Cmd-B, each way and mixed.
	State_Seen :: struct {
		shown: bool,
		mode:  nav.Mode,
	}
	seen :: proc(app: ^nav.App) -> State_Seen {return {app.tree_shown, app.mode}}
	app.tree_shown = true
	cmdb(st)
	by_b := seen(app)
	cmdb(st)
	cmd1(st)
	testing.expect_value(t, seen(app), by_b) // hidden by Cmd-1 as by Cmd-B
	testing.expect(t, !app.tree_shown)
	cmd1(st)
	testing.expect(t, app.tree_shown)
	cmdb(st)
	testing.expect(t, !app.tree_shown)

	// One row in the key list, with both keys.
	rows := 0
	for &b in nav.BINDINGS {
		if b.act == .Tree_Toggle {
			rows += 1
			testing.expect_value(t, nav.binding_keys(&b), "Cmd-B, Cmd-1")
		}
	}
	testing.expect_value(t, rows, 1)
}
