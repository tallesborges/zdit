package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The tree's Git status letters sit in a gutter left of the scroll bar: in a tree long
// enough for a scroll bar, with the thumb widened under the pointer, on the selected and
// hovered rows, with long names, in both font sets and a narrow tree, no glyph of a row
// reaches the bar, and names end before the letter. Rendered offscreen with Metal (no
// window); with ZDIT_PREVIEW_DIR set, the frames are saved there as PNG.
@(test)
test_tree_status_gutter :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_tree_status_gutter: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tree-gutter-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	script := `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p server/handlers web
for f in rpc server server_test tools turn types; do echo x > server/$f.go; done
echo x > server/handlers/a_handler_with_an_extremely_long_descriptive_name_test.go
echo x > server/WWWWWWWWWWWWWWWWWWWWWWWWWWWWWW.go
for i in $(seq 1 60); do echo x > web/page_$i.ts; done
for f in Cargo.lock Cargo.toml README.md; do echo x > $f; done
git add -A && git commit -q -m base
for f in server/server_test.go server/types.go server/WWWWWWWWWWWWWWWWWWWWWWWWWWWWWW.go server/handlers/a_handler_with_an_extremely_long_descriptive_name_test.go web/page_10.ts web/page_11.ts Cargo.lock Cargo.toml README.md; do echo y >> $f; done
`
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup: %s%s", string(out), string(errout)) {
		return
	}
	preview, _ := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	for fonts in Font_Set {
		for width in ([]int{2400, 900}) {
			gutter_case(t, device, dir, fonts, width, preview)
		}
	}
}

@(private = "file")
gutter_case :: proc(t: ^testing.T, device: ^MTL.Device, dir: string, fonts: Font_Set, width: int, preview: string) {
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	if !testing.expect(t, renderer_init(&st.r, device)) {
		return
	}
	defer delete(st.r.insts)
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2, fonts)
	gc := &st.r.gc
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	// The letters show once Git was read for the tree (]c reads it).
	testing.expect(t, nav.open_path(app, "README.md"))
	app.mode = .Tree
	for &n in app.tree.nodes {
		if n.path == "server" || n.path == "server/handlers" || n.path == "web" {
			nav.tree_set_expanded(&app.tree, &n, true)
		}
	}
	nav.handle_event(app, ']')
	nav.handle_event(app, 'c')
	start = time.tick_now()
	for (app.changes.result == nil || app.changes.job != nil || app.review.pending != .None) && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	app.mode = .Tree
	H :: 1200
	st.layout = layout(app, gc, width, H)
	l := st.layout
	if !testing.expectf(t, l.tbar[2] > 0, "%v %d: the tree has no scroll bar", fonts, width) {
		return
	}
	// Select and hover changed rows; widen the thumb as under the pointer.
	tr := &app.tree
	changed := make([dynamic]int, context.temp_allocator)
	for r, i in tr.rows[tr.scroll:min(tr.scroll + app.tree_rows, len(tr.rows))] {
		if _, _, ok := nav.change_status_of(app, tr.nodes[r].path); ok {
			append(&changed, tr.scroll + i)
		}
	}
	if !testing.expectf(t, len(changed) >= 4, "%v %d: %d changed rows shown", fonts, width, len(changed)) {
		return
	}
	tr.sel = changed[1]
	mouse = {}
	pane_mouse = {}
	mouse.tree_row = changed[2] + 1
	mouse.on_bar = .Tree_V
	build_frame(&st.r, app, l)
	gutter := tree_gutter(gc, l)
	bar_left := l.tbar[0]
	thumb := false
	for inst in st.r.insts {
		x0, y0 := int(inst.pos.x), int(inst.pos.y)
		x1 := int(inst.pos.x + inst.size.x)
		if x0 >= l.side_w || y0 < gc.line_h || y0 >= l.text_h {
			continue // not a tree row
		}
		glyph := inst.uv != {1, 1} && inst.image == 0
		if !glyph {
			thumb ||= inst.color == C_BAR_HOVER && x0 == bar_left // the widened thumb
			continue
		}
		testing.expectf(t, x1 <= bar_left, "%v %d: a glyph at %d..%d reaches the scroll bar at %d", fonts, width, x0, x1, bar_left)
	}
	testing.expectf(t, thumb, "%v %d: the widened thumb was not drawn", fonts, width)
	// Each changed row: its letter in the gutter, the name's glyphs before the gap.
	for i in changed {
		y := (i - tr.scroll + 1) * gc.line_h
		letter := false
		for inst in st.r.insts {
			if int(inst.pos.y) < y || int(inst.pos.y) >= y + gc.line_h || inst.uv == {1, 1} || inst.image != 0 || int(inst.pos.x) >= l.side_w {
				continue
			}
			x0, x1 := int(inst.pos.x), int(inst.pos.x + inst.size.x)
			if x0 >= gutter.x - gc.cell_w / 4 {
				letter = true
				testing.expectf(t, x1 <= gutter.x + gc.cell_w + gc.cell_w / 4, "%v %d row %d: letter %d..%d outside its cell", fonts, width, i, x0, x1)
			} else {
				testing.expectf(t, x1 <= gutter.x - gutter.gap / 2, "%v %d row %d: name glyph %d..%d reaches the letter at %d", fonts, width, i, x0, x1, gutter.x)
			}
		}
		testing.expectf(t, letter, "%v %d row %d: no status letter", fonts, width, i)
	}
	if len(preview) > 0 {
		offscreen_png(t, st, width, H, fmt.tprintf("%s/tree-gutter-%s-%d.png", preview, strings.to_lower(fmt.tprint(fonts), context.temp_allocator), width))
	}
	mouse = {}
}
