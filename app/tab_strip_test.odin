package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"

import nav "../navcore"

@(private = "file")
Tabs_Env :: struct {
	dir: string,
	st:  ^State,
}

// A folder with the given files open as tabs, in order; no window. Cells are
// Retina-sized (2x scale, odd line height).
@(private = "file")
tabs_env :: proc(t: ^testing.T, e: ^Tabs_Env, names: []string, w: int) {
	mouse = {} // no drag or hover left by another test on this thread
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-tabs-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for name in names {
		full := fmt.tprintf("%s/%s", dir, name)
		if i := strings.last_index_byte(full, '/'); i > 0 {
			_ = os.make_directory_all(full[:i])
		}
		_ = os.write_entire_file(full, "x\n")
	}
	e.st = state_new()
	st := e.st
	nav.app_init(&st.app, dir)
	start := time.tick_now()
	for !st.app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(&st.app)
		time.sleep(time.Millisecond)
	}
	for name in names {
		testing.expect(t, nav.open_path(&st.app, name))
	}
	st.app.mode = .Normal
	gc := &st.r.gc
	gc.scale = 2
	gc.cell_w = 18
	gc.line_h = 37
	st.scale = 2
	st.px_w, st.px_h = w, 1600
	tab_first = 0
	tabs_relayout(st)
}

@(private = "file")
tabs_relayout :: proc(st: ^State) {
	st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
}

@(private = "file")
tabs_free :: proc(e: ^Tabs_Env) {
	nav.app_destroy(&e.st.app)
	state_free(e.st)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

// The strip as build_tabs makes it (it keeps the scroll position).
@(private = "file")
strip_now :: proc(st: ^State) -> Tab_Strip {
	s := tab_strip(&st.app, &st.r.gc, st.layout)
	tab_first = s.first
	return s
}

// Rects tile the strip in order without overlap, inside the room left by the cues and
// the count; the active tab is visible; the hidden counts add up; every tab's pixels
// hit that tab, and the cues and count hit themselves.
@(private = "file")
check_strip :: proc(t: ^testing.T, st: ^State, loc := #caller_location) -> Tab_Strip {
	s := strip_now(st)
	l := st.layout
	n := len(st.app.tabs)
	testing.expect(t, s.first <= s.end && s.end <= n && s.end > s.first, "a tab is visible", loc = loc)
	testing.expect_value(t, s.hidden_left + (s.end - s.first) + s.hidden_right, n, loc = loc)
	lo := l.code_x + s.left[2]
	hi := (s.count[0] if s.count[2] > 0 else l.w) - s.right[2]
	if s.right[2] > 0 {
		testing.expect_value(t, s.right[0] + s.right[2], s.count[0] if s.count[2] > 0 else l.w, loc = loc)
	}
	x := lo
	for i in s.first ..< s.end {
		testing.expect_value(t, s.x[i], x, loc = loc)
		testing.expect(t, s.x[i] + s.w[i] <= hi, "tab inside its room", loc = loc)
		x += s.w[i]
		for px in ([]int{s.x[i], s.x[i] + s.w[i] / 2, s.x[i] + s.w[i] - 1}) {
			part, at := tab_part_at(s, px, l.text_y / 2)
			testing.expect(t, part == .Tab && at == i, fmt.tprintf("pixel %d hits tab %d, got %v %d", px, i, part, at), loc = loc)
		}
		testing.expect(t, tab_at(st, s.x[i] + 1, l.text_y - 1) == i, "tab_at agrees at the bottom row", loc = loc)
	}
	if s.active >= 0 {
		testing.expect(t, s.active >= s.first && s.active < s.end, "active tab visible", loc = loc)
		testing.expect_value(t, s.w[s.active], (utf8.rune_count(s.labels[s.active]) + 2) * st.r.gc.cell_w if s.end - s.first > 1 else s.w[s.active], loc = loc)
	}
	if s.hidden_right > 0 {
		// The room after the last tab is too small for a shortened one.
		testing.expect(t, hi - x < TAB_MIN_CELLS * st.r.gc.cell_w, "no unused room on the right", loc = loc)
	}
	if s.left[2] > 0 {
		part, _ := tab_part_at(s, s.left[0] + 1, 2)
		testing.expect_value(t, part, Tab_Part.Left, loc = loc)
		part, _ = tab_part_at(s, s.right[0] + s.right[2] - 1, 2)
		testing.expect_value(t, part, Tab_Part.Right, loc = loc)
		testing.expect_value(t, tab_at(st, s.left[0] + 1, 2), -1, loc = loc)
	}
	if n >= 2 {
		testing.expect(t, s.count[2] > 0 && s.count[0] + s.count[2] == l.w, "count at the right edge", loc = loc)
		testing.expect_value(t, tab_at(st, s.count[0] + 2, 2), -1, loc = loc)
	}
	testing.expect_value(t, tab_at(st, l.code_x + 1, l.text_y), -1, loc = loc) // the code
	return s
}

@(test)
test_tab_strip_wide :: proc(t: ^testing.T) {
	e: Tabs_Env
	tabs_env(t, &e, {"a.go", "src/util.go", "lib/util.go", "README.md"}, 2400)
	defer tabs_free(&e)
	s := check_strip(t, e.st)
	// Everything fits: no cues; the count says where the active tab is.
	testing.expect_value(t, s.left[2], 0)
	testing.expect_value(t, s.count_text, "4/4")
	testing.expect_value(t, s.labels[1], "src/util.go") // disambiguated, as before
	testing.expect_value(t, tab_count_help(s), "Tab 4 of 4 open files. Cmd-Shift-[ and ] switch tabs")
	testing.expect_value(t, tab_count_tip(s), "Tab 4 of 4 · ⌘⇧[ ⌘⇧] switch")
	// A single tab: no count.
	for len(e.st.app.tabs) > 1 {
		nav.tab_close(&e.st.app)
	}
	tabs_relayout(e.st)
	s = check_strip(t, e.st)
	testing.expect_value(t, s.count[2], 0)
}

@(test)
test_tab_strip_many :: proc(t: ^testing.T) {
	names := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 40 {
		append(&names, fmt.tprintf("pkg/file_with_a_name_%02d.go", i))
	}
	append(&names, "a_really_long_file_name_that_goes_on_and_on_forever_and_ever.rs")
	e: Tabs_Env
	tabs_env(t, &e, names[:], 1800) // narrow window: ~60 cells of tabs
	defer tabs_free(&e)
	app := &e.st.app
	s := check_strip(t, e.st)
	testing.expect(t, s.left[2] > 0 && s.hidden_left > 0, "overflow cues")
	testing.expect_value(t, s.count_text, "41/41")
	testing.expect_value(t, s.hidden_right, 0)
	// The long name is shortened in the middle and keeps its extension.
	last := s.labels[40]
	testing.expect(t, strings.has_suffix(last, ".rs") && strings.contains(last, "…"), last)
	testing.expect(t, strings.has_prefix(tab_count_help(s), "Tab 41 of 41 open files ("), tab_count_help(s))

	// Walking left one tab at a time: the strip moves only when the active tab would
	// leave it, by as little as needed.
	prev := s.first
	moves := 0
	for k := 39; k >= 0; k -= 1 {
		nav.tab_show(app, app.tabs[k])
		s = check_strip(t, e.st)
		if s.first != prev {
			moves += 1
			testing.expect_value(t, s.first, k) // the active tab is now the first shown
		}
		prev = s.first
	}
	testing.expect_value(t, s.first, 0)
	testing.expect(t, moves > 0 && moves < 40, "the strip scrolled in steps")
	// Back to the right: stays until the active tab reaches the right edge.
	nav.tab_show(app, app.tabs[1])
	s = check_strip(t, e.st)
	testing.expect_value(t, s.first, 0)

	// A cue click shows the nearest hidden tab on that side.
	right := s.end
	mouse_down(e.st, s.right[0] + s.right[2] / 2, 4, 1, false)
	tabs_relayout(e.st)
	testing.expect_value(t, nav.tab_index(app, app.doc), right)
	s = check_strip(t, e.st)
	testing.expect_value(t, s.active, right)
	// Middle click on a cue or the count: nothing closes.
	n := len(app.tabs)
	for p in ([][2]int{{s.left[0] + 2, 4}, {s.count[0] + 2, 4}}) {
		mouse_other(e.st, p[0], p[1], 2, true, true)
		mouse_other(e.st, p[0], p[1], 2, false, true)
	}
	testing.expect_value(t, len(app.tabs), n)
	// Middle click on the rightmost visible tab: the next hidden one slides in.
	tabs_relayout(e.st)
	s = check_strip(t, e.st)
	edge := s.end - 1
	if edge == s.active {
		edge -= 1
	}
	cx := s.x[edge] + s.w[edge] / 2
	mouse_other(e.st, cx, 4, 2, true, true)
	mouse_other(e.st, cx, 4, 2, false, true)
	tabs_relayout(e.st)
	testing.expect_value(t, len(app.tabs), n - 1)
	check_strip(t, e.st)

	// Closing tabs on the right: the strip shows more on the left, no empty room.
	nav.tab_show(app, app.tabs[len(app.tabs) - 1])
	tabs_relayout(e.st)
	check_strip(t, e.st)
	for _ in 0 ..< 5 {
		nav.tab_close(app)
	}
	tabs_relayout(e.st)
	s = check_strip(t, e.st)
	used := 0
	for i in s.first ..< s.end {
		used += s.w[i]
	}
	room := s.right[0] - (s.left[0] + s.left[2])
	if s.hidden_left > 0 {
		testing.expect(t, room - used < s.w[s.first - 1], "no room left for one more tab on the left")
	}

	// A preview file without a tab: no active tab, the count says so.
	app.doc = nil
	s = check_strip(t, e.st)
	testing.expect(t, strings.has_prefix(s.count_text, "–/"), s.count_text)
}

@(test)
test_tab_strip_too_narrow :: proc(t: ^testing.T) {
	e: Tabs_Env
	tabs_env(t, &e, {"x.go", "an_extremely_long_name_for_a_file_that_will_not_fit.go"}, 700)
	defer tabs_free(&e)
	s := check_strip(t, e.st)
	// The active tab alone is wider than the room: shown alone, shortened to fit.
	testing.expect_value(t, s.end - s.first, 1)
	testing.expect_value(t, s.first, 1)
	testing.expect(t, strings.contains(s.labels[1], "…") && strings.has_suffix(s.labels[1], ".go"), s.labels[1])
	testing.expect_value(t, s.x[1] + s.w[1], s.right[0])
}

@(test)
test_fit_middle :: proc(t: ^testing.T) {
	testing.expect_value(t, fit_middle("short.go", 28), "short.go")
	testing.expect_value(t, fit_middle("abcdefghij.go", 9), "abcd…j.go")
	testing.expect_value(t, fit_middle("héllo_wörld.rs", 7), "hél….rs")
}

// Renders the strip offscreen (Metal, no window) and checks its pixels: the active tab
// in the code's color with its accent bar, the count box, and the cues. With
// ZDIT_TAB_PREVIEW=<dir>, the frames are saved there as PNG.
@(test)
test_tab_strip_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	// The renderer and glyph cache live for the process in the app; not tracked here.
	context.allocator = runtime.heap_allocator()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_tab_strip_render: no Metal device, skipped")
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	for i in 0 ..< 18 {
		append(&names, fmt.tprintf("internal/acp/file_%02d.go", i))
	}
	append(&names, "cmd/server.go", "pkg/server.go", "README.md", "rust-toolchain.toml")
	out, _ := os.lookup_env("ZDIT_TAB_PREVIEW", context.temp_allocator)
	for width, k in ([]int{2400, 1400}) {
		e: Tabs_Env
		tabs_env(t, &e, names[:], width)
		defer tabs_free(&e)
		st := e.st
		app := &st.app
		nav.tab_show(app, app.tabs[19]) // pkg/server.go, in the middle
		testing.expect(t, renderer_init(&st.r, device))
		glyph_cache_init(&st.r.gc, device, 15, 2)
		st.r.gc.scale = 2
		tabs_relayout(st)
		layer := CA.MetalLayer.layer()
		layer->setDevice(device)
		layer->setPixelFormat(.BGRA8Unorm)
		layer->setFramebufferOnly(false)
		layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
		// The hover state of the count box, so its tooltip is drawn too.
		mouse.on_tab_part = .Count
		defer mouse.on_tab_part = .None
		capture: Capture
		if render(&st.r, layer, app, st.layout, 0, 0, &capture) < 0 || capture.buffer == nil {
			fmt.eprintln("test_tab_strip_render: no offscreen drawable, skipped")
			return
		}
		defer capture.buffer->release()
		s := tab_strip(app, &st.r.gc, st.layout)
		px := capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
		at :: proc(px: []u8, w, x, y: int) -> Color {
			i := (y * w + x) * 4
			return {px[i + 2], px[i + 1], px[i], 255}
		}
		a := s.active
		h := st.layout.text_y
		testing.expect_value(t, at(px, capture.w, s.x[a] + 2, 1), C_ACCENT) // accent bar
		testing.expect_value(t, at(px, capture.w, s.x[a] + s.w[a] / 2, h - 1), C_BG) // joined to the code
		testing.expect_value(t, at(px, capture.w, s.count[0], h / 2), C_TAB_SEP) // count's edge
		testing.expect_value(t, at(px, capture.w, s.count[0] + st.r.gc.cell_w / 2 + 1, h / 2 - h / 4), C_TAB_HOVER)
		if k == 1 {
			testing.expect(t, s.hidden_left + s.hidden_right > 0, "narrow: tabs hidden")
		}
		if len(out) > 0 {
			save_capture(&capture, fmt.tprintf("%s/tabs-%d.png", out, st.px_w))
		}
	}
}
