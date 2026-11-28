package navcore

import "core:fmt"
import "core:slice"
import "core:strings"

// The inline diff: `d o` in the reader (as in Zed's Vim mode) shows the Git change at
// the cursor in place, read-only. Rows with the removed lines (and with added lines
// that are not the working-tree text) are drawn between the document lines; added
// lines that are the working-tree text are tinted where they are. Presentation only:
// document offsets, the cursor, the jump list, and the Git index stay as they are; the
// rows exist only on screen. `d o` again or Esc hides it.
//
// Which text each side shows:
//   unstaged hunk: removed = index lines, added = working-tree lines (tinted in place)
//   staged hunk:   removed = HEAD lines, added = index lines, tinted in place only when
//                  the file has no unstaged changes (then the index is the working tree);
//                  else drawn as rows too, because the working tree may differ there.
// A pure deletion shows its rows below the line before it (above line 1 at the top). A
// ]c stop with a staged and an unstaged hunk shows both, unstaged first.
//
// While it is on, ]c / [c and a hunk opened from the Git sidebar move it to the new
// place. It is not shown while the Git read it needs is not done: after the open file
// changed on disk or the index changed, it waits for a read that started later. Rows
// whose added lines do not match the file's text are not shown (a stale read).

Inline_Diff :: struct {
	on:      bool,
	doc:     ^Document, // compared only: cleared or remapped when it is retired
	line:    int, // 1-based working-tree line of the ]c stop it shows
	min_gen: int, // show only Git reads with Changes.result_gen >= this
}

Inline_Row_Kind :: enum u8 {
	Header, // what the hunk is, and the keys
	Removed,
	Added,
	More, // "… N more lines": the rest did not fit
}

Inline_Row :: struct {
	kind: Inline_Row_Kind,
	text: string, // a line without its mark, or the header or "more" text
}

// Rows drawn above one document line.
Inline_Block :: struct {
	at:         int, // 0-based document line the rows are above; line_count: below the last line
	rows:       []Inline_Row,
	tint_first: int, // document lines the hunk added, tinted; none when tint_last < tint_first
	tint_last:  int,
}

// Below this many text rows the inline diff is not shown.
INLINE_MIN_ROWS :: 8

// Whether the inline diff is on for the open document (shown, or waiting for Git).
inline_on_here :: proc(app: ^App) -> bool {
	return app.inline.on && app.doc != nil && app.inline.doc == app.doc
}

@(private)
inline_close :: proc(app: ^App) {
	app.inline = {}
}

// d o: hides the inline diff of this file, or shows the change at the cursor. Showing
// needs the Git changes; the review motion machinery reads them first (review.odin).
@(private)
inline_toggle :: proc(app: ^App) {
	if app.doc == nil {
		return
	}
	if inline_on_here(app) {
		inline_close(app)
		set_message(app, "do: inline diff hidden")
		return
	}
	review_request(app, .Diff_Here)
}

// Shows the ]c stop under the cursor in place. Called with fresh Git changes.
@(private)
inline_open :: proc(app: ^App) {
	d := app.doc
	r := app.changes.result
	if d.binary {
		set_message(app, "do: binary file, no inline diff")
		return
	}
	for f in r.files {
		if f.path != d.path {
			continue
		}
		if f.section == .Untracked {
			set_message(app, "do: untracked file: every line is new, nothing to compare")
			return
		}
		if f.status == .Conflict {
			set_message(app, "do: the file has merge conflicts; no inline diff")
			return
		}
	}
	if app.rows < INLINE_MIN_ROWS {
		set_message(app, "do: the window is too short to show the diff here")
		return
	}
	stops := review_hunks(app, d.path)
	line := line_of(d, app.view.cursor) + 1
	pick := -1
	for s, i in stops {
		if s.line <= line && line <= s.line + max(s.span, 1) - 1 {
			pick = i
		}
	}
	if pick < 0 {
		if len(stops) == 0 {
			set_message(app, "do: no Git changes in this file")
		} else {
			set_message(app, "do: no Git change on this line (%d in this file: ]c goes to the next)", len(stops))
		}
		return
	}
	app.inline = {on = true, doc = d, line = stops[pick].line, min_gen = app.changes.result_gen}
	blocks := inline_blocks(app)
	if len(blocks) == 0 {
		// The text does not match the Git read: read again, show it when that is done.
		inline_invalidate(app)
		set_message(app, "do: the file changed since Git was read; reading it again…")
		return
	}
	ensure_visible(app, false)
	set_message(app, "do: change %d/%d, %s; do or Esc hides it", pick + 1, len(stops), sections_text(stops[pick].sections))
}

// While the inline diff is on, a hunk jump in `d` to working-tree line `line` (1-based)
// moves it there. Call it before the jump scrolls, so the scroll sees the new rows.
@(private)
inline_follow :: proc(app: ^App, d: ^Document, line: int) {
	if app.inline.on {
		app.inline.doc = d
		app.inline.line = line
	}
}

// The open file changed on disk or the Git index changed: wait for a Git read that
// starts after now.
@(private)
inline_invalidate :: proc(app: ^App) {
	if !app.inline.on {
		return
	}
	app.inline.min_gen = app.changes.refreshes + 1
	app.changes.dirty = true
}

// Called by reload_doc when `old` is replaced by `new`.
@(private)
inline_doc_replaced :: proc(app: ^App, old, new: ^Document, df: Text_Diff) {
	id := &app.inline
	if !id.on || id.doc != old {
		return
	}
	l := clamp(id.line - 1, 0, line_count(old) - 1)
	id.doc = new
	id.line = line_of(new, map_offset(old, new, df, line_start(old, l))) + 1
	inline_invalidate(app)
}

// Called when a document is freed without a replacement.
@(private)
inline_doc_retired :: proc(app: ^App, d: ^Document) {
	if app.inline.doc == d {
		inline_close(app)
	}
}

// Called when a Git read is taken: the inline diff closes when its change is gone.
@(private)
inline_after_read :: proc(app: ^App) {
	id := &app.inline
	if !inline_on_here(app) || app.changes.result_gen < id.min_gen {
		return
	}
	if len(inline_hunks(app, app.doc.path, id.line)) == 0 {
		set_message(app, "do: no Git change at line %d any more; inline diff hidden", id.line)
		inline_close(app)
	}
}

// The Git read can be shown for the open document.
@(private)
inline_ready :: proc(app: ^App) -> bool {
	id := &app.inline
	c := &app.changes
	d := app.doc
	return inline_on_here(app) && !d.binary && !d.stale && c.result != nil && c.result_gen >= id.min_gen
}

// The hunks of the ]c stop at working-tree line `line` (1-based) of `path`: unstaged first.
@(private)
inline_hunks :: proc(app: ^App, path: string, line: int) -> []^Change_Hunk {
	out := make([dynamic]^Change_Hunk, context.temp_allocator)
	r := app.changes.result
	if r == nil {
		return nil
	}
	for section in ([]Change_Section{.Unstaged, .Staged}) {
		for &f in r.files {
			if f.section != section || f.path != path || f.status == .Deleted || f.status == .Conflict {
				continue
			}
			for &h in r.hunks[f.first_hunk:][:f.hunks] {
				if h.line == line {
					append(&out, &h)
				}
			}
		}
	}
	return out[:]
}

// The rows to draw in the open document, sorted by line (temp allocator); none when the
// inline diff is off, waiting for Git, or the window is too short.
inline_blocks :: proc(app: ^App) -> []Inline_Block {
	if !inline_ready(app) || app.rows < INLINE_MIN_ROWS {
		return nil
	}
	rows := app.rows
	so := min(SCROLL_OFF, (rows - 1) / 2)
	budget := max(rows - 2 * so - 2, 3) // the cursor line and the scroll margins stay
	out := make([dynamic]Inline_Block, context.temp_allocator)
	for h in inline_hunks(app, app.doc.path, app.inline.line) {
		if budget < 1 {
			break
		}
		b, ok := inline_block(app, h, budget, len(out) == 0)
		if !ok {
			continue
		}
		budget -= len(b.rows)
		append(&out, b)
	}
	slice.stable_sort_by(out[:], proc(a, b: Inline_Block) -> bool {return a.at < b.at})
	return out[:]
}

@(private)
inline_block :: proc(app: ^App, h: ^Change_Hunk, budget: int, first: bool) -> (b: Inline_Block, ok: bool) {
	d := app.doc
	r := app.changes.result
	f := r.files[h.file]
	n := line_count(d)
	removed := make([dynamic]string, context.temp_allocator)
	added := make([dynamic]string, context.temp_allocator)
	rest := h.body
	for len(rest) > 0 {
		ln: string
		if i := strings.index_byte(rest, '\n'); i >= 0 {
			ln, rest = rest[:i], rest[i + 1:]
		} else {
			ln, rest = rest, ""
		}
		if len(ln) == 0 {
			continue
		}
		switch ln[0] {
		case '-':
			append(&removed, strings.trim_right(ln[1:], "\r"))
		case '+':
			append(&added, strings.trim_right(ln[1:], "\r"))
		}
	}
	// The added lines are the working tree's when the hunk's new side is the working
	// tree: unstaged hunks, and staged ones of a file without unstaged changes.
	in_place := f.section == .Unstaged || (!f.also && !r.truncated && h.exact)
	b.tint_first, b.tint_last = 0, -1
	if h.new_count == 0 {
		// A removal is anchored on the line before it (git's new_start), or line 1.
		b.at = 0 if h.new_start == 0 else clamp(h.line, 0, n)
	} else {
		b.at = clamp(h.line - 1, 0, n)
	}
	if in_place && h.new_count > 0 {
		first_line := h.line - 1
		if first_line + h.new_count > n {
			return {}, false
		}
		for t, k in added {
			ln := first_line + k
			if string(d.text[line_start(d, ln):line_end(d, ln)]) != t {
				return {}, false // a stale read: the file is not what Git saw
			}
		}
		b.tint_first, b.tint_last = first_line, first_line + h.new_count - 1
	}
	rows := make([dynamic]Inline_Row, context.temp_allocator)
	append(&rows, Inline_Row{.Header, inline_header(f, h, in_place, first)})
	room := budget - 1
	tr := h.old_count
	ta := 0 if in_place else h.new_count
	ra := min(ta, max(room / 2, room - tr))
	rr := min(tr, room - ra)
	inline_side(&rows, .Removed, removed[:], tr, rr)
	inline_side(&rows, .Added, added[:], ta, ra)
	b.rows = rows[:]
	return b, true
}

// Up to `rows` rows for `total` lines of one side; when they do not all fit, the last
// row says how many are left out. `lines` may be fewer than `total` (a cut body).
@(private)
inline_side :: proc(out: ^[dynamic]Inline_Row, kind: Inline_Row_Kind, lines: []string, total, rows: int) {
	if rows <= 0 || total == 0 {
		return
	}
	show := min(len(lines), rows if total <= rows else rows - 1)
	for t in lines[:show] {
		append(out, Inline_Row{kind, t})
	}
	if show < total {
		what := "removed" if kind == .Removed else "added"
		append(out, Inline_Row{.More, fmt.tprintf("… %d more %s %s", total - show, what, "line" if total - show == 1 else "lines")})
	}
}

@(private)
inline_header :: proc(f: Change_File, h: ^Change_Hunk, in_place, first: bool) -> string {
	staged := f.section == .Staged
	sides := "HEAD → index" if staged else "index → working tree"
	counts: string
	switch {
	case h.new_count == 0:
		counts = fmt.tprintf("%d %s removed", h.old_count, "line" if h.old_count == 1 else "lines")
	case h.old_count == 0:
		counts = fmt.tprintf("%d %s added", h.new_count, "line" if h.new_count == 1 else "lines")
	case:
		counts = fmt.tprintf("−%d +%d", h.old_count, h.new_count)
	}
	note := ""
	if staged && !h.exact {
		note = " (near: unstaged edits moved it)"
	} else if staged && !in_place {
		note = " (the file has unstaged edits)"
	}
	keys := "  ·  do: hide, ]c: next" if first else ""
	return fmt.tprintf("%s: %s, %s%s%s", "staged" if staged else "unstaged", sides, counts, note, keys)
}

// ---------------------------------------------------------------- screen rows

// Rows the blocks put above document line `line`.
@(private)
inline_rows_at :: proc(blocks: []Inline_Block, line: int) -> int {
	n := 0
	for b in blocks {
		if b.at == line {
			n += len(b.rows)
		}
	}
	return n
}

// The screen row of document line `line` (>= top) when `top` is the first line shown;
// the rows above `top` itself are shown.
@(private)
inline_row_of :: proc(blocks: []Inline_Block, top, line: int) -> int {
	n := line - top
	for b in blocks {
		if b.at >= top && b.at <= line {
			n += len(b.rows)
		}
	}
	return n
}

// The lowest first line that keeps document line `line` at screen row `want` or above.
@(private)
inline_top_for :: proc(blocks: []Inline_Block, line, want: int) -> int {
	top := line
	row := inline_rows_at(blocks, line)
	for top > 0 {
		next := row + 1 + inline_rows_at(blocks, top - 1)
		if next > want {
			break
		}
		top -= 1
		row = next
	}
	return top
}

// The document line at screen row `row` of the reader. A row of the inline diff gives
// the line below it, or with `above` the line above it.
reader_line_at :: proc(app: ^App, row: int, above := false) -> int {
	top := app.view.top
	if fold_active(app) {
		// Shown lines: a closed fold is its first line.
		d := app.doc
		line := fold_shown_line(d, clamp(top, 0, line_count(d) - 1))
		for r := 0; r < row; r += 1 {
			next := fold_step(d, line, 1)
			if next == line {
				return line_count(d) + (row - r - 1) // below the last line
			}
			line = next
		}
		return line
	}
	blocks := inline_blocks(app)
	if len(blocks) == 0 {
		return top + row
	}
	n := line_count(app.doc)
	r := 0
	for line := top; line < n; line += 1 {
		r += inline_rows_at(blocks, line)
		if row < r {
			return max(line - 1, top) if above else line
		}
		if row == r {
			return line
		}
		r += 1
	}
	return n + (row - r)
}

// Screen rows the inline diff adds to the open document.
reader_extra_rows :: proc(app: ^App) -> int {
	extra := 0
	for b in inline_blocks(app) {
		extra += len(b.rows)
	}
	return extra
}

// The highest first line the reader scrolls to: the inline diff's rows push the end of
// the file down.
reader_max_top :: proc(app: ^App) -> int {
	if fold_active(app) {
		d := app.doc
		return fold_step(d, line_count(d) - 1, -(app.rows - 1))
	}
	return max(0, line_count(app.doc) - app.rows + reader_extra_rows(app))
}

// The reader's rows (shown lines and the inline diff's rows) and the row the first
// shown line is, for the scroll bar.
reader_rows :: proc(app: ^App) -> (total, top: int) {
	d := app.doc
	if fold_active(app) {
		t := fold_shown_line(d, clamp(app.view.top, 0, line_count(d) - 1))
		return fold_shown_count(d), fold_rows_between(d, 0, t)
	}
	return line_count(d) + reader_extra_rows(app), app.view.top
}

// The vertical part of ensure_visible while the inline diff has rows on screen.
@(private)
inline_scroll :: proc(app: ^App, blocks: []Inline_Block, center: bool) {
	d := app.doc
	v := &app.view
	rows := max(app.rows, 1)
	line := line_of(d, v.cursor)
	so := min(SCROLL_OFF, (rows - 1) / 2)
	row := inline_row_of(blocks, v.top, line) if line >= v.top else -1
	switch {
	case center && (line < v.top || row >= rows):
		v.top = inline_top_for(blocks, line, rows / 2)
	case line < v.top || row < so:
		v.top = min(v.top, inline_top_for(blocks, line, so))
	case row > rows - 1 - so:
		for v.top < line && inline_row_of(blocks, v.top, line) > rows - 1 - so {
			v.top += 1
		}
	}
	// On the change itself, rows below the cursor (a removal under the line before it)
	// stay on screen too, while the cursor does.
	if line != app.inline.line - 1 {
		return
	}
	for b in blocks {
		if b.at <= line {
			continue
		}
		for v.top < line && inline_row_of(blocks, v.top, b.at) - 1 > rows - 1 {
			v.top += 1
		}
	}
}
