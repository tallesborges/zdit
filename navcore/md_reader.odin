package navcore

import "core:fmt"
import "core:strings"
import "core:time"

// Markdown pipe tables in the code reader, drawn in place as cells (the same layout and
// drawing as the chat's tables: md_table.odin, app/render_md_table.odin). Each source
// line of a table is one row on screen (header, rule, body rows), so line numbers,
// scrolling, folds, counts, and :N stay as for any line. The reader does not wrap lines,
// so a table keeps its natural width and scrolls sideways like a long line of code; the
// window's width never changes its layout.
//
// The text is never changed by the drawing: the cursor, a selection, copy, undo, save,
// and / work on the source. The cursor rests only on characters a table draws: after a
// motion lands on a byte the table hides (a pipe, blanks, the ** of strong text, a
// link's target), it goes on to the next one drawn the same way. A / match in a link's
// hidden target puts the cursor at the start of that link's label (n goes on after the
// match). j and k keep the column on screen. With the cursor on a link, the status bar
// shows the target; Enter opens it (reader_open_link).
//
// Shown as source: the table the cursor is in while in Insert mode (Esc draws it again
// when it is still a table), and a table Space t switched to its source (Space t again
// draws it); a table with a row of more cells than its header is always source.
//
// The tables of a file are found and laid out once per version of its text (an edit or a
// reload makes a new Document), not on each frame.

Md_Reader :: struct {
	// The tables of `doc` (laid out; ok false: shown as source), found for this version.
	doc:    ^Document, // compared, never read
	born:   time.Tick, // with `doc`: a freed document's address may be reused
	ranges: [dynamic][2]int, // source lines
	tables: [dynamic]Md_Table,
	ok:     [dynamic]bool,
	// Tables Space t shows as source: a byte of their first line, in `raw_doc`.
	raw:     [dynamic]int,
	raw_doc: ^Document,
	// The last / match the cursor went to (n and N go on from it: search_from).
	search: Search_Spot,
}

// Wide enough that no cell wraps: a table's natural width.
@(private = "file")
MD_READER_WIDTH :: 1 << 20

// The tables of `d` (temp: none when it is not Markdown).
@(private)
md_reader_refresh :: proc(app: ^App) -> bool {
	m := &app.md
	d := app.doc
	if d == nil || d.binary || d.lang != .Markdown {
		return false
	}
	if m.doc == d && m.born == d.born {
		return len(m.ranges) > 0
	}
	md_reader_clear(m)
	m.doc, m.born = d, d.born
	md_tables_find(d, 0, line_count(d) - 1, &m.ranges)
	for r in m.ranges {
		t, ok := md_table_layout(d, r[0], r[1], MD_READER_WIDTH)
		append(&m.tables, t)
		append(&m.ok, ok)
	}
	return len(m.ranges) > 0
}

@(private = "file")
md_reader_clear :: proc(m: ^Md_Reader) {
	for &t in m.tables {
		md_table_destroy(&t)
	}
	clear(&m.tables)
	clear(&m.ranges)
	clear(&m.ok)
	m.doc = nil
}

md_reader_destroy :: proc(m: ^Md_Reader) {
	md_reader_clear(m)
	delete(m.tables)
	delete(m.ranges)
	delete(m.ok)
	delete(m.raw)
	m^ = {}
}

// The table (an index) that holds line `line` of the open file, drawn or not; -1.
md_reader_table_of :: proc(app: ^App, line: int) -> int {
	if !md_reader_refresh(app) {
		return -1
	}
	r := app.md.ranges[:]
	lo, hi := 0, len(r)
	for lo < hi {
		mid := (lo + hi) / 2
		if r[mid][1] < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(r) && r[lo][0] <= line {
		return lo
	}
	return -1
}

// Whether table `i` shows its source: Space t switched it, the cursor is in it in Insert
// mode, or it cannot be laid out.
md_reader_raw :: proc(app: ^App, i: int) -> bool {
	m := &app.md
	if !m.ok[i] {
		return true
	}
	r := m.ranges[i]
	d := app.doc
	if app.edit.insert {
		if line := line_of(d, app.view.cursor); line >= r[0] && line <= r[1] {
			return true
		}
	}
	if m.raw_doc == d {
		for p in m.raw {
			if p >= line_start(d, r[0]) && p <= line_end(d, r[0]) {
				return true
			}
		}
	}
	return false
}

// The drawn table row of line `line` of the open file, if it is one.
md_reader_line :: proc(app: ^App, line: int) -> (t: ^Md_Table, row: int, ok: bool) {
	i := md_reader_table_of(app, line)
	if i < 0 || md_reader_raw(app, i) {
		return nil, 0, false
	}
	t = &app.md.tables[i]
	return t, line - t.first, true
}

// The column the reader draws byte `pos` at (in a drawn table: its cell's).
reader_col :: proc(app: ^App, pos: int) -> int {
	d := app.doc
	if t, _, ok := md_reader_line(app, line_of(d, pos)); ok {
		return md_table_col(t, pos)
	}
	return visual_col(d, pos)
}

// The byte at column `col` of line `line` as the reader draws it (j, k, a click).
reader_offset_at_col :: proc(app: ^App, line, col: int) -> int {
	if t, row, ok := md_reader_line(app, line); ok {
		return md_table_at(t, row, col)
	}
	return offset_at_col(app.doc, line, col)
}

// Space t: the table at the cursor as source, or drawn again.
@(private)
md_reader_toggle :: proc(app: ^App) {
	d := app.doc
	if d == nil || d.binary || d.lang != .Markdown {
		set_message(app, "Space t: switches a Markdown table between cells and its source")
		return
	}
	i := md_reader_table_of(app, line_of(d, app.view.cursor))
	if i < 0 {
		set_message(app, "Space t: no Markdown table at the cursor")
		return
	}
	m := &app.md
	if !m.ok[i] {
		set_message(app, "Space t: this table has a row with more cells than its header: shown as source")
		return
	}
	if m.raw_doc != d {
		clear(&m.raw)
		m.raw_doc = d
	}
	r := m.ranges[i]
	ls, le := line_start(d, r[0]), line_end(d, r[0])
	for p, k in m.raw {
		if p >= ls && p <= le {
			unordered_remove(&m.raw, k)
			md_reader_settle(app, app.view)
			set_message(app, "Space t: table drawn as cells")
			return
		}
	}
	append(&m.raw, ls)
	set_message(app, "Space t: table source shown (Space t: cells again)")
}

// After each event: the cursor on a character a drawn table shows, and the column j and
// k keep in the table's terms. `before`: the view before the event.
@(private)
md_reader_settle :: proc(app: ^App, before: View_State) {
	d := app.doc
	if d == nil || app.edit.insert || (app.mode != .Normal && app.mode != .Search) {
		return
	}
	v := &app.view
	t, _, ok := md_reader_line(app, line_of(d, v.cursor))
	if !ok {
		return
	}
	m := &app.md
	pos := v.cursor
	if md_table_glyph(t, pos) < 0 {
		switch {
		case pos == m.search.at:
			// A / match the table hides: on its link's label (or where it shows).
			v.cursor = md_table_match_cursor(t, pos)
			m.search.cur = v.cursor
		case:
			v.cursor = md_table_show(t, pos, 1 if pos >= before.cursor else -1)
		}
	}
	if v.cursor != before.cursor && v.want_col != before.want_col && v.want_col != max(int) {
		v.want_col = md_table_col(t, v.cursor) // a motion along the text: its cell
	}
	ensure_visible(app, false)
}

// Called by doc_replace: Space t's tables stay on their text.
@(private)
md_reader_doc_replaced :: proc(app: ^App, old, new: ^Document, df: Text_Diff) {
	m := &app.md
	if m.raw_doc == old {
		for &p in m.raw {
			p = map_offset(old, new, df, p)
		}
		m.raw_doc = new
	}
	m.search = {-1, -1}
}

// The target of the Markdown link at the cursor in a Markdown file, with what Enter does;
// "" when there is none.
reader_link_hint :: proc(app: ^App) -> string {
	d := app.doc
	if d == nil || d.binary || d.lang != .Markdown || app.mode != .Normal || app.edit.insert {
		return ""
	}
	if dest, ok := md_source_link_at(d, app.view.cursor); ok {
		return md_link_hint(dest)
	}
	return ""
}

// The matches of the last / search in bytes [lo, hi) of the open file, as the code
// shows them (temp memory).
search_hits_in :: proc(app: ^App, lo, hi: int) -> [][2]int {
	out := make([dynamic][2]int, context.temp_allocator)
	pat, whole_word := search_highlight(app)
	if app.doc != nil {
		literal_hits(app.doc.text, lo, hi, pat, whole_word, &out)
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
// [label](target) or <https://...>, in prose or a table): a file of the project in the
// code (relative to the Markdown file), an http or https address with the system.
// Elsewhere it says there is none.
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
