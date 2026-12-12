package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// A commit's file from History in the diff view, through the key handler as typed:
// Cmd-9, j, l, Enter; the title shows both modes; d s and a click on a mode switch them
// (in either mode); ] f / [ f go through the commit's files with History following;
// Enter on a line opens today's file and says it differs; Ctrl-O comes back. With
// ZDIT_PREVIEW_DIR set, the Inline and Split frames are saved there as PNG.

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
printf 'fn main() {\n    let total = 1;\n    println!("{}", total);\n}\n' > src/main.rs
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start'
printf 'fn main() {\n    let total = add(1, 2);\n    println!("total: {}", total);\n}\n' > src/main.rs
printf 'pub fn add(a: i32, b: i32) -> i32 {\n    a + b\n}\n' > src/math.rs
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git commit -q -m 'Add numbers'
printf '// later\n' >> src/main.rs
git add -A
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git commit -q -m 'A later change'
`

@(test)
test_history_diff_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-history-diff-app-*", context.allocator)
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
	read :: proc(app: ^nav.App) -> bool {
		v := nav.diff_view_shown(app)
		return v != nil && v.loaded && len(app.diff.jobs) == 0
	}
	W, H :: 2400, 1400
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, W, H)}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf := [1]u8{u8(ch)}
			handle_key(st, key_event(string(buf[:]), string(buf[:]), 0, {}))
		}
		relayout(st)
	}
	KEY_RETURN :: 36
	enter :: proc(st: ^State) {
		handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
		relayout(st)
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/main.rs"))
	app.mode = .Normal
	relayout(st)

	// Cmd-9, j to "Add numbers", l opens it, j to its first file, Enter: its diff.
	handle_key(st, key_event("9", "9", 25, {.Command}))
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.history.loaded && !nav.history_reading(app)}))
	h := &app.history
	type(st, "j")
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "Add numbers")
	commit := h.commits[h.rows[h.sel].commit]
	type(st, "l")
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.history.commits[1].hash in app.history.files}))
	type(st, "j")
	testing.expect_value(t, nav.history_row_file(app, h.rows[h.sel]).path, "src/main.rs")
	enter(st)
	if !testing.expect(t, wait(app, read), "the diff view was not read") {
		return
	}
	v := nav.diff_view_shown(app)
	testing.expect(t, v.src.commit && v.src.head == commit.hash)
	testing.expect_value(t, app.doc.path, fmt.tprintf("src/main.rs @%s", commit.short))
	testing.expect(t, app.mode == .Normal && app.changes.shown)
	testing.expect_value(t, v.mode, nav.Diff_Mode.Inline)
	title := string(app.doc.text[:nav.line_end(app.doc, 0)])
	testing.expect(t, strings.has_prefix(title, "[Inline]  Split   d s: switch   commit "), title)
	testing.expect(t, strings.contains(string(app.doc.text), "file 1 of 2, modified"))
	// The commit's side: not the later line on disk.
	testing.expect(t, !strings.contains(string(v.data.new.text), "later"))

	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	cw, lh := st.r.gc.cell_w, st.r.gc.line_h
	preview, save := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if save {
		pane_mouse = {}
		type(st, "]c")
		offscreen_png(t, st, W, H, fmt.tprintf("%s/history-diff-inline.png", preview))
	}

	// d s as typed: Split, and the title says so.
	type(st, "ds")
	testing.expect_value(t, v.mode, nav.Diff_Mode.Split)
	title = string(app.doc.text[:nav.line_end(app.doc, 0)])
	testing.expect(t, strings.has_prefix(title, " Inline  [Split]  d s: switch   commit "), title)
	if save {
		pane_mouse = {}
		offscreen_png(t, st, W, H, fmt.tprintf("%s/history-diff-split.png", preview))
	}

	// A click on "Inline" in the title (Split draws it across both halves): Inline.
	type(st, "gg")
	click_mode :: proc(st: ^State, v: ^nav.Diff_View, m: nav.Diff_Mode, cw, lh: int) {
		l := &st.layout
		col := nav.visual_col(st.app.doc, v.mode_at[m][0] + 1)
		x := l.code_x + cw if v.mode == .Split else l.gutter_w - st.app.view.left * cw
		mouse_down(st, x + col * cw + cw / 2, l.text_y + lh / 2, 1, false)
		mouse.drag = .None
		relayout(st)
	}
	click_mode(st, v, .Inline, cw, lh)
	testing.expect_value(t, v.mode, nav.Diff_Mode.Inline)
	// And on "Split" in the Inline title: Split.
	type(st, "gg")
	click_mode(st, v, .Split, cw, lh)
	testing.expect_value(t, v.mode, nav.Diff_Mode.Split)
	// The next file opens in the mode chosen last.
	type(st, "]f")
	if !testing.expect(t, wait(app, read)) {
		return
	}
	v2 := nav.diff_view_shown(app)
	testing.expect_value(t, v2.src.path, "src/math.rs")
	testing.expect_value(t, v2.mode, nav.Diff_Mode.Split)
	testing.expect_value(t, nav.history_row_file(app, h.rows[h.sel]).path, "src/math.rs")
	testing.expect(t, strings.contains(string(app.doc.text), "file 2 of 2, added"))
	// ] f wraps to the first file; [ f back to the second.
	type(st, "]f")
	testing.expect(t, nav.diff_view_shown(app) == v)
	type(st, "[f")
	testing.expect(t, nav.diff_view_shown(app) == v2)
	type(st, "[f")
	testing.expect(t, nav.diff_view_shown(app) == v)

	// Enter on the changed line: today's src/main.rs at that line, "near" (it has a
	// later line).
	type(st, "ds")
	testing.expect_value(t, v.mode, nav.Diff_Mode.Inline)
	type(st, "gg]c")
	for nav.diff_row_at(v, nav.line_of(app.doc, app.view.cursor)).kind != .Added {
		type(st, "j")
	}
	enter(st)
	testing.expect_value(t, app.doc.path, "src/main.rs")
	testing.expect_value(t, nav.line_of(app.doc, app.view.cursor), 1)
	testing.expect(t, strings.contains(app.message, "near: the file here differs from commit"), app.message)
	// Ctrl-O: the diff again.
	handle_key(st, key_event("\x0f", "o", 31, {.Control}))
	testing.expect(t, nav.diff_view_shown(app) == v)
}
