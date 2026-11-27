package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The status bar's terminal button, without a window: it sits right of the sidebar button
// and the status text starts after it; the Git button stays at the right. A click on it,
// from the code, the tree, or an open list, runs what Cmd-J runs (State.toggle records
// it); a click beside it does not. Hover is its own; a narrow window drops it before it
// reaches the Git button. Drawn: dim while the panel is hidden, bright with an accent
// line while it is open, and the tooltip names the action and the key. Accessibility: a
// button whose label says the same and follows the panel.
@(test)
test_terminal_button :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	mouse = {} // no drag or hover left by another test on this thread
	defer mouse = {}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-termbtn-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), "fn alpha() {}\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "main.rs"))
	app.mode = .Normal
	app.tree_shown = true
	@(static) toggles: int
	toggles = 0
	st.toggle = proc(st: ^State) {
		toggles += 1
		st.term.shown = !st.term.shown // what terminal_show does to the state drawn
	}

	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	gc := &st.r.gc
	st.scale = 2
	st.px_w, st.px_h = 2400, 1400
	relayout :: proc(st: ^State) {
		st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	relayout(st)
	l := st.layout

	// Geometry.
	sx, _, sw, _ := sidebar_button(app, gc, l)
	bx, by, bw, bh := terminal_button(app, gc, l)
	cx, _, cw, _ := changes_button(app, gc, l)
	testing.expect(t, sw > 0 && bw == 3 * gc.cell_w && bx == sx + sw)
	testing.expect(t, by == l.text_h && bh == l.h - l.text_h)
	testing.expect(t, cw > 0 && cx + cw == l.w - gc.cell_w) // the Git button: still at the right

	// Clicks: on it, as Cmd-J; next to it, not.
	mid_y := by + bh / 2
	mouse_down(st, bx + bw / 2, mid_y, 1, false)
	testing.expect_value(t, toggles, 1)
	mouse_down(st, bx + 1, by + 1, 1, false) // its top-left pixel
	testing.expect_value(t, toggles, 2)
	mouse_down(st, bx + bw + gc.cell_w, mid_y, 1, false) // the status text
	mouse_down(st, sx + sw / 2, mid_y, 1, false) // the sidebar button: the tree hides
	testing.expect_value(t, toggles, 2)
	testing.expect(t, !app.tree_shown)
	relayout(st)
	nav.handle_event(app, nav.Key.Toggle_Tree)
	relayout(st)
	testing.expect_value(t, st.layout.side_w > 0, true)
	// From the tree and from an open list, too (as Cmd-J from there).
	app.mode = .Tree
	mouse_down(st, bx + bw / 2, mid_y, 1, false)
	nav.handle_event(app, nav.Key.Ctrl_P)
	relayout(st)
	mouse_down(st, bx + bw / 2, mid_y, 1, false)
	testing.expect_value(t, toggles, 4)
	testing.expect_value(t, app.mode, nav.Mode.Picker) // the button does not close it; Cmd-J's show does
	nav.handle_event(app, nav.Key.Escape)
	// Cmd-J from the keyboard: the same call.
	handle_key(st, key_event("j", "j", 38, {.Command}))
	testing.expect_value(t, toggles, 5)
	st.term.shown = false

	// Hover: the button's own state; the sidebar button's stays off.
	relayout(st)
	mouse_hover(st, bx + bw / 2, mid_y, true)
	testing.expect(t, mouse.on_terminal && !mouse.on_sidebar)
	mouse_hover(st, sx + sw / 2, mid_y, true)
	testing.expect(t, !mouse.on_terminal && mouse.on_sidebar)
	mouse_leave(st)
	testing.expect(t, !mouse.on_terminal && !mouse.on_sidebar)

	// Drawn.
	glyphs_in :: proc(r: ^Renderer, x, y, w, h: int, color: Color) -> int {
		n := 0
		for i in r.insts {
			if i.uv_size.x > 0 && i.color == color && int(i.pos.x) >= x && int(i.pos.x) < x + w && int(i.pos.y) >= y && int(i.pos.y) < y + h {
				n += 1
			}
		}
		return n
	}
	rects_in :: proc(r: ^Renderer, x, y, w, h: int, color: Color) -> int {
		n := 0
		for i in r.insts {
			if i.uv_size.x == 0 && i.color == color && int(i.pos.x) >= x && int(i.pos.x) < x + w && int(i.pos.y) >= y && int(i.pos.y) < y + h {
				n += 1
			}
		}
		return n
	}
	first_text_x :: proc(r: ^Renderer, y, from: int) -> int {
		best := max(int)
		for i in r.insts {
			if i.uv_size.x > 0 && i.color == C_FG && int(i.pos.y) >= y && int(i.pos.x) >= from {
				best = min(best, int(i.pos.x))
			}
		}
		return best
	}
	r := &st.r
	st.r.term_shown = false
	build_frame(r, app, st.layout)
	testing.expect_value(t, glyphs_in(r, bx, by, bw, bh, C_DIM), 2) // ">_", dim
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_ACCENT), 0)
	// The file path starts after the button, as after the sidebar button before.
	testing.expect(t, first_text_x(r, by, sx + sw) >= bx + bw)
	st.r.term_shown = true
	build_frame(r, app, st.layout)
	testing.expect_value(t, glyphs_in(r, bx, by, bw, bh, C_FG), 2)
	testing.expect_value(t, rects_in(r, bx, by, bw, bh, C_ACCENT), 1) // the active line
	// The tooltip, over the code above the button.
	mouse_hover(st, bx + bw / 2, mid_y, true)
	build_frame(r, app, st.layout)
	testing.expect_value(t, rects_in(r, 0, 0, l.w, by, C_TOOLTIP), 1)
	label := "Hide terminal"
	testing.expect(t, glyphs_in(r, 0, by - 2 * gc.line_h, l.w, 2 * gc.line_h, C_FG) >= len(label) - 1)
	testing.expect_value(t, terminal_button_label(true), "Hide terminal (⌘J)")
	testing.expect_value(t, terminal_button_label(false), "Show terminal (⌘J)")
	mouse_leave(st)
	if out, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/terminal-button.png", out))
	}

	// A narrow window: the button goes before it reaches the Git button; the sidebar
	// button stays.
	for w := st.px_w; w >= 8 * gc.cell_w; w -= gc.cell_w {
		nl := layout(app, gc, w, st.px_h)
		tx, _, tw, _ := terminal_button(app, gc, nl)
		ncx, _, ncw, _ := changes_button(app, gc, nl)
		if tw > 0 {
			testing.expectf(t, tx + tw <= ncx - gc.cell_w, "width %d: over the Git button", w)
		}
		_ = ncw
	}
	nl := layout(app, gc, 10 * gc.cell_w, st.px_h)
	_, _, tw, _ := terminal_button(app, gc, nl)
	_, _, nsw, _ := sidebar_button(app, gc, nl)
	testing.expect(t, tw == 0 && nsw > 0)

	// Accessibility: a button with the label, its frame, and the state.
	st.view = msgSend(^NS.View, NS.View.alloc(), "initWithFrame:", NS.Rect{{0, 0}, {1200, 700}})
	defer st.view->release()
	chrome_init(st)
	st.term.shown = false
	chrome_sync(st)
	ax_label :: proc(el: ^NS.Object) -> string {
		s := msgSend(^NS.String, el, "accessibilityLabel")
		return strings.clone(s->odinString(), context.temp_allocator) if s != nil else ""
	}
	te := chrome.ax_term
	testing.expect(t, te != nil)
	testing.expect_value(t, ax_label(te), "Show terminal (⌘J)")
	kids := msgSend(^NS.Object, st.view, "accessibilityChildren")
	testing.expect(t, kids != nil && msgSend(NS.UInteger, kids, "count") >= 3)
	st.term.shown = true
	chrome_sync(st)
	testing.expect_value(t, ax_label(te), "Hide terminal (⌘J)")
	// AXPress: what a click does, on the next pass of the loop.
	n0 := toggles
	msgSend(NS.BOOL, te, "accessibilityPerformPress")
	chrome_tick(st)
	testing.expect_value(t, toggles, n0 + 1)
	testing.expect(t, !st.term.shown)
}
