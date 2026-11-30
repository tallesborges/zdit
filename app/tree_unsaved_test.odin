package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The tree marks a file with unsaved edits with the tab's dot, left of its Git letter:
// both show on a changed file with edits, also while another file is shown. The dot
// goes when the file is saved and when undo brings back the saved text; a failed save
// keeps it. A frame is saved as tree-unsaved.png under ZDIT_PREVIEW_DIR when set.
@(test)
test_tree_unsaved_dot :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_tree_unsaved_dot: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tree-unsaved-*", context.allocator)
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
printf '[package]\nname = "x"\n' > Cargo.toml
printf 'notes\n' > README.md
git add -A && git commit -q -m base
printf '[package]\nname = "y"\n' > Cargo.toml
`
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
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
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	// Git read for the tree's letters.
	nav.changes_refresh(app)
	start = time.tick_now()
	for (app.changes.result == nil || app.changes.job != nil) && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "Cargo.toml"))
	app.mode = .Normal
	app.tree_shown = true

	// What the tree row of `path` draws in its gutter: the dot, the Git letter.
	marks :: proc(st: ^State, path: string) -> (dot, letter: bool) {
		app := &st.app
		gc := &st.r.gc
		st.layout = layout(app, gc, 1600, 800)
		l := st.layout
		build_frame(&st.r, app, l)
		row := -1
		for r, i in app.tree.rows {
			if app.tree.nodes[r].path == path {
				row = i - app.tree.scroll
			}
		}
		if row < 0 {
			return
		}
		y := (row + 1) * gc.line_h
		g := tree_gutter(gc, l)
		dg := glyph_get(gc, '●')
		mg := glyph_get(gc, 'M')
		for inst in st.r.insts {
			if int(inst.pos.y) < y || int(inst.pos.y) >= y + gc.line_h || inst.uv_size.x == 0 {
				continue
			}
			x := int(inst.pos.x)
			if inst.uv == {f32(dg.u), f32(dg.v)} && x >= g.x - 2 * gc.cell_w && x < g.x && inst.color == C_ACCENT {
				dot = true
			}
			if inst.uv == {f32(mg.u), f32(mg.v)} && x >= g.x && x < g.x + gc.cell_w {
				letter = true
			}
		}
		return
	}
	dot, letter := marks(st, "Cargo.toml")
	testing.expect(t, !dot && letter) // Git's M; no unsaved edits

	// An edit: the dot next to the M, also while README.md is shown.
	nav.handle_event(app, 'x')
	testing.expect(t, nav.doc_dirty(app, app.doc))
	dot, letter = marks(st, "Cargo.toml")
	testing.expect(t, dot && letter)
	testing.expect(t, nav.open_path(app, "README.md"))
	dot, letter = marks(st, "Cargo.toml")
	testing.expect(t, dot && letter)
	rdot, _ := marks(st, "README.md")
	testing.expect(t, !rdot)
	if preview, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); ok {
		offscreen_png(t, st, 1600, 800, fmt.tprintf("%s/tree-unsaved.png", preview))
	}

	// Undo back to the saved text: no dot.
	testing.expect(t, nav.open_path(app, "Cargo.toml"))
	app.mode = .Normal
	nav.handle_event(app, 'u')
	dot, _ = marks(st, "Cargo.toml")
	testing.expect(t, !dot)
	// A failed save keeps it; a save clears it.
	nav.handle_event(app, 'x')
	_ = os.chmod(dir, {.Read_User, .Execute_User})
	testing.expect_value(t, nav.edit_save(app), nav.Save_Result.Failed)
	_ = os.chmod(dir, {.Read_User, .Write_User, .Execute_User})
	dot, _ = marks(st, "Cargo.toml")
	testing.expect(t, dot)
	testing.expect_value(t, nav.edit_save(app), nav.Save_Result.Saved)
	dot, _ = marks(st, "Cargo.toml")
	testing.expect(t, !dot)
}
