package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The inline assistant and the @ list through the window's key handler, headless, with a
// mock zdx: Ctrl-Enter (Return with Control) in the code opens the prompt, plain Return
// does not; the prompt's box is drawn with its caret; @ in the prompt lists the files;
// the answer is drawn as removed and added lines, and Return accepts it. In the chat
// message (Insert mode) @ at a word's start lists the files, Tab puts the path in; Esc
// keeps a typed @. Frames are saved as assist-prompt.png and assist-preview.png under
// ZDIT_PREVIEW_DIR when set.

@(private = "file")
AS_MOCK :: `#!/bin/sh
d='%s'
for a in "$@"; do printf '%%s\n' "$a" >> "$d/argv"; done
cat "$d/answer"
`

@(test)
test_assist_keys :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zassist-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	mock := fmt.tprintf("%s/.mock", dir)
	_ = os.make_directory_all(mock)
	_ = os.write_entire_file(fmt.tprintf("%s/zdx", mock), fmt.tprintf(AS_MOCK, mock))
	_ = os.chmod(fmt.tprintf("%s/zdx", mock), {.Read_User, .Write_User, .Execute_User})
	final := "<zdit-replacement>\ndef cart_total(items, tax=0.08):\n    return round(sum(items) * (1 + tax), 2)\n</zdit-replacement>"
	_ = os.write_entire_file(fmt.tprintf("%s/answer", mock), fmt.tprintf(`{{"type":"turn_finished","status":{{"status":"completed"}},"final_text":%s}}`, nav.jq(final)))
	src := "def cart_total(items):\n    total = 0\n    for i in items:\n        total += i\n    return total * 1.08\n"
	_ = os.make_directory_all(fmt.tprintf("%s/shop", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/shop/cart.py", dir), src)
	_ = os.write_entire_file(fmt.tprintf("%s/shop/tax.py", dir), "RATE = 0.08\n")

	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	app.assist.program = strings.clone(fmt.tprintf("%s/zdx", mock))
	app.chat.socket = strings.clone(fmt.tprintf("%s/none.sock", dir)) // no engine: no threads
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, nav.open_path(app, "shop/cart.py"))
	app.mode = .Normal
	st.px_w, st.px_h = 2000, 1100
	relayout :: proc(st: ^State) {st.layout = layout(&st.app, &st.r.gc, st.px_w, st.px_h)}
	key :: proc(st: ^State, s: string, code: u16, flags: NS.EventModifierFlags = {}) {
		handle_key(st, key_event(s, s, code, flags))
		relayout(st)
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf := [1]u8{u8(ch)}
			handle_key(st, key_event(string(buf[:]), string(buf[:]), 0, {}))
		}
		relayout(st)
	}
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	st.scale = 2
	relayout(st)
	preview, has_preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)

	// Plain Return in the code: nothing opens. Ctrl-Return on the V selection: the prompt.
	key(st, "\r", KEY_RETURN)
	testing.expect_value(t, app.assist.phase, nav.Assist_Phase.None)
	type(st, "Vjjjj")
	key(st, "\r", KEY_RETURN, {.Control})
	testing.expect_value(t, app.assist.phase, nav.Assist_Phase.Prompt)
	type(st, "add a tax argument and round, use ")
	type(st, "@tax")
	testing.expect(t, app.assist.picker.open && len(app.assist.picker.rows) > 0 && app.assist.picker.rows[0].key == "shop/tax.py")
	if has_preview {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/assist-prompt.png", preview))
	}
	key(st, "\r", KEY_RETURN) // picks the file
	testing.expect(t, !app.assist.picker.open && len(app.assist.refs) == 1)
	// Ctrl-L: the model list over the prompt (no engine here: it says so); Esc gives the
	// keys back to the prompt, as it was.
	prompt := strings.clone(string(app.assist.prompt[:]), context.temp_allocator)
	handle_key(st, key_event("\x0c", "l", 37, {.Control})) // as macOS sends it
	testing.expect(t, app.assist.mpick)
	key(st, "\x1b", 53)
	testing.expect(t, !app.assist.mpick && app.assist.phase == .Prompt && string(app.assist.prompt[:]) == prompt && len(app.assist.refs) == 1)
	// The box: drawn in the code, with the prompt's caret.
	build_frame(&st.r, app, st.layout)
	carets := 0
	for i in st.r.insts {
		if i.uv_size.x == 0 && i.color == C_CURSOR && int(i.pos.x) > st.layout.code_x {
			carets += 1
		}
	}
	testing.expect_value(t, carets, 1)
	key(st, "\r", KEY_RETURN)
	start = time.tick_now()
	for app.assist.phase == .Running && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, app.assist.phase, nav.Assist_Phase.Preview)
	relayout(st)
	build_frame(&st.r, app, st.layout)
	dels, adds := 0, 0
	for i in st.r.insts {
		if i.uv_size.x == 0 && i.color == C_DIFF_DEL_BG {
			dels += 1
		}
		if i.uv_size.x == 0 && i.color == C_DIFF_ADD_BG {
			adds += 1
		}
	}
	testing.expect(t, dels == 5 && adds == 2, fmt.tprintf("%d removed, %d added rows", dels, adds))
	if has_preview {
		offscreen_png(t, st, st.px_w, st.px_h, fmt.tprintf("%s/assist-preview.png", preview))
	}
	testing.expect_value(t, string(app.doc.text), src) // nothing changed yet
	key(st, "\r", KEY_RETURN)
	testing.expect_value(t, string(app.doc.text), "def cart_total(items, tax=0.08):\n    return round(sum(items) * (1 + tax), 2)\n")
	argv, _ := os.read_entire_file(fmt.tprintf("%s/argv", mock), context.temp_allocator)
	testing.expect(t, strings.contains(string(argv), "--no-thread\nexec\n--no-tools\n--no-system-prompt\n"), string(argv))

	// The chat message: @ at a word's start lists the files; Tab puts the path in.
	c := &app.chat
	c.shown, c.keys, c.started, c.root = true, true, true, app.root
	relayout(st)
	type(st, "see @tax")
	testing.expect(t, c.refs.open && len(c.refs.rows) > 0 && c.refs.rows[0].key == "shop/tax.py")
	key(st, "\t", 48)
	testing.expect_value(t, string(c.input[:]), "see `shop/tax.py`")
	testing.expect(t, !c.refs.open && c.tab == .Chat)
	// Esc keeps a typed @ (and stays in Insert mode); an @ in a word opens nothing.
	type(st, " @x")
	testing.expect(t, c.refs.open)
	key(st, "\x1b", 53)
	testing.expect(t, !c.refs.open && c.vim == .Insert && string(c.input[:]) == "see `shop/tax.py` @x")
	type(st, " mail@host")
	testing.expect(t, !c.refs.open)
}
