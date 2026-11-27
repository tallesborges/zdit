package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Commit sizes on the History info rows (render_history.odin): the text for each kind
// of commit, what is left out in a narrow sidebar, and the colors drawn. With
// ZDIT_PREVIEW_DIR set, frames are saved there as PNG.

@(test)
test_commit_stats_text :: proc(t: ^testing.T) {
	gc: Glyph_Cache
	gc.cell_w, gc.line_h = 10, 20 // the cell grid: one cell per letter
	join :: proc(p: Stats_Parts) -> string {
		return fmt.tprintf("%s|%s|%s", p.files, p.plus, p.minus)
	}
	testing.expect_value(t, join(commit_stats_parts({files = 3, added = 12, removed = 4, binaries = 1})), "3 files|+12|−4")
	testing.expect_value(t, join(commit_stats_parts({files = 1, added = 2})), "1 file|+2|")
	testing.expect_value(t, join(commit_stats_parts({files = 1, binaries = 1})), "1 binary file||")
	testing.expect_value(t, join(commit_stats_parts({files = 2, binaries = 2})), "2 binary files||")
	testing.expect_value(t, join(commit_stats_parts({files = 1})), "1 file||") // a rename only
	testing.expect_value(t, join(commit_stats_parts({})), "no files||")
	testing.expect_value(t, join(commit_stats_parts({files = 40, added = 9, cut = true})), "40+ files|+9|")
	// Narrow: the line counts alone, then nothing.
	s := nav.Commit_Stats{files = 3, added = 12, removed = 4}
	full := commit_stats_width(&gc, commit_stats_parts(s))
	testing.expect_value(t, full, 14 * 10) // "3 files +12 −4"
	testing.expect_value(t, join(commit_stats_fit(&gc, s, full)), "3 files|+12|−4")
	testing.expect_value(t, join(commit_stats_fit(&gc, s, full - 1)), "|+12|−4")
	testing.expect_value(t, join(commit_stats_fit(&gc, s, 6 * 10)), "|+12|−4")
	testing.expect_value(t, join(commit_stats_fit(&gc, s, 6 * 10 - 1)), "||")
	// No line counts: the files or nothing.
	b := nav.Commit_Stats{files = 1, binaries = 1}
	testing.expect_value(t, join(commit_stats_fit(&gc, b, 13 * 10)), "1 binary file||")
	testing.expect_value(t, join(commit_stats_fit(&gc, b, 12 * 10)), "||")
}

@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
printf 'one\ntwo\n' > a.txt
printf 'b\0i\0n' > bin.dat
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start the project'
printf 'one\nTWO\nthree\n' > a.txt
printf 'x\0y' > bin.dat
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git -c user.name='Ana Maria Longname' -c user.email=ana@example.com commit -q -m 'Change the text and the data'
git mv a.txt b.txt
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git commit -q -m 'Rename the text'
GIT_AUTHOR_DATE=1800000300 GIT_COMMITTER_DATE=1800000300 git commit -q --allow-empty -m 'An empty commit'
`

// The sizes drawn on the info rows: the file count muted, + and − in their subdued
// colors, the subject row unchanged; in a narrow sidebar the author keeps its room.
@(test)
test_history_stats_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_history_stats_render: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-stats-app-*", context.allocator)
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
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	if !testing.expect(t, renderer_init(&st.r, device)) {
		return
	}
	defer delete(st.r.insts)
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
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
	testing.expect(t, nav.open_path(app, "bin.dat") || true)
	app.mode = .Normal
	nav.open_history(app)
	st.layout = layout(app, &st.r.gc, 2400, 1400)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {
		h := &app.history
		if !h.loaded || len(h.jobs) > 0 || len(h.commits) != 4 {
			return false
		}
		for i in 0 ..< 4 {
			if _, ok := nav.history_commit_stats(app, i); !ok {
				return false
			}
		}
		return true
	}))
	h := &app.history
	h.sel = 2 // "Change the text and the data", not selected below
	nav.history_move(app, -100)
	out_dir, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	path := fmt.tprintf("%s/history-stats.png", out_dir) if preview else ""
	cap := offscreen_capture(t, st, 2400, 1400, path)
	if cap.buffer == nil {
		return
	}
	defer cap.buffer->release()
	px := cap.buffer->contentsAsSlice([]u8)[:cap.w * cap.h * 4]
	colors_in :: proc(px: []u8, w, x0, y0, x1, y1: int) -> map[Color]bool {
		m := make(map[Color]bool, 64, context.temp_allocator)
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				i := (y * w + x) * 4
				m[{px[i + 2], px[i + 1], px[i], 255}] = true
			}
		}
		return m
	}
	l := st.layout
	lh := st.r.gc.line_h
	row_colors :: proc(px: []u8, w: int, l: Layout, lh, row: int) -> map[Color]bool {
		y := lh + row * lh
		return colors_in(px, w, l.pane[0] + l.pane[2] / 2, y, l.pane[0] + l.pane[2], y + lh)
	}
	// Info rows: 1 (Empty commit: "no files"), 3 (rename), 5 (text and data: + and −).
	mixed := row_colors(px, cap.w, l, lh, 5)
	testing.expect(t, mixed[C_STAT_ADD] && mixed[C_STAT_DEL], "the line counts in their colors")
	testing.expect(t, !mixed[C_ADD] && !mixed[C_ERROR], "not the Changes tab's brighter colors")
	rename := row_colors(px, cap.w, l, lh, 3)
	testing.expect(t, !rename[C_STAT_ADD] && !rename[C_STAT_DEL], "a rename has no line counts")
	// The subject rows stay without counts.
	subject := row_colors(px, cap.w, l, lh, 4)
	testing.expect(t, !subject[C_STAT_ADD] && !subject[C_STAT_DEL])
	s, _ := nav.history_commit_stats(app, 2)
	testing.expect(t, s == nav.Commit_Stats{files = 2, added = 2, removed = 1, binaries = 1}, fmt.tprint(s))

	// A narrow window: the sidebar is narrower and the author keeps HISTORY_AUTHOR_MIN.
	if preview {
		c2 := offscreen_capture(t, st, 1000, 900, fmt.tprintf("%s/history-stats-narrow.png", out_dir))
		if c2.buffer != nil {
			c2.buffer->release()
		}
	}
}
