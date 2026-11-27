package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf16"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"

import nav "../navcore"

@(private = "file")
FONTS_SAMPLE :: `use std::time::Instant;

/// A message in the conversation.
pub enum Message {
    Text { text: String },
    ToolCall { id: String, name: String, input: Value, started_at: Instant },
}

impl Message {
    pub fn text(s: impl Into<String>) -> Self {
        Message::Text { text: s.into() }
    }

    /// A tool call the model asked for; ` + "`input`" + ` is the raw JSON arguments.
    pub fn tool_call(id: impl Into<String>, name: impl Into<String>, input: Value) -> Self {
        let id = id.into();
        let name = name.into();
        Message::ToolCall { id, name, input, started_at: Instant::now() }
    }

    pub fn is_tool_call(&self) -> bool {
        matches!(self, Message::ToolCall { .. })
    }
}

pub fn tool_names(messages: &[Message]) -> Vec<&str> {
    messages.iter().filter_map(|m| match m {
        Message::ToolCall { name, .. } => Some(name.as_str()),
        _ => None,
    }).collect()
}
`

@(private = "file")
Fonts_Scene :: enum {
	Symbols_Docked, // tree, the open file, gs "tool" docked under the code
	Files_Docked, // Ctrl-P "msg" with Preview on
	Files_Floating, // Ctrl-P "rs" with Preview off
}

// Renders the tree, the code, and the pickers offscreen (Metal, no window) with each font
// set, and checks the file picker's first row. With ZDIT_FONTS_PREVIEW=<dir>, frames are
// saved there as PNG (<fonts>-<scene>-<width>.png).
@(test)
test_fonts_render :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_fonts_render: no Metal device, skipped")
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-app-fonts-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	files := []string {
		"crates/core/src/lib.rs",
		"crates/core/src/tool_registry.rs",
		"crates/core/Cargo.toml",
		"crates/cli/src/main.rs",
		"crates/cli/src/commands/thread_list_show.rs",
		"docs/notes.md",
		"Cargo.toml",
		"README.md",
		"rust-toolchain.toml",
	}
	for f in files {
		full := fmt.tprintf("%s/%s", dir, f)
		_ = os.make_directory_all(full[:strings.last_index_byte(full, '/')])
		_ = os.write_entire_file(full, "x\n")
	}
	_ = os.write_entire_file(fmt.tprintf("%s/crates/core/src/messages.rs", dir), FONTS_SAMPLE)
	out, _ := os.lookup_env("ZDIT_FONTS_PREVIEW", context.temp_allocator)
	for fonts in Font_Set {
		for scene in Fonts_Scene {
			for width in ([]int{2400, 1120}) {
				fonts_render_scene(t, device, dir, fonts, scene, width, out)
			}
		}
	}
}

@(private = "file")
fonts_render_scene :: proc(t: ^testing.T, device: ^MTL.Device, dir: string, fonts: Font_Set, scene: Fonts_Scene, width: int, out: string) {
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
	path := "crates/core/src/messages.rs"
	testing.expect(t, nav.open_path(app, path))
	for nav.doc_spans(app.doc) == nil && time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		time.sleep(time.Millisecond)
	}
	app.mode = .Normal
	testing.expect(t, renderer_init(&st.r, device))
	t_init := time.tick_now()
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2, fonts)
	init_ms := time.duration_milliseconds(time.tick_since(t_init))
	testing.expect_value(t, st.r.gc.fonts, fonts)
	st.scale = 2
	st.px_w, st.px_h = width, 1100
	st.layout = layout(app, &st.r.gc, st.px_w, st.px_h)
	nav.tree_reveal(&app.tree, path, app.tree_rows)
	for _ in 0 ..< 14 {
		nav.handle_event(app, 'j')
	}
	switch scene {
	case .Symbols_Docked:
		nav.handle_event(app, nav.Key.Symbols)
		for !nav.symbols_ready(app) && time.duration_seconds(time.tick_since(start)) < 20 {
			nav.app_tick(app)
			time.sleep(time.Millisecond)
		}
		for ch in "tool" {
			nav.handle_event(app, ch)
		}
	case .Files_Docked, .Files_Floating:
		app.preview_on[.Files] = scene == .Files_Docked
		nav.handle_event(app, nav.Key.Ctrl_P)
		for ch in ("msg" if scene == .Files_Docked else "rs") {
			nav.handle_event(app, ch)
		}
	}
	nav.app_tick(app)
	st.layout = layout(app, &st.r.gc, st.px_w, st.px_h)
	if width == 2400 {
		build_frame(&st.r, app, st.layout) // the glyphs on screen are in the atlas now
		t_build := time.tick_now()
		for _ in 0 ..< 200 {
			build_frame(&st.r, app, st.layout)
		}
		fmt.printfln("%v %v: glyph cache init %.2f ms, build_frame %.1f us, %d instances", fonts, scene, init_ms, time.duration_microseconds(time.tick_since(t_build)) / 200, len(st.r.insts))
	}
	layer := CA.MetalLayer.layer()
	layer->setDevice(device)
	layer->setPixelFormat(.BGRA8Unorm)
	layer->setFramebufferOnly(false)
	layer->setDrawableSize(NS.Size{NS.Float(st.px_w), NS.Float(st.px_h)})
	capture: Capture
	if render(&st.r, layer, app, st.layout, 0, 0, &capture) < 0 || capture.buffer == nil {
		fmt.eprintln("test_fonts_render: no offscreen drawable, skipped")
		return
	}
	defer capture.buffer->release()
	if scene == .Files_Docked {
		// "messages.rs": the matched "m" in the accent color on the match background,
		// "s" of ".rs" in the text color, the folder muted.
		gc := &st.r.gc
		p := st.layout.panel
		testing.expect(t, len(app.picker.matches) > 0)
		testing.expect_value(t, app.picker.sel, 0)
		testing.expect_value(t, app.snap.paths[app.picker.matches[0].index], "crates/core/src/messages.rs")
		ry := p[1] + gc.line_h + gc.line_h / 8
		name_x := p[0] + gc.cell_w + PICKER_ICON_CELLS * gc.cell_w
		name := "messages.rs"
		px := capture.buffer->contentsAsSlice([]u8)[:capture.w * capture.h * 4]
		m := fonts_colors(px, capture.w, name_x, ry, ui_offset(gc, name, 1), gc.line_h)
		testing.expect(t, m[C_MATCH] && m[C_ACCENT], fmt.tprintf("%v: matched letter", fonts))
		end := ui_width(gc, name)
		s := fonts_colors(px, capture.w, name_x + ui_offset(gc, name, len(name) - 1), ry, end - ui_offset(gc, name, len(name) - 1), gc.line_h)
		testing.expect(t, s[C_FG], fmt.tprintf("%v: name in the text color", fonts))
		dir_x := name_x + end + PICKER_GAP_CELLS * gc.cell_w
		d := fonts_colors(px, capture.w, dir_x, ry, 3 * gc.cell_w, gc.line_h)
		testing.expect(t, d[on_select(C_PICK_DIR)] && !d[C_FG], fmt.tprintf("%v: folder muted", fonts))
	}
	if len(out) > 0 {
		names := FONT_SET_NAMES
		save_capture(&capture, fmt.tprintf("%s/%s-%v-%d.png", out, names[fonts], scene, width))
	}
}

@(private = "file")
fonts_colors :: proc(px: []u8, w, x0, y0, cw, lh: int) -> map[Color]bool {
	m := make(map[Color]bool, 16, context.temp_allocator)
	for y in y0 ..< y0 + lh {
		for x in x0 ..< x0 + cw {
			i := (y * w + x) * 4
			m[{px[i + 2], px[i + 1], px[i], 255}] = true
		}
	}
	return m
}

// The font set's fonts and sizes: JetBrains Mono for code at SF Mono's x-height and line
// height, the system UI font for UI text; UI text is measured, cut to fit, and laid out
// in pixels in the picker. Prints which UI symbols come from a fallback font.
@(test)
test_font_sets :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	context.allocator = runtime.heap_allocator()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_font_sets: no Metal device, skipped")
		return
	}
	sys, new := new(Glyph_Cache), new(Glyph_Cache)
	defer free(sys)
	defer free(new)
	glyph_cache_init(sys, device, DEFAULT_FONT_SIZE, 2)
	glyph_cache_init(new, device, DEFAULT_FONT_SIZE, 2, .Jetbrains_SF)
	testing.expect(t, sys.ui_font == nil)
	testing.expect_value(t, font_name(new.font), "JetBrainsMono-Regular")
	ui_name := font_name(new.ui_font)
	testing.expect(t, strings.has_prefix(ui_name, ".SFNS"), ui_name) // SF Pro, as the system names it
	testing.expect(t, abs(CTFontGetXHeight(new.font) - CTFontGetXHeight(sys.font)) < 0.01)
	testing.expect_value(t, new.line_h, sys.line_h)
	fmt.printfln("code: %s %.2f pt em, cell %d px (system: %s, cell %d px); UI: %s %.1f pt; line %d px", font_name(new.font), ct_size(new.font), new.cell_w, font_name(sys.font), sys.cell_w, ui_name, ct_size(new.ui_font), new.line_h)
	for name in ([]string{"messages.rs", "tool_registry.rs", "rust-toolchain.toml", "crates/core/src/messages.rs"}) {
		fmt.printfln("  %-28s UI %d px, grid %d px (%.0f%%)", name, ui_width(new, name), ui_width(sys, name), 100 * f64(ui_width(new, name)) / f64(ui_width(sys, name)))
	}
	for ch in "…●○⌘⌥▾▸·–" {
		u: [2]u16
		n := utf16.encode(u[:], {ch})
		g: [2]CGGlyph
		for f, which in ([]CTFontRef{new.font, new.ui_font}) {
			if !CTFontGetGlyphsForCharacters(f, &u[0], &g[0], n) || g[0] == 0 {
				fmt.printfln("  %c: not in %s, drawn with a fallback font", ch, "the code font" if which == 0 else "the UI font")
			}
		}
	}
	// Picker rows in pixels: never wider than the room; the name keeps its end.
	for p in ([]string{"crates/zdx-assets/bundled_skills/model-dispatch/SKILL.md", "dir/an_extremely_long_file_name.odin", "dossiê/relatório/ação.md"}) {
		for w := 0; w < 900; w += 7 {
			row := picker_row(p, w, {new})
			used := row.name_cells + (PICKER_GAP_CELLS * new.cell_w + row.dir_cells if row.dir_n > 0 else 0)
			testing.expect(t, used <= max(w, 0), fmt.tprintf("%s in %d px uses %d", p, w, used))
		}
	}
	// In the room for the name and "crates/…/model-dispatch/" (each part's width is
	// rounded up on its own: 2 px of slack).
	room := ui_width(new, "SKILL.md") + PICKER_GAP_CELLS * new.cell_w + ui_width(new, "crates/…/model-dispatch/") + 2
	testing.expect_value(t, fonts_row_text("crates/zdx-assets/bundled_skills/model-dispatch/SKILL.md", room, new), "SKILL.md crates/…/model-dispatch/")
	// The same rows on the grid, in cells, as before.
	testing.expect_value(t, fonts_row_text("crates/zdx-assets/bundled_skills/model-dispatch/SKILL.md", 40, nil), "SKILL.md crates/…/model-dispatch/")
	// Fit from the end: "…" and the rest, within the room.
	fit := ui_width(new, "…messages.rs:15")
	start, dots, w := ui_fit_tail(new, "crates/core/src/messages.rs:15", fit)
	testing.expect(t, dots && w <= fit)
	testing.expect_value(t, start, len("crates/core/src/"))
}

// ZDIT_FONTS: unset or empty gives the default, JetBrains Mono with SF Pro; "system" the
// earlier SF Mono look; "jetbrains-sf" still works; an unknown name gives the default and
// a warning. The default set draws code in JetBrains Mono with a UI font.
@(test)
test_font_set_env :: proc(t: ^testing.T) {
	Case :: struct {
		value: string,
		set:   bool,
		want:  Font_Set,
		warn:  bool,
	}
	for c in ([]Case{{"", false, .Jetbrains_SF, false}, {"", true, .Jetbrains_SF, false}, {"system", true, .System, false}, {"jetbrains-sf", true, .Jetbrains_SF, false}, {"System", true, .Jetbrains_SF, true}, {"sf-mono", true, .Jetbrains_SF, true}}) {
		fonts, warning := font_set_from_env(c.value, c.set)
		testing.expectf(t, fonts == c.want, "%q (set %v): %v, want %v", c.value, c.set, fonts, c.want)
		testing.expectf(t, (len(warning) > 0) == c.warn, "%q: warning %q", c.value, warning)
	}
	_, warning := font_set_from_env("sf-mono", true)
	testing.expect_value(t, warning, `zdit: unknown ZDIT_FONTS "sf-mono" (jetbrains-sf, the default; system); using jetbrains-sf`)
	testing.expect_value(t, DEFAULT_FONT_SET, Font_Set.Jetbrains_SF)

	NS.scoped_autoreleasepool()
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		fmt.eprintln("test_font_set_env: no Metal device, fonts not checked")
		return
	}
	for c in ([]Case{{"", false, .Jetbrains_SF, false}, {"system", true, .System, false}}) {
		fonts, _ := font_set_from_env(c.value, c.set)
		gc := new(Glyph_Cache)
		defer free(gc)
		glyph_cache_init(gc, device, DEFAULT_FONT_SIZE, 2, fonts)
		testing.expect_value(t, gc.fonts, c.want)
		if c.want == .Jetbrains_SF {
			testing.expect_value(t, font_name(gc.font), "JetBrainsMono-Regular")
			testing.expect(t, gc.ui_font != nil)
		} else {
			mono := system_mono_font(DEFAULT_FONT_SIZE)
			defer CFRelease(rawptr(mono))
			testing.expect_value(t, font_name(gc.font), font_name(mono)) // SF Mono, as the system names it
			testing.expect(t, gc.ui_font == nil)
		}
	}
}

@(private = "file")
ct_size :: proc(f: CTFontRef) -> f64 {
	return CTFontGetSize(f)
}

@(private = "file")
fonts_row_text :: proc(path: string, w: int, gc: ^Glyph_Cache) -> string {
	row := picker_row(path, w, {gc})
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
