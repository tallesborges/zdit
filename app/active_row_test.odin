package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import CA "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The open document's row in the folder tree and in the Git changes sidebar: an accent
// bar at the left edge, and the name not in the accent color: in the tree, its Git
// status color (a modified file: amber), as for any changed file; in the sidebar, the
// text color. An ignored open file keeps the ignored dim color. Rendered offscreen with Metal; no
// window. With ZDIT_ACTIVE_ROW_PREVIEW=<dir>, the frame is saved there as PNG.
@(test)
test_active_row_name_color :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_active_row_name_color: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-active-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	script := `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
printf '*.log\n' > .gitignore
printf 'one\n' > main.rs
printf 'one\n' > other.rs
git add -A && git commit -q -m base
printf 'two\n' > main.rs
printf 'x\n' > debug.log
`
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return
	}

	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	tick_until :: proc(app: ^nav.App, pred: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(app)
			if pred(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, tick_until(app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, renderer_init(&st.r, device))
	glyph_cache_init(&st.r.gc, device, 15, 2)
	st.scale = 2
	st.px_w, st.px_h = 2400, 1200
	app.tree_shown = true
	nav.handle_event(app, nav.Key.Changes)
	testing.expect(t, tick_until(app, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	// Show ignored paths in the tree (dimmed), so debug.log has a row.
	nav.toggle_ignored(app)
	testing.expect(t, tick_until(app, proc(app: ^nav.App) -> bool {
		for r in app.tree.rows {
			if app.tree.nodes[r].path == "debug.log" {
				return true
			}
		}
		return false
	}))
	gc := &st.r.gc
	g := tree_geom(gc)
	cw, lh := gc.cell_w, gc.line_h
	preview, _ := os.lookup_env("ZDIT_ACTIVE_ROW_PREVIEW", context.temp_allocator)

	Want :: struct {
		path:    string,
		name:    Color, // the name's color in the tree
		changes: bool, // also a row in the changes sidebar
	}
	for w in ([]Want{{"main.rs", TREE_KIND_COLOR[.Modified], true}, {"debug.log", C_IGNORED, false}}) {
		testing.expect(t, nav.open_path(app, w.path))
		app.mode = .Normal
		st.layout = layout(app, gc, st.px_w, st.px_h)
		l := st.layout
		layer := CA.MetalLayer.layer()
		layer->setDevice(device)
		layer->setPixelFormat(.BGRA8Unorm)
		layer->setFramebufferOnly(false)
		layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
		capture: Capture
		if render(&st.r, layer, app, l, 0, 0, &capture) < 0 || capture.buffer == nil {
			fmt.eprintln("test_active_row_name_color: no offscreen drawable, skipped")
			return
		}
		defer capture.buffer->release()
		px := capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
		colors_in :: proc(px: []u8, w, x0, y0, rw, rh: int) -> map[Color]bool {
			m := make(map[Color]bool, 16, context.temp_allocator)
			for y in y0 ..< y0 + rh {
				for x in x0 ..< x0 + rw {
					i := (y * w + x) * 4
					m[{px[i + 2], px[i + 1], px[i], 255}] = true
				}
			}
			return m
		}
		name_cells := len(w.path) // ASCII names

		// The folder tree: the row of the open file.
		tr := &app.tree
		row := -1
		for i in tr.scroll ..< min(tr.scroll + app.tree_rows, len(tr.rows)) {
			if tr.nodes[tr.rows[i]].path == w.path {
				row = i
			}
		}
		if testing.expectf(t, row >= 0, "%s: no tree row", w.path) {
			n := &tr.nodes[tr.rows[row]]
			y := (row - tr.scroll + 1) * lh
			x := g.pad + int(n.depth) * g.indent + g.name_x
			name := colors_in(px, capture.w, x, y, name_cells * cw, lh)
			testing.expectf(t, name[w.name], "%s: tree name not in %v", w.path, w.name)
			testing.expectf(t, !name[C_ACCENT], "%s: tree name in the accent color", w.path)
			bar := colors_in(px, capture.w, 0, y + lh / 2, 1, 1)
			testing.expectf(t, bar[C_ACCENT], "%s: no accent bar in the tree", w.path)
		}

		// The changes sidebar: the same file's row.
		if w.changes {
			c := &app.changes
			crow := -1
			for r, i in c.rows {
				if r.kind == .File && c.result.files[r.index].path == w.path {
					crow = i
				}
			}
			if testing.expectf(t, crow >= 0 && crow >= c.scroll, "%s: no changes row", w.path) {
				r := c.rows[crow]
				y := lh + (crow - c.scroll) * lh
				x := pane_depth_x(gc, l, r.depth) + g.name_x
				name := colors_in(px, capture.w, x, y, name_cells * cw, lh)
				testing.expectf(t, name[C_FG], "%s: changes name not in the text color", w.path)
				testing.expectf(t, !name[C_ACCENT], "%s: changes name in the accent color", w.path)
				bar := colors_in(px, capture.w, l.pane[0] + max(1, cw / 8) + 1, y + lh / 2, 1, 1) // inside the bar, right of the edge line
				testing.expectf(t, bar[C_ACCENT], "%s: no accent bar in the changes sidebar", w.path)
			}
		}
		if len(preview) > 0 {
			testing.expect_value(t, save_capture(&capture, fmt.tprintf("%s/active-row-%s.png", preview, w.path)), 0)
		}
	}
}
