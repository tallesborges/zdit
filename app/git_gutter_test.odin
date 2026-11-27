package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The Git gutter drawn offscreen (render.odin, build_git_gutter): with the Git sidebar
// hidden and before any ]c, added lines have the green bar, changed lines the blue one,
// a removal its red tick, a staged change the dimmer color; unchanged lines and the
// code itself stay as they were. With ZDIT_PREVIEW_DIR, the frame is saved as PNG.

@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
i=1; while [ $i -le 30 ]; do echo "line $i"; i=$((i + 1)); done > main.txt
git add -A
git commit -q -m base
awk 'NR == 25 { print; print "staged new"; next } { print }' main.txt > t && mv t main.txt
git add main.txt
awk 'NR == 3 { print "line 3 changed"; next } NR == 10 { print; print "new a"; print "new b"; next } NR == 20 || NR == 21 { next } { print }' main.txt > t && mv t main.txt
`

@(test)
test_git_gutter_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_git_gutter_render: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-gutter-app-*", context.allocator)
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
	testing.expect(t, nav.open_path(app, "main.txt"))
	app.mode = .Normal
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil && len(nav.gutter_marks(app, app.doc)) == 4}))
	testing.expect(t, !app.changes.shown && app.changes.mark.doc == nil)
	app.view.cursor = nav.line_start(app.doc, 27) // the cursor line away from the marks
	out_dir, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	cap := offscreen_capture(t, st, 1600, 1400, fmt.tprintf("%s/git-gutter.png", out_dir) if preview else "")
	if cap.buffer == nil {
		return
	}
	defer cap.buffer->release()
	px := cap.buffer->contentsAsSlice([]u8)[:cap.w * cap.h * 4]
	l := st.layout
	lh := st.r.gc.line_h
	testing.expect_value(t, app.view.top, 0)
	at :: proc(px: []u8, w, x, y: int) -> Color {
		i := (y * w + x) * 4
		return {px[i + 2], px[i + 1], px[i], 255}
	}
	// A pixel in the bar's middle, on 1-based line `n`.
	bar :: proc(px: []u8, w: int, l: Layout, lh, n: int) -> Color {
		return at(px, w, l.code_x + 1, l.text_y + (n - 1) * lh + lh / 2)
	}
	staged := gutter_color({kind = .Added, staged = true})
	testing.expect_value(t, bar(px, cap.w, l, lh, 3), C_GUTTER_MOD) // line 3 changed
	testing.expect_value(t, bar(px, cap.w, l, lh, 11), C_GUTTER_ADD) // new a
	testing.expect_value(t, bar(px, cap.w, l, lh, 12), C_GUTTER_ADD) // new b
	testing.expect_value(t, bar(px, cap.w, l, lh, 26), staged) // staged new
	testing.expect(t, staged != C_GUTTER_ADD)
	for n in ([]int{1, 2, 4, 10, 13, 25}) {
		c := bar(px, cap.w, l, lh, n)
		testing.expectf(t, c != C_GUTTER_ADD && c != C_GUTTER_MOD && c != C_GUTTER_DEL, "line %d is marked", n)
	}
	// The removal (lines 20-21, now after line 21 "line 19"): a tick on the edge
	// between lines 21 and 22, not along either line.
	edge := l.text_y + 21 * lh
	testing.expect_value(t, at(px, cap.w, l.code_x + 1, edge), C_GUTTER_DEL)
	testing.expect(t, bar(px, cap.w, l, lh, 21) != C_GUTTER_DEL && bar(px, cap.w, l, lh, 22) != C_GUTTER_DEL)
	// The code's background is not tinted.
	testing.expect_value(t, at(px, cap.w, l.gutter_w + 40 * st.r.gc.cell_w, l.text_y + 10 * lh + lh / 2), C_BG)
}
