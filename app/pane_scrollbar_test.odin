package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The Git sidebar's scroll bar, in both tabs, driven with mouse coordinates: hover
// widens it, the thumb drags the list, the track pages it, and none of that moves the
// selection, opens a row, takes the keyboard, or reads more History. It hides when the
// rows fit, follows a filter and a resize, leaves room for the counts, and does not
// take the left edge's resize. Headless: fixed cell metrics, no window; with
// ZDIT_PREVIEW_DIR, offscreen frames are saved as PNG.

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
printf 'one\n' > a.txt
i=1; while [ $i -le 300 ]; do echo "line $i"; i=$((i + 1)); done > long.txt
git add -A
GIT_AUTHOR_DATE=1600000000 GIT_COMMITTER_DATE=1600000000 git commit -q -m root
{
i=1
while [ $i -le 230 ]; do
	echo "commit refs/heads/main"
	echo "committer Me <me@example.com> $((1700000000 + i)) +0000"
	echo "data <<EOT"; echo "commit number $i"; echo "EOT"
	if [ $i = 1 ]; then echo "from refs/heads/main^0"; fi
	echo "M 100644 inline f.txt"; echo "data <<EOT"; echo "$i"; echo "EOT"; echo
	i=$((i + 1))
done
} | git fast-import --quiet
git reset -q --hard
i=1; while [ $i -le 40 ]; do mkdir -p "d$i"; printf 'n\n' > "d$i/new_file_$i.txt"; i=$((i + 1)); done
i=1; while [ $i -le 200 ]; do echo "two $i"; i=$((i + 1)); done >> a.txt # a long diff: shown with the sidebar, it has a scroll bar too
`

@(test)
test_pane_scrollbar :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-pane-bar-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup: %s%s", string(out), string(errout)) {
		return
	}
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	mouse, pane_mouse = {}, {}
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
	testing.expect(t, nav.open_path(app, "long.txt"))
	app.mode = .Normal
	W, H :: 2400, 1000
	relayout :: proc(st: ^State, w := W, h := H) {
		st.px_w, st.px_h = w, h
		st.layout = layout(&st.app, &st.r.gc, w, h)
	}
	up :: proc(st: ^State) {
		mouse.drag = .None
		mouse.drag_bar = .None
	}

	// Changes: the sidebar shown with the bar button; the code keeps the keyboard.
	nav.toggle_changes_pane(app)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	c := &app.changes
	relayout(st)
	l := st.layout
	testing.expect(t, len(c.rows) > c.view_rows, fmt.tprintf("%d rows, %d shown", len(c.rows), c.view_rows))
	b := pane_vbar(app, l)
	testing.expect(t, b.track[2] >= bar_size(gc) && b.track[2] >= int(7 * gc.scale))
	testing.expect_value(t, b.track[0] + b.track[2], l.pane[0] + l.pane[2]) // at the right edge
	testing.expect_value(t, b.track[1], LH) // under the title
	testing.expect_value(t, b.track[3], c.view_rows * LH)
	testing.expect(t, pane_text_right(gc, l) <= b.track[0] - CW / 4) // the counts end before it
	bx := b.track[0] + b.track[2] / 2

	// Hover: the bar, not a row; the arrow cursor.
	mouse_hover(st, bx, LH + 3 * LH, true)
	testing.expect_value(t, mouse.on_bar, Bar_Kind.Pane_V)
	testing.expect_value(t, pane_mouse.row, 0)
	sel, doc, jumps := c.sel, app.doc, len(app.jumps)

	// Drag the thumb to the bottom: the list scrolls to its end; nothing else changes.
	start, length := bar_thumb(b)
	grab_y := b.track[1] + start + length / 2
	mouse_down(st, bx, grab_y, 1, false)
	testing.expect(t, mouse.drag == .Bar && mouse.drag_bar == .Pane_V)
	mouse_dragged(st, bx, b.track[1] + b.track[3] + 400)
	testing.expect_value(t, c.scroll, len(c.rows) - c.view_rows)
	mouse_dragged(st, bx + 300, b.track[1] - 400) // and to the top, off to the side
	testing.expect_value(t, c.scroll, 0)
	mouse_dragged(st, bx, grab_y + b.track[3] / 3)
	mid := c.scroll
	testing.expect(t, mid > 0 && mid < len(c.rows) - c.view_rows)
	up(st)
	testing.expect(t, c.sel == sel && app.doc == doc && len(app.jumps) == jumps && app.mode == .Normal)

	// The track: a page down below the thumb, a page up above it; no drag.
	relayout(st)
	b = pane_vbar(app, st.layout)
	start, length = bar_thumb(b)
	mouse_down(st, bx, b.track[1] + b.track[3] - 2, 1, false)
	testing.expect_value(t, c.scroll, min(mid + c.view_rows - 1, len(c.rows) - c.view_rows))
	mouse_dragged(st, bx, b.track[1])
	testing.expect_value(t, c.scroll, min(mid + c.view_rows - 1, len(c.rows) - c.view_rows)) // no drag
	up(st)
	relayout(st)
	b = pane_vbar(app, st.layout)
	before := c.scroll
	mouse_down(st, bx, b.track[1] + 1, 1, false)
	testing.expect_value(t, c.scroll, max(before - (c.view_rows - 1), 0))
	up(st)
	testing.expect(t, c.sel == sel && app.mode == .Normal)

	// With the keyboard in the sidebar, it stays there.
	nav.focus_changes(app)
	relayout(st)
	b = pane_vbar(app, st.layout)
	mouse_down(st, bx, b.track[1] + b.track[3] - 2, 1, false)
	up(st)
	testing.expect(t, app.mode == .Changes && c.sel == sel)

	// The wheel still scrolls on its own.
	wheel := c.scroll
	testing.expect(t, changes_pane_scroll(st, st.layout.pane[0] + CW * 4, LH * 3, 2))
	testing.expect_value(t, c.scroll, min(wheel + 2, len(c.rows) - c.view_rows))
	testing.expect(t, c.sel == sel && mouse.drag == .None)

	// The left edge still resizes; the bar is at the other side.
	relayout(st)
	l = st.layout
	cols := c.cols
	mouse_down(st, l.pane[0] + 1, LH * 4, 1, false)
	testing.expect_value(t, mouse.drag, Drag.Pane_Divider)
	mouse_dragged(st, l.pane[0] - 10 * CW, LH * 4)
	up(st)
	testing.expect(t, c.cols != cols)
	relayout(st)
	b = pane_vbar(app, st.layout)
	testing.expect_value(t, b.track[0] + b.track[2], st.layout.pane[0] + st.layout.pane[2])

	// A filter that fits: no bar (now, and after the next layout); a click there selects
	// the row as usual.
	for r in "/a.txt" {
		nav.handle_event(app, r)
	}
	testing.expect(t, len(c.rows) <= c.view_rows)
	testing.expect_value(t, pane_vbar(app, st.layout).track[2], 0)
	relayout(st)
	testing.expect_value(t, st.layout.sbar[2], 0)
	testing.expect(t, pane_text_right(gc, st.layout) == st.layout.pane[0] + st.layout.pane[2] - CW / 2)
	nav.handle_event(app, nav.Key.Escape)
	relayout(st)
	testing.expect(t, st.layout.sbar[2] > 0)

	// A shorter window: fewer rows shown, the track follows.
	relayout(st, W, 600)
	testing.expect_value(t, st.layout.sbar[3], c.view_rows * LH)
	testing.expect(t, st.layout.sbar[1] + st.layout.sbar[3] <= st.layout.pane[3])

	// A narrow window: the sidebar covers the code; its bar wins over the code's. The
	// reader shows the selected file's diff (read first).
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return len(app.diff.jobs) == 0 && !app.changes.peek.pending}))
	relayout(st, 60 * CW, H)
	l = st.layout
	testing.expect(t, l.code_r == l.w && l.vbar[2] > 0 && l.sbar[2] > 0)
	mouse_hover(st, l.sbar[0] + l.sbar[2] / 2, LH * 2, true)
	testing.expect_value(t, mouse.on_bar, Bar_Kind.Pane_V)
	top := app.view.top
	b = pane_vbar(app, l)
	mouse_down(st, l.sbar[0] + 1, l.sbar[1] + l.sbar[3] - 2, 1, false)
	up(st)
	testing.expect_value(t, app.view.top, top)
	relayout(st)

	// History: 200 commits read, more on the last row. Dragging to the end reads no more.
	nav.focus_changes(app)
	nav.sidebar_show_tab(app, .History)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.history.loaded && !nav.history_reading(app)}))
	h := &app.history
	testing.expect_value(t, len(h.commits), nav.HISTORY_PAGE)
	relayout(st)
	b = pane_vbar(app, st.layout)
	testing.expect_value(t, b.total, len(h.rows))
	hsel := h.sel
	start, length = bar_thumb(b)
	mouse_down(st, bx, b.track[1] + start + 1, 1, false)
	mouse_dragged(st, bx, b.track[1] + b.track[3] + 100)
	up(st)
	testing.expect_value(t, h.scroll, len(h.rows) - h.view_rows)
	for _ in 0 ..< 20 {
		nav.app_tick(app)
	}
	testing.expect(t, !nav.history_reading_more(app) && len(h.commits) == nav.HISTORY_PAGE)
	testing.expect(t, h.sel == hsel && app.mode == .Changes)
	// The History counts end before the bar too (the same right edge).
	testing.expect(t, pane_text_right(gc, st.layout) < st.layout.sbar[0])

	out_dir, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		return
	}
	if !testing.expect(t, renderer_init(&st.r, device)) {
		return
	}
	defer delete(st.r.insts)
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	gc = &st.r.gc
	nav.history_scroll(app, -40)
	relayout(st, 1800, 900)
	// Hover: the track and the wider thumb in the hover color; away: the thin thumb.
	sb := st.layout.sbar
	mouse_hover(st, sb[0] + sb[2] / 2, sb[1] + sb[3] / 2, true)
	path := fmt.tprintf("%s/pane-bar-hover.png", out_dir) if preview else ""
	cap := offscreen_capture(t, st, 1800, 900, path)
	if cap.buffer == nil {
		return
	}
	px := cap.buffer->contentsAsSlice([]u8)[:cap.w * cap.h * 4]
	color_at :: proc(px: []u8, w, x, y: int) -> Color {
		i := (y * w + x) * 4
		return {px[i + 2], px[i + 1], px[i], 255}
	}
	b = pane_vbar(app, st.layout)
	start, length = bar_thumb(b)
	testing.expect_value(t, color_at(px, cap.w, sb[0] + 1, sb[1] + start + length / 2), C_BAR_HOVER)
	testing.expect_value(t, color_at(px, cap.w, sb[0] + 1, sb[1] + (start + length + 4 if start < sb[3] / 2 else start - 4)), C_BAR_TRACK)
	cap.buffer->release()
	mouse_hover(st, st.layout.pane[0] + 6 * gc.cell_w, sb[1] + sb[3] / 2, true)
	testing.expect_value(t, mouse.on_bar, Bar_Kind.None)
	cap = offscreen_capture(t, st, 1800, 900, fmt.tprintf("%s/pane-bar.png", out_dir) if preview else "")
	if cap.buffer == nil {
		return
	}
	px = cap.buffer->contentsAsSlice([]u8)[:cap.w * cap.h * 4]
	testing.expect_value(t, color_at(px, cap.w, sb[0] + sb[2] - 1, sb[1] + start + length / 2), C_BAR_THUMB)
	testing.expect(t, color_at(px, cap.w, sb[0] + 1, sb[1] + start + length / 2) != C_BAR_THUMB)
	cap.buffer->release()
	if preview {
		nav.sidebar_show_tab(app, .Changes)
		relayout(st, 1800, 900)
		offscreen_png(t, st, 1800, 900, fmt.tprintf("%s/pane-bar-changes.png", out_dir))
	}
}
