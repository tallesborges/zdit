package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// S in the code, through the window's key handler: each node around the cursor gets a
// label box with its letter on its first character and in the cell after its last one
// (after the line's text when it ends the line), only on an end no smaller node shares;
// the status bar lists the labels. A label typed selects its node (v or V), and vaf
// selects the function the same way. The frame is saved as syntax-pick.png under
// ZDIT_PREVIEW_DIR when set.
@(test)
test_syntax_pick_screen :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_syntax_pick_screen: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zpick-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	src := `class Config:
    def get(self, *items):
        found = []
        for item in items:
            if item.mode:
                found.append(defaults.modes[item.mode] or {})
        return found
`
	_ = os.write_entire_file(fmt.tprintf("%s/config.py", dir), src)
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
	gc := &st.r.gc
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "config.py"))
	app.mode = .Normal
	for i := 0; i < 500 && nav.doc_spans(app.doc) == nil; i += 1 {
		nav.app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	W, H :: 1600, 900
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	wait_select :: proc(app: ^nav.App) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(app)
			if !app.select.pending && app.select.job == nil {
				return true
			}
			time.sleep(time.Millisecond)
		}
		return false
	}
	d := app.doc
	app.view.cursor = strings.index(string(d.text), "mode]")
	type(st, "S")
	testing.expect(t, wait_select(app))
	testing.expect(t, app.select.open)
	ranges := nav.pick_ranges(app)
	marks := nav.pick_marks(app)
	testing.expect(t, len(ranges) >= 6)
	st.layout = layout(app, gc, W, H)
	build_frame(&st.r, app, st.layout)
	l := st.layout
	boxes := 0
	for inst in st.r.insts {
		if inst.uv_size.x == 0 && inst.color == C_LABEL {
			boxes += 1
		}
	}
	testing.expect_value(t, boxes, len(marks)) // all on screen
	// Each label's letter, in the background color, at its cell.
	for m in marks {
		row := nav.line_of(d, m.pos) - app.view.top
		x := l.gutter_w + (nav.visual_col(d, m.pos) - app.view.left) * gc.cell_w
		y := l.text_y + row * gc.line_h
		g := glyph_get(gc, m.label)
		found := false
		for inst in st.r.insts {
			cx := int(inst.pos.x + inst.size.x / 2) // the glyph's middle: a w starts left of its cell
			if inst.uv == {f32(g.u), f32(g.v)} && inst.color == C_BG && cx >= x && cx < x + gc.cell_w && int(inst.pos.y) >= y && int(inst.pos.y) < y + gc.line_h {
				found = true
			}
		}
		testing.expectf(t, found, "label %c not drawn at %d (line %d)", m.label, m.pos, nav.line_of(d, m.pos) + 1)
	}
	if preview, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		offscreen_png(t, st, W, H, fmt.tprintf("%s/syntax-pick.png", preview))
	}
	// The if statement's label: its lines, linewise.
	label: rune
	for r in ranges {
		if strings.has_prefix(string(d.text[r.start:r.end]), "if item.mode") {
			label = r.label
		}
	}
	testing.expect(t, label != 0)
	type(st, string([]u8{u8(label)}))
	testing.expect(t, !app.select.open)
	testing.expect_value(t, app.visual.kind, nav.Visual_Kind.Line)
	lo, hi, _ := nav.visual_range(app)
	testing.expect_value(t, string(d.text[lo:hi]), "            if item.mode:\n                found.append(defaults.modes[item.mode] or {})\n")
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	testing.expect_value(t, app.visual.kind, nav.Visual_Kind.None)
	// vaf: the method, by lines.
	type(st, "vaf")
	testing.expect(t, wait_select(app))
	lo, hi, _ = nav.visual_range(app)
	testing.expect(t, strings.has_prefix(string(d.text[lo:hi]), "    def get(self, *items):\n") && strings.has_suffix(string(d.text[lo:hi]), "        return found\n"))
}
