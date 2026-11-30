package main

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

import nav "../navcore"

// The tab strip above the code: one tab per open file, a count of the open files at
// the right ("7/14": the active tab's place and the total), and, when the tabs do not
// fit, a cue at each end with the number of tabs hidden on that side. A click on a
// tab shows it; a click on a cue shows the nearest hidden tab; a middle click closes a
// tab (mouse.odin).
//
// tab_strip computes every rect (device pixels). The renderer, the mouse, and the
// accessibility element all use it, so what is drawn is what is hit. The strip keeps
// its scroll position (tab_first) between frames and moves it only as far as needed to
// keep the active tab in view, so switching tabs does not make the strip jump.

Tab_Strip :: struct {
	labels:       []string, // by tab index; long names shortened in the middle
	first, end:   int, // visible tabs: first ..< end
	x, w:         []int, // by tab index; valid for first ..< end
	active:       int, // -1 when the reader shows a file without a tab (a preview)
	left, right:  [4]int, // overflow cues: x, y, w, h; w == 0 when every tab fits
	count:        [4]int, // the "7/14" box; w == 0 with fewer than two tabs
	count_text:   string,
	hidden_left:  int,
	hidden_right: int,
	h:            int, // strip height
}

Tab_Part :: enum u8 {
	None,
	Tab,
	Left, // the cue for hidden tabs on the left
	Right,
	Count,
}

// First visible tab, kept between frames; written by build_tabs only. Thread-local so
// that tests on several threads do not share it; the app uses it on the main thread.
@(thread_local)
tab_first: int

TAB_MAX_CELLS :: 28 // a longer label is shortened in the middle
TAB_MIN_CELLS :: 7 // the smallest room a shortened tab is shown in (5 label cells)

C_TAB_FG :: Color{163, 168, 178, 255} // inactive labels: 6:1 on the strip
C_TAB_DIR :: Color{118, 124, 135, 255} // the folder part of a disambiguated label
C_TAB_SEP :: Color{66, 70, 79, 255}
C_TAB_HOVER :: Color{45, 48, 54, 255}
C_TAB_COUNT_BG :: Color{48, 51, 57, 255}

// `s` in at most `cells` cells: a longer string keeps its start and end around "…", so
// the extension stays visible.
fit_middle :: proc(s: string, cells: int) -> string {
	n := utf8.rune_count(s)
	if n <= cells || cells < 3 {
		return s
	}
	tail := (cells - 1) / 2
	head := cells - 1 - tail
	b := strings.builder_make(context.temp_allocator)
	i := 0
	for ch in s {
		if i < head {
			strings.write_rune(&b, ch)
		} else if i == head {
			strings.write_rune(&b, '…')
		}
		if i >= n - tail {
			strings.write_rune(&b, ch)
		}
		i += 1
	}
	return strings.to_string(b)
}

tab_strip :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (s: Tab_Strip) {
	n := len(app.tabs)
	cw := gc.cell_w
	h := l.text_y
	s.active = nav.tab_index(app, app.doc)
	s.labels = make([]string, n, context.temp_allocator)
	s.x = make([]int, n, context.temp_allocator)
	s.w = make([]int, n, context.temp_allocator)
	s.h = h
	if n == 0 || h == 0 {
		return
	}
	for d, i in app.tabs {
		label := nav.tab_label(app, d)
		if nav.doc_dirty(app, d) {
			label = strings.concatenate({"● ", label}, context.temp_allocator) // unsaved edits
		}
		s.labels[i] = fit_middle(label, TAB_MAX_CELLS)
		s.w[i] = (utf8.rune_count(s.labels[i]) + 2) * cw // one cell of padding each side
	}
	x0, x1 := l.code_x, l.code_r
	if n >= 2 {
		s.count_text = fmt.tprintf("%d/%d", s.active + 1, n) if s.active >= 0 else fmt.tprintf("–/%d", n)
		w := (utf8.rune_count(s.count_text) + 2) * cw
		s.count = {x1 - w, 0, w, h}
		x1 -= w
	}
	total := 0
	for w in s.w {
		total += w
	}
	s.end = n
	if total <= x1 - x0 {
		x := x0
		for i in 0 ..< n {
			s.x[i] = x
			x += s.w[i]
		}
		return
	}
	// Overflow: a cue at each end, wide enough for "‹" and the largest count.
	cue := (len(fmt.tprint(n)) + 2) * cw
	s.left = {x0, 0, cue, h}
	s.right = {x1 - cue, 0, cue, h}
	in0 := x0 + cue
	room := x1 - cue - in0
	span :: proc(w: []int, a, b: int) -> int { 	// tabs a ..= b
		sum := 0
		for i in a ..= b {
			sum += w[i]
		}
		return sum
	}
	f := clamp(tab_first, 0, n - 1)
	if s.active >= 0 {
		if s.active < f {
			f = s.active
		}
		for f < s.active && span(s.w, f, s.active) > room {
			f += 1
		}
	}
	fit_end :: proc(w: []int, f, room: int) -> int {
		used := 0
		for i in f ..< len(w) {
			if used + w[i] > room {
				return i
			}
			used += w[i]
		}
		return len(w)
	}
	// After closing tabs on the right: show more on the left instead of empty space.
	for f > 0 && fit_end(s.w, f, room) == n && span(s.w, f - 1, n - 1) <= room {
		f -= 1
	}
	s.first = f
	s.end = fit_end(s.w, f, room)
	if s.end == f {
		// One tab wider than the room: shown alone, its label shortened to fit.
		s.end = f + 1
		s.labels[f] = fit_middle(s.labels[f], max(room / cw - 2, 3))
		s.w[f] = room
	} else if left := room - span(s.w, f, s.end - 1); s.end < n && left >= TAB_MIN_CELLS * cw {
		// The next tab in the room that is left, shortened: it shows that more follow,
		// and a click on it works as on any tab.
		s.labels[s.end] = fit_middle(s.labels[s.end], left / cw - 2)
		s.w[s.end] = left
		s.end += 1
	}
	x := in0
	for i in s.first ..< s.end {
		s.x[i] = x
		x += s.w[i]
	}
	s.hidden_left = s.first
	s.hidden_right = n - s.end
	return
}

// The part of the strip at a point, and the tab for .Tab.
tab_part_at :: proc(s: Tab_Strip, x, y: int) -> (Tab_Part, int) {
	in_box :: proc(r: [4]int, x, y: int) -> bool {
		return r[2] > 0 && x >= r[0] && y >= r[1] && x < r[0] + r[2] && y < r[1] + r[3]
	}
	switch {
	case in_box(s.left, x, y):
		return .Left, -1
	case in_box(s.right, x, y):
		return .Right, -1
	case in_box(s.count, x, y):
		return .Count, -1
	}
	if y >= 0 && y < s.h {
		for i in s.first ..< s.end {
			if x >= s.x[i] && x < s.x[i] + s.w[i] {
				return .Tab, i
			}
		}
	}
	return .None, -1
}

// The count box's tooltip.
tab_count_tip :: proc(s: Tab_Strip) -> string {
	n := len(s.labels)
	what := fmt.tprintf("Tab %d of %d", s.active + 1, n) if s.active >= 0 else fmt.tprintf("%d tabs, this file has none", n)
	if s.hidden_left + s.hidden_right > 0 {
		what = fmt.tprintf("%s · %d hidden left, %d right", what, s.hidden_left, s.hidden_right)
	}
	return fmt.tprintf("%s · ⌘⇧[ ⌘⇧] switch", what)
}

// What the count box says to assistive apps, in words.
tab_count_help :: proc(s: Tab_Strip) -> string {
	n := len(s.labels)
	what := fmt.tprintf("Tab %d of %d open files", s.active + 1, n) if s.active >= 0 else fmt.tprintf("%d open files; this file has no tab", n)
	if s.hidden_left + s.hidden_right > 0 {
		return fmt.tprintf("%s (%d hidden left, %d right). Cmd-Shift-[ and ] switch tabs", what, s.hidden_left, s.hidden_right)
	}
	return fmt.tprintf("%s. Cmd-Shift-[ and ] switch tabs", what)
}

@(private = "file")
push_tip :: proc(r: ^Renderer, l: Layout, text: string, right_x, y: int) {
	gc := &r.gc
	cells := min(utf8.rune_count(text), max((l.code_r - l.code_x) / gc.cell_w - 2, 4))
	w := (cells + 2) * gc.cell_w
	th := gc.line_h + gc.line_h / 2
	x := clamp(right_x - w, l.code_x, max(l.code_r - w, l.code_x))
	push_rect(r, x - 1, y - 1, w + 2, th + 2, C_BORDER)
	push_rect(r, x, y, w, th, C_TOOLTIP)
	push_clipped(r, text, x + gc.cell_w, y + (th - gc.line_h) / 2, C_FG, cells)
}

build_tabs :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	cw := gc.cell_w
	h := l.text_y
	line := max(1, cw / 8)
	s := tab_strip(app, gc, l)
	tab_first = s.first
	push_rect(r, l.code_x, 0, l.code_r - l.code_x, h, C_PANEL)
	push_rect(r, l.code_x, h - line, l.code_r - l.code_x, line, C_BORDER)
	top := (h - gc.line_h) / 2
	sep_inset := h / 5
	for i in s.first ..< s.end {
		d := app.tabs[i]
		x, w := s.x[i], s.w[i]
		active := i == s.active
		hover := mouse.on_tab_part == .Tab && mouse.on_tab == i + 1
		label := s.labels[i]
		dir := strings.last_index_byte(label, '/') + 1 // folder part of "dir/name"
		name_color := C_TAB_FG
		switch {
		case active:
			// Joined to the code below: the code's color, no bottom border, an accent
			// bar on top, and edges on both sides.
			push_rect(r, x, 0, w, h, C_BG)
			push_rect(r, x, 0, w, max(2, cw / 6), C_ACCENT)
			push_rect(r, x, 0, line, h, C_TAB_SEP)
			push_rect(r, x + w - line, 0, line, h, C_TAB_SEP)
			name_color = C_FG
		case hover:
			push_rect(r, x, 0, w, h - line, C_TAB_HOVER)
			name_color = C_FG
		}
		if d.missing {
			name_color = C_ERROR // deleted on disk
		}
		cell := 0
		for ch, b in label {
			c := name_color
			if b < dir && !d.missing {
				c = C_TAB_DIR
			}
			if ch != ' ' {
				push_rune(r, ch, x + (1 + cell) * cw, top, c)
			}
			cell += 1
		}
		// A divider after each tab that does not touch the active one.
		if !active && i + 1 != s.active && i + 1 < s.end {
			push_rect(r, x + w - line, sep_inset, line, h - 2 * sep_inset, C_TAB_SEP)
		}
	}
	// Overflow cues: "‹3" and "2›", each on its own button face.
	cue :: proc(r: ^Renderer, box: [4]int, hidden: int, left, hover: bool, top: int) {
		gc := &r.gc
		if box[2] == 0 {
			return
		}
		inset := max(2, box[3] / 8)
		face := C_TAB_HOVER if hover && hidden > 0 else C_TAB_COUNT_BG
		push_rect(r, box[0] + inset / 2, inset, box[2] - inset, box[3] - 2 * inset, face)
		color := C_FG if hidden > 0 else C_DIM
		num := fmt.tprint(hidden) if hidden > 0 else ""
		cells := utf8.rune_count(num) + 1
		x := box[0] + (box[2] - cells * gc.cell_w) / 2
		if left {
			push_rune(r, '‹', x, top, color)
			push_str(r, num, x + gc.cell_w, top, color)
		} else {
			push_str(r, num, x, top, color)
			push_rune(r, '›', x + (cells - 1) * gc.cell_w, top, color)
		}
	}
	cue(r, s.left, s.hidden_left, true, mouse.on_tab_part == .Left, top)
	cue(r, s.right, s.hidden_right, false, mouse.on_tab_part == .Right, top)
	if s.count[2] > 0 {
		c := s.count
		inset := max(2, h / 8)
		push_rect(r, c[0], 0, line, h, C_TAB_SEP)
		push_rect(r, c[0] + cw / 2, inset, c[2] - cw, h - 2 * inset, C_TAB_HOVER if mouse.on_tab_part == .Count else C_TAB_COUNT_BG)
		push_str(r, s.count_text, c[0] + cw, top, C_FG)
	}
	// Tooltips under the strip, over the code.
	#partial switch mouse.on_tab_part {
	case .Count:
		push_tip(r, l, tab_count_tip(s), s.count[0] + s.count[2], h + gc.line_h / 4)
	case .Left:
		if s.hidden_left > 0 {
			tip := fmt.tprintf("%d hidden left · click: %s", s.hidden_left, s.labels[s.first - 1])
			push_tip(r, l, tip, s.left[0] + (utf8.rune_count(tip) + 2) * cw, h + gc.line_h / 4)
		}
	case .Right:
		if s.hidden_right > 0 {
			push_tip(r, l, fmt.tprintf("%d hidden right · click: %s", s.hidden_right, s.labels[s.end]), s.right[0] + s.right[2], h + gc.line_h / 4)
		}
	}
}
