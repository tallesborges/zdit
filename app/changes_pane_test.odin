package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Headless tests for the Git changes sidebar: layout, hit testing, and what a press,
// the wheel, and the status bar button do. No window: the Layout comes from `layout`
// with fixed cell metrics, and presses go to the sidebar's handlers directly.

@(private = "file")
CW :: 16
@(private = "file")
LH :: 32

@(private = "file")
metrics :: proc(gc: ^Glyph_Cache) {
	gc.cell_w, gc.line_h, gc.scale = CW, LH, 2
}

// A folder-mode App without threads: enough for layout.
@(private = "file")
fake_folder_app :: proc(app: ^nav.App) {
	nav.app_init_viewer(app, ".")
	app.has_files = true
	app.tree_shown = true
}

@(test)
test_changes_pane_layout :: proc(t: ^testing.T) {
	gc: Glyph_Cache
	metrics(&gc)
	app: nav.App
	fake_folder_app(&app)

	// Hidden: the code reaches the right edge.
	l := layout(&app, &gc, 2400, 1600)
	testing.expect_value(t, l.pane[2], 0)
	testing.expect_value(t, l.code_r, 2400)
	code_cols := app.cols

	// Wide: tree 37 cells, sidebar 37 cells (a quarter), the code between them.
	app.changes.shown = true
	l = layout(&app, &gc, 2400, 1600)
	testing.expect_value(t, l.side_cols, 37)
	testing.expect_value(t, l.pane, [4]int{2400 - (37 * CW + CW / 2), 0, 37 * CW + CW / 2, l.text_h})
	testing.expect_value(t, l.code_r, l.pane[0])
	testing.expect(t, l.pane[0] >= l.side_w)
	testing.expect_value(t, app.cols, (l.code_r - l.gutter_w - CW) / CW)
	testing.expect(t, app.cols < code_cols)
	testing.expect_value(t, app.changes.view_rows, l.text_h / LH - 1)

	// Narrow: no room for 30 cells of code next to it; it covers the code instead.
	l = layout(&app, &gc, 900, 1600)
	testing.expect_value(t, l.code_r, 900)
	testing.expect_value(t, l.pane[2], 24 * CW + CW / 2)
	testing.expect_value(t, l.pane[0] + l.pane[2], 900)

	// Without the tree there is room again.
	app.tree_shown = false
	l = layout(&app, &gc, 900, 1600)
	testing.expect_value(t, l.side_w, 0)
	testing.expect_value(t, l.code_r, l.pane[0])
	testing.expect(t, (l.code_r - l.gutter_w) / CW >= nav.CHANGES_CODE_MIN - 6)
	app.tree_shown = true

	// The status bar buttons: the sidebar's at the left, this one at the right, apart.
	l = layout(&app, &gc, 2400, 1600)
	sx, sy, sw, _ := sidebar_button(&app, &gc, l)
	cx, cy, cw, ch := changes_button(&app, &gc, l)
	testing.expect(t, sw > 0 && cw > 0 && sy == l.text_h && cy == l.text_h)
	testing.expect(t, cx + cw <= l.w - CW && cx > sx + sw)
	testing.expect_value(t, ch, l.h - l.text_h)

	// The scroll bars of a long document stay left of the sidebar.
	d := nav.doc_from_bytes(strings.clone("long.txt"), transmute([]u8)strings.repeat(fmt.tprintf("%s\n", strings.repeat("wide ", 40, context.temp_allocator)), 200))
	app.doc = d
	l = layout(&app, &gc, 2400, 1600)
	testing.expect(t, l.vbar[2] > 0 && l.vbar[0] + l.vbar[2] == l.code_r)
	testing.expect(t, l.hbar[2] > 0 && l.hbar[0] + l.hbar[2] <= l.code_r)
	app.doc = nil
	nav.doc_destroy(d)

	// The tab strip, its count, and its overflow cues end at the code's right edge, not
	// under the sidebar; with the sidebar hidden, at the window's.
	docs: [dynamic]^nav.Document
	defer {
		for doc in docs {
			nav.doc_destroy(doc)
		}
		delete(docs)
		delete(app.tabs)
		app.tabs = nil
		app.doc = nil
	}
	for i in 0 ..< 12 {
		doc := nav.doc_from_bytes(fmt.aprintf("src/some_long_module_name_%02d.rs", i), transmute([]u8)strings.clone("x\n"))
		append(&docs, doc)
		append(&app.tabs, doc)
	}
	app.doc = docs[5]
	for shown in ([]bool{true, false}) {
		app.changes.shown = shown
		l = layout(&app, &gc, 2400, 1600)
		edge := l.pane[0] if shown else l.w
		testing.expect_value(t, l.code_r, edge)
		ts := tab_strip(&app, &gc, l)
		testing.expect(t, ts.end > ts.first)
		for i in ts.first ..< ts.end {
			testing.expectf(t, ts.x[i] + ts.w[i] <= edge, "tab %d ends at %d, past %d", i, ts.x[i] + ts.w[i], edge)
		}
		testing.expect(t, ts.count[2] > 0 && ts.count[0] + ts.count[2] == edge)
		if ts.right[2] > 0 {
			testing.expect(t, ts.right[0] + ts.right[2] <= edge)
		}
	}
	app.changes.shown = true

	// A single-file viewer has no sidebar and no button.
	viewer: nav.App
	nav.app_init_viewer(&viewer, ".")
	viewer.changes.shown = true
	l = layout(&viewer, &gc, 2400, 1600)
	testing.expect_value(t, l.pane[2], 0)
	_, _, bw, _ := changes_button(&viewer, &gc, l)
	testing.expect_value(t, bw, 0)
}

// A Git repository with changes in two folders, opened in a State with fixed metrics.
@(private = "file")
Pane_Env :: struct {
	dir: string,
	st:  ^State,
}

@(private = "file")
pane_env :: proc(t: ^testing.T, e: ^Pane_Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-pane-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	script := `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
mkdir -p src/core docs
for f in src/core/a.rs src/core/b.rs docs/notes.md; do printf 'one\ntwo\nthree\n' > $f; done
git add -A && git commit -q -m base
printf 'one\nTWO\nthree\nfour\n' > src/core/a.rs
printf 'one\n' > src/core/b.rs
printf 'one\ntwo\nthree\n' > docs/new.md
git add src/core/b.rs
`
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return false
	}
	e.st = state_new()
	st := e.st
	metrics(&st.r.gc)
	nav.app_init(&st.app, dir)
	start := time.tick_now()
	for !st.app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(&st.app)
		time.sleep(time.Millisecond)
	}
	nav.handle_event(&st.app, nav.Key.Changes)
	return wait_pane(e)
}

@(private = "file")
wait_pane :: proc(e: ^Pane_Env) -> bool {
	app := &e.st.app
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		if app.changes.result != nil && app.changes.job == nil {
			e.st.layout = layout(app, &e.st.r.gc, 2400, 1600)
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
free_pane_env :: proc(e: ^Pane_Env) {
	if e.st != nil {
		nav.app_destroy(&e.st.app)
		state_free(e.st)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

// The rows as "kind label" lines, for readable checks.
@(private = "file")
pane_rows :: proc(app: ^nav.App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for row in app.changes.rows {
		fmt.sbprintf(&b, "%v %s\n", row.kind, row.label)
	}
	return strings.to_string(b)
}

// Lays the frame out again, as the main loop does before it draws.
@(private = "file")
relayout :: proc(st: ^State) {
	st.layout = layout(&st.app, &st.r.gc, 2400, 1600)
}

// Center of sidebar row `row` (on screen), at `x`.
@(private = "file")
row_y :: proc(app: ^nav.App, row: int) -> int {
	return LH + (row - app.changes.scroll) * LH + LH / 2
}

@(test)
test_changes_pane_hits :: proc(t: ^testing.T) {
	e: Pane_Env
	defer free_pane_env(&e)
	if !testing.expect(t, pane_env(t, &e), "the sidebar did not read git") {
		return
	}
	st := e.st
	app := &st.app
	gc := &st.r.gc
	l := st.layout
	testing.expect_value(t, pane_rows(app), `Header 
Folder src/core
File b.rs
Header 
Folder src/core
File a.rs
Header 
Folder docs
File new.md
`)
	name_x := l.pane[0] + l.pane[2] / 2
	// The title row and points outside the sidebar are no row.
	testing.expect_value(t, changes_row_at(app, gc, l, name_x, LH / 2), -1)
	testing.expect_value(t, changes_row_at(app, gc, l, l.pane[0] - 1, row_y(app, 1)), -1)
	testing.expect_value(t, changes_row_at(app, gc, l, name_x, l.text_h + 1), -1)
	testing.expect_value(t, changes_row_at(app, gc, l, name_x, row_y(app, len(app.changes.rows))), -1)
	for i in 0 ..< len(app.changes.rows) {
		testing.expect_value(t, changes_row_at(app, gc, l, name_x, row_y(app, i)), i)
	}
	testing.expect(t, in_changes_pane(l, l.pane[0], 0))
	testing.expect(t, !in_changes_pane(l, l.pane[0] - 1, 0))
	// The open/close mark: left of a folder's or file's icon; not on its name.
	g := tree_geom(gc)
	mark_x := l.pane[0] + max(1, CW / 8) + g.pad
	testing.expect(t, changes_on_mark(app, gc, l, 1, mark_x))
	testing.expect(t, !changes_on_mark(app, gc, l, 1, name_x))
	testing.expect(t, changes_on_mark(app, gc, l, 2, mark_x + g.indent))
	testing.expect(t, !changes_on_mark(app, gc, l, 2, mark_x)) // one level in
	testing.expect(t, !changes_on_mark(app, gc, l, 0, mark_x)) // a section title

	// Scrolled by two rows: the first visible row is row 2.
	nav.changes_set_rows(app, 3)
	nav.changes_scroll(app, 2)
	testing.expect_value(t, app.changes.scroll, 2)
	testing.expect_value(t, changes_row_at(app, gc, l, name_x, LH + LH / 2), 2)
	testing.expect_value(t, changes_row_at(app, gc, l, name_x, LH + 3 * LH + 1), -1) // past view_rows
}

@(test)
test_changes_pane_mouse :: proc(t: ^testing.T) {
	e: Pane_Env
	defer free_pane_env(&e)
	if !testing.expect(t, pane_env(t, &e), "the sidebar did not read git") {
		return
	}
	st := e.st
	app := &st.app
	c := &app.changes
	gc := &st.r.gc
	l := st.layout
	name_x := l.pane[0] + l.pane[2] / 2
	g := tree_geom(gc)
	mark_x := l.pane[0] + max(1, CW / 8) + g.pad

	// A press on a file's name: it opens, and the code jumps to its hunk and gets the
	// keyboard. The sidebar stays.
	testing.expect(t, nav.open_path(app, "docs/notes.md"))
	app.mode = .Changes
	before := app.view
	relayout(st)
	testing.expect(t, changes_pane_mouse_down(st, name_x, row_y(app, 5), 1))
	testing.expect_value(t, app.doc.path, "src/core/a.rs")
	testing.expect_value(t, nav.line_of(app.doc, app.view.cursor), 1) // "TWO"
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect(t, c.shown)
	testing.expect_value(t, c.rows[6].kind, nav.Change_Row_Kind.Hunk)
	// Ctrl-O goes back to where the code was before.
	nav.handle_event(app, nav.Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "docs/notes.md")
	testing.expect_value(t, app.view, before)

	// A press on a folder's mark closes it and gives the sidebar the keyboard.
	relayout(st)
	testing.expect(t, changes_pane_mouse_down(st, mark_x, row_y(app, 1), 1))
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	testing.expect_value(t, c.rows[1].open, false)
	testing.expect_value(t, c.rows[2].kind, nav.Change_Row_Kind.Header)
	// The rows changed since they were laid out: a press on a row only focuses.
	sel := c.sel
	testing.expect(t, changes_pane_mouse_down(st, name_x, row_y(app, 2), 1))
	testing.expect_value(t, c.sel, sel)
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	// On the title, right of the tabs: the keyboard, nothing else.
	relayout(st)
	title_x := st.layout.pane[0] + st.layout.pane[2] - 2
	testing.expect_value(t, pane_title_at(app, gc, st.layout, title_x, LH / 2), 0)
	testing.expect(t, changes_pane_mouse_down(st, title_x, LH / 2, 1))
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	testing.expect_value(t, c.sel, sel)
	// A file with no hunks (untracked) has no mark: the press opens it.
	new_md := len(c.rows) - 1
	testing.expect_value(t, c.rows[new_md].label, "new.md")
	testing.expect(t, !changes_on_mark(app, gc, st.layout, new_md, mark_x + g.indent))
	testing.expect(t, changes_pane_mouse_down(st, mark_x + g.indent, row_y(app, new_md), 1))
	testing.expect_value(t, app.doc.path, "docs/new.md")

	// A press elsewhere takes the keyboard from the sidebar; the caller handles it.
	nav.handle_event(app, nav.Key.Changes)
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	relayout(st)
	testing.expect(t, !changes_pane_mouse_down(st, l.code_x + 4 * CW, l.text_y + LH, 1))
	testing.expect(t, app.mode != .Changes)
	testing.expect(t, c.shown)

	// The wheel over the sidebar scrolls it, not the code.
	nav.changes_set_rows(app, 2)
	nav.changes_scroll(app, -100)
	testing.expect(t, changes_pane_scroll(st, name_x, row_y(app, 1), 1.5))
	testing.expect_value(t, c.scroll, 1)
	testing.expect(t, !changes_pane_scroll(st, l.pane[0] - 1, row_y(app, 1), 1))

	// Hover: rows and the button; changes redraw.
	relayout(st)
	st.dirty = false
	changes_pane_hover(st, name_x, LH + LH / 2, true)
	testing.expect_value(t, pane_mouse.row, c.scroll + 1)
	testing.expect(t, st.dirty)
	bx, by, bw, bh := changes_button(app, gc, st.layout)
	changes_pane_hover(st, bx + bw / 2, by + bh / 2, true)
	testing.expect(t, pane_mouse.on_button && pane_mouse.row == 0)
	changes_pane_hover(st, -1, -1, false)
	testing.expect(t, !pane_mouse.on_button)

	// With a panel open, a press on the sidebar is the panel's (it closes it).
	nav.handle_event(app, nav.Key.Files)
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	testing.expect(t, !changes_pane_mouse_down(st, name_x, row_y(app, 2), 1))
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	nav.handle_event(app, nav.Key.Escape)

	// The status bar button hides the sidebar and gives the keyboard back; again shows
	// it without taking the keyboard.
	nav.handle_event(app, nav.Key.Changes)
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	testing.expect(t, changes_pane_mouse_down(st, bx + bw / 2, by + bh / 2, 1))
	testing.expect(t, !c.shown)
	testing.expect(t, app.mode != .Changes)
	relayout(st)
	testing.expect_value(t, st.layout.pane[2], 0)
	mode := app.mode
	testing.expect(t, changes_pane_mouse_down(st, bx + bw / 2, by + bh / 2, 1))
	testing.expect(t, c.shown)
	testing.expect_value(t, app.mode, mode)
	testing.expect(t, wait_pane(&e))
}

// Deep folders in a narrow sidebar: rows are indented less, so the mark and the start
// of the name stay inside it, and the mark is where the press finds it.
@(test)
test_changes_pane_deep_rows :: proc(t: ^testing.T) {
	gc: Glyph_Cache
	metrics(&gc)
	l: Layout
	l.w, l.h = 800, 800
	l.pane = {800 - (18 * CW + CW / 2), 0, 18 * CW + CW / 2, 768}
	g := tree_geom(&gc)
	for depth in 0 ..< 12 {
		x := pane_depth_x(&gc, l, depth)
		testing.expectf(t, x + g.name_x + 4 * CW <= l.pane[0] + l.pane[2], "depth %d: content starts at %d, too far right", depth, x)
		if depth > 0 {
			testing.expect(t, x >= pane_depth_x(&gc, l, depth - 1))
		}
	}
}

// Renders the sidebar offscreen to PNG files when ZDIT_PREVIEW_DIR is set (no window:
// Metal draws into a texture). Skipped otherwise.
@(test)
test_changes_pane_preview :: proc(t: ^testing.T) {
	dir, ok := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	if !ok {
		return
	}
	e: Pane_Env
	defer free_pane_env(&e)
	if !testing.expect(t, pane_env(t, &e), "the sidebar did not read git") {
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

	// The code shows a file opened from the sidebar; the sidebar has the keyboard, with
	// that file open to show its hunks.
	nav.changes_click(app, 5, false)
	nav.handle_event(app, nav.Key.Changes)
	testing.expect(t, wait_pane(&e))
	offscreen_png(t, st, 2400, 1400, fmt.tprintf("%s/changes-sidebar.png", dir))
	// A smaller window: the sidebar narrows; a narrow one: it covers the code.
	offscreen_png(t, st, 1100, 900, fmt.tprintf("%s/changes-sidebar-medium.png", dir))
	offscreen_png(t, st, 760, 900, fmt.tprintf("%s/changes-sidebar-narrow.png", dir))
	// The code has the keyboard; the pointer is on the status bar button (tooltip).
	nav.handle_event(app, nav.Key.Escape)
	l := layout(app, &st.r.gc, 2400, 1400)
	bx, by, bw, bh := changes_button(app, &st.r.gc, l)
	st.layout = l
	changes_pane_hover(st, bx + bw / 2, by + bh / 2, true)
	offscreen_png(t, st, 2400, 1400, fmt.tprintf("%s/changes-sidebar-button.png", dir))
	changes_pane_hover(st, -1, -1, false)
}

// Draws one frame into a texture and saves it as PNG.
@(private)
offscreen_png :: proc(t: ^testing.T, st: ^State, w, h: int, path: string) {
	c := offscreen_capture(t, st, w, h, path)
	if c.buffer != nil {
		c.buffer->release()
	}
}

// Renders a frame offscreen and returns its pixels (BGRA; the caller releases the
// buffer). With a path, also saves it there as PNG (then the pixels are RGBA).
offscreen_capture :: proc(t: ^testing.T, st: ^State, w, h: int, path: string) -> Capture {
	r := &st.r
	l := layout(&st.app, &r.gc, w, h)
	st.layout = l
	build_frame(r, &st.app, l)
	n := min(len(r.insts), MAX_INSTS)
	buf := r.bufs[0]
	copy(buf->contentsAsSlice([]Inst)[:n], r.insts[:n])
	desc := MTL.TextureDescriptor.texture2DDescriptorWithPixelFormat(.BGRA8Unorm, NS.UInteger(w), NS.UInteger(h), false)
	desc->setUsage({.RenderTarget})
	desc->setStorageMode(.Private)
	tex := r.device->newTextureWithDescriptor(desc)
	defer tex->release()
	pass := MTL.RenderPassDescriptor.renderPassDescriptor()
	att := pass->colorAttachments()->object(0)
	att->setTexture(tex)
	att->setLoadAction(.Clear)
	att->setStoreAction(.Store)
	att->setClearColor(MTL.ClearColor{f64(C_BG.r) / 255, f64(C_BG.g) / 255, f64(C_BG.b) / 255, 1})
	cb := r.queue->commandBuffer()
	enc := cb->renderCommandEncoderWithDescriptor(pass)
	enc->setRenderPipelineState(r.pso)
	enc->setVertexBuffer(buf, 0, 0)
	vp := [2]f32{f32(w), f32(h)}
	enc->setVertexBytes(([^]byte)(&vp)[:size_of(vp)], 1)
	enc->setFragmentTexture(r.gc.atlas, 0)
	if n > 0 {
		enc->drawPrimitivesWithInstanceCount(.TriangleStrip, 0, 4, NS.UInteger(n))
	}
	enc->endEncoding()
	capture := Capture{w = w, h = h}
	capture.buffer = r.device->newBufferWithLength(NS.UInteger(w * h * 4), {})
	blit := cb->blitCommandEncoder()
	blit->copyFromTextureEx(tex, 0, 0, {0, 0, 0}, {NS.Integer(w), NS.Integer(h), 1}, capture.buffer, 0, NS.UInteger(w * 4), NS.UInteger(w * h * 4))
	blit->endEncoding()
	cb->commit()
	cb->waitUntilCompleted()
	if len(path) > 0 {
		// save_capture turns the pixels to RGBA; the checks read a copy made before.
		px := capture.buffer->contentsAsSlice([]u8)[:w * h * 4]
		keep := make([]u8, len(px), context.temp_allocator)
		copy(keep, px)
		testing.expect_value(t, save_capture(&capture, path), 0)
		copy(px, keep)
	}
	return capture
}
