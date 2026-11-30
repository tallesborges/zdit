package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import CA "vendor:darwin/QuartzCore"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The key code of a key name on a US keyboard, the inverse of us_key_name.
@(private = "file")
code_of :: proc(name: string) -> (u16, bool) {
	for c in u16(0) ..< 128 {
		if us_key_name(c) == name {
			return c, true
		}
	}
	return 0, false
}

// Every Cmd and Ctrl-Shift shortcut of the table, typed on a US keyboard, is named by
// global_spec as the table writes it and runs the table's action: the keys handle_key
// routes are the keys the table shows.
@(test)
test_global_spec :: proc(t: ^testing.T) {
	n := 0
	for &b in nav.BINDINGS {
		if b.chat {
			continue // the chat pane's own keys (render_chat.odin)
		}
		for k in b.keys {
			if !nav.is_global_spec(k) {
				continue
			}
			rest := k
			take :: proc(s: ^string, p: string) -> bool {
				if strings.has_prefix(s^, p) {
					s^ = s[len(p):]
					return true
				}
				return false
			}
			cmd := take(&rest, "Cmd-")
			ctrl := take(&rest, "Ctrl-")
			option := take(&rest, "Option-")
			shift := take(&rest, "Shift-")
			code, ok := code_of(rest)
			if !testing.expectf(t, ok, "%s: no US key %q", k, rest) {
				continue
			}
			// Without Shift, charactersIgnoringModifiers gives the unshifted character.
			chars := strings.to_lower(rest, context.temp_allocator)
			buf: [48]u8
			spec := global_spec(cmd, ctrl, option, shift, code, chars, buf[:])
			testing.expectf(t, spec == k, "typed %s: named %q", k, spec)
			testing.expectf(t, nav.global_action(spec) == b.act, "%s: runs %v, the table says %v", k, nav.global_action(spec), b.act)
			_, is_event := nav.global_event(b.act)
			testing.expectf(t, is_event || b.act == .Close || b.act == .Quit || b.act == .Copy || b.act == .New_Window || b.act == .Terminal_Toggle || b.act == .Terminal_Focus || b.act == .Terminal_Split || b.act == .Terminal_New_Tab || b.act == .Project_New_Window || b.act == .Project_Close || b.act == .Chat_Toggle || b.act == .Chat_Attach || b.act == .Save || b.act == .Paste || b.act == .Open_Chooser, "%s: %v runs nothing", k, b.act)
			n += 1
		}
	}
	testing.expect(t, n >= 17)
	buf: [48]u8
	o, _ := code_of("O")
	testing.expect_value(t, global_spec(false, true, false, false, o, "o", buf[:]), "") // Ctrl-O: a key of the views
	slash, _ := code_of("/")
	testing.expect_value(t, global_spec(true, false, false, false, slash, "/", buf[:]), "Cmd-/")
	testing.expect_value(t, nav.global_action("Cmd-/"), nav.Key_Action.Keys_Toggle)
	k, _ := nav.global_event(.Keys_Toggle)
	testing.expect_value(t, k, nav.Key.Keys)
	testing.expect_value(t, nav.global_action("Cmd-Shift-P"), nav.Key_Action.None) // free
}

// Renders the Space hint and the Cmd-/ list offscreen (Metal, no window) and checks
// that their keys are drawn in the accent color and their text in the text color. With
// ZDIT_KEYS_PREVIEW=<dir>, the frames are saved there as PNG.
@(test)
test_keys_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_keys_render: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-keys-render-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 80 {
		fmt.sbprintf(&b, "fn item_%d() -> u32 {{ %d }}\n", i, i)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), strings.to_string(b))
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "main.rs"))
	app.mode = .Normal
	testing.expect(t, renderer_init(&st.r, device))
	glyph_cache_init(&st.r.gc, device, 15, 2)
	st.scale = 2
	st.px_w, st.px_h = 2400, 1500
	gc := &st.r.gc
	out, _ := os.lookup_env("ZDIT_KEYS_PREVIEW", context.temp_allocator)

	frame :: proc(t: ^testing.T, st: ^State, device: ^MTL.Device, name, out: string) -> (px: []u8, w, h: int, capture: Capture, ok: bool) {
		st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
		layer := CA.MetalLayer.layer()
		layer->setDevice(device)
		layer->setPixelFormat(.BGRA8Unorm)
		layer->setFramebufferOnly(false)
		layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
		if render(&st.r, layer, &st.app, st.layout, 0, 0, &capture) < 0 || capture.buffer == nil {
			fmt.eprintln("test_keys_render: no offscreen drawable, skipped")
			return
		}
		px = capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
		return px, capture.w, capture.h, capture, true
	}
	count_color :: proc(px: []u8, w, x0, y0, x1, y1: int, c: Color) -> int {
		n := 0
		for y in y0 ..< y1 {
			for x in x0 ..< x1 {
				i := (y * w + x) * 4
				if px[i + 2] == c.r && px[i + 1] == c.g && px[i] == c.b {
					n += 1
				}
			}
		}
		return n
	}

	// Space, then the pause: the hint over the bottom of the window.
	nav.handle_event(app, ' ')
	app.hint.since = time.tick_add(time.tick_now(), -nav.KEY_HINT_DELAY)
	testing.expect(t, nav.key_hint_tick(app) && nav.key_hint_visible(app))
	{
		px, w, h, capture, ok := frame(t, st, device, "hint", out)
		if !ok {
			return
		}
		defer capture.buffer->release()
		// The hint's rows are in the lower part of the code area, above the status bar.
		lo := st.layout.text_h / 3
		keys := count_color(px, w, gc.cell_w, lo, w - gc.cell_w, st.layout.text_h, C_ACCENT)
		text := count_color(px, w, gc.cell_w, lo, w - gc.cell_w, st.layout.text_h, C_FG)
		heads := count_color(px, w, gc.cell_w, lo, w - gc.cell_w, st.layout.text_h, C_GROUP)
		testing.expectf(t, keys > 500, "hint: %d accent pixels (keys)", keys)
		testing.expectf(t, text > 500, "hint: %d text pixels", text)
		testing.expectf(t, heads > 300, "hint: %d heading pixels (groups)", heads)
		_ = h
		if len(out) > 0 {
			testing.expect_value(t, save_capture(&capture, fmt.tprintf("%s/keys-hint-space.png", out)), 0)
		}
	}
	// A narrow window: more rows per column, the same groups.
	if len(out) > 0 {
		st.px_w = 1100
		_, _, _, capture, ok := frame(t, st, device, "hint-narrow", out)
		if ok {
			testing.expect_value(t, save_capture(&capture, fmt.tprintf("%s/keys-hint-space-narrow.png", out)), 0)
			capture.buffer->release()
		}
		st.px_w = 2400
	}
	// g, then the pause: the keys that follow g.
	nav.handle_event(app, nav.Key.Escape)
	nav.handle_event(app, 'g')
	app.hint.since = time.tick_add(time.tick_now(), -nav.KEY_HINT_DELAY)
	nav.key_hint_tick(app)
	if len(out) > 0 {
		_, _, _, capture, ok := frame(t, st, device, "hint-g", out)
		if ok {
			testing.expect_value(t, save_capture(&capture, fmt.tprintf("%s/keys-hint-g.png", out)), 0)
			capture.buffer->release()
		}
	}
	nav.handle_event(app, nav.Key.Escape)

	// Cmd-/: the list in the panel, filtered by "jump".
	nav.handle_event(app, nav.Key.Keys)
	for r in "jump" {
		nav.handle_event(app, r)
	}
	testing.expect(t, app.keys.open && len(app.keys.rows) > 0)
	{
		px, w, _, capture, ok := frame(t, st, device, "keys", out)
		if !ok {
			return
		}
		defer capture.buffer->release()
		p := st.layout.panel
		rows := min(len(app.keys.rows), app.picker_rows)
		keys := count_color(px, w, p[0], p[1] + gc.line_h, p[0] + KEYS_KEY_CELLS * gc.cell_w, p[1] + (rows + 1) * gc.line_h, C_ACCENT)
		keys_sel := count_color(px, w, p[0], p[1] + gc.line_h, p[0] + KEYS_KEY_CELLS * gc.cell_w, p[1] + (rows + 1) * gc.line_h, on_select(C_ACCENT))
		testing.expectf(t, keys + keys_sel > 200, "keys list: %d accent pixels in the keys column", keys + keys_sel)
		heads := count_color(px, w, p[0], p[1] + gc.line_h, p[0] + p[2], p[1] + (rows + 1) * gc.line_h, C_GROUP)
		testing.expectf(t, heads > 100, "keys list: %d heading pixels (groups)", heads)
		if len(out) > 0 {
			testing.expect_value(t, save_capture(&capture, fmt.tprintf("%s/keys-list.png", out)), 0)
		}
	}
}

// The hint's columns: a heading never ends a column, a group that goes on repeats its
// heading at the top of the next one, and too few columns is reported.
@(test)
test_sheet_place :: proc(t: ^testing.T) {
	cells := make([dynamic]Sheet_Cell, context.temp_allocator)
	G :: []nav.Key_Group{.Move, .Jump, .Search}
	testing.expect(t, !sheet_place({3, 1, 5}, G, 3, 4, &cells)) // 13 lines in 12 rows
	testing.expect(t, sheet_place({3, 1, 5}, G, 3, 5, &cells))
	b := strings.builder_make(context.temp_allocator)
	for c in cells {
		if c.heading {
			fmt.sbprintf(&b, "%d:%d %s%v ", c.col, c.row, "+" if c.cont else "", c.group)
		} else {
			fmt.sbprintf(&b, "%d:%d k%d ", c.col, c.row, c.item)
		}
	}
	// Jump moves to column 1 (no room for it and its key at the end of column 0);
	// Search goes on in column 2 under a repeated heading.
	testing.expect_value(t, strings.to_string(b), "0:0 Move 0:1 k0 0:2 k1 0:3 k2 1:0 Jump 1:1 k3 1:2 Search 1:3 k4 1:4 k5 2:0 +Search 2:1 k6 2:2 k7 2:3 k8 ")
	// Any sizes and heights: every heading has its key under it in the same column.
	sizes := []int{1, 7, 2, 3, 11, 1, 4}
	groups := []nav.Key_Group{.Move, .Jump, .Search, .Select, .Symbols, .Git, .Files}
	for per_col in 2 ..= 12 {
		if !sheet_place(sizes, groups, 99, per_col, &cells) {
			testing.expectf(t, false, "%d rows: did not fit in 99 columns", per_col)
			continue
		}
		items := 0
		for c, i in cells {
			testing.expect(t, c.row < per_col)
			if c.heading {
				testing.expectf(t, i + 1 < len(cells) && cells[i + 1].col == c.col && !cells[i + 1].heading, "%d rows: heading %v alone at %d:%d", per_col, c.group, c.col, c.row)
			} else {
				testing.expect_value(t, c.item, items)
				items += 1
			}
		}
		testing.expect_value(t, items, 29)
	}
}

// The O keys, by their modifiers, through handle_key: Cmd-O the system's chooser (here
// a stand-in that cancels: nothing changes), Cmd-Shift-O the project list; Cmd-Option-O,
// Cmd-T, and Cmd-Shift-R are not keys (gS is all symbols); Go to type is the palette's
// "types in all files", and in its list the palette's "symbols in all files" switches the
// filter; Ctrl-O and Cmd-Ctrl-O are not them. Ctrl-P opens nothing (Space f is the file list). Cmd-R is not a zdit key
// (gs is this file's symbols). Cmd-P is the palette.
@(thread_local, private = "file")
ij_chooser_asked: int

@(test)
test_intellij_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	buf: [48]u8
	o, _ := code_of("O")
	spec :: proc(cmd, ctrl, opt, shift: bool, code: u16, chars: string, buf: []u8) -> nav.Key_Action {
		return nav.global_action(global_spec(cmd, ctrl, opt, shift, code, chars, buf))
	}
	testing.expect_value(t, spec(true, false, false, false, o, "o", buf[:]), nav.Key_Action.Open_Chooser)
	testing.expect_value(t, spec(true, false, false, true, o, "O", buf[:]), nav.Key_Action.Projects_Open)
	testing.expect_value(t, spec(true, false, true, false, o, "ø", buf[:]), nav.Key_Action.None)
	t_code, _ := code_of("T")
	r_code, _ := code_of("R")
	testing.expect_value(t, spec(true, false, false, false, t_code, "t", buf[:]), nav.Key_Action.None) // Cmd-T
	testing.expect_value(t, spec(true, false, false, true, r_code, "R", buf[:]), nav.Key_Action.None) // Cmd-Shift-R
	testing.expect_value(t, spec(true, false, true, true, o, "Ø", buf[:]), nav.Key_Action.None) // Cmd-Option-Shift-O
	testing.expect_value(t, spec(true, true, false, false, o, "o", buf[:]), nav.Key_Action.None) // Cmd-Ctrl-O
	testing.expect_value(t, spec(false, true, false, false, o, "o", buf[:]), nav.Key_Action.None) // Ctrl-O: a view key

	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-ij-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.write_entire_file(fmt.tprintf("%s/main.rs", dir), "struct Alpha {}\nfn beta() {}\n")
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "main.rs"))
	app.mode = .Normal
	esc :: proc(st: ^State) {
		nav.handle_event(&st.app, nav.Key.Escape)
		testing.expect_value(nil, st.app.mode, nav.Mode.Normal)
	}
	st.choose_open = proc(start: string) -> (string, bool) {
		ij_chooser_asked += 1
		return "", false
	}
	ij_chooser_asked = 0
	handle_key(st, key_event("o", "o", o, {.Command}))
	testing.expect_value(t, ij_chooser_asked, 1)
	testing.expect(t, app.mode == .Normal && app.doc != nil && app.doc.path == "main.rs")
	// Go to type: the palette's command.
	handle_key(st, key_event("p", "p", 35, {.Command}))
	for ch in "types in all" {
		handle_key(st, key_event(fmt.tprintf("%c", ch), fmt.tprintf("%c", ch), 0, {}))
	}
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	testing.expect(t, app.mode == .Project_Symbols && app.psym.types)
	handle_key(st, key_event("ø", "o", o, {.Command, .Option})) // not a key any more
	testing.expect(t, app.mode == .Project_Symbols && app.psym.types)
	handle_key(st, key_event("p", "p", 35, {.Command})) // in the list: the palette switches
	for ch in "symbols in all" {
		handle_key(st, key_event(fmt.tprintf("%c", ch), fmt.tprintf("%c", ch), 0, {}))
	}
	handle_key(st, key_event("\r", "\r", KEY_RETURN, {}))
	testing.expect(t, app.mode == .Project_Symbols && !app.psym.types)
	esc(st)
	handle_key(st, key_event("O", "O", o, {.Command, .Shift}))
	testing.expect(t, app.projects.open)
	nav.handle_event(app, nav.Key.Escape)
	testing.expect(t, !app.projects.open && app.mode == .Normal)
	handle_key(st, key_event("r", "r", 15, {.Command})) // Cmd-R: nothing
	testing.expect(t, app.mode == .Normal && !app.keys.open)
	testing.expect_value(t, spec(true, false, false, false, 15, "r", buf[:]), nav.Key_Action.None)
	nav.handle_event(app, 'g')
	nav.handle_event(app, 's')
	testing.expect_value(t, app.mode, nav.Mode.Symbols)
	esc(st)
	handle_key(st, key_event("\x10", "p", 35, {.Control}))
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	handle_key(st, key_event(" ", " ", 49, {}))
	handle_key(st, key_event("f", "f", 3, {}))
	testing.expect_value(t, app.mode, nav.Mode.Picker)
	esc(st)
	handle_key(st, key_event("p", "p", 35, {.Command}))
	testing.expect(t, app.keys.open && app.keys.run)
	nav.handle_event(app, nav.Key.Escape)
	handle_key(st, key_event("\x0f", "o", o, {.Control})) // Ctrl-O: back, not a list
	testing.expect_value(t, app.mode, nav.Mode.Normal)
	testing.expect(t, !app.keys.open)
}

// The Space overview's layout from the real lines of the reader: every shown key and
// text is read whole (no "…") in a wide and in a narrow window; a window tall enough
// shows every line; one too small for that says how many more and that Space ? lists
// them. Space then Esc leaves the reader as it was.
@(test)
test_key_overview_layout :: proc(t: ^testing.T) {
	app: nav.App
	nav.app_init_viewer(&app, "/tmp")
	defer nav.app_destroy(&app)
	d := nav.doc_from_bytes(strings.clone("a.rs"), transmute([]u8)strings.clone("fn a() {}\nfn b() {}\n"))
	app.docs[d.path] = d
	app.doc = d
	app.mode = .Normal
	app.view.cursor = 10
	view := app.view
	nav.handle_event(&app, ' ')
	items := make([dynamic]nav.Key_Overview_Item, context.temp_allocator)
	nav.key_overview(&app, &items)
	sizes := make([dynamic]int, context.temp_allocator)
	groups := make([dynamic]nav.Key_Group, context.temp_allocator)
	for it in items {
		if len(groups) == 0 || groups[len(groups) - 1] != it.group {
			append(&groups, it.group)
			append(&sizes, 0)
		}
		sizes[len(sizes) - 1] += 1
	}
	whole :: proc(t: ^testing.T, plan: Sheet_Plan, items: []nav.Key_Overview_Item, inner: int, name: string) {
		testing.expectf(t, plan.width <= inner, "%s: %d cells wide in %d", name, plan.width, inner)
		for c in plan.cells {
			if c.heading {
				continue
			}
			it := items[c.item]
			testing.expectf(t, utf8.rune_count(it.keys) <= plan.key_w[c.col], "%s: keys %q cut", name, it.keys)
			testing.expectf(t, utf8.rune_count(it.does) <= plan.does_w[c.col], "%s: %q cut", name, it.does)
		}
	}
	// Wide and tall (4 columns of 30 rows): every line, whole.
	plan := sheet_plan(items[:], sizes[:], groups[:], 260, 30)
	testing.expect_value(t, plan.hidden, 0)
	whole(t, plan, items[:], 260, "wide")
	shown := 0
	for c in plan.cells {
		shown += 0 if c.heading else 1
	}
	testing.expect_value(t, shown, len(items))
	// The window of the screenshot (about 150 cells, 30 rows): the lines that fit, whole;
	// the rest is the basic moves.
	plan = sheet_plan(items[:], sizes[:], groups[:], 150, 30)
	whole(t, plan, items[:], 150, "150 cells")
	testing.expect(t, plan.cols >= 2)
	for it in items[len(items) - plan.hidden:] {
		testing.expectf(t, it.group == .Move, "150 cells: %s hidden", it.keys)
	}
	// Narrow: one column, whole lines, the rest noted.
	plan = sheet_plan(items[:], sizes[:], groups[:], 70, 24)
	testing.expect_value(t, plan.cols, 1)
	testing.expect(t, plan.hidden > 0)
	whole(t, plan, items[:], 70, "narrow")
	// Space, Esc: nothing changed.
	nav.handle_event(&app, nav.Key.Escape)
	testing.expect(t, app.mode == .Normal && app.view == view && nav.key_pending(&app) == .None)
}
