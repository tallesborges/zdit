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
import stbi "vendor:stb/image"

import nav "../navcore"

@(private = "file")
icon_name :: proc(i: int) -> string {
	return MATERIAL_ICON_NAMES[i] if i >= 0 && i < MATERIAL_ICON_COUNT else "?"
}

@(test)
test_material_lookup :: proc(t: ^testing.T) {
	file :: proc(name: string) -> string {
		return icon_name(material_file_icon(name))
	}
	dir :: proc(name: string, open := false) -> string {
		return icon_name(material_dir_icon(name, open))
	}
	// Exact names first, without case; then the longest extension; then the generic icon.
	testing.expect_value(t, file("README.md"), "readme")
	testing.expect_value(t, file("notes.md"), "markdown")
	testing.expect_value(t, file("AGENTS.md"), "agent")
	testing.expect_value(t, file("Cargo.lock"), "lock") // no exact entry: ".lock"
	testing.expect_value(t, file("Cargo.toml"), "toml")
	testing.expect_value(t, file("go.mod"), "go-mod")
	testing.expect_value(t, file("Justfile"), "just")
	testing.expect_value(t, file(".gitignore"), "git")
	testing.expect_value(t, file("LICENSE"), "license")
	testing.expect_value(t, file("types.d.ts"), "typescript-def")
	testing.expect_value(t, file("index.ts"), "typescript")
	testing.expect_value(t, file("App.TSX"), "react_ts")
	testing.expect_value(t, file("main.rs"), "rust")
	testing.expect_value(t, file("app.odin"), "odin")
	testing.expect_value(t, file("build.sh"), "console")
	testing.expect_value(t, file(".env"), "tune")
	testing.expect_value(t, file("archive.tar.gz"), "zip")
	testing.expect_value(t, file("languages.manifest"), "file")
	testing.expect_value(t, file("noext"), "file")
	testing.expect_value(t, file("trailing."), "file")
	testing.expect_value(t, file(""), "file")
	testing.expect_value(t, file(strings.repeat("x", 300, context.temp_allocator)), "file")
	// Folders: closed and open; ".x", "_x", "-x", "__x__" as x; otherwise the generic one.
	testing.expect_value(t, dir("src"), "folder-src")
	testing.expect_value(t, dir("src", true), "folder-src-open")
	testing.expect_value(t, dir("Tests"), "folder-test")
	testing.expect_value(t, dir("_lib"), "folder-lib")
	testing.expect_value(t, dir("__tests__"), "folder-test")
	testing.expect_value(t, dir("-docs"), "folder-docs")
	testing.expect_value(t, dir(".github"), "folder-github")
	testing.expect_value(t, dir(".git"), "folder-git")
	testing.expect_value(t, dir(".cargo"), "folder-rust")
	testing.expect_value(t, dir("navcore"), "folder")
	testing.expect_value(t, dir("navcore", true), "folder-open")
	testing.expect_value(t, dir("..."), "folder")

	// The tables: sorted (binary search), icons in range, folders with an open variant.
	for table in ([][]Material_Key{MATERIAL_BY_NAME[:], MATERIAL_BY_EXT[:], MATERIAL_BY_DIR[:]}) {
		for e, i in table {
			testing.expect(t, int(e.icon) < MATERIAL_ICON_COUNT)
			testing.expect(t, i == 0 || table[i - 1].key < e.key, e.key)
		}
	}
	for e in MATERIAL_BY_DIR {
		testing.expect_value(t, icon_name(int(e.icon) + 1), fmt.tprintf("%s-open", icon_name(int(e.icon))))
	}
	testing.expect_value(t, icon_name(MATERIAL_FILE), "file")
	testing.expect_value(t, icon_name(MATERIAL_FOLDER + 1), "folder-open")

	// Every icon decodes at 64 px and draws something; scaled, a one-color icon keeps
	// its exact color inside.
	for i in 0 ..< MATERIAL_ICON_COUNT {
		png := MATERIAL_ICONS_BIN[MATERIAL_ICON_OFFSETS[i]:MATERIAL_ICON_OFFSETS[i + 1]]
		w, h, comp: i32
		data := stbi.load_from_memory(raw_data(png), i32(len(png)), &w, &h, &comp, 4)
		if !testing.expect(t, data != nil && w == MATERIAL_ICON_PX && h == MATERIAL_ICON_PX, icon_name(i)) {
			continue
		}
		opaque := 0
		for k in 0 ..< int(w * h) {
			if data[k * 4 + 3] > 200 {
				opaque += 1
			}
		}
		stbi.image_free(data)
		testing.expect(t, opaque > 100, icon_name(i))
	}
	testing.expect_value(t, int(MATERIAL_ICON_OFFSETS[MATERIAL_ICON_COUNT]), len(MATERIAL_ICONS_BIN))
	cell: [27 * 27 * 4]u8
	testing.expect(t, icon_scaled(MATERIAL_FOLDER, 27, cell[:]))
	center := cell[(15 * 27 + 13) * 4:][:4] // inside the folder
	testing.expect_value(t, [4]u8{center[0], center[1], center[2], center[3]}, [4]u8{0x90, 0xa4, 0xae, 255})
	corner := cell[:4] // outside it
	testing.expect_value(t, corner[3], 0)
}

// Renders a project tree and the file picker offscreen (Metal, no window) and checks
// that rows show their Material icons in the icons' own colors, the names keep their
// colors, and the selection and ignored states stay. With ZDIT_ICON_PREVIEW=<dir>,
// the frames are saved there as PNG.
@(test)
test_material_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_material_render: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-icons-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	files := []string {
		".cargo/config.toml", ".claude/settings.json", ".github/workflows/ci.yml",
		"apps/cli/main.go", "apps/web/index.ts", "apps/shared/util.ts", "apps/bin/run.sh",
		"apps/go.mod", "apps/go.sum", "apps/.gitignore", "apps/build.sh",
		"crates/core/src/lib.rs", "docs/guide.md", "src/main.rs", "src/app.odin", "tests/smoke.rs",
		"target/debug/out.bin", ".gitignore", ".mcp.json", "AGENTS.md", "Cargo.lock", "Cargo.toml",
		"justfile", "LICENSE", "README.md", "rust-toolchain.toml", "languages.manifest",
	}
	for f in files {
		full := fmt.tprintf("%s/%s", dir, f)
		if i := strings.last_index_byte(full, '/'); i > 0 {
			_ = os.make_directory_all(full[:i])
		}
		_ = os.write_entire_file(full, "x\n")
	}
	_ = os.write_entire_file(fmt.tprintf("%s/.gitignore", dir), "target/\n")
	state, _, _, gerr := nav.process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.temp_allocator)
	testing.expect(t, gerr == nil && state.exit_code == 0)

	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	tick_until :: proc(app: ^nav.App, cond: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for !cond(app) {
			nav.app_tick(app)
			time.sleep(time.Millisecond)
			if time.duration_seconds(time.tick_since(start)) > 5 {
				return false
			}
		}
		return true
	}
	testing.expect(t, tick_until(app, proc(a: ^nav.App) -> bool {return a.files_done}))
	nav.toggle_ignored(app) // target/ dimmed
	testing.expect(t, tick_until(app, proc(a: ^nav.App) -> bool {return a.tree.ign.job == nil && len(a.tree.ign.list) > 0}))
	row_of :: proc(app: ^nav.App, path: string) -> int {
		for r, i in app.tree.rows {
			if app.tree.nodes[r].path == path {
				return i
			}
		}
		return -1
	}
	for path in ([]string{"apps", "apps/web", "src"}) {
		r := row_of(app, path)
		testing.expect(t, r >= 0, path)
		nav.tree_set_expanded(&app.tree, &app.tree.nodes[app.tree.rows[r]], true)
	}
	testing.expect(t, nav.open_path(app, "src/main.rs"))
	app.mode = .Tree
	app.tree.sel = row_of(app, "Cargo.lock")

	testing.expect(t, renderer_init(&st.r, device))
	glyph_cache_init(&st.r.gc, device, 15, 2)
	st.scale = 2
	st.px_w, st.px_h = 1800, 1500
	st.layout = layout(app, &st.r.gc, st.px_w, st.px_h)
	layer := CA.MetalLayer.layer()
	layer->setDevice(device)
	layer->setPixelFormat(.BGRA8Unorm)
	layer->setFramebufferOnly(false)
	layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
	capture: Capture
	if render(&st.r, layer, app, st.layout, 0, 0, &capture) < 0 || capture.buffer == nil {
		fmt.eprintln("test_material_render: no offscreen drawable, skipped")
		return
	}
	defer capture.buffer->release()
	px := capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
	colors_in :: proc(px: []u8, w, x0, y0, bw, bh: int) -> map[Color]bool {
		m := make(map[Color]bool, 16, context.temp_allocator)
		for y in y0 ..< y0 + bh {
			for x in x0 ..< x0 + bw {
				i := (y * w + x) * 4
				m[{px[i + 2], px[i + 1], px[i], 255}] = true
			}
		}
		return m
	}
	gc := &st.r.gc
	g := tree_geom(gc)
	icon_box :: proc(app: ^nav.App, gc: ^Glyph_Cache, g: Tree_Geom, path: string, row: int) -> (x, y: int) {
		n := &app.tree.nodes[app.tree.rows[row]]
		return g.pad + int(n.depth) * g.indent + g.icon_x, (row - app.tree.scroll + 1) * gc.line_h + (gc.line_h - g.icon_h) / 2
	}
	want := []struct {
		path:  string,
		color: Color,
	} {
		{".cargo", {0xff, 0x70, 0x43, 255}},
		{"apps", {0xef, 0x53, 0x50, 255}},
		{"apps/cli", {0x03, 0xa9, 0xf4, 255}},
		{"apps/web", {0x03, 0x9b, 0xe5, 255}}, // open
		{"apps/go.mod", {0xec, 0x40, 0x7a, 255}},
		{"src", {0x4c, 0xaf, 0x50, 255}}, // open
		{"src/main.rs", {0xff, 0x70, 0x43, 255}},
		{"Cargo.lock", {0xff, 0xd5, 0x4f, 255}}, // selected row
		{"README.md", {0x42, 0xa5, 0xf5, 255}},
		{"AGENTS.md", {0xff, 0x52, 0x52, 255}},
		{"languages.manifest", {0x90, 0xa4, 0xae, 255}}, // the generic file icon
		{"docs", {0x02, 0x77, 0xbd, 255}},
	}
	for w in want {
		row := row_of(app, w.path)
		if !testing.expect(t, row >= 0 && row - app.tree.scroll < app.tree_rows, w.path) {
			continue
		}
		x, y := icon_box(app, gc, g, w.path, row)
		cs := colors_in(px, capture.w, x, y, g.icon_w, g.icon_h)
		testing.expect(t, cs[w.color], fmt.tprintf("%s: icon color %v", w.path, w.color))
	}
	// The selection fill stays around the icon; the ignored folder's icon is dimmed.
	sel := row_of(app, "Cargo.lock")
	testing.expect(t, colors_in(px, capture.w, st.layout.side_w - 3 * gc.cell_w, (sel + 1) * gc.line_h + 2, 1, 1)[C_SELECT])
	tr := row_of(app, "target")
	tx, ty := icon_box(app, gc, g, "target", tr)
	testing.expect(t, !colors_in(px, capture.w, tx, ty, g.icon_w, g.icon_h)[{0x54, 0x6e, 0x7a, 255}], "ignored icon dimmed")

	out, _ := os.lookup_env("ZDIT_ICON_PREVIEW", context.temp_allocator)
	if len(out) > 0 {
		save_capture(&capture, fmt.tprintf("%s/icons-tree.png", out))
	}
	// The picker: the same icons, the file name first.
	nav.handle_event(app, nav.Key.Ctrl_P)
	for ch in "toml" {
		nav.handle_event(app, ch)
	}
	st.layout = layout(app, gc, st.px_w, st.px_h)
	c2: Capture
	testing.expect(t, render(&st.r, layer, app, st.layout, 0, 0, &c2) >= 0 && c2.buffer != nil)
	defer c2.buffer->release()
	px2 := c2.buffer->contentsAsSlice([]u8)[:c2.w * c2.h * 4]
	p := st.layout.panel
	found := 0
	for i in 0 ..< min(len(app.picker.matches), app.picker_rows) {
		path := app.snap.paths[app.picker.matches[i].index]
		ry := p[1] + (i + 1) * gc.line_h + gc.line_h / 8
		cs := colors_in(px2, c2.w, p[0] + gc.cell_w, ry, PICKER_ICON_CELLS * gc.cell_w, gc.line_h)
		if strings.has_suffix(path, ".toml") {
			testing.expect(t, cs[{0xef, 0x53, 0x50, 255}], path) // the TOML icon's red
			found += 1
		}
	}
	testing.expect(t, found >= 3, "toml rows in the picker")
	if len(out) > 0 {
		save_capture(&c2, fmt.tprintf("%s/icons-picker.png", out))
	}
}
