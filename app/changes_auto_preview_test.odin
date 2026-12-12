package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The reader follows the Git sidebar's selection, through the key handler as typed:
// Cmd-0 and j to a file with two hunks far apart show its whole diff while the sidebar
// keeps the keyboard; Cmd-9, l, j show a commit's file the same way. With
// ZDIT_PREVIEW_DIR set, both frames are saved there as changes-auto-preview.png and
// history-auto-preview.png.

@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p src
printf 'fn main() {\n    run();\n}\n' > src/main.rs
i=1; while [ $i -le 90 ]; do echo "pub fn step_$i() -> u32 { $i }"; i=$((i+1)); done > src/steps.rs
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Start'
awk 'NR==4{print "pub fn step_4() -> u32 { 40 }"; print "pub fn step_4b() -> u32 { 41 }"; next} NR==80{print "pub fn step_80() -> u32 { 800 }"; next} {print}' src/steps.rs > .t && cat .t > src/steps.rs && rm .t
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git commit -q -m 'Tune the steps'
awk 'NR==20{print "pub fn step_20() -> u32 { 200 }"; next} NR==70{next} {print}' src/steps.rs > .t && cat .t > src/steps.rs && rm .t
printf 'fn main() {\n    run();\n    done();\n}\n' > src/main.rs
`

// The ASCII glyphs drawn on the reader's first row (the diff's title) between x0 and x1,
// in order, without the blanks.
@(private = "file")
title_text :: proc(r: ^Renderer, l: Layout, x0, x1: int) -> string {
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
	for i in r.insts {
		x, y := int(i.pos.x + i.size.x / 2), int(i.pos.y + i.size.y / 2)
		if i.uv_size.x == 0 || x < x0 || x >= x1 || y < l.text_y || y >= l.text_y + gc.line_h {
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

// The diff's title as drawn between the sidebar and the tree (the reader's width with
// the sidebar shown): both modes and the key that switches them are on screen, then
// what is compared. `what`: the start of that part, without blanks.
@(private = "file")
title_controls :: proc(t: ^testing.T, st: ^State, what: string, loc := #caller_location) {
	st.app.view.top, st.app.view.left = 0, 0
	l := st.layout
	build_frame(&st.r, &st.app, l)
	shown := title_text(&st.r, l, l.code_x, l.code_r)
	testing.expectf(t, strings.has_prefix(shown, fmt.tprintf("[Inline]Splitds:switch%s", what)), "title drawn: %q", shown, loc = loc)
}

@(test)
test_auto_preview_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-auto-preview-app-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	state, out, errout, perr := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return
	}
	st := state_new()
	defer state_free(st)
	app := &st.app
	gc := &st.r.gc
	gc.cell_w, gc.line_h, gc.scale = 16, 32, 2
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	W, H :: 2400, 1400
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, W, H)}
	wait :: proc(st: ^State, done: proc(app: ^nav.App) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			relayout(st)
			if done(&st.app) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	read :: proc(app: ^nav.App) -> bool {
		v := nav.diff_view_shown(app)
		return v != nil && v.loaded && len(app.diff.jobs) == 0 && !app.changes.peek.pending
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf := [1]u8{u8(ch)}
			handle_key(st, key_event(string(buf[:]), string(buf[:]), 0, {}))
		}
		relayout(st)
	}
	testing.expect(t, wait(st, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(app, "src/main.rs"))
	app.mode = .Normal
	relayout(st)
	main_doc := app.doc

	// Cmd-0: the sidebar has the keyboard; j to src/steps.rs (unstaged): its whole diff.
	handle_key(st, key_event("0", "0", 29, {.Command}))
	testing.expect(t, wait(st, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	c := &app.changes
	for _ in 0 ..< len(c.rows) {
		if c.rows[c.sel].kind == .File && c.rows[c.sel].path == "src/steps.rs" {
			break
		}
		type(st, "j")
	}
	testing.expect(t, wait(st, read), "the diff was not read")
	v := nav.diff_view_shown(app)
	if !testing.expect(t, v != nil && app.doc.path == "src/steps.rs @unstaged", "no whole diff shown") {
		return
	}
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	testing.expect(t, nav.tab_index(app, app.doc) < 0)
	text := string(app.doc.text)
	testing.expect(t, strings.contains(text, "{ 200 }") && strings.contains(text, "step_70"), "not every hunk")

	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	relayout(st)
	preview, save := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)
	title_controls(t, st, "unstaged:index")
	if save {
		pane_mouse = {}
		offscreen_png(t, st, W, H, fmt.tprintf("%s/changes-auto-preview.png", preview))
	}
	app.view = {}

	// Esc: the diff stays (a key moved to it) as a tab; Ctrl-O back to src/main.rs.
	key_esc := key_event("\x1b", "\x1b", 53, {})
	handle_key(st, key_esc)
	testing.expect(t, app.mode == .Normal && nav.diff_view_shown(app) == v && nav.tab_index(app, app.doc) >= 0)
	// A click on "Split" in the title, where it is drawn: Split; d s back to Inline.
	{
		app.view = {}
		relayout(st)
		l := st.layout
		cw := st.r.gc.cell_w
		col := nav.visual_col(app.doc, v.mode_at[.Split][0] + 1)
		testing.expect(t, l.gutter_w + col * cw < l.code_r, "Split is not on screen")
		mouse_down(st, l.gutter_w + col * cw + cw / 2, l.text_y + st.r.gc.line_h / 2, 1, false)
		mouse.drag = .None
		testing.expect_value(t, v.mode, nav.Diff_Mode.Split)
		type(st, "ds")
		testing.expect_value(t, v.mode, nav.Diff_Mode.Inline)
	}
	handle_key(st, key_event("\x0f", "o", 31, {.Control}))
	testing.expect(t, app.doc == main_doc)

	// Cmd-9: "Tune the steps" is selected (the newest commit); l opens it, j to its
	// file: its whole diff in that commit, the sidebar keeping the keyboard.
	handle_key(st, key_event("9", "9", 25, {.Command}))
	testing.expect(t, wait(st, proc(app: ^nav.App) -> bool {return app.history.loaded && !nav.history_reading(app)}))
	h := &app.history
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "Tune the steps")
	commit := h.commits[h.rows[h.sel].commit]
	type(st, "l")
	testing.expect(t, wait(st, proc(app: ^nav.App) -> bool {return app.history.commits[0].hash in app.history.files}))
	type(st, "j")
	testing.expect(t, wait(st, read), "the commit's diff was not read")
	hv := nav.diff_view_shown(app)
	if !testing.expect(t, hv != nil && hv.src.commit && hv.src.head == commit.hash && hv.src.path == "src/steps.rs") {
		return
	}
	testing.expect_value(t, app.mode, nav.Mode.Changes)
	text = string(app.doc.text)
	testing.expect(t, strings.contains(text, "{ 41 }") && strings.contains(text, "{ 800 }") && !strings.contains(text, "{ 200 }"))
	title_controls(t, st, fmt.tprintf("commit%s", commit.short))
	if save {
		pane_mouse = {}
		offscreen_png(t, st, W, H, fmt.tprintf("%s/history-auto-preview.png", preview))
	}
	app.view = {}
	// Esc: the commit diff stays as a visit; Ctrl-O back to src/main.rs.
	handle_key(st, key_esc)
	testing.expect(t, app.mode == .Normal && nav.diff_view_shown(app) == hv)
	handle_key(st, key_event("\x0f", "o", 31, {.Control}))
	testing.expect(t, app.doc == main_doc)
}
