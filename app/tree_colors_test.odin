package main

import "core:fmt"
import "core:math"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The tree's Git colors drawn offscreen (render.odin, build_tree): with only the tree
// shown (no file, sidebar hidden, no ]c), a modified file's name in amber with its M,
// an untracked one in green with its ?, a clean one in the text color; a folder with a
// modified and an added file below it in amber, also closed (with its dot), one with
// only added files in green; on the focused selection the color is lifted; ignored
// names stay dimmed. Every color reads at 4.5:1 or more on its row. With
// ZDIT_PREVIEW_DIR, the frame is saved as PNG.

@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p amix/deep fresh tidy
echo a > amix/deep/old.txt
echo a > amix/keep.txt
echo a > tidy/t.txt
echo a > mod.txt
echo a > same.txt
echo 'ign/' > .gitignore
git add -A
git commit -q -m base
echo b >> amix/deep/old.txt
echo n > amix/new.txt
echo n > fresh/n.txt
echo b >> mod.txt
echo n > untracked.txt
mkdir -p ign && echo i > ign/i.txt
`

@(private = "file")
luminance :: proc(c: Color) -> f64 {
	ch :: proc(v: u8) -> f64 {
		x := f64(v) / 255
		return x / 12.92 if x <= 0.03928 else math.pow((x + 0.055) / 1.055, 2.4)
	}
	return 0.2126 * ch(c.r) + 0.7152 * ch(c.g) + 0.0722 * ch(c.b)
}

@(private = "file")
contrast :: proc(a, b: Color) -> f64 {
	la, lb := luminance(a), luminance(b)
	return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
}

@(test)
test_tree_git_colors :: proc(t: ^testing.T) {
	// Readable on every row state.
	for kind in ([]nav.Change_Kind{.Added, .Modified, .Conflict}) {
		c := TREE_KIND_COLOR[kind]
		for bg in ([]Color{C_PANEL, C_TREE_HOVER}) {
			testing.expectf(t, contrast(c, bg) >= 4.5, "%v on %v: %.2f", kind, bg, contrast(c, bg))
		}
		testing.expectf(t, contrast(on_select(c), C_SELECT) >= 4.5, "%v selected: %.2f", kind, contrast(on_select(c), C_SELECT))
		testing.expect(t, c != C_FG && c != C_IGNORED)
	}

	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_tree_git_colors: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tree-colors-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup: %s%s", string(out), string(errout)) {
		return
	}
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
	wait :: proc(app: ^nav.App, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(app)
			if done(app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {return app.files_done && app.changes.result != nil && app.changes.job == nil}))
	testing.expect(t, app.doc == nil && !app.changes.shown && app.tree_shown)
	nav.toggle_ignored(app) // show ign/ (dimmed)
	testing.expect(t, wait(app, proc(app: ^nav.App) -> bool {
		for r in app.tree.rows {
			if app.tree.nodes[r].path == "ign" {
				return true
			}
		}
		return false
	}))
	app.mode = .Tree
	row_of :: proc(app: ^nav.App, path: string) -> int {
		for r, i in app.tree.rows {
			if app.tree.nodes[r].path == path {
				return i
			}
		}
		return -1
	}
	// amix closed; select "tidy" (clean) with the tree focused, then check fresh lifted.
	for path in ([]string{"amix", "fresh", "tidy"}) {
		testing.expect(t, row_of(app, path) >= 0, path)
	}
	app.tree.sel = row_of(app, "fresh")
	out_dir, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	cap := offscreen_capture(t, st, 1600, 1000, fmt.tprintf("%s/tree-git-colors.png", out_dir) if preview else "")
	if cap.buffer == nil {
		return
	}
	defer cap.buffer->release()
	px := cap.buffer->contentsAsSlice([]u8)[:cap.w * cap.h * 4]
	l := st.layout
	gc := &st.r.gc
	lh := gc.line_h
	g := tree_geom(gc)
	gut := tree_gutter(gc, l)
	colors_in :: proc(px: []u8, w, x0, y0, x1, y1: int) -> map[Color]bool {
		m := make(map[Color]bool, 64, context.temp_allocator)
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				i := (y * w + x) * 4
				m[{px[i + 2], px[i + 1], px[i], 255}] = true
			}
		}
		return m
	}
	// The name part of row `path`: from the name's start to before the gutter.
	name_colors :: proc(px: []u8, w: int, app: ^nav.App, g: Tree_Geom, gut: Tree_Gutter, lh: int, path: string) -> map[Color]bool {
		i := row_of(app, path)
		n := app.tree.nodes[app.tree.rows[i]]
		x := g.pad + int(n.depth) * g.indent + g.name_x
		y := (i - app.tree.scroll + 1) * lh
		return colors_in(px, w, x, y, gut.x - gut.gap, y + lh)
	}
	gutter_colors :: proc(px: []u8, w: int, app: ^nav.App, gut: Tree_Gutter, cw, lh: int, path: string) -> map[Color]bool {
		i := row_of(app, path)
		y := (i - app.tree.scroll + 1) * lh
		return colors_in(px, w, gut.x, y, gut.x + cw, y + lh)
	}
	amber, green := TREE_KIND_COLOR[.Modified], TREE_KIND_COLOR[.Added]
	testing.expect(t, name_colors(px, cap.w, app, g, gut, lh, "mod.txt")[amber], "mod.txt amber")
	testing.expect(t, gutter_colors(px, cap.w, app, gut, gc.cell_w, lh, "mod.txt")[C_ACCENT], "mod.txt: its M")
	testing.expect(t, name_colors(px, cap.w, app, g, gut, lh, "untracked.txt")[green], "untracked.txt green")
	testing.expect(t, gutter_colors(px, cap.w, app, gut, gc.cell_w, lh, "untracked.txt")[C_ADD], "untracked.txt: its ?")
	same := name_colors(px, cap.w, app, g, gut, lh, "same.txt")
	testing.expect(t, same[C_FG] && !same[amber] && !same[green], "same.txt neutral")
	// Folders: amix (closed, modified + added below) amber with a dot; fresh (only
	// added, selected and focused) lifted green; tidy (clean) neutral, no dot.
	testing.expect(t, name_colors(px, cap.w, app, g, gut, lh, "amix")[amber], "amix amber")
	testing.expect(t, gutter_colors(px, cap.w, app, gut, gc.cell_w, lh, "amix")[amber], "amix: its dot")
	testing.expect(t, name_colors(px, cap.w, app, g, gut, lh, "fresh")[on_select(green)], "fresh lifted green on the selection")
	tidy := name_colors(px, cap.w, app, g, gut, lh, "tidy")
	testing.expect(t, tidy[C_FG] && !tidy[amber] && !tidy[green])
	tg := gutter_colors(px, cap.w, app, gut, gc.cell_w, lh, "tidy")
	testing.expect(t, !tg[amber] && !tg[green] && !tg[C_ACCENT], "tidy: no dot")
	ign := name_colors(px, cap.w, app, g, gut, lh, "ign")
	testing.expect(t, ign[C_IGNORED] && !ign[C_FG], "ign dimmed")
}
