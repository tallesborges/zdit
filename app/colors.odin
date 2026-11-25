package main

import "core:fmt"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

import nav "../navcore"
import "../perf"
import "../syntax"

// Blocks until the current document's highlighting finishes (or `seconds` pass).
wait_for_highlight :: proc(app: ^nav.App, seconds: f64) {
	if app.doc == nil {
		return
	}
	deadline := perf.now() + seconds
	for sync.atomic_load(&app.doc.hl_state) == .Pending && perf.now() < deadline {
		time.sleep(2 * time.Millisecond)
	}
	nav.app_tick(app)
}

// --check-colors: for every highlighted token on screen, looks inside the token's
// cells in the rendered frame (device pixels, BGRA) for a pixel in the kind's color.
// Glyph stems are fully covered, so a correct frame has exact-color pixels there.
check_colors :: proc(st: ^State, c: ^Capture, l: Layout) -> int {
	app := &st.app
	d := app.doc
	state := sync.atomic_load(&d.hl_state)
	spans := nav.doc_spans(d)
	fmt.printfln("check-colors: %s, language %v, highlight %v, %d spans", d.path, d.lang, state, len(spans))
	if len(spans) == 0 {
		fmt.println("  FAIL: no syntax colors")
		return 1
	}
	px := c.buffer->contentsAsSlice([]u8)[:c.w * c.h * 4]
	gc := &st.r.gc
	v := app.view
	checked, failed: [syntax.Kind]int
	shown := 0
	last := min(v.top + app.rows, nav.line_count(d))
	for line in v.top ..< last {
		ls := nav.line_start(d, line)
		le := nav.line_end(d, line)
		y := l.text_y + (line - v.top) * gc.line_h
		si := first_span_after(spans, ls)
		for ; si < len(spans) && int(spans[si].start) < le; si += 1 {
			sp := spans[si]
			s := max(int(sp.start), ls)
			e := min(int(sp.end), le)
			if s >= e || (v.cursor >= s && v.cursor < e) {
				continue
			}
			// Skip whitespace-only parts: nothing is drawn there.
			visible := false
			for r in string(d.text[s:e]) {
				if r != ' ' && r != '\t' {
					visible = true
					break
				}
			}
			if !visible {
				continue
			}
			c0 := nav.visual_col(d, s) - v.left
			c1 := nav.visual_col(d, prev_end(d.text, e)) - v.left + 1
			if c0 < 0 || c1 > app.cols {
				continue
			}
			want := KIND_COLOR[sp.kind]
			checked[sp.kind] += 1
			if !rect_has_color(px, c.w, c.h, l.gutter_w + c0 * gc.cell_w, y, (c1 - c0) * gc.cell_w, gc.line_h, want) {
				failed[sp.kind] += 1
				if shown < 10 {
					fmt.printfln("  miss: line %d bytes %d-%d %v %q", line + 1, s, e, sp.kind, string(d.text[s:e]))
					shown += 1
				}
			}
		}
	}
	total, bad := 0, 0
	for k in syntax.Kind {
		if checked[k] == 0 {
			continue
		}
		total += checked[k]
		bad += failed[k]
		fmt.printfln("  %-11v %d tokens, %d without their color", k, checked[k], failed[k])
	}
	fmt.printfln("check-colors: %s (%d tokens on screen, %d failed)", "PASS" if bad == 0 && total > 0 else "FAIL", total, bad)
	return 0 if bad == 0 && total > 0 else 1
}

// Start offset of the last code point before `e`.
@(private = "file")
prev_end :: proc(text: []u8, e: int) -> int {
	_, w := utf8.decode_last_rune(text[:e])
	return e - max(w, 1)
}

@(private = "file")
rect_has_color :: proc(px: []u8, w, h, x, y, rw, rh: int, want: Color) -> bool {
	for yy in max(y, 0) ..< min(y + rh, h) {
		row := yy * w * 4
		for xx in max(x, 0) ..< min(x + rw, w) {
			i := row + xx * 4
			// BGRA
			if abs(int(px[i + 2]) - int(want.r)) <= 4 && abs(int(px[i + 1]) - int(want.g)) <= 4 && abs(int(px[i]) - int(want.b)) <= 4 {
				return true
			}
		}
	}
	return false
}
