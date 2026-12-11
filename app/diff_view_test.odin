package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The diff view on screen (render_diff.odin): Split draws the old text left and the new
// text right on the same rows, with an empty side across from added lines; Inline shows
// both line numbers. A click in either half puts the cursor on that row and column; a
// click on hidden lines shows them. With ZDIT_PREVIEW_DIR set, the Inline and Split
// frames are saved there as PNG.

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32

@(private = "file")
SOURCE :: `use std::collections::HashMap;

pub struct Inventory {
    items: HashMap<String, u32>,
}

impl Inventory {
    pub fn new() -> Self {
        Inventory { items: HashMap::new() }
    }

    pub fn add(&mut self, name: &str, count: u32) {
        *self.items.entry(name.to_string()).or_insert(0) += count;
    }

    pub fn remove(&mut self, name: &str, count: u32) -> bool {
        match self.items.get_mut(name) {
            Some(have) if *have >= count => {
                *have -= count;
                true
            }
            _ => false,
        }
    }

    pub fn total(&self) -> u32 {
        self.items.values().sum()
    }

    pub fn names(&self) -> Vec<&String> {
        self.items.keys().collect()
    }
}

fn main() {
    let mut inv = Inventory::new();
    inv.add("apple", 3);
    inv.add("pear", 2);
    println!("{}", inv.total());
}
`

// Line 13 replaced by four lines; line 22 ("_ => false,") by two; lines 29-32 (a
// blank line and names) removed.
@(private = "file")
SCRIPT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
git add -A && git commit -q -m base
awk '
NR==13{print "        if count == 0 {"; print "            return;"; print "        }"; print "        *self.items.entry(name.to_owned()).or_default() += count;"; next}
NR==22{print "            Some(_) => false,"; print "            None => false,"; next}
NR>=29&&NR<=32{next}
{print}' inventory.rs > .t && cat .t > inventory.rs
rm .t
`

@(private = "file")
Env :: struct {
	dir: string,
	st:  ^State,
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-diffview-app-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	_ = os.write_entire_file(fmt.tprintf("%s/inventory.rs", dir), SOURCE)
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return false
	}
	e.st = state_new()
	st := e.st
	st.r.gc.cell_w, st.r.gc.line_h, st.r.gc.scale = CW, LH, 2
	nav.app_init(&st.app, dir)
	start := time.tick_now()
	for !st.app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(&st.app)
		time.sleep(time.Millisecond)
	}
	return true
}

@(private = "file")
free_env :: proc(e: ^Env) {
	if e.st != nil {
		nav.app_destroy(&e.st.app)
		state_free(e.st)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
wait :: proc(t: ^testing.T, app: ^nav.App, cond: proc(app: ^nav.App) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		if cond(app) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	testing.expect(t, false, "timed out", loc = loc)
	return false
}

// The ASCII glyphs drawn on screen row `row` between x0 and x1, in order, without the
// blanks (a glyph belongs where its middle is).
@(private = "file")
screen_text :: proc(r: ^Renderer, l: Layout, row, x0, x1: int) -> string {
	gc := &r.gc
	chars := make(map[[4]f32]rune, 128, context.temp_allocator)
	for ch in rune(33) ..= 126 {
		g := glyph_get(gc, ch)
		chars[{f32(g.u), f32(g.v), f32(g.w), f32(g.h)}] = ch
	}
	Cell :: struct {
		x:  int,
		ch: rune,
	}
	cells := make([dynamic]Cell, context.temp_allocator)
	y0 := l.text_y + row * gc.line_h
	for i in r.insts {
		x, y := int(i.pos.x + i.size.x / 2), int(i.pos.y + i.size.y / 2)
		if i.uv_size.x == 0 || x < x0 || x >= x1 || y < y0 || y >= y0 + gc.line_h {
			continue
		}
		if ch, ok := chars[{i.uv.x, i.uv.y, i.uv_size.x, i.uv_size.y}]; ok {
			append(&cells, Cell{x, ch})
		}
	}
	slice.sort_by(cells[:], proc(a, b: Cell) -> bool {return a.x < b.x})
	b := strings.builder_make(context.temp_allocator)
	for c in cells {
		strings.write_rune(&b, c.ch)
	}
	return strings.to_string(b)
}

// Whether a rectangle of `color` starts at x on screen row `row`.
@(private = "file")
has_rect :: proc(r: ^Renderer, l: Layout, row, x: int, color: Color) -> bool {
	y := l.text_y + row * r.gc.line_h
	for i in r.insts {
		if i.uv_size.x == 0 && i.color == color && int(i.pos.x) == x && int(i.pos.y) == y {
			return true
		}
	}
	return false
}

// The screen row of the first row of `kind` with old line `old` / new line `new`
// (-2: any).
@(private = "file")
screen_row :: proc(app: ^nav.App, kind: nav.Diff_Row_Kind, old, new: int) -> int {
	v := nav.diff_view_shown(app)
	for row, i in v.rows {
		if row.kind == kind && (old == -2 || row.old_line == old) && (new == -2 || row.new_line == new) {
			return i - app.view.top
		}
	}
	return -1
}

@(test)
test_diff_view_screen :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	st := e.st
	app := &st.app
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	cw, lh := st.r.gc.cell_w, st.r.gc.line_h
	app.tree_shown = false
	W, H :: 1600, 1400

	// Cmd-0, the file, d: its diff, Inline.
	nav.open_changes(app)
	if !wait(t, app, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil}) {
		return
	}
	c := &app.changes
	for row, i in c.rows {
		if row.kind == .File && row.path == "inventory.rs" {
			c.sel = i
		}
	}
	nav.handle_event(app, 'd')
	if !wait(t, app, proc(app: ^nav.App) -> bool {
		v := nav.diff_view_shown(app)
		return v != nil && v.loaded && len(app.diff.jobs) == 0
	}) {
		return
	}
	nav.hide_changes(app)
	v := nav.diff_view_shown(app)
	testing.expect_value(t, v.mode, nav.Diff_Mode.Inline)
	nav.handle_event(app, 'g')
	nav.handle_event(app, 'g')
	st.layout = layout(app, &st.r.gc, W, H)
	l := st.layout
	build_frame(&st.r, app, l)
	// Inline: the old and the new number, then the sign and the text.
	nums := l.gutter_w - 2 * cw // where the sign starts
	row := screen_row(app, .Context, 11, 11) // "pub fn add", line 12 on both sides
	testing.expect_value(t, screen_text(&st.r, l, row, l.code_x, nums), "1212")
	testing.expect_value(t, screen_text(&st.r, l, row, l.gutter_w, l.code_r), "pubfnadd(&mutself,name:&str,count:u32){")
	row = screen_row(app, .Removed, 12, -1)
	testing.expect_value(t, screen_text(&st.r, l, row, l.code_x, nums), "13")
	testing.expect(t, has_rect(&st.r, l, row, l.code_x, C_DIFF_DEL_BG))
	row = screen_row(app, .Added, -1, 12)
	testing.expect_value(t, screen_text(&st.r, l, row, l.code_x, nums), "13")
	testing.expect(t, has_rect(&st.r, l, row, l.code_x, C_DIFF_ADD_BG))

	dir, save := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if save {
		pane_mouse = {}
		app.view.cursor = nav.line_start(app.doc, screen_row(app, .Removed, 12, -1))
		offscreen_png(t, st, W, H, fmt.tprintf("%s/diff-view-inline.png", dir))
	}

	// d s: Split. A changed row: the old text left, the new text right.
	nav.handle_event(app, 'd')
	nav.handle_event(app, 's')
	testing.expect_value(t, v.mode, nav.Diff_Mode.Split)
	nav.handle_event(app, 'g')
	nav.handle_event(app, 'g')
	st.layout = layout(app, &st.r.gc, W, H)
	l = st.layout
	testing.expect(t, l.split_x > l.code_x)
	build_frame(&st.r, app, l)
	row = screen_row(app, .Changed, 12, 12)
	left := screen_text(&st.r, l, row, l.code_x, l.split_x)
	testing.expectf(t, strings.has_prefix(left, "13*self.items.entry(name.to_"), "left: %q", left)
	testing.expect_value(t, screen_text(&st.r, l, row, l.split_x, l.code_r), "13+ifcount==0{")
	// The lines added after it: nothing on the left.
	row = screen_row(app, .Added, -1, 13)
	testing.expect(t, has_rect(&st.r, l, row, l.code_x, C_DIFF_EMPTY))
	testing.expect_value(t, screen_text(&st.r, l, row, l.code_x, l.split_x), "")
	testing.expect_value(t, screen_text(&st.r, l, row, l.split_x, l.code_r), "14+return;")
	// Removed lines: nothing on the right.
	row = screen_row(app, .Removed, 28, -1)
	testing.expect(t, has_rect(&st.r, l, row, l.split_x, C_DIFF_EMPTY))

	// A click on the right half: that row, at that column of the new text.
	row = screen_row(app, .Changed, 12, 12)
	y := l.text_y + row * lh + lh / 2
	mouse_down(st, l.split_x + l.split_gutter + 11 * cw + cw / 2, y, 1, false)
	mouse.drag = .None
	testing.expect_value(t, nav.line_of(app.doc, app.view.cursor), row + app.view.top)
	testing.expect_value(t, nav.visual_col(app.doc, app.view.cursor), 11)
	// A click on the hidden lines at the top shows them.
	gap := screen_row(app, .Gap, -2, -2)
	testing.expect(t, gap >= 0)
	n := nav.line_count(app.doc)
	hidden := v.rows[gap + app.view.top].count
	mouse_down(st, l.code_x + 4 * cw, l.text_y + gap * lh + lh / 2, 1, false)
	mouse.drag = .None
	testing.expect_value(t, nav.line_count(app.doc), n + hidden - 1)

	if save {
		pane_mouse = {}
		nav.handle_event(app, 'g')
		nav.handle_event(app, 'g')
		nav.handle_event(app, 'j')
		nav.handle_event(app, 'j')
		offscreen_png(t, st, W, H, fmt.tprintf("%s/diff-view-split.png", dir))
	}
}
