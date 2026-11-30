package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The inline diff (d o) on screen: its rows sit between the document lines, and a
// click on one of them puts the cursor on the line below it. Headless: fixed cell
// metrics, no window. With ZDIT_PREVIEW_DIR set, frames are also rendered offscreen
// (Metal, no window) and saved there as PNG.

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32

@(private = "file")
SOURCE :: `fn parse(input: &str) -> Vec<u32> {
    input
        .split(',')
        .map(|s| s.trim().parse().unwrap())
        .collect()
}

fn total(values: &[u32]) -> u32 {
    values.iter().sum()
}

// Read the numbers, then print their sum.
fn main() {
    let values = parse("1, 2, 3");
    println!("{}", total(&values));
}
`

@(private = "file")
SCRIPT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
git add -A && git commit -q -m base
sed 's/1, 2, 3/4, 5, 6/' main.rs > .t && cat .t > main.rs
git add main.rs
awk 'NR==4{print "        .map(str::trim)"; print "        .filter_map(|s| s.parse().ok())"; next} NR==12{next} {print}' main.rs > .t && cat .t > main.rs
rm .t
sleep 1.1
touch main.rs
`

@(private = "file")
Env :: struct {
	dir: string,
	st:  ^State,
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-inline-app-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), SOURCE)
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
	st.layout = layout(&st.app, &st.r.gc, 2400, 1400)
	return testing.expect(t, nav.open_path(&st.app, "main.rs"))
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

// Types `s` in the reader and ticks until no Git read or motion waits.
@(private = "file")
type_keys :: proc(t: ^testing.T, st: ^State, s: string) {
	app := &st.app
	for r in s {
		nav.handle_event(app, r)
	}
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		if app.review.pending == .None && app.changes.job == nil && !app.changes.dirty {
			st.layout = layout(app, &st.r.gc, 2400, 1400)
			return
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, false, "Git was not read in 10 s")
}

@(test)
test_inline_diff_screen :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	st := e.st
	app := &st.app
	app.mode = .Normal
	app.view.cursor = nav.line_start(app.doc, 3) // the changed .map line
	type_keys(t, st, "do")
	testing.expect(t, nav.inline_on_here(app), app.message)
	blocks := nav.inline_blocks(app)
	if !testing.expect_value(t, len(blocks), 1) {
		return
	}
	testing.expect_value(t, blocks[0].at, 3)
	testing.expect_value(t, len(blocks[0].rows), 2) // header, removed line
	testing.expect_value(t, app.view.top, 0)

	// Rows 3 and 4 are the header and the removed line; line 4 is at row 5.
	l := st.layout
	x := l.gutter_w + 2 * CW
	row_y :: proc(l: Layout, row: int) -> int {return l.text_y + row * LH + LH / 2}
	for c in ([][2]int{{2, 2}, {3, 3}, {4, 3}, {5, 3}, {6, 4}}) {
		mouse_down(st, x, row_y(l, c[0]), 1, false)
		testing.expectf(t, nav.line_of(app.doc, app.view.cursor) == c[1], "row %d: line %d, want %d", c[0], nav.line_of(app.doc, app.view.cursor), c[1])
	}
	mouse.drag = .None
	testing.expect_value(t, string(app.doc.text[nav.line_start(app.doc, 3):nav.line_end(app.doc, 3)]), "        .map(str::trim)")

	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	// The line numbers: the inline rows have none and are not counted (j and k step
	// over them); the source lines keep theirs.
	app.view.cursor = nav.line_start(app.doc, 4) // the line under the inline rows
	st.layout = layout(app, &st.r.gc, 1600, 900)
	build_frame(&st.r, app, st.layout)
	nums, _ := gutter_rows(&st.r, st.layout)
	testing.expect_value(t, strings.join(nums[:8], " ", context.temp_allocator), "4 3 2   1 5 1")

	dir, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if !ok {
		return
	}
	pane_mouse = {} // no hover left by another test
	app.view.cursor = nav.line_start(app.doc, 3)
	offscreen_png(t, st, 1600, 900, fmt.tprintf("%s/inline-diff-unstaged.png", dir))
	// ]c follows: the removed comment line, then the staged line under unstaged edits.
	type_keys(t, st, "]c")
	offscreen_png(t, st, 1600, 900, fmt.tprintf("%s/inline-diff-removed.png", dir))
	type_keys(t, st, "]c")
	testing.expect(t, strings.contains(nav.inline_blocks(app)[0].rows[0].text, "staged: HEAD → index"))
	offscreen_png(t, st, 1600, 900, fmt.tprintf("%s/inline-diff-staged.png", dir))
	// A narrow window with the tree: the rows are cut at the edge like the code.
	app.tree_shown = true
	offscreen_png(t, st, 760, 700, fmt.tprintf("%s/inline-diff-narrow.png", dir))
}
