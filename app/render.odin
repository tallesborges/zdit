package main

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:unicode/utf8"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"

import nav "../navcore"
import "../perf"
import "../syntax"

Color :: [4]u8

C_BG :: Color{30, 31, 34, 255}
C_FG :: Color{212, 212, 212, 255}
C_DIM :: Color{92, 99, 112, 255}
C_CURLINE :: Color{42, 44, 49, 255}
C_CURSOR :: Color{200, 211, 245, 255}
C_LABEL :: Color{255, 121, 198, 255} // a / search label: unlike any syntax or match color
C_MATCH :: Color{88, 74, 32, 255}
C_STATUS :: Color{43, 45, 49, 255}
C_ACCENT :: Color{229, 192, 123, 255}
C_PANEL :: Color{37, 39, 43, 255}
C_BORDER :: Color{58, 61, 68, 255}
C_SELECT :: Color{52, 80, 122, 255}
C_SELECT_DIM :: Color{50, 54, 62, 255}
C_VISUAL :: Color{62, 78, 108, 255} // reader selection (v / V)
C_ADD :: Color{152, 195, 121, 255}
C_DIFF_DEL_BG :: Color{70, 38, 43, 255} // inline diff: a removed line
C_DIFF_ADD_BG :: Color{39, 60, 43, 255} // inline diff: an added line
C_DIFF_ADD_CUR :: Color{48, 72, 52, 255} // an added line under the cursor
C_RENAME :: Color{86, 182, 194, 255}
C_FOLD :: Color{36, 39, 45, 255} // a closed fold's first line

// Text color for each syntax kind (a One Dark-like palette).
KIND_COLOR := [syntax.Kind]Color {
	.Plain       = C_FG,
	.Keyword     = {198, 120, 221, 255},
	.Type        = {229, 192, 123, 255},
	.Function    = {97, 175, 239, 255},
	.String      = {152, 195, 121, 255},
	.Escape      = {86, 182, 194, 255},
	.Number      = {209, 154, 102, 255},
	.Constant    = {209, 154, 102, 255},
	.Comment     = {127, 132, 142, 255},
	.Attribute   = {86, 182, 194, 255},
	.Namespace   = {224, 108, 117, 255},
	.Property    = {224, 108, 117, 255},
	.Operator    = {86, 182, 194, 255},
	.Punctuation = {150, 156, 168, 255},
	.Heading     = {224, 108, 117, 255},
	.Code        = {152, 195, 121, 255},
	.Link        = {86, 182, 194, 255},
	.Link_Text   = {97, 175, 239, 255},
	.Emphasis    = {198, 120, 221, 255},
	.Strong      = {209, 154, 102, 255},
	.Markup      = {209, 154, 102, 255},
}

// Index of the first span that ends after `pos` (len(spans) if none).
first_span_after :: proc(spans: []syntax.Span, pos: int) -> int {
	lo, hi := 0, len(spans)
	for lo < hi {
		mid := (lo + hi) / 2
		if int(spans[mid].end) <= pos {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}
C_ERROR :: Color{224, 108, 117, 255}

// Must match `Inst` in SHADER.
Inst :: struct {
	pos, size, uv, uv_size: [2]f32,
	color:                  Color,
	image:                  u32, // 0: glyph atlas coverage in `color`; 1: color icon (material_icons.odin)
}

SHADER :: `
#include <metal_stdlib>
using namespace metal;

struct Inst { float2 pos; float2 size; float2 uv; float2 uv_size; uchar4 color; uint image; };
struct VOut { float4 pos [[position]]; float2 uv; float4 color; uint image [[flat]]; };

vertex VOut vs_main(uint vid [[vertex_id]], uint iid [[instance_id]],
                    const device Inst* insts [[buffer(0)]],
                    constant float2& viewport [[buffer(1)]]) {
    Inst i = insts[iid];
    float2 corner = float2(vid & 1, vid >> 1);
    float2 p = i.pos + corner * i.size;
    VOut o;
    o.pos = float4(p.x / viewport.x * 2.0 - 1.0, 1.0 - p.y / viewport.y * 2.0, 0.0, 1.0);
    o.uv = i.uv + corner * i.uv_size;
    o.color = float4(i.color) / 255.0;
    o.image = i.image;
    return o;
}

fragment float4 fs_main(VOut in [[stage_in]], texture2d<float> atlas [[texture(0)]],
                        texture2d<float> icons [[texture(1)]]) {
    if (in.image == 1) {
        float4 c = icons.read(uint2(in.uv));
        return float4(c.rgb, c.a * in.color.a);
    }
    float a = atlas.read(uint2(in.uv)).r;
    return float4(in.color.rgb, in.color.a * a);
}
`

FRAMES_IN_FLIGHT :: 3
MAX_INSTS :: 1 << 16
PRESENT_SLOTS :: 16
MAX_FRAME_RECORDS :: 4096

Frame_Record :: struct {
	input_t:   f64, // timestamp of the oldest key event shown by this frame (0: none)
	handled_t: f64, // after navcore handled that event
	commit_t:  f64, // after the command buffer was committed
	presented: f64, // CAMetalDrawable presentedTime (atomic; 0 until presented)
	build_ms:  f64,
	insts:     int,
}

Present_Slot :: struct {
	frame: int,
}

Renderer :: struct {
	device:        ^MTL.Device,
	queue:         ^MTL.CommandQueue,
	pso:           ^MTL.RenderPipelineState,
	bufs:          [FRAMES_IN_FLIGHT]^MTL.Buffer,
	buf_i:         int,
	inflight:      sync.Sema,
	completed:     ^NS.Block,
	present_slots: [PRESENT_SLOTS]Present_Slot,
	present_block: [PRESENT_SLOTS]^NS.Block,
	insts:         [dynamic]Inst,
	gc:            Glyph_Cache,
	icons:         Icon_Atlas, // material_icons.odin
	frames:        []Frame_Record,
	frame_count:   int,
	term_shown:    bool, // the terminal panel is open: its status bar button is active
	leader_hint:   string, // the terminal leader waits for its key: what it takes ("" else)
	caret_off:     bool, // the text caret is in the off phase of its blink (caret.odin)
}

// A text caret (an input that takes typing): left out in the off phase of its blink.
// Block cursors (Normal mode) use push_rect: they do not blink.
push_caret :: proc(r: ^Renderer, x, y, w, h: int) {
	if !r.caret_off {
		push_rect(r, x, y, w, h, C_CURSOR)
	}
}

frames_global: []Frame_Record

renderer_init :: proc(r: ^Renderer, device: ^MTL.Device) -> (ok: bool) {
	r.device = device
	r.queue = device->newCommandQueue()

	src := NS.String.alloc()->initWithOdinString(SHADER)
	lib, err := device->newLibraryWithSource(src, nil)
	if lib == nil {
		fmt.eprintln("zdit: shader compile failed:", err->localizedDescription()->odinString())
		return false
	}
	desc := MTL.RenderPipelineDescriptor.alloc()->init()
	desc->setVertexFunction(lib->newFunctionWithName(NS.AT("vs_main")))
	desc->setFragmentFunction(lib->newFunctionWithName(NS.AT("fs_main")))
	ca := desc->colorAttachments()->object(0)
	ca->setPixelFormat(.BGRA8Unorm)
	ca->setBlendingEnabled(true)
	ca->setSourceRGBBlendFactor(.SourceAlpha)
	ca->setDestinationRGBBlendFactor(.OneMinusSourceAlpha)
	ca->setSourceAlphaBlendFactor(.One)
	ca->setDestinationAlphaBlendFactor(.OneMinusSourceAlpha)
	pso, perr := device->newRenderPipelineStateWithDescriptor(desc)
	if pso == nil {
		fmt.eprintln("zdit: pipeline failed:", perr->localizedDescription()->odinString())
		return false
	}
	r.pso = pso
	for &b in r.bufs {
		b = device->newBufferWithLength(MAX_INSTS * size_of(Inst), {})
	}
	sync.sema_post(&r.inflight, FRAMES_IN_FLIGHT)
	r.completed = NS.Block_createGlobalWithParam(&r.inflight, proc "c" (ud: rawptr, cb: ^MTL.CommandBuffer) {
		context = runtime.default_context()
		sync.sema_post((^sync.Sema)(ud))
	})
	for i in 0 ..< PRESENT_SLOTS {
		r.present_block[i] = NS.Block_createGlobalWithParam(&r.present_slots[i], proc "c" (ud: rawptr, d: ^MTL.Drawable) {
			slot := (^Present_Slot)(ud)
			t := d->presentedTime()
			if slot.frame < len(frames_global) {
				sync.atomic_store(&frames_global[slot.frame].presented, f64(t))
			}
		})
	}
	r.frames = make([]Frame_Record, MAX_FRAME_RECORDS)
	frames_global = r.frames
	return true
}

push_rect :: proc(r: ^Renderer, x, y, w, h: int, color: Color) {
	append(&r.insts, Inst{pos = {f32(x), f32(y)}, size = {f32(w), f32(h)}, uv = {1, 1}, color = color})
}

push_rune :: proc(r: ^Renderer, ch: rune, x, top: int, color: Color) {
	push_glyph(r, glyph_get(&r.gc, ch), x, top, color)
}

// Draws glyph `g` with the pen at x on the baseline of the line at `top`.
push_glyph :: proc(r: ^Renderer, g: Glyph, x, top: int, color: Color) {
	if g.w == 0 {
		return
	}
	px := f32(x + int(g.ox))
	py := f32(top + r.gc.baseline + int(g.oy))
	append(&r.insts, Inst{pos = {px, py}, size = {f32(g.w), f32(g.h)}, uv = {f32(g.u), f32(g.v)}, uv_size = {f32(g.w), f32(g.h)}, color = color})
}

push_str :: proc(r: ^Renderer, s: string, x, top: int, color: Color) -> int {
	n := 0
	for ch in s {
		push_rune(r, ch, x + n * r.gc.cell_w, top, color)
		n += 1
	}
	return n
}

Layout :: struct {
	w, h:      int,
	side_w:    int, // folder sidebar width, 0 when hidden
	side_cols: int,
	code_x:    int, // left edge of the code area
	gutter_w:  int, // x where code text starts (after the line numbers)
	text_h:    int,
	text_y:    int, // y where code lines start: below the tab strip, when it is shown
	panel:     [4]int, // picker panel x, y, w, h
	vbar:      [4]int, // scroll bar tracks (scrollbar.odin); width 0 when hidden
	hbar:      [4]int,
	tbar:      [4]int, // the tree's
	sbar:      [4]int, // the Git sidebar's (either tab)
	code_r:    int, // right edge of the code area (the Git changes sidebar is right of it)
	pane:      [4]int, // the Git changes sidebar: x, y, w, h; w == 0 when hidden
	chat:      [4]int, // the ZDX chat pane at the right edge (render_chat.odin); w == 0 when hidden
	strip:     [4]int, // over the open result list: its Preview bar (render_preview.odin)
	pbutton:   [4]int, // the Preview button in it; w == 0 when no list is open
	split_x:   int, // a Split diff view (render_diff.odin): x of the right half; 0 otherwise
	split_gutter: int, // and the width of a half's line numbers and sign
}

layout :: proc(app: ^nav.App, gc: ^Glyph_Cache, w, h: int) -> Layout {
	l: Layout
	l.w = w
	l.h = h
	l.text_h = h - gc.line_h
	rows := l.text_h / gc.line_h
	if app.has_files && len(app.tabs) > 0 {
		l.text_y = gc.line_h // tab strip
	}
	if app.has_files && app.tree_shown {
		l.side_cols = clamp(w / gc.cell_w / 4, 16, 40)
		if app.tree_cols > 0 {
			// Set by dragging the sidebar edge; keep at least 30 cells for the code.
			l.side_cols = clamp(app.tree_cols, 12, max(12, w / gc.cell_w - 30))
		}
		l.side_w = l.side_cols * gc.cell_w + gc.cell_w / 2
		app.tree_rows = max(rows - 1, 1) // the first row is the folder header
	}
	l.code_x = l.side_w
	l.code_r = w
	layout_chat_pane(app, gc, &l)
	layout_changes_pane(app, gc, &l, rows)
	digits := 3
	if app.doc != nil {
		digits = max(3, len(fmt.tprint(nav.line_count(app.doc))))
	}
	l.gutter_w = l.code_x + (digits + 2) * gc.cell_w
	cols := (l.code_r - l.gutter_w - gc.cell_w) / gc.cell_w
	if dv := nav.diff_view_shown(app); dv != nil {
		cols = layout_diff(gc, &l, dv)
	}

	pw := min(w - 2 * gc.cell_w, 110 * gc.cell_w)
	prows := clamp(int(f64(h) * 0.7) / gc.line_h - 2, 1, 20)
	l.panel = {(w - pw) / 2, gc.line_h * 2, pw, (prows + 2) * gc.line_h}
	code_rows := layout_bars(app, gc, &l, cols)
	layout_pane_bar(app, gc, &l)
	layout_preview(app, gc, &l, &code_rows, &prows)
	nav.set_viewport(app, code_rows, cols, prows)
	return l
}

MAX_HITS :: 64

build_frame :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	clear(&r.insts)
	gc := &r.gc
	if app.doc != nil {
		build_document(r, app, l)
		build_code_bars(r, app, l)
		build_assist(r, app, l) // the inline assistant's box, over the code
		build_review_box(r, app, l) // a PR review's comment, reply, or submit box
	} else if app.has_files {
		x := l.code_x + 2 * gc.cell_w
		if app.snap != nil && len(app.snap.paths) == 0 {
			push_str(r, "This folder has no files to show.", x, gc.line_h, C_DIM)
		} else {
			push_str(r, "Enter opens the selected file. Space f finds files by name.", x, gc.line_h, C_DIM)
			push_str(r, "Space e shows the current file in the tree. Cmd-B hides the tree.", x, 2 * gc.line_h, C_DIM)
			push_str(r, "Cmd-0 shows the Git changes. Ctrl-Shift-F finds text in files.", x, 3 * gc.line_h, C_DIM)
			push_str(r, "Cmd-J shows a terminal. Ctrl-` moves the keyboard to it and back.", x, 4 * gc.line_h, C_DIM)
		}
	}
	if l.text_y > 0 {
		build_tabs(r, app, l)
	}
	if l.side_w > 0 {
		build_tree(r, app, l)
	}
	if l.pane[2] > 0 {
		build_changes_pane(r, app, l)
	}
	if l.chat[2] > 0 {
		build_chat_pane(r, app, l)
	}
	defer build_projects_screen(r, app, l) // runs last: the project list is over everything
	defer build_keys_screen(r, app, l)
	defer build_key_hint(r, app, l)
	defer build_sidebar_tooltip(r, app, l) // over the panels
	defer build_terminal_tooltip(r, app, l)
	defer build_changes_tooltip(r, app, l)
	defer build_chat_tooltip(r, app, l)
	defer build_preview_strip(r, app, l) // after the list: its bar sits on the list's top edge
	defer if app.mode == .Picker {
		build_picker(r, app, l)
	} else if app.mode == .Grep {
		build_grep(r, app, l)
	} else if app.mode == .Symbols {
		build_symbols(r, app, l)
	} else if app.mode == .Locations {
		build_locations(r, app, l)
	} else if app.mode == .Project_Symbols {
		build_project_symbols(r, app, l)
	} else if app.mode == .Project_Uses {
		build_project_uses(r, app, l)
	}
	// Status bar: the sidebar and terminal buttons, then the file, mode, and message.
	y := l.text_h
	push_rect(r, 0, y, l.w, l.h - y, C_STATUS)
	x := gc.cell_w
	if bx, _, bw, _ := sidebar_button(app, gc, l); bw > 0 {
		build_sidebar_button(r, app, l)
		x = bx + bw + gc.cell_w / 2
	}
	if bx, _, bw, _ := terminal_button(app, gc, l); bw > 0 {
		build_terminal_button(r, app, l)
		x = bx + bw + gc.cell_w / 2
	}
	if len(r.leader_hint) > 0 {
		// The terminal leader (Ctrl-B) waits: what it takes, in the accent color.
		push_ui_clipped(r, r.leader_hint, x, y, C_ACCENT, max(l.w - x - gc.cell_w, gc.cell_w))
		return
	}
	if q := nav.side_query(app); app.mode == .Changes && q.typing && !app.keys.open && !app.projects.open {
		// The sidebar's / or f text, typed here.
		n := push_str(r, "filter: " if q.kind == .Filter else "find: ", x, y, C_ACCENT)
		n += push_str(r, string(q.text[:]), x + n * gc.cell_w, y, C_FG)
		push_caret(r, x + n * gc.cell_w, y, gc.cell_w, gc.line_h)
		if len(app.message) > 0 {
			push_str(r, app.message, x + (n + 3) * gc.cell_w, y, C_DIM)
		}
		build_status_right(r, app, l, "")
		return
	}
	if q := &app.tree.q; app.mode == .Tree && q.typing && !app.keys.open {
		// The tree's / or f text, typed here.
		n := push_str(r, "filter: " if q.kind == .Filter else "find: ", x, y, C_ACCENT)
		n += push_str(r, string(q.text[:]), x + n * gc.cell_w, y, C_FG)
		push_caret(r, x + n * gc.cell_w, y, gc.cell_w, gc.line_h)
		if len(app.message) > 0 {
			push_str(r, app.message, x + (n + 3) * gc.cell_w, y, C_DIM)
		}
		build_status_right(r, app, l, "")
		return
	}
	if app.mode == .Search {
		n := push_str(r, ":" if app.search_line else "/", x, y, C_ACCENT)
		n += push_str(r, string(app.search_input[:]), x + n * gc.cell_w, y, C_FG)
		push_caret(r, x + n * gc.cell_w, y, gc.cell_w, gc.line_h)
		if len(nav.search_labels(app)) > 0 {
			push_str(r, "type a match's label to go there", x + (n + 3) * gc.cell_w, y, C_DIM)
		}
		build_status_right(r, app, l, "")
		return
	}
	right: string
	if app.doc == nil && app.has_files {
		x += push_ui_str(r, app.root, x, y, C_FG) + 3 * gc.cell_w
	}
	if app.doc != nil {
		d := app.doc
		line := nav.line_of(d, app.view.cursor)
		col := nav.visual_col(d, app.view.cursor)
		right = fmt.tprintf("%d/%d:%d", line + 1, nav.line_count(d), col + 1)
		w := push_ui_str(r, d.path, x, y, C_FG)
		if nav.doc_dirty(app, d) {
			w += push_ui_str(r, "  ● modified", x + w, y, C_ACCENT)
			if nav.doc_conflict(app, d) {
				w += push_ui_str(r, ", changed on disk", x + w, y, C_ERROR)
			}
		}
		if d.missing {
			w += push_ui_str(r, "  deleted on disk, showing the last version", x + w, y, C_ERROR)
		}
		x += w + 3 * gc.cell_w
	}
	if app.edit.insert && app.doc != nil && app.mode == .Normal {
		n := push_str(r, "-- INSERT --", x, y, C_ACCENT)
		x += (n + 2) * gc.cell_w
	}
	if vk := app.visual.kind; vk != .None && app.doc != nil {
		n := push_str(r, "-- VISUAL LINE --" if vk == .Line else "-- VISUAL --", x, y, C_ACCENT)
		x += (n + 2) * gc.cell_w
	}
	if picks := nav.pick_ranges(app); len(picks) > 0 {
		// The S picker: each label and the node it selects, innermost first.
		n := push_str(r, "select:", x, y, C_ACCENT)
		x += (n + 1) * gc.cell_w
		push_clipped(r, nav.pick_summary(app), x, y, C_FG, max((l.w - x) / gc.cell_w - 16, 1))
		build_status_right(r, app, l, right)
		return
	}
	if len(app.message) > 0 {
		color := C_ERROR if strings.has_prefix(app.message, "pattern not found") || strings.has_prefix(app.message, "cannot") else C_DIM
		x += (push_str(r, app.message, x, y, color) + 2) * gc.cell_w
	}
	if hint := nav.reader_link_hint(app); len(hint) > 0 {
		// The cursor on a Markdown link: its target (a table shows only the label).
		x += push_str(r, hint, x, y, C_ACCENT) * gc.cell_w
	}
	build_status_right(r, app, l, right, x)
}

build_document :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	d := app.doc
	v := app.view
	if d.binary {
		push_str(r, "[binary file]", l.gutter_w, l.text_y, C_DIM)
		return
	}
	dv := d.diff // a diff view (render_diff.odin)
	if dv != nil && dv.mode == .Split {
		build_diff_split(r, app, l, dv)
		return
	}
	cur_line := nav.line_of(d, v.cursor)
	n_lines := nav.line_count(d)
	inserting := app.edit.insert // Insert mode (navcore/edit.odin): the cursor is a bar
	blocks := nav.inline_blocks(app) // d o: rows drawn between the lines
	row := 0
	text := d.text
	pat, whole_word := nav.search_highlight(app) // "" after Esc hid the matches
	spans := nav.doc_spans(d) // nil until the background highlighter is done: plain text
	mark_first, mark_last, mark_removed, marked := nav.change_mark_for(app, d)
	sel_lo, sel_hi, has_sel := nav.visual_range(app) // v / V selection, byte range
	mk_lo, mk_hi, has_mk := nav.preview_mark(app) // gr / gR preview: the name shown
	labels := nav.search_labels(app) // / typed: a letter on each match shown
	picks := nav.pick_marks(app) // S: a letter on the ends of the nodes around the cursor
	num_buf: [24]u8
	// Where each line on screen was drawn, for the Git marks drawn after the lines.
	shown := make([dynamic][2]int, 0, app.rows + 2, context.temp_allocator)
	defer build_git_gutter(r, app, l, shown[:], mark_first, mark_last, mark_removed, marked)
	defer if row <= app.rows {
		build_inline_rows(r, app, l, blocks, n_lines, &row) // below the last line
	}
	folds := nav.fold_active(app)
	start := nav.fold_shown_line(d, clamp(v.top, 0, n_lines - 1)) if folds else v.top
	// Hybrid line numbers, as Vim's relativenumber with number: the cursor's line has
	// its number, the others how many j or k reach them (a closed fold is one line).
	if folds {
		cur_line = nav.fold_shown_line(d, cur_line)
	}
	cur_at := nav.shown_distance(app, start, cur_line) // shown lines from the top line
	shown_i := 0
	for line := start; line < n_lines && row <= app.rows; line += 1 {
		if folds {
			if _, last, hidden := nav.fold_hidden_at(d, line); hidden {
				line = last // a closed fold's lines: not drawn
				continue
			}
		}
		build_inline_rows(r, app, l, blocks, line, &row)
		if row > app.rows {
			break
		}
		y := l.text_y + row * gc.line_h
		row += 1
		tinted := false
		for b in blocks {
			tinted ||= line >= b.tint_first && line <= b.tint_last
		}
		folded := nav.fold_hidden_below(d, line) if folds else 0
		if dv != nil {
			build_diff_inline_gutter(r, app, l, dv, line, y, line == cur_line)
		} else if tinted {
			push_rect(r, l.code_x, y, l.code_r - l.code_x, gc.line_h, C_DIFF_ADD_CUR if line == cur_line else C_DIFF_ADD_BG)
		} else if line == cur_line {
			push_rect(r, l.code_x, y, l.code_r - l.code_x, gc.line_h, C_CURLINE)
		} else if folded > 0 {
			push_rect(r, l.code_x, y, l.code_r - l.code_x, gc.line_h, C_FOLD)
		}
		if folded > 0 {
			push_rect(r, l.code_x, y + gc.line_h - max(1, gc.line_h / 16), l.code_r - l.code_x, max(1, gc.line_h / 16), C_BORDER)
		}
		append(&shown, [2]int{line, y})
		num := strconv.write_int(num_buf[:], i64(line + 1 if line == cur_line else abs(shown_i - cur_at)), 10)
		shown_i += 1
		if dv == nil {
			push_str(r, num, l.gutter_w - (len(num) + 1) * gc.cell_w, y, C_FG if line == cur_line else C_DIM)
		}
		if t, trow, is_table := nav.md_reader_line(app, line); is_table {
			build_md_reader_row(r, app, l, t, trow, line, y) // a Markdown table row as cells
			continue
		}

		ls := nav.line_start(d, line)
		le := nav.line_end(d, line)
		hits: [MAX_HITS][2]int
		nhits := 0
		if len(pat) > 0 {
			off := ls
			for nhits < MAX_HITS {
				i := strings.index(string(text[off:le]), pat)
				if i < 0 {
					break
				}
				if whole_word && !nav.is_word_match(text, off + i, len(pat)) {
					off += i + 1 // * / #: whole words only
					continue
				}
				hits[nhits] = {off + i, off + i + len(pat)}
				nhits += 1
				off += i + len(pat)
			}
		}
		// The labels on this line.
		line_labels: [len(nav.SEARCH_LABEL_CHARS)]nav.Search_Label
		nlab := 0
		for lb in labels {
			if lb.pos >= ls && lb.pos < le && nlab < len(line_labels) {
				line_labels[nlab] = lb
				nlab += 1
			}
		}
		col := 0
		p := ls
		h := 0
		si := first_span_after(spans, ls)
		for p < le {
			ch, rw := utf8.decode_rune(text[p:le])
			cw := 1
			if ch == '\t' {
				cw = nav.TAB_WIDTH - col % nav.TAB_WIDTH
			}
			if col + cw > v.left {
				if col - v.left >= app.cols + 1 {
					break
				}
				x := l.gutter_w + (col - v.left) * gc.cell_w
				for h < nhits && hits[h][1] <= p {
					h += 1
				}
				if h < nhits && p >= hits[h][0] {
					push_rect(r, x, y, cw * gc.cell_w, gc.line_h, C_MATCH)
				}
				if has_mk && p >= mk_lo && p < mk_hi {
					// The previewed name: filled, with an accent underline.
					push_rect(r, x, y, cw * gc.cell_w, gc.line_h, C_MATCH)
					push_rect(r, x, y + gc.line_h - max(2, gc.line_h / 12), cw * gc.cell_w, max(2, gc.line_h / 12), C_ACCENT)
				}
				if has_sel && p >= sel_lo && p < sel_hi {
					push_rect(r, x, y, cw * gc.cell_w, gc.line_h, C_VISUAL)
				}
				is_cursor := p == v.cursor && app.mode == .Normal && !app.chat.keys && app.assist.phase != .Prompt
				if is_cursor && inserting {
					push_caret(r, x, y, insert_bar_w(gc), gc.line_h) // Insert mode: a bar before the character
					is_cursor = false
				} else if is_cursor {
					push_rect(r, x, y, gc.cell_w, gc.line_h, C_CURSOR)
				}
				label: rune
				for k in 0 ..< nlab {
					if line_labels[k].pos == p {
						label = line_labels[k].ch
					}
				}
				for m in picks {
					if m.pos == p {
						label = m.label
					}
				}
				if label != 0 {
					// A label: the letter that goes here, over the match's first character.
					push_rect(r, x, y, gc.cell_w, gc.line_h, C_LABEL)
					push_rune(r, label, x, y, C_BG)
				} else if ch != ' ' && ch != '\t' {
					if ch == utf8.RUNE_ERROR {
						ch = '?'
					}
					color := C_FG
					for si < len(spans) && int(spans[si].end) <= p {
						si += 1
					}
					if si < len(spans) && int(spans[si].start) <= p {
						color = KIND_COLOR[spans[si].kind]
					}
					push_rune(r, ch, x, y, C_BG if is_cursor else color)
				}
			}
			col += cw
			p += max(rw, 1)
		}
		// A selected line break shows as one cell after the line's text.
		if has_sel && le >= sel_lo && le < sel_hi && col >= v.left && col - v.left <= app.cols {
			push_rect(r, l.gutter_w + (col - v.left) * gc.cell_w, y, gc.cell_w, gc.line_h, C_VISUAL)
		}
		// An S label for a node that ends with the line: the cell after the text.
		for m in picks {
			if m.pos == le && col >= v.left && col - v.left <= app.cols {
				push_rect(r, l.gutter_w + (col - v.left) * gc.cell_w, y, gc.cell_w, gc.line_h, C_LABEL)
				push_rune(r, m.label, l.gutter_w + (col - v.left) * gc.cell_w, y, C_BG)
			}
		}
		if line == cur_line && v.cursor >= le && app.mode == .Normal && !app.chat.keys && app.assist.phase != .Prompt && col >= v.left {
			if inserting {
				push_caret(r, l.gutter_w + (col - v.left) * gc.cell_w, y, insert_bar_w(gc), gc.line_h)
			} else {
				push_rect(r, l.gutter_w + (col - v.left) * gc.cell_w, y, gc.cell_w, gc.line_h, C_CURSOR)
			}
		}
		if folded > 0 {
			// A closed fold: how many lines it hides, after the line's text.
			mark := fmt.tprintf(" ⋯ %d %s", folded, "line" if folded == 1 else "lines")
			at := max(col - v.left + 1, 0)
			if at < app.cols {
				push_clipped(r, mark, l.gutter_w + at * gc.cell_w, y, C_DIM, app.cols - at + 1)
			}
		}
	}
}

// The Git marks of the open file (navcore/gutter.odin), in the gutter's left edge: a bar
// along added lines (green) and changed lines (blue), a red tick where lines were
// removed. A staged change is dimmer; one whose working-tree place is only near shows a
// short dash on that line. Over them, the last hunk jumped to, wider (]c, Enter in the
// sidebar). `shown`: each line drawn and its y.
C_GUTTER_ADD :: Color{112, 153, 92, 255}
C_GUTTER_MOD :: Color{86, 132, 186, 255}
C_GUTTER_DEL :: Color{196, 92, 102, 255}

gutter_color :: proc(m: nav.Gutter_Mark) -> Color {
	c := C_GUTTER_ADD
	switch m.kind {
	case .Added:
	case .Modified:
		c = C_GUTTER_MOD
	case .Removed:
		c = C_GUTTER_DEL
	}
	if m.staged {
		// Halfway to the background.
		c = {u8((int(c.r) + int(C_BG.r)) / 2), u8((int(c.g) + int(C_BG.g)) / 2), u8((int(c.b) + int(C_BG.b)) / 2), 255}
	}
	return c
}

build_git_gutter :: proc(r: ^Renderer, app: ^nav.App, l: Layout, shown: [][2]int, jump_first, jump_last: int, jump_removed, jumped: bool) {
	if len(shown) == 0 {
		return
	}
	gc := &r.gc
	lh := gc.line_h
	w := max(2, gc.cell_w / 4)
	tick_h := max(2, lh / 6)
	tick_w := max(w * 2, gc.cell_w * 2 / 3)
	last_line := nav.line_count(app.doc) - 1
	for m in nav.gutter_marks(app, app.doc) {
		color := gutter_color(m)
		for s in shown {
			line, y := s[0], s[1]
			switch {
			case m.kind == .Removed:
				// The removed lines' place: the top edge of the line under it, or the
				// bottom edge of the last line.
				if line == m.first + 1 {
					push_rect(r, l.code_x, max(y - tick_h / 2, l.text_y), tick_w, tick_h, color)
				} else if line == m.first && line == last_line {
					push_rect(r, l.code_x, y + lh - tick_h, tick_w, tick_h, color)
				}
			case line < m.first || line > m.last:
			case m.approx:
				push_rect(r, l.code_x, y + lh / 3, w, lh / 3, color) // near here
			case:
				push_rect(r, l.code_x, y, w, lh, color)
			}
		}
	}
	if jumped {
		for s in shown {
			if s[0] >= jump_first && s[0] <= jump_last {
				push_rect(r, l.code_x, s[1], max(2, gc.cell_w / 3), lh, C_ERROR if jump_removed else C_ADD)
			}
		}
	}
}

// The inline diff rows above document line `line` (line_count: below the last line),
// from screen row `row` on; `row` moves past them.
build_inline_rows :: proc(r: ^Renderer, app: ^nav.App, l: Layout, blocks: []nav.Inline_Block, line: int, row: ^int) {
	gc := &r.gc
	v := app.view
	bar := max(2, gc.cell_w / 3)
	for b in blocks {
		if b.at != line {
			continue
		}
		for ir in b.rows {
			if row^ > app.rows {
				return
			}
			y := l.text_y + row^ * gc.line_h
			row^ += 1
			switch ir.kind {
			case .Header, .More:
				push_rect(r, l.code_x, y, l.code_r - l.code_x, gc.line_h, C_PANEL)
				push_rect(r, l.code_x, y, bar, gc.line_h, C_ACCENT if ir.kind == .Header else C_DIM)
				push_clipped(r, ir.text, l.gutter_w, y, C_ACCENT if ir.kind == .Header else C_DIM, app.cols + 1)
			case .Removed, .Added:
				removed := ir.kind == .Removed
				push_rect(r, l.code_x, y, l.code_r - l.code_x, gc.line_h, C_DIFF_DEL_BG if removed else C_DIFF_ADD_BG)
				push_rect(r, l.code_x, y, bar, gc.line_h, C_ERROR if removed else C_ADD)
				push_rune(r, '−' if removed else '+', l.gutter_w - 2 * gc.cell_w, y, C_ERROR if removed else C_ADD)
				// The line's text, with tabs and the horizontal scroll of the code.
				col := 0
				for ch in ir.text {
					cw := nav.TAB_WIDTH - col % nav.TAB_WIDTH if ch == '\t' else 1
					if col - v.left >= app.cols + 1 {
						break
					}
					if col >= v.left && ch != ' ' && ch != '\t' {
						push_rune(r, '?' if ch == utf8.RUNE_ERROR else ch, l.gutter_w + (col - v.left) * gc.cell_w, y, C_FG)
					}
					col += cw
				}
			}
		}
	}
}

// Draws up to `max_cells` cells of `s`; a longer string ends with an ellipsis.
push_clipped :: proc(r: ^Renderer, s: string, x, top: int, color: Color, max_cells: int) {
	n := 0
	for ch in s {
		if n == max_cells - 1 && utf8.rune_count(s) > max_cells {
			push_rune(r, '…', x + n * r.gc.cell_w, top, C_DIM)
			return
		}
		if n >= max_cells {
			return
		}
		push_rune(r, ch, x + n * r.gc.cell_w, top, color)
		n += 1
	}
}

C_TREE_HOVER :: Color{44, 47, 53, 255}
C_TREE_GUIDE :: Color{55, 58, 65, 255}
C_CHEVRON :: Color{140, 146, 158, 255}
C_IGNORED :: Color{122, 128, 140, 255} // ignored paths: dimmed but readable

// Sidebar row geometry in device pixels: per-depth indent, the disclosure cell, the
// icon box, and where the name starts (relative to the depth's left edge).
Tree_Geom :: struct {
	pad, indent, icon_x, icon_w, icon_h, name_x: int,
}

tree_geom :: proc(gc: ^Glyph_Cache) -> (g: Tree_Geom) {
	cw := gc.cell_w
	g.pad = cw / 2
	g.indent = cw + cw / 2
	g.icon_x = cw + cw / 8
	// Material icons are square: about the cap height plus the descender.
	g.icon_w = max(min(cw * 3 / 2, gc.line_h * 3 / 4), 1)
	g.icon_h = g.icon_w
	g.name_x = g.icon_x + g.icon_w + cw / 2
	return
}

IGNORED_LABEL :: "ignored"

// The "ignored" button in the sidebar header (x and width; width 0 when not shown).
// Shown in Git folders only: elsewhere nothing is ignored.
ignored_button :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (x, w: int) {
	if l.side_w == 0 || app.snap == nil || app.files.walked {
		return 0, 0
	}
	w = (len(IGNORED_LABEL) + 3) * gc.cell_w // check box, label, padding
	x = l.side_w - gc.cell_w / 2 - w
	if x < gc.cell_w * 8 {
		return 0, 0 // too narrow
	}
	return
}

// A rectangle outline `t` pixels thick.
push_frame :: proc(r: ^Renderer, x, y, w, h, t: int, color: Color) {
	push_rect(r, x, y, w, t, color)
	push_rect(r, x, y + h - t, w, t, color)
	push_rect(r, x, y + t, t, h - 2 * t, color)
	push_rect(r, x + w - t, y + t, t, h - 2 * t, color)
}

// The Material icon of a tree node (folder closed or open, or file), in a w x h box;
// ignored paths are dimmed. One icon size per frame: every caller uses tree_geom.
push_tree_icon :: proc(r: ^Renderer, n: ^nav.Tree_Node, open: bool, x, y, w, h: int) {
	px := min(w, h)
	push_icon(r, material_node_icon(n, open), x + (w - px) / 2, y + (h - px) / 2, px, 150 if n.ignored else 255)
}

// The tree's right gutter: one cell for a Git status letter (or the open-file dot), left
// of the scroll bar at its widest and the divider's grab area, so the thumb (thin or
// widened under the pointer) never covers it. Its place does not depend on whether the
// tree has a scroll bar, so letters stay in one column. `text_end`: where names end on
// rows without a letter while the tree has a scroll bar; `gap` the space before the letter.
Tree_Gutter :: struct {
	x, gap, text_end: int,
}

tree_gutter :: proc(gc: ^Glyph_Cache, l: Layout) -> Tree_Gutter {
	cw := gc.cell_w
	bar := tree_bar_x(gc, l.side_w)
	pad := max(cw / 4, int(2 * gc.scale))
	return {x = bar - pad - cw, gap = cw / 2, text_end = bar - pad}
}

// Names of changed files and of folders with changes below them: subdued amber for
// modified, green for added and untracked, red for a conflict. The status letter (files)
// and the dot (closed folders) say it without color too.
TREE_KIND_COLOR := [nav.Change_Kind]Color {
	.None     = C_FG,
	.Added    = {143, 184, 118, 255},
	.Modified = {214, 184, 128, 255},
	.Conflict = {226, 124, 132, 255},
}

// The folder sidebar. Row states, from weakest to strongest: hover (pointer), the
// keyboard selection (filled when the tree has focus, outlined otherwise), and the
// open document (accent bar). Names are colored by Git status only (TREE_KIND_COLOR),
// never for being open or selected. Ignored paths are dimmed.
build_tree :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	t := &app.tree
	cw, lh := gc.cell_w, gc.line_h
	bw := max(1, cw / 8)
	push_rect(r, 0, 0, l.side_w, l.text_h, C_PANEL)
	edge := C_SELECT if mouse.on_divider || mouse.drag == .Divider else C_BORDER
	push_rect(r, l.side_w - bw, 0, bw, l.text_h, edge)
	inner := l.side_w - bw
	g := tree_geom(gc)

	// Header: folder name, file count, and the "ignored" button.
	name := app.root
	if i := strings.last_index_byte(name, '/'); i >= 0 && i + 1 < len(name) {
		name = name[i + 1:]
	}
	info: string
	switch {
	case app.snap == nil && !app.files_done:
		info = "listing…"
	case app.snap == nil:
		info = "no files"
	case len(app.snap.paths) == 0:
		info = "empty"
	case app.files.walked:
		info = fmt.tprintf("%d files, no Git", len(app.snap.paths))
	case !app.files_done:
		info = fmt.tprintf("%d+ files", len(app.snap.paths))
	case:
		info = fmt.tprintf("%d files", len(app.snap.paths))
	}
	right := inner - cw / 2
	if bx, bwid := ignored_button(app, gc, l); bwid > 0 {
		// A check box and its label: "show ignored paths".
		on := t.ign.shown
		inset := max(2, lh / 8)
		if mouse.on_button {
			push_rect(r, bx, inset, bwid, lh - 2 * inset, C_TREE_HOVER)
		}
		box := cw - cw / 8
		boxx, boxy := bx + cw / 2, (lh - box) / 2
		if on {
			push_rect(r, boxx, boxy, box, box, C_SELECT + {20, 30, 40, 0})
			push_rect(r, boxx + box / 4, boxy + box / 4, box - box / 2, box - box / 2, C_FG)
		} else {
			push_frame(r, boxx, boxy, box, box, max(2, bw), C_FG if mouse.on_button else C_DIM)
		}
		push_ui_str(r, IGNORED_LABEL, bx + 2 * cw, 0, C_FG if on || mouse.on_button else C_DIM)
		right = bx - cw / 2
	}
	name_color := C_FG
	if label, qinfo, on := nav.tree_query_info(app); on {
		// A filter or find: its text and matches replace the folder name.
		name, info, name_color = label, qinfo, C_ACCENT
	}
	info_w := ui_width(gc, info)
	head_w := right - g.pad
	if gc.ui_font == nil {
		head_w = head_w / cw * cw // whole cells, as before
	}
	if head_w - info_w - cw >= 4 * cw {
		push_ui_str(r, info, right - info_w, 0, C_DIM)
		head_w -= info_w + cw
	}
	push_ui_clipped(r, name, g.pad, 0, name_color, max(head_w, cw))
	push_rect(r, 0, lh - bw, inner, bw, C_BORDER)

	focused := app.mode == .Tree
	doc_path := app.doc.path if app.doc != nil else ""
	end := min(t.scroll + app.tree_rows, len(t.rows))
	gutter := tree_gutter(gc, l)
	if len(t.rows) == 0 && nav.tree_filtering(t) {
		push_ui_clipped(r, "no name contains it; Esc: whole tree", g.pad, lh, C_DIM, max(inner - g.pad, cw))
	}
	for i in t.scroll ..< end {
		n := &t.nodes[t.rows[i]]
		y := (i - t.scroll + 1) * lh
		active := !n.is_dir && n.path == doc_path
		expanded := nav.tree_row_open(t, i)
		switch {
		case i == t.sel && focused:
			push_rect(r, 0, y, inner, lh, C_SELECT)
		case i == t.sel:
			if mouse.tree_row == i + 1 {
				push_rect(r, 0, y, inner, lh, C_TREE_HOVER)
			}
			push_frame(r, 0, y, inner, lh, bw, C_SELECT_DIM + {14, 18, 26, 0})
		case mouse.tree_row == i + 1:
			push_rect(r, 0, y, inner, lh, C_TREE_HOVER)
		}
		if active {
			push_rect(r, 0, y, max(2, cw / 5), lh, C_ACCENT)
		}
		// Indent guides: one line per ancestor folder, under its disclosure mark.
		for k in 0 ..< int(n.depth) {
			push_rect(r, g.pad + k * g.indent + cw / 2, y, bw, lh, C_TREE_GUIDE)
		}
		x := g.pad + int(n.depth) * g.indent
		if x + g.name_x + 2 * cw > inner {
			continue
		}
		if n.is_dir {
			push_rune(r, '▾' if expanded else '▸', x, y, C_FG if i == t.sel && focused else C_CHEVRON)
		}
		push_tree_icon(r, n, expanded, x + g.icon_x, y + (lh - g.icon_h) / 2, g.icon_w, g.icon_h)
		// The name in its Git color (a changed file, or a folder with changes below it);
		// clean names in the text color, ignored ones dimmed. On the focused selection
		// the color is lifted to stay readable.
		kind := nav.Change_Kind.None
		status: nav.Change_Status
		changed := false
		if n.is_dir {
			kind = nav.change_kind_below(app, n.path)
		} else if status, _, changed = nav.change_status_of(app, n.path); changed {
			kind = nav.change_kind(status)
		}
		color := C_IGNORED if n.ignored else C_FG
		if kind != .None && !n.ignored {
			color = TREE_KIND_COLOR[kind]
			if i == t.sel && focused {
				color = on_select(color)
			}
		}
		name_x := x + g.name_x
		// Names end before the scroll bar (when the tree has one), else before the edge.
		name_w := (gutter.text_end if l.tbar[2] > 0 else inner - cw / 2) - name_x
		// A changed file gets its Git status letter in the gutter (render_changes.odin);
		// its name ends before it.
		if changed && gutter.x >= name_x {
			letter, lcolor := change_status_letter(status)
			push_str(r, letter, gutter.x, y, lcolor)
			name_w = gutter.x - gutter.gap - name_x
		}
		// A file with unsaved edits (navcore/edit.odin): the tab's dot, left of the Git
		// letter's cell, in the accent color; the name ends before it.
		if dot_x := gutter.x - cw - cw / 4; !n.is_dir && nav.path_dirty(app, n.path) && dot_x >= name_x {
			push_rune(r, '●', dot_x, y, C_ACCENT)
			name_w = dot_x - gutter.gap - name_x
		}
		// A closed folder that holds the open document gets an accent dot in the same
		// gutter; else one with changes below it a smaller dot in their color.
		if n.is_dir && !expanded && gutter.x >= name_x {
			holds_doc := len(doc_path) > len(n.path) && strings.has_prefix(doc_path, n.path) && doc_path[len(n.path)] == '/'
			if holds_doc || kind != .None {
				d := max(4, cw / 3)
				push_rect(r, gutter.x + (cw - d) / 2, y + (lh - d) / 2, d, d, C_ACCENT if holds_doc else TREE_KIND_COLOR[kind])
				name_w = gutter.x - gutter.gap - name_x
			}
		}
		name_w = max(name_w, 0)
		if gc.ui_font == nil {
			name_w = name_w / cw * cw // whole cells
		}
		if lo, hi, ok := nav.tree_name_match(t, n); ok {
			// The text of the filter or find, marked in the name.
			x0 := ui_offset(gc, n.name, lo)
			x1 := min(ui_offset(gc, n.name, hi), name_w)
			if x1 > x0 {
				push_rect(r, x + g.name_x + x0, y + max(2, lh / 10), x1 - x0, lh - 2 * max(2, lh / 10), C_MATCH)
			}
		}
		push_ui_clipped(r, n.name, name_x, y, color, name_w)
	}
	build_tree_bar(r, app, l)
}

// Project-wide search panel: query line, then one row per match:
// "path:line  text", with the path dimmed and the matched text marked.
build_grep :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	g := &app.grep
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + gc.cell_w
	max_cells := (pw - 2 * gc.cell_w) / gc.cell_w

	n := push_str(r, "Find in files: ", x, py, C_ACCENT)
	n += push_str(r, string(g.query[:]), x + n * gc.cell_w, py, C_FG)
	push_caret(r, x + n * gc.cell_w, py, gc.cell_w, gc.line_h)

	info: string
	color := C_DIM
	switch {
	case len(g.error) > 0:
		info = g.error
		color = C_ERROR
	case len(g.query) == 0:
		info = "type to search"
	case !g.done:
		info = fmt.tprintf("searching… %d", len(g.hits)) if len(g.hits) > 0 else "searching…"
	case len(g.hits) == 0:
		info = "no matches"
	case g.truncated:
		info = fmt.tprintf("first %d matches, %d files", len(g.hits), g.files)
	case:
		info = fmt.tprintf("%d %s in %d %s", len(g.hits), "match" if len(g.hits) == 1 else "matches", g.files, "file" if g.files == 1 else "files")
	}
	info_n := utf8.rune_count(info)
	if info_n < max_cells - n - 2 {
		push_str(r, info, px + pw - (info_n + 1) * gc.cell_w, py, color)
	} else {
		push_clipped(r, info, x, py + gc.line_h, color, max_cells)
	}
	push_rect(r, px, py + gc.line_h, pw, max(1, gc.cell_w / 8), C_BORDER)

	query := string(g.query[:])
	end := min(g.scroll + app.picker_rows, len(g.hits))
	for i in g.scroll ..< end {
		h := g.hits[i]
		ry := py + (i - g.scroll + 1) * gc.line_h + gc.line_h / 8
		if i == g.sel {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		// "dir/" dimmed, then the file name, then ":line".
		loc := fmt.tprintf("%s:%d", h.path, h.line)
		loc_max := max_cells * 2 / 5
		base := strings.last_index_byte(h.path, '/') + 1
		cells := utf8.rune_count(loc)
		skip := max(cells - loc_max, 0)
		cell := 0
		k := 0
		for ch, bi in loc {
			if k < skip {
				k += 1
				continue
			}
			c := C_DIM
			if bi >= base && bi < len(h.path) {
				c = C_FG
			}
			if k == skip && skip > 0 {
				push_rune(r, '…', x, ry, C_DIM)
			} else {
				push_rune(r, ch, x + cell * gc.cell_w, ry, c)
			}
			cell += 1
			k += 1
		}
		tx := x + (cell + 2) * gc.cell_w
		avail := max_cells - cell - 2
		if avail < 4 {
			continue
		}
		// The line without its indentation; keep the match visible on long lines.
		text := h.text
		match := h.col - 1
		trim := 0
		for trim < len(text) && trim < match && (text[trim] == ' ' || text[trim] == '\t') {
			trim += 1
		}
		text = text[trim:]
		match -= trim
		mstart := utf8.rune_count(text[:clamp(match, 0, len(text))])
		qlen := utf8.rune_count(query)
		if match + len(query) > len(text) {
			// rg cut this long line before the match: show its start, nothing marked.
			mstart = max(int)
		}
		first := 0
		if mstart != max(int) && mstart + qlen > avail - 2 {
			first = max(0, mstart - max(avail / 3, 4))
		}
		cell = 0
		ci := 0
		if first > 0 {
			push_rune(r, '…', tx, ry, C_DIM)
			cell = 1
		}
		for ch in text {
			if ci < first {
				ci += 1
				continue
			}
			if cell >= avail {
				break
			}
			in_match := mstart != max(int) && ci >= mstart && ci < mstart + qlen
			cx := tx + cell * gc.cell_w
			if in_match {
				push_rect(r, cx, ry, gc.cell_w, gc.line_h, C_MATCH)
			}
			if ch != ' ' && ch != '\t' {
				push_rune(r, ch if ch != utf8.RUNE_ERROR else '?', cx, ry, C_ACCENT if in_match else C_FG)
			}
			cell += 1
			ci += 1
		}
	}
}

Capture :: struct {
	buffer: ^MTL.Buffer,
	w, h:   int,
}

// Encodes and presents one frame. Returns the frame record index.
render :: proc(r: ^Renderer, layer: ^CA.MetalLayer, app: ^nav.App, l: Layout, input_t, handled_t: f64, capture: ^Capture = nil) -> int {
	t0 := perf.now()
	build_frame(r, app, l)
	n := min(len(r.insts), MAX_INSTS)

	sync.sema_wait(&r.inflight)
	buf := r.bufs[r.buf_i]
	r.buf_i = (r.buf_i + 1) % FRAMES_IN_FLIGHT
	copy(buf->contentsAsSlice([]Inst)[:n], r.insts[:n])

	drawable := layer->nextDrawable()
	if drawable == nil {
		sync.sema_post(&r.inflight)
		return -1
	}
	tex := drawable->texture()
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
	vp := [2]f32{f32(l.w), f32(l.h)}
	enc->setVertexBytes(([^]byte)(&vp)[:size_of(vp)], 1)
	enc->setFragmentTexture(r.gc.atlas, 0)
	enc->setFragmentTexture(r.icons.tex if r.icons.tex != nil else icon_atlas_empty(r), 1)
	if n > 0 {
		enc->drawPrimitivesWithInstanceCount(.TriangleStrip, 0, 4, NS.UInteger(n))
	}
	enc->endEncoding()

	if capture != nil {
		capture.w = int(tex->width())
		capture.h = int(tex->height())
		capture.buffer = r.device->newBufferWithLength(NS.UInteger(capture.w * capture.h * 4), {})
		blit := cb->blitCommandEncoder()
		blit->copyFromTextureEx(tex, 0, 0, {0, 0, 0}, {NS.Integer(capture.w), NS.Integer(capture.h), 1}, capture.buffer, 0, NS.UInteger(capture.w * 4), NS.UInteger(capture.w * capture.h * 4))
		blit->endEncoding()
	}

	idx := r.frame_count % MAX_FRAME_RECORDS
	r.frame_count += 1
	slot := &r.present_slots[idx % PRESENT_SLOTS]
	slot.frame = idx
	r.frames[idx] = Frame_Record {
		input_t   = input_t,
		handled_t = handled_t,
		insts     = n,
	}
	drawable->addPresentedHandler(r.present_block[idx % PRESENT_SLOTS])
	cb->presentDrawable(drawable)
	cb->addCompletedHandler(MTL.CommandBufferHandler(r.completed))
	cb->commit()
	t1 := perf.now()
	r.frames[idx].commit_t = t1
	r.frames[idx].build_ms = (t1 - t0) * 1000
	if capture != nil {
		cb->waitUntilCompleted()
	}
	return idx
}

// The Insert mode cursor: a bar at the left of the cell.
insert_bar_w :: proc(gc: ^Glyph_Cache) -> int {
	return max(2, gc.cell_w / 6)
}
