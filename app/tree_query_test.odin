package main

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The tree's / filter and f find on screen: a click on a filtered row opens it where
// it is drawn. With ZDIT_PREVIEW_DIR set, frames are also rendered offscreen (Metal, no
// window) and saved there as PNG.
@(test)
test_tree_query_screen :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tree-query-app-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	for p in ([]string{"src/auth", "src/net", "src/util", "docs"}) {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", dir, p))
	}
	for p in ([]string{"src/auth/login.rs", "src/auth/token.rs", "src/main.rs", "src/net/mod.rs", "src/util/mod.rs", "docs/auth.md", "README.md"}) {
		_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, p), "x\n")
	}
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = 16, 32, 2
	st.px_w, st.px_h = 1600, 900
	st.layout = layout(app, gc, st.px_w, st.px_h)

	for r in "/mod" {
		nav.handle_event(app, r)
	}
	testing.expect_value(t, nav.key_context(app), nav.Key_Context.Tree_Filter_Input)
	testing.expect_value(t, len(app.tree.rows), 5) // src, net, mod.rs, util, mod.rs

	dir_png, preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if preview {
		device := MTL.CreateSystemDefaultDevice()
		if testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
			glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
			pane_mouse = {}
			offscreen_png(t, st, 1600, 900, fmt.tprintf("%s/tree-filter-typing.png", dir_png))
			nav.handle_event(app, nav.Key.Enter)
			offscreen_png(t, st, 1600, 900, fmt.tprintf("%s/tree-filter.png", dir_png))
			nav.handle_event(app, nav.Key.Escape)
			// f looks at shown rows only: open the folders first.
			for path in ([]string{"src", "src/net", "src/util"}) {
				for &n in app.tree.nodes {
					if n.path == path {
						nav.tree_set_expanded(&app.tree, &n, true)
					}
				}
			}
			for r in "fmod" {
				nav.handle_event(app, r)
			}
			nav.handle_event(app, nav.Key.Enter)
			nav.handle_event(app, 'n')
			testing.expect_value(t, nav.key_context(app), nav.Key_Context.Tree_Find)
			offscreen_png(t, st, 1600, 900, fmt.tprintf("%s/tree-find.png", dir_png))
			nav.handle_event(app, nav.Key.Escape)
			for &n in app.tree.nodes {
				if n.path == "src" {
					nav.tree_set_expanded(&app.tree, &n, false)
				}
			}
			for r in "/mod" {
				nav.handle_event(app, r)
			}
		}
	}

	// A click on the second mod.rs row (row 5 on screen: the header is row 0).
	st.layout = layout(app, gc, st.px_w, st.px_h)
	mouse_down(st, 4 * gc.cell_w, 5 * gc.line_h + gc.line_h / 2, 1, false)
	mouse.drag = .None
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/util/mod.rs")
	testing.expect_value(t, app.tree.q.kind, nav.Tree_Query_Kind.None)
	if preview {
		delete(st.r.insts)
	}
}
