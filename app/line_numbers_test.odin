package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The code's line numbers, read back from a drawn frame: the cursor's line has its
// number, every other line the count of j or k that reaches it. Through closed folds the
// count is the one j and k take: pressing it reaches that row. A frame is saved as
// line-numbers.png (folds closed) under ZDIT_PREVIEW_DIR when set.

@(private = "file")
NUMS_RS :: `use std::fmt;

pub struct Point {
    pub x: i32,
    pub y: i32,
}

impl Point {
    pub fn new(x: i32, y: i32) -> Point {
        Point { x, y }
    }

    pub fn len2(&self) -> i32 {
        self.x * self.x
            + self.y * self.y
    }
}

fn main() {
    let p = Point::new(3, 4);
    println!("{}", p.len2());
}
`

// The numbers drawn in the gutter of the frame in `r`, by screen row ("" for a row
// without one), and the row of the cursor's line (its current-line band).
gutter_rows :: proc(r: ^Renderer, l: Layout) -> (rows: []string, cursor_row: int) {
	gc := &r.gc
	digit := make(map[[2]f32]rune, 10, context.temp_allocator)
	for d in '0' ..= '9' {
		g := glyph_get(gc, d)
		digit[{f32(g.u), f32(g.v)}] = d
	}
	n := (l.text_h - l.text_y) / gc.line_h + 1
	Cell :: struct {
		x:  f32,
		ch: rune,
	}
	cells := make([][dynamic]Cell, n, context.temp_allocator)
	cursor_row = -1
	for i in r.insts {
		row := (int(i.pos.y) - l.text_y) / gc.line_h
		if i.pos.y < f32(l.text_y) || row >= n {
			continue
		}
		if i.uv_size.x == 0 && i.color == C_CURLINE && int(i.pos.x) == l.code_x {
			cursor_row = row
		}
		if i.uv_size.x > 0 && int(i.pos.x) >= l.code_x && int(i.pos.x) < l.gutter_w {
			if ch, ok := digit[i.uv]; ok {
				append(&cells[row], Cell{i.pos.x, ch})
			}
		}
	}
	out := make([]string, n, context.temp_allocator)
	for &c, row in cells {
		slice.sort_by(c[:], proc(a, b: Cell) -> bool {return a.x < b.x})
		b := strings.builder_make(context.temp_allocator)
		for cell in c {
			strings.write_rune(&b, cell.ch)
		}
		out[row] = strings.to_string(b)
	}
	return out, cursor_row
}

@(test)
test_relative_line_numbers :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "znums-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/point.rs", dir), NUMS_RS)
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	W, H :: 1600, 1600 // every line fits: nothing scrolls
	frame :: proc(st: ^State) -> (rows: []string, cursor_row: int) {
		st.layout = layout(&st.app, &st.r.gc, W, H)
		build_frame(&st.r, &st.app, st.layout)
		return gutter_rows(&st.r, st.layout)
	}
	settle :: proc(st: ^State) {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			if st.app.review.pending == .None && st.app.review.job == nil {
				break
			}
			time.sleep(2 * time.Millisecond)
		}
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
			settle(st)
		}
	}
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "point.rs"))
	app.mode = .Normal

	// No folds: line 13 has its number, the others their distance.
	type(st, "13G")
	rows, cur := frame(st)
	testing.expect_value(t, cur, 12)
	want := make([dynamic]string, context.temp_allocator)
	for line in 0 ..< nav.line_count(app.doc) {
		append(&want, fmt.tprintf("%d", line + 1 if line == 12 else abs(line - 12)))
	}
	testing.expect_value(t, strings.join(rows[:len(want)], " ", context.temp_allocator), strings.join(want[:], " ", context.temp_allocator))

	// Folds closed: each number is the count of j or k that reaches its row.
	type(st, "zM")
	type(st, "20G") // `fn main`, under the closed `impl Point`
	rows, cur = frame(st)
	testing.expect_value(t, rows[cur], "20")
	home := app.view.cursor
	checked := 0
	for text, row in rows {
		if row == cur || len(text) == 0 {
			continue
		}
		app.view.cursor = home
		type(st, fmt.tprintf("%s%c", text, 'j' if row > cur else 'k'))
		_, landed := frame(st)
		testing.expectf(t, landed == row, "%s%c from row %d: row %d, want %d", text, 'j' if row > cur else 'k', cur, landed, row)
		checked += 1
	}
	testing.expect(t, checked >= 5, "too few rows checked")
	app.view.cursor = home
	if d, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		for i := 0; i < 500 && nav.doc_spans(app.doc) == nil; i += 1 {
			nav.app_tick(app)
			time.sleep(5 * time.Millisecond)
		}
		offscreen_png(t, st, 1600, 1000, fmt.tprintf("%s/line-numbers.png", d))
	}
}
