package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// A tool row whose summary wraps (a long grep pattern, then " in " and a path): the
// mark and the tool's name keep their colors on the line's first row only, and a row
// that wrapping starts later in the line is drawn as the rest of the summary (dim, a
// file reference underlined in the link color), as the same text unwrapped. The text,
// the file references, and a click on a wrapped reference are the same at any width.
// A narrow and a wide pane are checked; the narrow frame is saved as
// chat-tool-wrap.png under ZDIT_PREVIEW_DIR.

// The items as a saved thread gives them (navcore/chat.odin: tool_head_text).
@(private = "file")
add_item :: proc(c: ^nav.Chat, kind: nav.Chat_Item_Kind, who, text: string) {
	it := nav.Chat_Item{kind = kind, who = strings.clone(who), mark = .Ok}
	append(&it.text, ..transmute([]u8)text)
	append(&c.items, it)
}

@(test)
test_chat_tool_row_wrap :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator() // the renderer lives for the process in the app
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zctw-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory_all(fmt.tprintf("%s/crates/demo/src/tools", dir))
	_ = os.make_directory_all(fmt.tprintf("%s/crates/demo/src/core/thread_store", dir)) // a folder: no link
	_ = os.write_entire_file(fmt.tprintf("%s/crates/demo/src/tools/runner.rs", dir), "fn run() {}\n")

	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init(app, dir)
	defer nav.app_destroy(app)
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	defer delete(st.r.insts)
	gc := &st.r.gc
	cw, lh := gc.cell_w, gc.line_h
	st.scale = 2

	c := &app.chat
	c.shown, c.started, c.root = true, true, app.root // no engine: the transcript only
	c.socket = strings.clone(fmt.tprintf("%s/none.sock", dir))
	add_item(c, .Tool, "read", "crates/demo/src/tools/runner.rs")
	add_item(c, .Tool, "grep", "read_latest_context_usage|LatestContextUsage in crates/demo/src/core/thread_store")
	add_item(c, .Tool, "grep", `fn thread_context_json|fn latest_context_json|worker\[.context.\] in crates/demo/src/tools/runner.rs`)
	add_item(c, .Agent, "Z", "Yes. It lives in `crates/demo`.")
	c.dirty = true
	nav.chat_poll(app)
	if !testing.expect(t, c.doc != nil) {
		return
	}
	text := string(c.doc.text)
	before := strings.clone(text, context.temp_allocator)
	link_text :: proc(c: ^nav.Chat, i: int) -> string {return string(c.doc.text[c.links[i].start:c.links[i].end])}
	testing.expect_value(t, len(c.links), 2)
	if len(c.links) == 2 {
		testing.expect_value(t, link_text(c, 0), "crates/demo/src/tools/runner.rs")
		testing.expect_value(t, link_text(c, 1), "crates/demo/src/tools/runner.rs")
	}

	// The color each character must have, from its place in the whole line.
	expected :: proc(c: ^nav.Chat, p: int) -> Color {
		for l in c.links {
			if p >= l.start && p < l.end {
				return KIND_COLOR[.Link]
			}
		}
		if nav.chat_line_kind(c, p) != .Tool {
			return {}
		}
		ls := nav.line_start(c.doc, nav.line_of(c.doc, p))
		if p == ls {
			return C_ADD // ✓
		}
		name_at := ls + len("✓ ")
		line := string(c.doc.text[name_at:])
		name_len := strings.index_byte(line, ' ')
		if p >= name_at && p < name_at + name_len {
			return KIND_COLOR[.Function]
		}
		return C_DIM
	}

	for width in ([]int{60, 150}) {
		c.cols = width
		c.scroll, c.follow = 0, false
		w, h := 4400, 1400
		st.px_w, st.px_h = w, h
		st.layout = layout(app, gc, w, h)
		g := chat_geom(app, gc, st.layout)
		rows := nav.chat_wrap(c, chat_wrap_cols(g))
		testing.expect(t, len(rows) <= g.body_rows, "the transcript fits")
		wrapped := 0 // rows that start inside a tool line
		for row in rows {
			if nav.chat_line_kind(c, row[0]) == .Tool && row[0] != nav.line_start(c.doc, nav.line_of(c.doc, row[0])) {
				wrapped += 1
			}
		}
		if width == 60 {
			testing.expectf(t, wrapped >= 2, "narrow: %d wrapped tool rows", wrapped)
		} else {
			testing.expectf(t, wrapped == 0, "wide: %d wrapped tool rows", wrapped)
		}

		// Each row's glyphs, by color, are the ones its characters must have.
		r := &st.r
		build_frame(r, app, st.layout)
		for row, i in rows {
			if nav.chat_line_kind(c, row[0]) != .Tool {
				continue
			}
			want := make(map[Color]int, context.temp_allocator)
			for p := row[0]; p < row[1]; {
				ch, n := utf8.decode_rune(c.doc.text[p:row[1]])
				if ch != ' ' {
					want[expected(c, p)] += 1
				}
				p += n
			}
			got := make(map[Color]int, context.temp_allocator)
			y := g.body_y + i * lh
			for inst in r.insts {
				mid := int(inst.pos.y + inst.size.y / 2)
				if inst.uv_size.x > 0 && int(inst.pos.x) >= g.x && int(inst.pos.x) < g.x + g.w && mid >= y && mid < y + lh {
					got[inst.color] += 1
				}
			}
			for col, n in want {
				testing.expectf(t, got[col] == n, "width %d row %d %q: %v: %d glyphs, want %d", width, i, c.doc.text[row[0]:row[1]], col, got[col], n)
			}
			for col, n in got {
				testing.expectf(t, want[col] == n, "width %d row %d %q: %v: %d glyphs, want %d", width, i, c.doc.text[row[0]:row[1]], col, n, want[col])
			}
		}

		// A click on the second reference, on whatever row holds its start, maps to it
		// and opens the file.
		if len(c.links) == 2 {
			ln := c.links[1]
			for row, i in rows {
				if ln.start < row[0] || ln.start >= row[1] {
					continue
				}
				col := utf8.rune_count(text[row[0]:ln.start])
				x := g.text_x + (2 + col) * cw + cw / 2
				y := g.body_y + i * lh + lh / 2
				testing.expect_value(t, chat_pos_at(app, gc, st.layout, x, y), ln.start)
				testing.expect(t, chat_mouse_down(st, x, y, 1))
				testing.expect(t, app.doc != nil && app.doc.path == "crates/demo/src/tools/runner.rs")
				c.keys = false
				app.mode = .Normal
				st.layout = layout(app, gc, w, h)
			}
		}
		if width == 60 {
			if d, has := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator); has {
				offscreen_png(t, st, w, h, fmt.tprintf("%s/chat-tool-wrap.png", d))
			}
		}
	}
	testing.expect_value(t, string(c.doc.text), before) // drawing changes no text
}
