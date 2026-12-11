package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The History tab of the Git sidebar through the app: Cmd-9 as typed (also from the
// terminal), clicks on the tabs, the "mine" box, a commit, and a file (its diff opens in
// the reader), and the wheel. Headless: fixed cell metrics, no window. With
// ZDIT_PREVIEW_DIR set, frames are also rendered offscreen and saved there as PNG.

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32

@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p src
printf 'fn main() {\n    println!("one");\n}\n' > src/main.rs
printf '# Notes\n' > notes.md
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start the project'
git mv notes.md README.md
printf 'fn main() {\n    println!("two");\n    println!("three");\n}\n' > src/main.rs
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git commit -q -m 'Print two lines and rename the notes'
git checkout -q -b side
printf 'pub fn helper() {}\n' > src/lib.rs
git add src/lib.rs
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git -c user.name=Ana -c user.email=ana@example.com commit -q -m 'Add a helper'
git checkout -q main
GIT_AUTHOR_DATE=1800000300 GIT_COMMITTER_DATE=1800000300 git merge -q --no-ff -m 'Merge the helper' side
`

@(test)
test_history_pane :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-history-app-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return
	}
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	idle :: proc(app: ^nav.App) -> bool {return app.history.loaded && !nav.history_reading(app) && app.files_done}
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/main.rs"))
	app.mode = .Normal
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, 2400, 1400)}

	// Cmd-9 as typed: the History tab with the keyboard. Its variants are not it.
	NINE :: 25
	buf: [48]u8
	testing.expect_value(t, global_spec(true, false, false, false, NINE, "9", buf[:]), "Cmd-9")
	testing.expect_value(t, nav.global_action("Cmd-9"), nav.Key_Action.History_Open)
	for spec in ([]string{"Cmd-Shift-9", "Cmd-Option-9", "Cmd-Ctrl-9"}) {
		testing.expectf(t, nav.global_action(spec) == .None, "%s is bound", spec)
	}
	testing.expect_value(t, terminal_route(.History_Open), Terminal_Route.Navigator)
	handle_key(st, key_event("(", "(", NINE, {.Command, .Shift}))
	testing.expect(t, !app.changes.shown)
	handle_key(st, key_event("9", "9", NINE, {.Command}))
	testing.expect(t, app.changes.shown && app.changes.tab == .History && app.mode == .Changes)
	testing.expect(t, wait(app, idle))
	h := &app.history
	testing.expect_value(t, len(h.commits), 4)
	testing.expect_value(t, h.commits[0].subject, "Merge the helper")
	relayout(st)

	// The tabs in the title: Changes, then History again; the keyboard stays.
	pt := pane_title(app, gc, st.layout)
	testing.expect(t, pt.mine_w > 0)
	cx := pt.tab_x[.Changes] + pt.tab_w[.Changes] / 2
	hx := pt.tab_x[.History] + pt.tab_w[.History] / 2
	testing.expect_value(t, pane_title_at(app, gc, st.layout, cx, LH / 2), 1)
	testing.expect_value(t, pane_title_at(app, gc, st.layout, hx, LH / 2), 2)
	testing.expect(t, changes_pane_mouse_down(st, cx, LH / 2, 1))
	testing.expect(t, app.changes.tab == .Changes && app.mode == .Changes)
	relayout(st)
	testing.expect(t, changes_pane_mouse_down(st, hx, LH / 2, 1))
	testing.expect(t, app.changes.tab == .History && app.mode == .Changes)
	relayout(st)

	// The mine box: only my commits (Ana's goes); again: all.
	mx := pt.mine_x + pt.mine_w / 2
	testing.expect(t, changes_pane_mouse_down(st, mx, LH / 2, 1))
	testing.expect(t, wait(app, idle))
	testing.expect(t, h.only_mine && len(h.commits) == 3)
	relayout(st)
	testing.expect(t, changes_pane_mouse_down(st, mx, LH / 2, 1))
	testing.expect(t, wait(app, idle))
	testing.expect(t, !h.only_mine && len(h.commits) == 4)
	relayout(st)

	// A click on a commit's second row (its info) opens it: the files are read.
	row_y :: proc(app: ^nav.App, row: int) -> int {return LH + (row - app.history.scroll) * LH + LH / 2}
	name_x := st.layout.pane[0] + st.layout.pane[2] / 2
	testing.expect_value(t, changes_row_at(app, gc, st.layout, name_x, row_y(app, 3)), 3)
	testing.expect(t, changes_pane_mouse_down(st, name_x, row_y(app, 3), 1)) // "Add a helper", its info
	// Its own files: the sizes may have read another commit's files first.
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {
		h := &app.history
		return idle(app) && h.sel < len(h.rows) && h.rows[h.sel].kind == .Commit && h.commits[h.rows[h.sel].commit].hash in h.files
	}))
	testing.expect_value(t, h.rows[h.sel].kind, nav.History_Row_Kind.Commit)
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "Add a helper")
	testing.expect_value(t, h.rows[h.sel + 2].kind, nav.History_Row_Kind.File)
	relayout(st)
	// A click on the file: its diff in the reader; the sidebar stays.
	testing.expect(t, changes_pane_mouse_down(st, name_x, row_y(app, h.sel + 2), 1))
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {v := nav.diff_view_shown(app); return v != nil && v.loaded}))
	testing.expect(t, strings.has_prefix(app.doc.path, "src/lib.rs @"))
	testing.expect(t, app.mode == .Normal && app.changes.shown)
	testing.expect(t, strings.contains(string(app.doc.text), "\npub fn helper() {}"))
	// A new window from a diff shows the folder only.
	args := new_window_args(app, "zdit", context.temp_allocator)
	testing.expect_value(t, args[len(args) - 1], dir)

	// From the terminal: the navigator takes the keyboard and History gets it.
	st.term.shown, st.term.keys = true, true
	handle_key(st, key_event("9", "9", NINE, {.Command}))
	testing.expect(t, !st.term.keys && app.mode == .Changes && app.changes.tab == .History)
	st.term.shown = false

	// The wheel over the sidebar scrolls the History rows.
	nav.changes_set_rows(app, 2)
	nav.history_scroll(app, -100)
	testing.expect(t, changes_pane_scroll(st, name_x, LH + LH / 2, 2))
	testing.expect_value(t, h.scroll, 2)
	nav.history_scroll(app, -100)

	dir_png, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if !preview {
		return
	}
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	pane_mouse = {}
	nav.sidebar_show_tab(app, .History)
	nav.focus_changes(app)
	for subject in ([]string{"Merge the helper", "Print two lines and rename the notes"}) {
		for row, i in h.rows {
			if row.kind == .Commit && h.commits[row.commit].subject == subject && !h.open[h.commits[row.commit].hash] {
				h.sel = i
				nav.history_activate(app)
				break
			}
		}
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return len(app.history.files) >= 3 && len(app.history.jobs) == 0}))
	nav.history_move(app, -100)
	nav.history_move(app, 2)
	offscreen_png(t, st, 2400, 1400, fmt.tprintf("%s/history-tab.png", dir_png))
	offscreen_png(t, st, 900, 900, fmt.tprintf("%s/history-tab-narrow.png", dir_png))
	// The diff of the rename commit's main.rs, the sidebar beside it.
	for row, i in h.rows {
		if row.kind == .File && nav.history_row_file(app, row).path == "src/main.rs" {
			h.sel = i
		}
	}
	nav.history_activate(app)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {v := nav.diff_view_shown(app); return v != nil && v.loaded && strings.has_prefix(app.doc.path, "src/main.rs")}))
	offscreen_png(t, st, 2400, 1400, fmt.tprintf("%s/history-diff.png", dir_png))
}
