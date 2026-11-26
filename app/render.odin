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
C_MATCH :: Color{88, 74, 32, 255}
C_STATUS :: Color{43, 45, 49, 255}
C_ACCENT :: Color{229, 192, 123, 255}
C_PANEL :: Color{37, 39, 43, 255}
C_BORDER :: Color{58, 61, 68, 255}
C_SELECT :: Color{52, 80, 122, 255}
C_SELECT_DIM :: Color{50, 54, 62, 255}
C_VISUAL :: Color{62, 78, 108, 255} // reader selection (v / V)
C_ADD :: Color{152, 195, 121, 255}
C_RENAME :: Color{86, 182, 194, 255}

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
	_:                      u32,
}

SHADER :: `
#include <metal_stdlib>
using namespace metal;

struct Inst { float2 pos; float2 size; float2 uv; float2 uv_size; uchar4 color; uint pad; };
struct VOut { float4 pos [[position]]; float2 uv; float4 color; };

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
    return o;
}

fragment float4 fs_main(VOut in [[stage_in]], texture2d<float> atlas [[texture(0)]]) {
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
	frames:        []Frame_Record,
	frame_count:   int,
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
	g := glyph_get(&r.gc, ch)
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
	digits := 3
	if app.doc != nil {
		digits = max(3, len(fmt.tprint(nav.line_count(app.doc))))
	}
	l.gutter_w = l.code_x + (digits + 2) * gc.cell_w
	cols := (w - l.gutter_w - gc.cell_w) / gc.cell_w

	pw := min(w - 2 * gc.cell_w, 110 * gc.cell_w)
	prows := clamp(int(f64(h) * 0.7) / gc.line_h - 2, 1, 20)
	l.panel = {(w - pw) / 2, gc.line_h * 2, pw, (prows + 2) * gc.line_h}
	nav.set_viewport(app, (l.text_h - l.text_y) / gc.line_h, cols, prows)
	return l
}

MAX_HITS :: 64

build_frame :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	clear(&r.insts)
	gc := &r.gc
	if app.doc != nil {
		build_document(r, app, l)
	} else if app.has_files {
		x := l.code_x + 2 * gc.cell_w
		if app.snap != nil && len(app.snap.paths) == 0 {
			push_str(r, "This folder has no files to show.", x, gc.line_h, C_DIM)
		} else {
			push_str(r, "Enter opens the selected file. Ctrl-P finds files by name.", x, gc.line_h, C_DIM)
			push_str(r, "Space e shows the current file in the tree. Cmd-B hides the tree.", x, 2 * gc.line_h, C_DIM)
			push_str(r, "Ctrl-Shift-G shows the Git changes. Ctrl-Shift-F finds text in files.", x, 3 * gc.line_h, C_DIM)
		}
	}
	if l.text_y > 0 {
		build_tabs(r, app, l)
	}
	if l.side_w > 0 {
		build_tree(r, app, l)
	}
	defer build_sidebar_tooltip(r, app, l) // runs last: over everything, panels too
	defer if app.mode == .Picker {
		build_picker(r, app, l)
	} else if app.mode == .Grep {
		build_grep(r, app, l)
	} else if app.mode == .Changes {
		build_changes(r, app, l)
	} else if app.mode == .Symbols {
		build_symbols(r, app, l)
	} else if app.mode == .Locations {
		build_locations(r, app, l)
	}
	// Status bar: the sidebar button, then the file, mode, and message.
	y := l.text_h
	push_rect(r, 0, y, l.w, l.h - y, C_STATUS)
	x := gc.cell_w
	if bx, _, bw, _ := sidebar_button(app, gc, l); bw > 0 {
		build_sidebar_button(r, app, l)
		x = bx + bw + gc.cell_w / 2
	}
	if app.mode == .Search {
		n := push_str(r, "/", x, y, C_ACCENT)
		n += push_str(r, string(app.search_input[:]), x + n * gc.cell_w, y, C_FG)
		push_rect(r, x + n * gc.cell_w, y, gc.cell_w, gc.line_h, C_CURSOR)
		return
	}
	right: string
	if app.doc == nil && app.has_files {
		n := push_str(r, app.root, x, y, C_FG)
		x += (n + 3) * gc.cell_w
	}
	if app.doc != nil {
		d := app.doc
		line := nav.line_of(d, app.view.cursor)
		col := nav.visual_col(d, app.view.cursor)
		right = fmt.tprintf("%d/%d:%d", line + 1, nav.line_count(d), col + 1)
		n := push_str(r, d.path, x, y, C_FG)
		if d.missing {
			n += push_str(r, "  deleted on disk, showing the last version", x + n * gc.cell_w, y, C_ERROR)
		}
		x += (n + 3) * gc.cell_w
	}
	if vk := app.visual.kind; vk != .None && app.doc != nil {
		n := push_str(r, "-- VISUAL LINE --" if vk == .Line else "-- VISUAL --", x, y, C_ACCENT)
		x += (n + 2) * gc.cell_w
	}
	if len(app.message) > 0 {
		color := C_ERROR if strings.has_prefix(app.message, "pattern not found") || strings.has_prefix(app.message, "cannot") else C_DIM
		push_str(r, app.message, x, y, color)
	}
	if len(right) > 0 {
		push_str(r, right, l.w - (len(right) + 1) * gc.cell_w, y, C_DIM)
	}
}

build_document :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	d := app.doc
	v := app.view
	if d.binary {
		push_str(r, "[binary file]", l.gutter_w, l.text_y, C_DIM)
		return
	}
	cur_line := nav.line_of(d, v.cursor)
	last := min(v.top + app.rows + 1, nav.line_count(d))
	text := d.text
	pat, whole_word := nav.search_highlight(app) // "" after Esc hid the matches
	spans := nav.doc_spans(d) // nil until the background highlighter is done: plain text
	mark_first, mark_last, mark_removed, marked := nav.change_mark_for(app, d)
	sel_lo, sel_hi, has_sel := nav.visual_range(app) // v / V selection, byte range
	num_buf: [24]u8
	for line in v.top ..< last {
		y := l.text_y + (line - v.top) * gc.line_h
		if line == cur_line {
			push_rect(r, l.code_x, y, l.w - l.code_x, gc.line_h, C_CURLINE)
		}
		if marked && line >= mark_first && line <= mark_last {
			// The hunk opened from the Git changes view.
			push_rect(r, l.code_x, y, max(2, gc.cell_w / 3), gc.line_h, C_ERROR if mark_removed else C_ADD)
		}
		num := strconv.write_int(num_buf[:], i64(line + 1), 10)
		push_str(r, num, l.gutter_w - (len(num) + 1) * gc.cell_w, y, C_FG if line == cur_line else C_DIM)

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
				if has_sel && p >= sel_lo && p < sel_hi {
					push_rect(r, x, y, cw * gc.cell_w, gc.line_h, C_VISUAL)
				}
				is_cursor := p == v.cursor && app.mode == .Normal
				if is_cursor {
					push_rect(r, x, y, gc.cell_w, gc.line_h, C_CURSOR)
				}
				if ch != ' ' && ch != '\t' {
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
		if line == cur_line && v.cursor >= le && app.mode == .Normal {
			push_rect(r, l.gutter_w + (col - v.left) * gc.cell_w, y, gc.cell_w, gc.line_h, C_CURSOR)
		}
	}
}

// The visible part of the tab strip: tabs first ..< end, with each tab's x and width.
// When the tabs do not fit, the strip scrolls so the active tab is visible.
Tab_Strip :: struct {
	labels:     []string,
	first, end: int,
	x, w:       []int, // by tab index; valid for first ..< end
}

tab_strip :: proc(app: ^nav.App, gc: ^Glyph_Cache, l: Layout) -> (s: Tab_Strip) {
	n := len(app.tabs)
	s.labels = make([]string, n, context.temp_allocator)
	s.x = make([]int, n, context.temp_allocator)
	s.w = make([]int, n, context.temp_allocator)
	cells := make([]int, n, context.temp_allocator)
	for d, i in app.tabs {
		s.labels[i] = nav.tab_label(app, d)
		cells[i] = utf8.rune_count(s.labels[i]) + 2 // one space on each side
	}
	avail := (l.w - l.code_x) / gc.cell_w
	active := max(nav.tab_index(app, app.doc), 0)
	total := 0
	for c in cells {
		total += c
	}
	if total > avail {
		avail -= 2 // room for ‹ and ›
		sum := 0
		for i := active; i >= 0; i -= 1 {
			if sum + cells[i] > avail && i < active {
				s.first = i + 1
				break
			}
			sum += cells[i]
		}
	}
	x := l.code_x + (gc.cell_w if s.first > 0 else 0)
	used := 0
	s.end = n
	for i in s.first ..< n {
		if used + cells[i] > avail {
			s.end = i
			break
		}
		s.x[i] = x
		s.w[i] = cells[i] * gc.cell_w
		x += s.w[i]
		used += cells[i]
	}
	return
}

// The tab strip above the code: one tab per open file, the active one marked
// (‹ › show that more tabs are scrolled out). A click on a tab shows it (mouse.odin).
build_tabs :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	h := gc.line_h
	push_rect(r, l.code_x, 0, l.w - l.code_x, h, C_PANEL)
	push_rect(r, l.code_x, h - max(1, gc.cell_w / 8), l.w - l.code_x, max(1, gc.cell_w / 8), C_BORDER)
	s := tab_strip(app, gc, l)
	active := max(nav.tab_index(app, app.doc), 0)
	if s.first > 0 {
		push_rune(r, '‹', l.code_x, 0, C_DIM)
	}
	if s.end < len(app.tabs) {
		push_rune(r, '›', l.w - gc.cell_w, 0, C_DIM)
	}
	for i in s.first ..< s.end {
		d := app.tabs[i]
		x, w := s.x[i], s.w[i]
		color := C_DIM
		if i == active && d == app.doc {
			push_rect(r, x, 0, w, h, C_BG)
			push_rect(r, x, h - max(2, gc.cell_w / 5), w, max(2, gc.cell_w / 5), C_ACCENT)
			color = C_FG
		}
		if d.missing {
			color = C_ERROR // deleted on disk
		}
		push_str(r, s.labels[i], x + gc.cell_w, 0, color)
		push_rect(r, x + w - 1, gc.line_h / 5, 1, h - 2 * (gc.line_h / 5), C_BORDER)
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
C_FOLDER :: Color{108, 150, 201, 255}
C_FOLDER_BACK :: Color{74, 104, 142, 255}
C_FOLDER_IGN :: Color{80, 92, 110, 255}
C_FILE_ICON :: Color{134, 140, 152, 255}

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
	g.icon_w = cw + cw / 4
	g.icon_h = min(cw + cw / 8, gc.line_h - 2)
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

// Folder (closed or open) and file icons, drawn with rectangles.
push_tree_icon :: proc(r: ^Renderer, n: ^nav.Tree_Node, open: bool, x, y, w, h: int) {
	if n.is_dir {
		front := C_FOLDER_IGN if n.ignored else C_FOLDER
		back := C_FOLDER_BACK if !n.ignored else Color{62, 70, 82, 255}
		tab_h := max(2, h / 5)
		push_rect(r, x, y, w * 2 / 5, tab_h + 1, back)
		if open {
			push_rect(r, x, y + tab_h, w, h - tab_h, back)
			push_rect(r, x + w / 6, y + h * 2 / 5, w - w / 6, h - h * 2 / 5, front)
		} else {
			push_rect(r, x, y + tab_h, w, h - tab_h, front)
		}
		return
	}
	// A page with a folded corner and three text lines.
	t := max(1, w / 11)
	pw := w * 7 / 10
	px := x + (w - pw) / 2
	c := pw / 3 // folded corner size
	color := Color{96, 101, 112, 255} if n.ignored else C_FILE_ICON
	push_rect(r, px, y, pw - c, t, color) // top, up to the corner
	push_rect(r, px, y + h - t, pw, t, color) // bottom
	push_rect(r, px, y, t, h, color) // left
	push_rect(r, px + pw - t, y + c, t, h - c, color) // right, below the corner
	push_rect(r, px + pw - c, y, t, c, color) // the fold
	push_rect(r, px + pw - c, y + c - t, c, t, color)
	// Text lines inside, tinted by language for common source files.
	tint := color
	ext := n.name[strings.last_index_byte(n.name, '.') + 1:] if strings.last_index_byte(n.name, '.') > 0 else ""
	switch ext {
	case "odin", "c", "h", "swift":
		tint = KIND_COLOR[.Function]
	case "rs", "toml":
		tint = KIND_COLOR[.Number]
	case "go", "py":
		tint = KIND_COLOR[.Escape]
	case "md", "txt":
		tint = KIND_COLOR[.String]
	case "sh", "bash", "json", "yml", "yaml":
		tint = KIND_COLOR[.Keyword]
	}
	if n.ignored {
		tint = color
	}
	lx := px + 2 * t + 1
	lw := pw - 4 * t - 2
	if lw > 1 {
		push_rect(r, lx, y + h * 2 / 5, lw, t, tint)
		push_rect(r, lx, y + h * 3 / 5, lw, t, tint)
		push_rect(r, lx, y + h * 4 / 5 - t / 2, lw * 2 / 3, t, tint)
	}
}

// The folder sidebar. Row states, from weakest to strongest: hover (pointer), the
// keyboard selection (filled when the tree has focus, outlined otherwise), and the
// open document (accent bar and name). Ignored paths are dimmed.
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
		push_str(r, IGNORED_LABEL, bx + 2 * cw, 0, C_FG if on || mouse.on_button else C_DIM)
		right = bx - cw / 2
	}
	info_n := utf8.rune_count(info)
	name_cells := (right - g.pad) / cw
	if name_cells - info_n - 1 >= 4 {
		push_str(r, info, right - info_n * cw, 0, C_DIM)
		name_cells -= info_n + 1
	}
	push_clipped(r, name, g.pad, 0, C_FG, max(name_cells, 1))
	push_rect(r, 0, lh - bw, inner, bw, C_BORDER)

	focused := app.mode == .Tree
	doc_path := app.doc.path if app.doc != nil else ""
	end := min(t.scroll + app.tree_rows, len(t.rows))
	for i in t.scroll ..< end {
		n := &t.nodes[t.rows[i]]
		y := (i - t.scroll + 1) * lh
		active := !n.is_dir && n.path == doc_path
		expanded := n.is_dir && t.expanded[n.path]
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
		color := C_FG
		switch {
		case active:
			color = C_ACCENT
		case n.ignored:
			color = C_IGNORED
		}
		cells := (inner - x - g.name_x - cw / 2) / cw
		// A closed folder that holds the open document gets a dot at the right.
		if n.is_dir && !expanded && len(doc_path) > len(n.path) && strings.has_prefix(doc_path, n.path) && doc_path[len(n.path)] == '/' {
			d := max(4, cw / 3)
			push_rect(r, inner - cw / 2 - d, y + (lh - d) / 2, d, d, C_ACCENT)
			cells -= 1
		}
		push_clipped(r, n.name, x + g.name_x, y, color, cells)
	}
	// Scroll position, when the rows do not fit.
	if len(t.rows) > app.tree_rows && app.tree_rows > 0 {
		track := l.text_h - lh
		th := max(lh / 2, track * app.tree_rows / len(t.rows))
		ty := lh + (track - th) * t.scroll / max(len(t.rows) - app.tree_rows, 1)
		tw := max(3, cw / 5)
		push_rect(r, inner - tw - bw, ty, tw, th, Color{72, 76, 86, 255})
	}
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
	push_rect(r, x + n * gc.cell_w, py, gc.cell_w, gc.line_h, C_CURSOR)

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

// Git changes panel: one title row per section (staged, unstaged, untracked), a row
// per file, and a row per hunk with its working-tree line and first changed line.
build_changes :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	c := &app.changes
	res := c.result
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + gc.cell_w
	max_cells := (pw - 2 * gc.cell_w) / gc.cell_w

	n := push_str(r, "Git changes", x, py, C_ACCENT)
	n += push_str(r, "  read-only. Enter jumps, r refreshes, Esc closes", x + n * gc.cell_w, py, C_DIM)
	info: string
	color := C_DIM
	switch {
	case res == nil:
		info = "reading git…"
	case len(res.error) > 0:
		info = res.error
		color = C_ERROR
	case:
		info = fmt.tprintf("%d staged, %d unstaged, %d untracked", res.files_in[.Staged], res.files_in[.Unstaged], res.files_in[.Untracked])
		if res.truncated {
			info = fmt.tprintf("%s (cut at a limit)", info)
		}
		if nav.changes_loading(app) {
			info = fmt.tprintf("%s, refreshing…", info)
		}
	}
	info_n := utf8.rune_count(info)
	if info_n < max_cells - n - 2 {
		push_str(r, info, px + pw - (info_n + 1) * gc.cell_w, py, color)
	}
	push_rect(r, px, py + gc.line_h, pw, max(1, gc.cell_w / 8), C_BORDER)

	if res == nil || len(c.rows) == 0 {
		msg := "reading git…"
		mcolor := C_DIM
		if res != nil && len(res.error) > 0 {
			msg = res.error
			mcolor = C_ERROR
		} else if res != nil {
			msg = "No changes: the files match HEAD, and there are no untracked files."
		}
		push_clipped(r, msg, x, py + gc.line_h + gc.line_h / 8, mcolor, max_cells)
		return
	}
	end := min(c.scroll + app.picker_rows, len(c.rows))
	for i in c.scroll ..< end {
		row := c.rows[i]
		ry := py + (i - c.scroll + 1) * gc.line_h + gc.line_h / 8
		if i == c.sel {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		switch row.kind {
		case .Header:
			title, about: string
			switch row.section {
			case .Staged:
				title, about = "STAGED", "index vs HEAD (git diff --cached)"
			case .Unstaged:
				title, about = "UNSTAGED", "working tree vs index (git diff)"
			case .Untracked:
				title, about = "UNTRACKED", "new files, not in Git yet"
			}
			k := push_str(r, title, x, ry, C_ACCENT)
			push_clipped(r, about, x + (k + 2) * gc.cell_w, ry, C_DIM, max_cells - k - 2)
			files := res.files_in[row.section]
			counts := fmt.tprintf("%d %s", files, "file" if files == 1 else "files")
			if row.section != .Untracked {
				hunks := res.hunks_in[row.section]
				counts = fmt.tprintf("%s, %d %s", counts, hunks, "hunk" if hunks == 1 else "hunks")
			}
			cn := utf8.rune_count(counts)
			if k + 2 + utf8.rune_count(about) + 2 + cn <= max_cells {
				push_str(r, counts, px + pw - (cn + 1) * gc.cell_w, ry, C_DIM)
			}
		case .File:
			build_change_file(r, res.files[row.index], x + 2 * gc.cell_w, ry, max_cells - 2)
		case .Hunk:
			build_change_hunk(r, res.hunks[row.index], x + 4 * gc.cell_w, ry, max_cells - 4)
		}
	}
}

@(private = "file")
build_change_file :: proc(r: ^Renderer, f: nav.Change_File, x, y, max_cells: int) {
	gc := &r.gc
	letter := "M"
	lcolor := C_ACCENT
	switch f.status {
	case .Modified:
	case .Added:
		letter, lcolor = "A", C_ADD
	case .Deleted:
		letter, lcolor = "D", C_ERROR
	case .Renamed:
		letter, lcolor = "R", C_RENAME
	case .Copied:
		letter, lcolor = "C", C_RENAME
	case .Conflict:
		letter, lcolor = "!", C_ERROR
	case .Untracked:
		letter, lcolor = "?", C_ADD
	}
	push_str(r, letter, x, y, lcolor)
	openable := nav.change_file_openable(f)
	cell := 2
	base := strings.last_index_byte(f.path, '/') + 1
	path_max := max(max_cells - cell, 4) * 3 / 5
	count := utf8.rune_count(f.path)
	skip := max(count - path_max, 0)
	k := 0
	for ch, bi in f.path {
		if k < skip {
			k += 1
			continue
		}
		pc := C_FG if bi >= base && openable else C_DIM
		push_rune(r, '…' if k == skip && skip > 0 else ch, x + cell * gc.cell_w, y, pc)
		cell += 1
		k += 1
	}
	tags := strings.builder_make(context.temp_allocator)
	if f.added > 0 || f.removed > 0 {
		fmt.sbprintf(&tags, "+%d -%d", f.added, f.removed)
	}
	add_tag :: proc(b: ^strings.Builder, s: string) {
		if strings.builder_len(b^) > 0 {
			strings.write_string(b, ", ")
		}
		strings.write_string(b, s)
	}
	switch f.status {
	case .Renamed:
		add_tag(&tags, fmt.tprintf("renamed from %s", f.old_path))
	case .Copied:
		add_tag(&tags, fmt.tprintf("copied from %s", f.old_path))
	case .Added:
		add_tag(&tags, "new file")
	case .Conflict:
		add_tag(&tags, "conflict")
	case .Deleted:
		add_tag(&tags, "deleted, cannot open")
	case .Modified, .Untracked:
	}
	if f.binary {
		add_tag(&tags, "binary")
	}
	if f.mode {
		add_tag(&tags, "mode changed")
	}
	if !f.exists && f.status != .Deleted {
		add_tag(&tags, "cannot open")
	}
	if f.also {
		add_tag(&tags, "also unstaged" if f.section == .Staged else "also staged")
	}
	if strings.builder_len(tags) > 0 {
		push_clipped(r, strings.to_string(tags), x + (cell + 2) * gc.cell_w, y, C_DIM, max_cells - cell - 2)
	}
}

@(private = "file")
build_change_hunk :: proc(r: ^Renderer, h: nav.Change_Hunk, x, y, max_cells: int) {
	gc := &r.gc
	// "≈" marks a staged hunk whose line moved under unstaged edits: the line is near.
	num := fmt.tprintf("%s%d", "" if h.exact else "≈", h.line)
	nn := utf8.rune_count(num)
	push_str(r, num, x + max(6 - nn, 0) * gc.cell_w, y, C_DIM if h.exact else C_ACCENT)
	cell := max(nn, 6) + 2
	plus := fmt.tprintf("+%d", h.new_count)
	minus := fmt.tprintf("-%d", h.old_count)
	push_str(r, plus, x + cell * gc.cell_w, y, C_ADD if h.new_count > 0 else C_DIM)
	push_str(r, minus, x + (cell + len(plus) + 1) * gc.cell_w, y, C_ERROR if h.old_count > 0 else C_DIM)
	cell += max(len(plus) + len(minus) + 1, 9) + 1
	text := strings.trim_left(h.text, " \t")
	avail := max_cells - cell
	if avail < 4 {
		return
	}
	tcolor := C_FG
	if h.removed_only {
		k := push_str(r, "removed: ", x + cell * gc.cell_w, y, C_DIM)
		cell += k
		avail -= k
		tcolor = C_ERROR
	}
	push_clipped(r, text, x + cell * gc.cell_w, y, tcolor, avail)
}

build_picker :: proc(r: ^Renderer, app: ^nav.App, l: Layout) {
	gc := &r.gc
	p := &app.picker
	px, py, pw, ph := l.panel[0], l.panel[1], l.panel[2], l.panel[3]
	push_rect(r, px - 2, py - 2, pw + 4, ph + 4, C_BORDER)
	push_rect(r, px, py, pw, ph, C_PANEL)
	x := px + gc.cell_w
	max_cells := (pw - 2 * gc.cell_w) / gc.cell_w

	n := push_str(r, "> ", x, py, C_ACCENT)
	n += push_str(r, string(p.query[:]), x + n * gc.cell_w, py, C_FG)
	push_rect(r, x + n * gc.cell_w, py, gc.cell_w, gc.line_h, C_CURSOR)

	info: string
	switch {
	case app.snap == nil && app.files_done:
		info = app.files.error
	case app.snap == nil:
		info = "listing…"
	case !app.files_done:
		info = fmt.tprintf("%d/%d+", len(p.matches), len(app.snap.paths))
	case:
		info = fmt.tprintf("%d/%d", len(p.matches), len(app.snap.paths))
	}
	push_str(r, info, px + pw - (utf8.rune_count(info) + 1) * gc.cell_w, py, C_DIM)
	push_rect(r, px, py + gc.line_h, pw, max(1, gc.cell_w / 8), C_BORDER)
	if app.snap == nil {
		return
	}
	query := string(p.query[:])
	positions: [256]int
	use_pos := len(query) > 0 && len(query) <= len(positions)
	end := min(p.scroll + app.picker_rows, len(p.matches))
	for i in p.scroll ..< end {
		ry := py + (i - p.scroll + 1) * gc.line_h + gc.line_h / 8
		if i == p.sel {
			push_rect(r, px, ry, pw, gc.line_h, C_SELECT)
		}
		path := app.snap.paths[p.matches[i].index]
		npos := 0
		if use_pos {
			nav.fuzzy_score(path, query, positions[:len(query)])
			npos = len(query)
		}
		// Long paths keep their tail, where the file name is.
		start := 0
		if count := utf8.rune_count(path); count > max_cells {
			skip := count - max_cells
			for _ in 0 ..< skip {
				_, w := utf8.decode_rune(path[start:])
				start += w
			}
		}
		k := 0
		cell := 0
		for b := start; b < len(path); {
			ch, w := utf8.decode_rune(path[b:])
			for k < npos && positions[k] < b {
				k += 1
			}
			hit := k < npos && positions[k] == b
			push_rune(r, ch, x + cell * gc.cell_w, ry, C_ACCENT if hit else C_FG)
			cell += 1
			b += max(w, 1)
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
