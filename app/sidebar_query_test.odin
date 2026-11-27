package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Find and filter in the Git sidebar through the app: keys as typed, clicks on rows of
// a filter, and the title that shows the text. Headless: fixed cell metrics, no
// window. With ZDIT_PREVIEW_DIR set, frames are also rendered offscreen and saved there
// as PNG.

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
mkdir -p src/util lib
echo a > src/util/helper.rs
echo m > src/main.rs
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start the project'
echo b >> src/util/helper.rs
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git -c user.name=Ana -c user.email=ana@example.com commit -q -m 'Grow the helper'
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git commit -q --allow-empty -m 'Tidy up'
echo c >> src/util/helper.rs
git add src/util/helper.rs
echo d >> src/util/helper.rs
echo y >> src/main.rs
echo h > lib/helper.rs
`

@(test)
test_sidebar_query_pane :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-sidequery-app-*", context.allocator)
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
	typed :: proc(st: ^State, s: string) {
		for r in s {
			c := fmt.tprintf("%c", r)
			handle_key(st, key_event(c, c, 0, {}))
		}
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/main.rs"))
	app.mode = .Normal
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, 2400, 1400)}

	// Cmd-0, then / helper as typed: the staged and unstaged helper.rs, and the new one.
	handle_key(st, key_event("0", "0", 29, {.Command}))
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	c := &app.changes
	typed(st, "/helper")
	testing.expect_value(t, nav.key_context(app), nav.Key_Context.Changes_Filter_Input)
	files := 0
	for row in c.rows {
		if row.kind == .File {
			testing.expect(t, strings.has_suffix(row.path, "helper.rs"), row.path)
			files += 1
		}
	}
	testing.expect_value(t, files, 3)
	label, info, on := nav.side_query_info(app)
	testing.expect(t, on && label == `filter "helper"` && info == "3")
	relayout(st)
	dir_png, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	device: ^MTL.Device
	if preview {
		device = MTL.CreateSystemDefaultDevice()
		if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
			return
		}
		glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
		offscreen_png(t, st, 1800, 900, fmt.tprintf("%s/changes-filter.png", dir_png))
	}
	defer if device != nil {
		delete(st.r.insts)
	}
	relayout(st)
	// A click on the untracked helper.rs: the filter ends, all changes show it, and it
	// opens in the code.
	target := -1
	for row, i in c.rows {
		if row.kind == .File && row.section == .Untracked {
			target = i
		}
	}
	name_x := st.layout.pane[0] + st.layout.pane[2] / 2
	lh := st.r.gc.line_h
	y := lh + (target - c.scroll) * lh + lh / 2
	testing.expect_value(t, changes_row_at(app, &st.r.gc, st.layout, name_x, y), target)
	testing.expect(t, changes_pane_mouse_down(st, name_x, y, 1))
	testing.expect_value(t, c.q.kind, nav.Tree_Query_Kind.None)
	testing.expect(t, app.doc != nil && app.doc.path == "lib/helper.rs")
	testing.expect_value(t, app.mode, nav.Mode.Normal)

	// Cmd-9, then / ana: the commit by Ana; a click on it opens its files.
	handle_key(st, key_event("9", "9", 25, {.Command}))
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.history.loaded && len(app.history.jobs) == 0}))
	h := &app.history
	testing.expect_value(t, len(h.commits), 3)
	typed(st, "/ana")
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return len(app.history.jobs) == 0}))
	testing.expect_value(t, len(h.commits), 1)
	testing.expect_value(t, h.commits[0].subject, "Grow the helper")
	if preview {
		offscreen_png(t, st, 1800, 900, fmt.tprintf("%s/history-filter.png", dir_png))
	}
	handle_key(st, key_event("\r", "\r", 36, {})) // Enter: the typing ends
	testing.expect_value(t, nav.key_context(app), nav.Key_Context.History_Filter)
	nav.history_click(app, 0, false)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return len(app.history.files) > 0 && len(app.history.jobs) == 0}))
	testing.expect(t, h.open[h.commits[0].hash] && h.saved.on)
	// Its file's diff: the filter stays while the code shows it.
	for row, i in h.rows {
		if row.kind == .File {
			nav.history_click(app, i, false)
			break
		}
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.doc != nil && app.doc.git_view}))
	nav.app_tick(app)
	testing.expect(t, h.q.kind == .Filter && h.saved.on)
	if preview {
		offscreen_png(t, st, 1800, 900, fmt.tprintf("%s/history-filter-diff.png", dir_png))
	}
	// Cmd-9 back to it, Esc: all commits, Ana's commit closed again.
	handle_key(st, key_event("9", "9", 25, {.Command}))
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return len(app.history.jobs) == 0}))
	testing.expect(t, h.q.kind == .None && !h.saved.on && len(h.commits) == 3)
	testing.expect_value(t, len(h.open), 0)

	// Find: f tidy as typed selects the loaded commit; the rows stay.
	rows := len(h.rows)
	typed(st, "ftidy")
	testing.expect_value(t, nav.key_context(app), nav.Key_Context.History_Find_Input)
	testing.expect_value(t, len(h.rows), rows)
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "Tidy up")
	if preview {
		offscreen_png(t, st, 1800, 900, fmt.tprintf("%s/history-find.png", dir_png))
	}
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect_value(t, h.q.kind, nav.Tree_Query_Kind.None)
}
