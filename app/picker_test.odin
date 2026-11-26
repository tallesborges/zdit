package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"

import nav "../navcore"

// What a row shows, as text: the name, a space, the folder; "…" where parts are cut.
@(private = "file")
row_text :: proc(path: string, cells: int) -> string {
	row := picker_row(path, cells)
	b := strings.builder_make(context.temp_allocator)
	for s in row.name[:row.name_n] {
		if s.dots {
			strings.write_string(&b, "…")
		}
		strings.write_string(&b, path[s.lo:s.hi])
	}
	if row.dir_n > 0 {
		strings.write_byte(&b, ' ')
	}
	for s in row.dir[:row.dir_n] {
		if s.dots {
			strings.write_string(&b, "…")
		}
		strings.write_string(&b, path[s.lo:s.hi])
	}
	return strings.to_string(b)
}

@(test)
test_picker_row :: proc(t: ^testing.T) {
	// Room: name, then the whole folder.
	testing.expect_value(t, row_text("zdx/apps/monitor/internal/data/data.go", 60), "data.go zdx/apps/monitor/internal/data/")
	testing.expect_value(t, row_text("README.md", 60), "README.md") // top level: no folder
	// Narrow: the first folder and the end stay, so same-named files stay apart.
	a := row_text("zdx/crates/zdx-assets/bundled_skills/model-dispatch/SKILL.md", 40)
	b := row_text("zdx/crates/zdx-assets/bundled_skills/html-artifacts/SKILL.md", 40)
	testing.expect_value(t, a, "SKILL.md zdx/…/model-dispatch/")
	testing.expect_value(t, b, "SKILL.md zdx/…/html-artifacts/")
	// Never wider than the room; what is shown takes exactly the cells it claims.
	for p in ([]string{"zdx/crates/x/SKILL.md", "lib/very/deep/path/to/file.rs", "héllo/wörld/ü.go"}) {
		for c in 0 ..< 40 {
			row := picker_row(p, c)
			used := row.name_cells + (PICKER_GAP_CELLS + row.dir_cells if row.dir_n > 0 else 0)
			testing.expect(t, used <= c, fmt.tprintf("%s in %d cells uses %d", p, c, used))
			text := row_text(p, c)
			testing.expect_value(t, strings.rune_count(text), used)
		}
	}
	// A first folder too long to keep: only the end.
	testing.expect_value(t, row_text("a_very_long_first_folder/x/y/z.go", 14), "z.go …/x/y/")
	// The last folder alone does not fit: cut.
	testing.expect_value(t, row_text("src/model-dispatch-and-more/SKILL.md", 22), "SKILL.md src/…nd-more/")
	// Too little room for a folder: the name alone.
	testing.expect_value(t, row_text("src/main.odin", 12), "main.odin")
	// A name longer than the room: shortened in the middle, extension kept.
	testing.expect_value(t, row_text("dir/an_extremely_long_file_name.odin", 12), "an_ext….odin")
	// UTF-8: cells are code points, cuts never split one.
	testing.expect_value(t, row_text("dossiê/relatório/ação.md", 17), "ação.md …latório/")
	testing.expect_value(t, row_text("dossiê/relatório/ação.md", 30), "ação.md dossiê/relatório/")
}

@(private = "file")
Pick_Env :: struct {
	dir: string,
	st:  ^State,
}

// Renders the picker offscreen (Metal, no window) for a query and checks the row
// pixels: the icon left of the name, the name in the text color, the folder muted,
// a matched letter of the folder in the accent color, and the selected row. With
// ZDIT_PICKER_PREVIEW=<dir>, frames are saved there as PNG.
@(test)
test_picker_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_picker_render: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-pick-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	files := []string {
		"apps/monitor/internal/data/data.go",
		"crates/zdx-providers/src/lib.rs",
		"apps/web/src/lib/cacheView.ts",
		"crates/zdx-cli/tests/integration/threads_list_show.rs",
		"README.md",
		"crates/zdx-assets/bundled_skills/model-dispatch/SKILL.md",
		"crates/zdx-assets/bundled_skills/html-artifacts/SKILL.md",
		"docs/notes.txt",
	}
	for f in files {
		full := fmt.tprintf("%s/%s", dir, f)
		_ = os.make_directory_all(full[:strings.last_index_byte(full, '/')])
		_ = os.write_entire_file(full, "x\n")
	}
	out, _ := os.lookup_env("ZDIT_PICKER_PREVIEW", context.temp_allocator)
	for width in ([]int{2400, 760}) {
		st := new(State)
		defer free(st)
		app := &st.app
		nav.app_init(app, dir)
		defer nav.app_destroy(app)
		start := time.tick_now()
		for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
			nav.app_tick(app)
			time.sleep(time.Millisecond)
		}
		testing.expect(t, nav.open_path(app, "README.md"))
		app.mode = .Normal
		testing.expect(t, renderer_init(&st.r, device))
		glyph_cache_init(&st.r.gc, device, 15, 2)
		st.scale = 2
		st.px_w, st.px_h = width, 1400
		nav.handle_event(app, nav.Key.Ctrl_P)
		for ch in "skill" {
			nav.handle_event(app, ch)
		}
		st.layout = layout(app, &st.r.gc, st.px_w, st.px_h)
		testing.expect_value(t, len(app.picker.matches), 2)
		layer := CA.MetalLayer.layer()
		layer->setDevice(device)
		layer->setPixelFormat(.BGRA8Unorm)
		layer->setFramebufferOnly(false)
		layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
		capture: Capture
		if render(&st.r, layer, app, st.layout, 0, 0, &capture) < 0 || capture.buffer == nil {
			fmt.eprintln("test_picker_render: no offscreen drawable, skipped")
			return
		}
		defer capture.buffer->release()
		px := capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
		// Colors drawn in a cell's box.
		colors_in :: proc(px: []u8, w, x0, y0, cw, lh: int) -> map[Color]bool {
			m := make(map[Color]bool, 16, context.temp_allocator)
			for y in y0 ..< y0 + lh {
				for x in x0 ..< x0 + cw {
					i := (y * w + x) * 4
					m[{px[i + 2], px[i + 1], px[i], 255}] = true
				}
			}
			return m
		}
		gc := &st.r.gc
		p := st.layout.panel
		x := p[0] + gc.cell_w
		cells := (p[2] - 2 * gc.cell_w) / gc.cell_w - PICKER_ICON_CELLS
		for i in 0 ..< 2 {
			ry := p[1] + (i + 1) * gc.line_h + gc.line_h / 8
			path := app.snap.paths[app.picker.matches[i].index]
			row := picker_row(path, cells)
			name_x := x + PICKER_ICON_CELLS * gc.cell_w
			// "SKILL.md": every letter of "skill" matched; the name starts with it.
			first := colors_in(px, capture.w, name_x, ry, gc.cell_w, gc.line_h)
			testing.expect(t, first[C_ACCENT], fmt.tprintf("row %d: matched name letter in the accent color", i))
			testing.expect(t, first[C_MATCH], fmt.tprintf("row %d: match background in the name", i))
			// The ".md" end of the name: the text color.
			tail := colors_in(px, capture.w, name_x + (row.name_cells - 1) * gc.cell_w, ry, gc.cell_w, gc.line_h)
			testing.expect(t, tail[C_FG], fmt.tprintf("row %d: name in the text color", i))
			// The folder: muted, never in the full text color.
			dir_x := name_x + (row.name_cells + PICKER_GAP_CELLS) * gc.cell_w
			muted := on_select(C_PICK_DIR) if i == app.picker.sel else C_PICK_DIR
			dcol := colors_in(px, capture.w, dir_x + gc.cell_w, ry, gc.cell_w * 3, gc.line_h)
			testing.expect(t, dcol[muted] && !dcol[C_FG], fmt.tprintf("row %d: folder muted", i))
			// The icon left of the name, in the color of its language (Markdown).
			icon := colors_in(px, capture.w, x, ry, gc.cell_w * 2, gc.line_h)
			testing.expect(t, icon[C_FILE_ICON] && icon[KIND_COLOR[.String]], fmt.tprintf("row %d: page icon", i))
			// The selected row's background.
			bg := colors_in(px, capture.w, p[0] + p[2] - gc.cell_w / 2, ry + 2, 1, 1)
			testing.expect(t, bg[C_SELECT] == (i == app.picker.sel), fmt.tprintf("row %d: selection background", i))
		}
		if len(out) > 0 {
			nav.handle_event(app, nav.Key.Backspace)
			for _ in 0 ..< 4 {
				nav.handle_event(app, nav.Key.Backspace)
			}
			st.layout = layout(app, &st.r.gc, st.px_w, st.px_h)
			save_capture(&capture, fmt.tprintf("%s/picker-skill-%d.png", out, width))
			c2: Capture
			if render(&st.r, layer, app, st.layout, 0, 0, &c2) >= 0 && c2.buffer != nil {
				save_capture(&c2, fmt.tprintf("%s/picker-all-%d.png", out, width))
				c2.buffer->release()
			}
		}
	}
}
