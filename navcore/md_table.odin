package navcore

import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// Markdown pipe tables (GFM), laid out in cells: one parser and one layout for the chat
// transcript (chat.odin) and Markdown files in the code reader (md_reader.odin).
// The app draws the layout the same way in both (app/render_md_table.odin). The source
// text is never changed: every cell drawn knows the byte it shows, so the cursor, a
// selection, copy, search, and links work on the original Markdown.
//
// Shown: each cell's text, wrapped in its column at spaces (inside a word only when the
// word is wider than the column), aligned as the delimiter row says; │ between the
// columns; a rule (─ ┼) for the delimiter row. Hidden: the outer pipes, the blanks around
// cells, a backslash before an escaped character, the backticks of a code span, the
// ** or __ of strong text, and a link's brackets and destination ([label](target) shows
// the label; <https://...> the address). A table that has rows with more cells than its
// header, or that the width cannot hold (MD_MIN_COL cells a column), is not laid out:
// the hosts show its source lines as text, so nothing is hidden.

MD_MIN_COL :: 3 // cells a column needs at least
MD_SEP :: 3 // cells between two columns: " │ "

Md_Align :: enum u8 {
	None,
	Left,
	Center,
	Right,
}

Md_Style :: enum u8 {
	Text,
	Code, // a code span's text
	Strong, // **text** or __text__
	Link, // a link's label
	Rule, // the delimiter row: ─ and ┼
	Border, // │ between two cells
}

// A Markdown link in the source: bytes [lo, hi) are the whole link, `label` the text
// shown, `dest` the target. Autolinks (<https://...>) have the same label and dest.
Md_Link :: struct {
	lo, hi: int,
	label:  [2]int,
	dest:   [2]int,
}

Md_Link_Kind :: enum u8 {
	Path, // a file: relative, absolute, or path:line
	Web, // http or https: the system opens it
	Other, // another scheme or an anchor: shown, never opened
}

// One character of a cell, as the inline parser gives it: the byte it shows, its link
// (an index in the links, -1 none).
Md_Atom :: struct {
	pos:   int,
	ch:    rune,
	style: Md_Style,
	link:  int,
}

// One cell drawn: the character, its column (in cells, from the table's left edge), its
// row in the layout, and the source byte it shows (-1: drawn only, as the │ of a row that
// a wrapped cell adds).
Md_Glyph :: struct {
	pos:   int,
	ch:    rune,
	col:   int,
	row:   int,
	style: Md_Style,
	link:  int,
}

Md_Row_Kind :: enum u8 {
	Header,
	Rule,
	Body,
}

// A row drawn: the source line it shows and its glyphs (glyphs[lo:hi], by column).
Md_Row :: struct {
	kind:   Md_Row_Kind,
	line:   int,
	lo, hi: int,
}

Md_Table :: struct {
	first, last: int, // source lines
	width:       int, // cells of the widest row
	widths:      [dynamic]int, // of each column
	aligns:      [dynamic]Md_Align,
	lines:       [dynamic][2]int, // each source line's bytes, first..last
	rows:        [dynamic]Md_Row,
	glyphs:      [dynamic]Md_Glyph,
	links:       [dynamic]Md_Link,
	order:       [dynamic]int, // glyphs that show a byte, by byte (then column)
}

md_table_destroy :: proc(t: ^Md_Table) {
	delete(t.widths)
	delete(t.aligns)
	delete(t.lines)
	delete(t.rows)
	delete(t.glyphs)
	delete(t.links)
	delete(t.order)
	t^ = {}
}

// ---------------------------------------------------------------- finding tables

// The tables in lines [first, last] of `d`, as line ranges: a header row and the
// delimiter row under it (as many cells, both with a pipe), then the rows under them
// that have a pipe, up to a blank line. Lines in a fenced code block, indented four
// cells or more, or quoted (>) are not tables.
md_tables_find :: proc(d: ^Document, first, last: int, out: ^[dynamic][2]int) {
	if d == nil || d.binary || first > last {
		return
	}
	fence: u8
	fence_n := 0
	cells := make([dynamic][2]int, context.temp_allocator)
	pipes := make([dynamic]int, context.temp_allocator)
	for ln := first; ln <= last; ln += 1 {
		ls, le := line_start(d, ln), line_end(d, ln)
		ind, p := md_indent(d.text, ls, le)
		if fence != 0 {
			if ind <= 3 && md_run(d.text, p, le, fence) >= fence_n && md_blank_to(d.text, p + md_run(d.text, p, le, fence), le) {
				fence = 0
			}
			continue
		}
		if ind <= 3 && p < le && (d.text[p] == '`' || d.text[p] == '~') {
			if n := md_run(d.text, p, le, d.text[p]); n >= 3 && (d.text[p] == '~' || strings.index_byte(string(d.text[p + n:le]), '`') < 0) {
				fence, fence_n = d.text[p], n
				continue
			}
		}
		if ind > 3 || ln + 1 > last || !md_has_pipe(d.text, ls, le) {
			continue
		}
		n := md_row_cells(d.text, ls, le, &cells, &pipes)
		dl, dle := line_start(d, ln + 1), line_end(d, ln + 1)
		if dind, _ := md_indent(d.text, dl, dle); dind > 3 || !md_has_pipe(d.text, dl, dle) {
			continue
		}
		if _, ok := md_delimiter(d.text, dl, dle, n, nil); !ok {
			continue
		}
		end := ln + 1
		for end + 1 <= last {
			bs, be := line_start(d, end + 1), line_end(d, end + 1)
			bind, bp := md_indent(d.text, bs, be)
			if bind > 3 || bp >= be || !md_has_pipe(d.text, bs, be) {
				break
			}
			end += 1
		}
		append(out, [2]int{ln, end})
		ln = end
	}
}

// The table that holds line `line` of `d` (all of `d` is read for code fences).
md_table_lines_at :: proc(d: ^Document, line: int) -> (first, last: int, ok: bool) {
	if d == nil || d.binary {
		return
	}
	found := make([dynamic][2]int, context.temp_allocator)
	md_tables_find(d, 0, line_count(d) - 1, &found)
	for r in found {
		if line >= r[0] && line <= r[1] {
			return r[0], r[1], true
		}
	}
	return
}

@(private = "file")
md_indent :: proc(text: []u8, ls, le: int) -> (cells, p: int) {
	p = ls
	for p < le && (text[p] == ' ' || text[p] == '\t') {
		cells += 4 - cells % 4 if text[p] == '\t' else 1
		p += 1
	}
	return
}

@(private = "file")
md_run :: proc(text: []u8, p, e: int, ch: u8) -> int {
	n := 0
	for p + n < e && text[p + n] == ch {
		n += 1
	}
	return n
}

@(private = "file")
md_blank_to :: proc(text: []u8, p, e: int) -> bool {
	for i in p ..< e {
		if text[i] != ' ' && text[i] != '\t' {
			return false
		}
	}
	return true
}

@(private = "file")
md_has_pipe :: proc(text: []u8, ls, le: int) -> bool {
	for i := ls; i < le; i += 1 {
		switch text[i] {
		case '\\':
			i += 1
		case '|':
			return true
		}
	}
	return false
}

// The cells of a table row, trimmed of blanks, and after each cell the pipe that ends
// it (-1: none). Returns how many.
@(private = "file")
md_row_cells :: proc(text: []u8, ls, le: int, cells: ^[dynamic][2]int, pipes: ^[dynamic]int) -> int {
	clear(cells)
	clear(pipes)
	p := ls
	for p < le && (text[p] == ' ' || text[p] == '\t') {
		p += 1
	}
	if p < le && text[p] == '|' {
		p += 1
	}
	start := p
	for i := p; i < le; i += 1 {
		switch text[i] {
		case '\\':
			i += 1
		case '|':
			append(cells, md_trim(text, start, i))
			append(pipes, i)
			start = i + 1
		}
	}
	if rest := md_trim(text, start, le); rest[1] > rest[0] || len(cells) == 0 {
		append(cells, rest)
		append(pipes, -1)
	}
	return len(cells)
}

@(private = "file")
md_trim :: proc(text: []u8, s, e: int) -> [2]int {
	s, e := s, e
	for s < e && (text[s] == ' ' || text[s] == '\t') {
		s += 1
	}
	for e > s && (text[e - 1] == ' ' || text[e - 1] == '\t') {
		e -= 1
	}
	return {s, e}
}

// Whether the line is a delimiter row with `n` cells (:--, ---, :-:, --:); `aligns`
// gets each column's alignment when not nil.
@(private = "file")
md_delimiter :: proc(text: []u8, ls, le, n: int, aligns: ^[dynamic]Md_Align) -> (cells: [dynamic][2]int, ok: bool) {
	cells = make([dynamic][2]int, context.temp_allocator)
	pipes := make([dynamic]int, context.temp_allocator)
	if md_row_cells(text, ls, le, &cells, &pipes) != n {
		return
	}
	for c in cells {
		s, e := c[0], c[1]
		left := s < e && text[s] == ':'
		right := e > s && text[e - 1] == ':'
		a, b := s + (1 if left else 0), e - (1 if right && e - 1 > s else 0)
		if a >= b {
			return
		}
		for i in a ..< b {
			if text[i] != '-' {
				return
			}
		}
		if aligns != nil {
			append(aligns, Md_Align.Center if left && right else .Left if left else .Right if right else .None)
		}
	}
	return cells, true
}

// ---------------------------------------------------------------- inline text

// The characters bytes [s, e) show (one cell's text, or later a line of prose), with
// their style and link: code spans, strong text, links, autolinks, and backslash
// escapes. `base` is the style of plain text there; `link` the link it is in (-1 none).
md_inline :: proc(text: []u8, s, e: int, base: Md_Style, link: int, atoms: ^[dynamic]Md_Atom, links: ^[dynamic]Md_Link) {
	i := s
	for i < e {
		c := text[i]
		switch {
		case c == '\\' && i + 1 < e && md_is_punct(text[i + 1]):
			append(atoms, Md_Atom{i + 1, rune(text[i + 1]), base, link})
			i += 2
			continue
		case c == '`':
			n := md_run(text, i, e, '`')
			if close := md_code_close(text, i + n, e, n); close >= 0 {
				md_code(text, i + n, close, link, atoms)
				i = close + n
			} else {
				for k in 0 ..< n {
					append(atoms, Md_Atom{i + k, '`', base, link})
				}
				i += n
			}
			continue
		case (c == '*' || c == '_') && i + 2 < e && text[i + 1] == c && !md_is_blank(text[i + 2]):
			if close := md_strong_close(text, i + 2, e, c); close >= 0 {
				md_inline(text, i + 2, close, .Strong if base == .Text else base, link, atoms, links)
				i = close + 2
				continue
			}
		case c == '[' && link < 0:
			if l, ok := md_link_parse(text, i, e); ok {
				k := len(links)
				append(links, l)
				if l.label[1] > l.label[0] {
					md_inline(text, l.label[0], l.label[1], .Link, k, atoms, links)
				} else {
					md_inline(text, l.dest[0], l.dest[1], .Link, k, atoms, nil) // [](target): the target
				}
				i = l.hi
				continue
			}
		case c == '<' && link < 0:
			if l, ok := md_autolink(text, i, e); ok {
				k := len(links)
				append(links, l)
				for p := l.label[0]; p < l.label[1]; {
					r, n := utf8.decode_rune(text[p:l.label[1]])
					append(atoms, Md_Atom{p, r, .Link, k})
					p += max(n, 1)
				}
				i = l.hi
				continue
			}
		}
		r, n := utf8.decode_rune(text[i:e])
		if r == '\t' {
			r = ' '
		}
		append(atoms, Md_Atom{i, r, base, link})
		i += max(n, 1)
	}
}

// The link at bytes [i, e) of `text` when one starts at i: [label](dest) or <https://...>.
md_link_parse :: proc(text: []u8, i, e: int) -> (l: Md_Link, ok: bool) {
	if i >= e {
		return
	}
	if text[i] == '<' {
		return md_autolink(text, i, e)
	}
	if text[i] != '[' {
		return
	}
	j, depth := i + 1, 0
	close := -1
	scan: for j < e {
		switch text[j] {
		case '\\':
			j += 2
			continue
		case '`':
			n := md_run(text, j, e, '`')
			if c := md_code_close(text, j + n, e, n); c >= 0 {
				j = c + n
			} else {
				j += n
			}
			continue
		case '[':
			depth += 1
		case ']':
			if depth == 0 {
				close = j
				break scan
			}
			depth -= 1
		}
		j += 1
	}
	if close < 0 || close + 1 >= e || text[close + 1] != '(' {
		return
	}
	k, pd := close + 2, 0
	end := -1
	paren: for k < e {
		switch text[k] {
		case '\\':
			k += 2
			continue
		case '(':
			pd += 1
		case ')':
			if pd == 0 {
				end = k
				break paren
			}
			pd -= 1
		}
		k += 1
	}
	if end < 0 {
		return
	}
	d := md_trim(text, close + 2, end)
	if d[0] < d[1] && text[d[0]] == '<' {
		gt := strings.index_byte(string(text[d[0]:d[1]]), '>')
		if gt < 0 {
			return
		}
		d = {d[0] + 1, d[0] + gt}
	} else {
		for q in d[0] ..< d[1] {
			if text[q] == ' ' || text[q] == '\t' {
				d[1] = q // a title follows
				break
			}
		}
	}
	if d[1] <= d[0] {
		return
	}
	return Md_Link{lo = i, hi = end + 1, label = {i + 1, close}, dest = d}, true
}

@(private = "file")
md_autolink :: proc(text: []u8, i, e: int) -> (l: Md_Link, ok: bool) {
	gt := -1
	for k in i + 1 ..< e {
		if text[k] == '>' {
			gt = k
			break
		}
		if text[k] == ' ' || text[k] == '<' {
			return
		}
	}
	if gt < 0 {
		return
	}
	inner := string(text[i + 1:gt])
	if !strings.has_prefix(inner, "http://") && !strings.has_prefix(inner, "https://") {
		return
	}
	return Md_Link{lo = i, hi = gt + 1, label = {i + 1, gt}, dest = {i + 1, gt}}, true
}

// What a link's target is: a file, a web address, or something not opened.
md_link_kind :: proc(dest: string) -> Md_Link_Kind {
	lower := strings.to_lower(dest, context.temp_allocator)
	if strings.has_prefix(lower, "http://") || strings.has_prefix(lower, "https://") {
		return .Web
	}
	if len(dest) == 0 || dest[0] == '#' {
		return .Other
	}
	// A scheme (mailto:, javascript:, file:, ...): letters first, then letters, digits,
	// + or -, then a colon not followed by a digit (path:12 is a file's line).
	colon := strings.index_byte(dest, ':')
	if colon > 0 && (colon + 1 >= len(dest) || dest[colon + 1] < '0' || dest[colon + 1] > '9') {
		scheme := true
		for b, k in transmute([]u8)dest[:colon] {
			is_letter := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
			if !(is_letter || (k > 0 && ((b >= '0' && b <= '9') || b == '+' || b == '-'))) {
				scheme = false
				break
			}
		}
		if scheme {
			return .Other
		}
	}
	return .Path
}

@(private = "file")
md_is_punct :: proc(b: u8) -> bool {
	return (b >= '!' && b <= '/') || (b >= ':' && b <= '@') || (b >= '[' && b <= '`') || (b >= '{' && b <= '~')
}

@(private = "file")
md_is_blank :: proc(b: u8) -> bool {
	return b == ' ' || b == '\t'
}

// The first run of exactly `n` backticks at or after `from`, or -1.
@(private = "file")
md_code_close :: proc(text: []u8, from, e, n: int) -> int {
	j := from
	for j < e {
		if text[j] != '`' {
			j += 1
			continue
		}
		m := md_run(text, j, e, '`')
		if m == n {
			return j
		}
		j += m
	}
	return -1
}

// A code span's text [s, e): one blank at each end goes when both are there (as GFM);
// \| shows the pipe (a table splits on a pipe that is not escaped, also in code).
@(private = "file")
md_code :: proc(text: []u8, s, e: int, link: int, atoms: ^[dynamic]Md_Atom) {
	s, e := s, e
	if e - s >= 2 && text[s] == ' ' && text[e - 1] == ' ' && !md_blank_to(text, s, e) {
		s, e = s + 1, e - 1
	}
	for p := s; p < e; {
		if text[p] == '\\' && p + 1 < e && text[p + 1] == '|' {
			p += 1
		}
		r, n := utf8.decode_rune(text[p:e])
		if r == '\t' {
			r = ' '
		}
		append(atoms, Md_Atom{p, r, .Code, link})
		p += max(n, 1)
	}
}

@(private = "file")
md_strong_close :: proc(text: []u8, from, e: int, c: u8) -> int {
	for j := from; j + 1 < e; j += 1 {
		if text[j] == '\\' {
			j += 1
			continue
		}
		if text[j] == c && text[j + 1] == c && j > from && !md_is_blank(text[j - 1]) {
			return j
		}
	}
	return -1
}

// ---------------------------------------------------------------- layout

// Lays out the table on lines [first, last] of `d` in `width` cells. ok is false when
// it cannot be shown as cells (see the top of this file): show its lines as text then.
md_table_layout :: proc(d: ^Document, first, last, width: int, allocator := context.allocator) -> (t: Md_Table, ok: bool) {
	if d == nil || d.binary || last < first + 1 {
		return
	}
	context.allocator = allocator
	text := d.text
	cells := make([dynamic][2]int, context.temp_allocator)
	pipes := make([dynamic]int, context.temp_allocator)
	n := md_row_cells(text, line_start(d, first), line_end(d, first), &cells, &pipes)
	aligns := make([dynamic]Md_Align, context.temp_allocator)
	delim, is_delim := md_delimiter(text, line_start(d, first + 1), line_end(d, first + 1), n, &aligns)
	avail := width - MD_SEP * (n - 1)
	if n == 0 || !is_delim || avail < n * MD_MIN_COL {
		return
	}
	// Each source row's cells: their characters, and the pipe after each cell.
	Src_Cell :: struct {
		lo, hi: int, // in atoms
		pipe:   int,
	}
	Src_Row :: struct {
		line:  int,
		cells: []Src_Cell,
	}
	atoms := make([dynamic]Md_Atom, context.temp_allocator)
	links := make([dynamic]Md_Link)
	src := make([dynamic]Src_Row, context.temp_allocator)
	natural := make([]int, n, context.temp_allocator)
	for ln in first ..= last {
		if ln == first + 1 {
			continue
		}
		got := md_row_cells(text, line_start(d, ln), line_end(d, ln), &cells, &pipes)
		if got > n {
			delete(links)
			return // a cell would have no column: shown as text
		}
		row := Src_Row{ln, make([]Src_Cell, n, context.temp_allocator)}
		for j in 0 ..< n {
			lo := len(atoms)
			pipe := -1
			if j < got {
				md_inline(text, cells[j][0], cells[j][1], .Text, -1, &atoms, &links)
				pipe = pipes[j]
			}
			row.cells[j] = {lo, len(atoms), pipe}
			natural[j] = max(natural[j], len(atoms) - lo)
		}
		append(&src, row)
	}
	// Column widths: each column its natural width when all fit, else a fair share of
	// the width (narrow columns keep theirs, wide ones split the rest).
	widths := make([dynamic]int, n)
	Nat :: struct {
		j, w: int,
	}
	by := make([]Nat, n, context.temp_allocator)
	for j in 0 ..< n {
		by[j] = {j, max(natural[j], 1)}
	}
	slice.sort_by(by, proc(a, b: Nat) -> bool {return a.w < b.w || (a.w == b.w && a.j < b.j)})
	remaining, left := avail, n
	for b in by {
		share := remaining / left
		widths[b.j] = max(min(b.w, share), 1)
		remaining -= widths[b.j]
		left -= 1
	}
	xs := make([]int, n, context.temp_allocator)
	for j in 1 ..< n {
		xs[j] = xs[j - 1] + widths[j - 1] + MD_SEP
	}
	t = Md_Table {
		first  = first,
		last   = last,
		width  = xs[n - 1] + widths[n - 1],
		widths = widths,
		links  = links,
	}
	t.aligns = make([dynamic]Md_Align, n)
	copy(t.aligns[:], aligns[:])
	for ln in first ..= last {
		append(&t.lines, [2]int{line_start(d, ln), line_end(d, ln)})
	}
	// Each cell's lines: ranges of its atoms.
	wraps := make([dynamic][2]int, context.temp_allocator)
	for &row, k in src {
		kind := Md_Row_Kind.Header if k == 0 else .Body
		starts := make([][2]int, n, context.temp_allocator) // each cell's lines in wraps
		height := 1
		for c, j in row.cells {
			at := len(wraps)
			md_wrap(atoms[c.lo:c.hi], c.lo, widths[j], &wraps)
			starts[j] = {at, len(wraps)}
			height = max(height, len(wraps) - at)
		}
		for r in 0 ..< height {
			ri := len(t.rows)
			lo := len(t.glyphs)
			for j in 0 ..< n {
				if j > 0 {
					pipe := row.cells[j - 1].pipe if r == 0 else -1
					append(&t.glyphs, Md_Glyph{pipe, '│', xs[j] - 2, ri, .Border, -1})
				}
				s := starts[j]
				if s[0] + r >= s[1] {
					continue
				}
				w := wraps[s[0] + r]
				used := w[1] - w[0]
				x := xs[j]
				switch t.aligns[j] {
				case .Right:
					x += widths[j] - used
				case .Center:
					x += (widths[j] - used) / 2
				case .None, .Left:
				}
				for a, q in atoms[w[0]:w[1]] {
					append(&t.glyphs, Md_Glyph{a.pos, a.ch, x + q, ri, a.style, a.link})
				}
			}
			append(&t.rows, Md_Row{kind, row.line, lo, len(t.glyphs)})
		}
		if k == 0 {
			// The delimiter row: a rule; each ─ under a column shows a byte of its cell.
			ri := len(t.rows)
			lo := len(t.glyphs)
			dpipes := make([dynamic]int, context.temp_allocator)
			dcells := make([dynamic][2]int, context.temp_allocator)
			md_row_cells(text, line_start(d, first + 1), line_end(d, first + 1), &dcells, &dpipes)
			for j in 0 ..< n {
				if j > 0 {
					append(&t.glyphs, Md_Glyph{-1, '─', xs[j] - 3, ri, .Rule, -1})
					append(&t.glyphs, Md_Glyph{dpipes[j - 1], '┼', xs[j] - 2, ri, .Rule, -1})
					append(&t.glyphs, Md_Glyph{-1, '─', xs[j] - 1, ri, .Rule, -1})
				}
				for q in 0 ..< widths[j] {
					pos := delim[j][0] + q if delim[j][0] + q < delim[j][1] else -1
					append(&t.glyphs, Md_Glyph{pos, '─', xs[j] + q, ri, .Rule, -1})
				}
			}
			append(&t.rows, Md_Row{.Rule, first + 1, lo, len(t.glyphs)})
		}
	}
	// The glyphs that show a byte, by byte: the first one of a byte is where it shows.
	Ord :: struct {
		pos, col, g: int,
	}
	ord := make([dynamic]Ord, context.temp_allocator)
	for g, i in t.glyphs {
		if g.pos >= 0 {
			append(&ord, Ord{g.pos, g.row * 1_000_000 + g.col, i})
		}
	}
	slice.sort_by(ord[:], proc(a, b: Ord) -> bool {return a.pos < b.pos || (a.pos == b.pos && a.col < b.col)})
	for o in ord {
		append(&t.order, o.g)
	}
	return t, true
}

// Wraps one cell's characters (atoms[k] is atom `base + k`) in `w` cells: at a blank,
// which is not shown, else inside the word. An empty cell is one empty line.
@(private = "file")
md_wrap :: proc(atoms: []Md_Atom, base, w: int, out: ^[dynamic][2]int) {
	if len(atoms) == 0 {
		append(out, [2]int{base, base})
		return
	}
	i := 0
	for i < len(atoms) {
		if len(atoms) - i <= w {
			append(out, [2]int{base + i, base + len(atoms)})
			return
		}
		brk := -1
		for k := i + w; k > i; k -= 1 {
			if atoms[k].ch == ' ' {
				brk = k
				break
			}
		}
		if brk > i {
			append(out, [2]int{base + i, base + brk})
			i = brk + 1
		} else {
			append(out, [2]int{base + i, base + i + w})
			i += w
		}
	}
}

// ---------------------------------------------------------------- source mapping

// The glyph that shows byte `pos` (the first, where it is drawn), or -1 when the byte is
// hidden.
md_table_glyph :: proc(t: ^Md_Table, pos: int) -> int {
	k := md_order_from(t, pos)
	if k < len(t.order) && t.glyphs[t.order[k]].pos == pos {
		return t.order[k]
	}
	return -1
}

// The byte shown nearest `pos` on its source line: `pos` when it is shown, else the next
// shown byte (dir < 0: the one before), else the other way.
md_table_show :: proc(t: ^Md_Table, pos, dir: int) -> int {
	if len(t.order) == 0 || len(t.lines) == 0 {
		return pos
	}
	li := 0
	for li + 1 < len(t.lines) && t.lines[li + 1][0] <= pos {
		li += 1
	}
	ls, le := t.lines[li][0], t.lines[li][1]
	k := md_order_from(t, pos)
	fwd, back := -1, -1
	if k < len(t.order) && t.glyphs[t.order[k]].pos < le {
		fwd = t.glyphs[t.order[k]].pos
	}
	if fwd == pos {
		return pos
	}
	if k > 0 && t.glyphs[t.order[k - 1]].pos >= ls {
		back = t.glyphs[t.order[k - 1]].pos
	}
	if dir < 0 {
		return back if back >= 0 else fwd if fwd >= 0 else pos
	}
	return fwd if fwd >= 0 else back if back >= 0 else pos
}

// Where a cursor on byte `pos` is drawn: the byte itself when it is shown; in a link's
// hidden part (its brackets, its target), the label's nearest character, so a match or a
// cursor in a target shows on the link; else the next byte shown (md_table_show).
md_table_cursor :: proc(t: ^Md_Table, pos: int) -> int {
	if md_table_glyph(t, pos) >= 0 {
		return pos
	}
	if k := md_table_link_at(t, pos); k >= 0 {
		for dir in ([]int{-1, 1}) {
			if q := md_table_show(t, pos, dir); md_table_link_at(t, q) == k && md_table_glyph(t, q) >= 0 {
				return q
			}
		}
	}
	return md_table_show(t, pos, 1)
}

// Where a search match at byte `pos` puts the cursor: in a link's hidden part, the start
// of its label (where the link begins); else as md_table_cursor. Both hosts use it.
md_table_match_cursor :: proc(t: ^Md_Table, pos: int) -> int {
	if k := md_table_link_at(t, pos); k >= 0 && md_table_glyph(t, pos) < 0 {
		if q := md_table_show(t, t.links[k].label[0], 1); md_table_link_at(t, q) == k {
			return q
		}
	}
	return md_table_cursor(t, pos)
}

// The layout row that shows byte `pos` (a hidden byte: where md_table_cursor puts it).
md_table_row_of :: proc(t: ^Md_Table, pos: int) -> int {
	if g := md_table_glyph(t, md_table_cursor(t, pos)); g >= 0 {
		return t.glyphs[g].row
	}
	for r, i in t.rows {
		if r.line - t.first < len(t.lines) && pos <= t.lines[r.line - t.first][1] {
			return i
		}
	}
	return max(len(t.rows) - 1, 0)
}

// The column byte `pos` shows at (a hidden byte: where md_table_cursor puts it).
md_table_col :: proc(t: ^Md_Table, pos: int) -> int {
	if g := md_table_glyph(t, md_table_cursor(t, pos)); g >= 0 {
		return t.glyphs[g].col
	}
	return 0
}

// The byte that row `row` shows at column `col`: the last shown at or before it, else
// the row's first.
md_table_at :: proc(t: ^Md_Table, row, col: int) -> int {
	r := t.rows[clamp(row, 0, len(t.rows) - 1)]
	first, pick := -1, -1
	for g in t.glyphs[r.lo:r.hi] {
		if g.pos < 0 {
			continue
		}
		if first < 0 {
			first = g.pos
		}
		if g.col > col {
			break
		}
		pick = g.pos
	}
	switch {
	case pick >= 0:
		return pick
	case first >= 0:
		return first
	}
	return md_table_show(t, t.lines[r.line - t.first][0], 1)
}

// The byte drawn at column `col` of row `row` (a click), or -1 where nothing that shows a
// byte is drawn.
md_table_hit :: proc(t: ^Md_Table, row, col: int) -> int {
	if row < 0 || row >= len(t.rows) {
		return -1
	}
	r := t.rows[row]
	for g in t.glyphs[r.lo:r.hi] {
		if g.col == col && g.pos >= 0 {
			return g.pos
		}
	}
	return -1
}

// The link (an index in t.links) whose source holds byte `pos`, label or target; -1.
md_table_link_at :: proc(t: ^Md_Table, pos: int) -> int {
	for l, i in t.links {
		if pos >= l.lo && pos < l.hi {
			return i
		}
	}
	return -1
}

// Whether glyph `g` is marked by a source range in `marks` (byte ranges, sorted or
// not): its byte is in one, or it is a link's label and a range falls in the link's
// hidden target, so a match the layout does not show still shows on its label.
md_glyph_marked :: proc(t: ^Md_Table, g: Md_Glyph, marks: [][2]int) -> bool {
	for m in marks {
		if g.pos >= 0 && g.pos >= m[0] && g.pos < m[1] {
			return true
		}
		if g.link >= 0 {
			l := t.links[g.link]
			if m[0] < l.dest[1] && m[1] > l.dest[0] && !(m[0] < l.label[1] && m[1] > l.label[0]) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
md_order_from :: proc(t: ^Md_Table, pos: int) -> int {
	lo, hi := 0, len(t.order)
	for lo < hi {
		mid := (lo + hi) / 2
		if t.glyphs[t.order[mid]].pos < pos {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}
