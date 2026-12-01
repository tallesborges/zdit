package navcore

import "core:fmt"
import "core:strings"

// Space t in a Markdown file: the pipe table under the cursor, drawn as cells in a panel
// over the code (the same layout as the chat's tables: md_table.odin). It is a view of
// the source only: the file's text, the cursor, the undo history, and the selection stay
// as they are, and editing goes on in the source while the panel follows it. The panel
// marks where the cursor is (a byte it hides: the nearest it shows), the selection, and
// the matches of the last / search (a match in a hidden link target marks that link's
// label). With the cursor on a link, its target shows in the panel's title row; Enter
// opens it (md_link.odin), as Enter does on a link in the source.
//
// Space t again or Esc hides it; so does moving the cursor out of the table, another
// file, or leaving the reader (the / and : inputs keep it).

Table_Preview :: struct {
	on:     bool,
	doc:    ^Document, // compared, never read: the file it was asked in
	scroll: int, // first layout row shown (the app keeps the cursor's row in view)
}

// Whether the panel shows for the open document now.
table_preview_on :: proc(app: ^App) -> bool {
	p := &app.table
	return p.on && app.doc != nil && p.doc == app.doc && (app.mode == .Normal || app.mode == .Search)
}

// Space t.
@(private)
table_preview_toggle :: proc(app: ^App) {
	if table_preview_on(app) {
		app.table = {}
		set_message(app, "Space t: table preview hidden")
		return
	}
	d := app.doc
	if d == nil || d.binary || d.lang != .Markdown {
		set_message(app, "Space t: previews a table of a Markdown file")
		return
	}
	if _, _, ok := md_table_lines_at(d, line_of(d, app.view.cursor)); !ok {
		set_message(app, "Space t: no Markdown table at the cursor")
		return
	}
	app.table = {on = true, doc = d}
	set_message(app, "Space t: table preview (Space t or Esc hides it; Enter opens a link)")
}

// After each event: the panel goes when its file is not shown or the cursor left the
// table.
@(private)
table_preview_check :: proc(app: ^App) {
	p := &app.table
	if !p.on {
		return
	}
	d := app.doc
	if d == nil || d != p.doc || (app.mode != .Normal && app.mode != .Search) {
		app.table = {}
		return
	}
	if _, _, ok := md_table_lines_at(d, line_of(d, app.view.cursor)); !ok {
		app.table = {}
	}
}

// The table under the cursor laid out in `width` cells (the panel's), when the preview
// shows. ok is false too when the width is too small: the app says so in the panel.
table_preview_layout :: proc(app: ^App, width: int, allocator := context.allocator) -> (t: Md_Table, ok: bool) {
	if !table_preview_on(app) {
		return
	}
	d := app.doc
	first, last, found := md_table_lines_at(d, line_of(d, app.view.cursor))
	if !found {
		return
	}
	return md_table_layout(d, first, last, width, allocator)
}

// The title row of the panel: the link target under the cursor, else the keys.
table_preview_title :: proc(app: ^App, t: ^Md_Table) -> string {
	if k := md_table_link_at(t, app.view.cursor); k >= 0 {
		l := t.links[k]
		return md_link_hint(string(app.doc.text[l.dest[0]:l.dest[1]]))
	}
	return "table preview  ·  Space t or Esc hides it"
}

// The matches of the last / search in bytes [lo, hi) of the open file, as the code
// shows them (temp memory).
search_hits_in :: proc(app: ^App, lo, hi: int) -> [][2]int {
	out := make([dynamic][2]int, context.temp_allocator)
	pat, whole_word := search_highlight(app)
	if len(pat) == 0 || app.doc == nil {
		return nil
	}
	text := app.doc.text
	off := lo
	for off < hi {
		i := strings.index(string(text[off:hi]), pat)
		if i < 0 {
			break
		}
		if whole_word && !is_word_match(text, off + i, len(pat)) {
			off += i + 1
			continue
		}
		append(&out, [2]int{off + i, off + i + len(pat)})
		off += i + len(pat)
	}
	return out[:]
}

// The Markdown link at byte `pos` of the open file (in prose or a table): its target.
@(private)
md_source_link_at :: proc(d: ^Document, pos: int) -> (dest: string, ok: bool) {
	ln := line_of(d, pos)
	atoms := make([dynamic]Md_Atom, context.temp_allocator)
	links := make([dynamic]Md_Link, context.temp_allocator)
	md_inline(d.text, line_start(d, ln), line_end(d, ln), .Text, -1, &atoms, &links)
	for l in links {
		if pos >= l.lo && pos < l.hi {
			return string(d.text[l.dest[0]:l.dest[1]]), true
		}
	}
	return
}

// Enter in the reader: opens the Markdown link at the cursor in a Markdown file (a
// [label](target) or <https://...>, in prose, a table, or the table preview): a file of
// the project in the code (relative to the Markdown file), an http or https address with
// the system. Elsewhere it says there is none.
@(private)
reader_open_link :: proc(app: ^App) {
	d := app.doc
	if d == nil || d.binary || d.lang != .Markdown {
		set_message(app, "Enter: no link here (Enter opens the links of Markdown files)")
		return
	}
	dest, ok := md_source_link_at(d, app.view.cursor)
	if !ok {
		set_message(app, "Enter: no Markdown link at the cursor")
		return
	}
	if md_link_kind(dest) != .Path {
		msg, _ := md_link_open_web(app, dest)
		set_message(app, "%s", msg)
		return
	}
	dir := ""
	if slash := strings.last_index_byte(d.path, '/'); slash >= 0 {
		dir = d.path[:slash]
	}
	rel, line, found := md_link_file(app.root, dir, dest)
	if !found {
		set_message(app, "Enter: not a file of this project: %s", dest)
		return
	}
	rel = strings.clone(rel, context.temp_allocator)
	if rel == d.path {
		push_jump(app)
	} else if !open_path(app, rel) {
		return
	}
	if line > 0 && !app.doc.binary {
		nd := app.doc
		ln := clamp(line - 1, 0, line_count(nd) - 1)
		app.view.cursor = first_non_blank(nd, ln)
		app.view.want_col = visual_col(nd, app.view.cursor)
		ensure_visible(app, true)
	}
	set_message(app, "%s", fmt.tprintf("%s:%d", rel, line) if line > 0 else rel)
}
