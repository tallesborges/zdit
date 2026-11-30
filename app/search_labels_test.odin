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

// The / search's labels drawn, through the window's key handler: each label is a box in
// the label color with its letter, on the first cell of its match (after the gutter, as
// the view scrolls), one per label; the status bar says what they are for. A label typed
// goes there. The frame is saved as search-labels.png under ZDIT_PREVIEW_DIR when set.
@(test)
test_search_labels_screen :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_search_labels_screen: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zlabels-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	src := `use std::collections::HashMap;

pub fn cart_total(items: &[Item], tax: f64) -> f64 {
    let subtotal = items.iter().map(|i| i.price).sum::<f64>();
    let tax_amount = subtotal * tax;
    subtotal + tax_amount
}

pub fn refund_total(items: &[Item], fee: f64) -> f64 {
    let subtotal = items.iter().map(|i| i.price).sum::<f64>();
    subtotal - fee
}

fn main() {
    let items = vec![];
    println!("{}", cart_total(&items, 0.08));
    println!("{}", refund_total(&items, 1.5));
}
`
	_ = os.write_entire_file(fmt.tprintf("%s/cart.rs", dir), src)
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
	testing.expect(t, nav.open_path(app, "cart.rs"))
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
	type(st, "/subtotal")
	st.layout = layout(app, gc, W, H)
	labels := nav.search_labels(app)
	testing.expect_value(t, len(labels), 5) // subtotal on 5 lines
	build_frame(&st.r, app, st.layout)
	l := st.layout
	boxes := 0
	for inst in st.r.insts {
		if inst.uv_size.x == 0 && inst.color == C_LABEL {
			boxes += 1
		}
	}
	testing.expect_value(t, boxes, len(labels))
	// Each label's letter, in the background color, at its match's first cell.
	d := app.doc
	for lb in labels {
		row := nav.line_of(d, lb.pos) - app.view.top
		x := l.gutter_w + (nav.visual_col(d, lb.pos) - app.view.left) * gc.cell_w
		y := l.text_y + row * gc.line_h
		g := glyph_get(gc, lb.ch)
		found := false
		for inst in st.r.insts {
			if inst.uv == {f32(g.u), f32(g.v)} && inst.color == C_BG && int(inst.pos.x) >= x && int(inst.pos.x) < x + gc.cell_w && int(inst.pos.y) >= y && int(inst.pos.y) < y + gc.line_h {
				found = true
			}
		}
		testing.expectf(t, found, "label %c not drawn at its match (line %d)", lb.ch, nav.line_of(d, lb.pos) + 1)
	}
	if preview, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		offscreen_png(t, st, W, H, fmt.tprintf("%s/search-labels.png", preview))
	}
	// A label typed: its match.
	target := labels[len(labels) - 1]
	pos, ch := target.pos, target.ch
	type(st, string([]u8{u8(ch)}))
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.view.cursor, pos)
	testing.expect(t, strings.has_prefix(app.message, "/subtotal"))
}
