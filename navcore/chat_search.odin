package navcore

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// / in the chat transcript (VIEW: Normal mode, the transcript has the keyboard), as / in
// the code: a literal, case-sensitive search of the transcript's whole text (rows off
// screen too, and the parts a table hides, such as a link's target). While the query is
// typed every match is marked, the view scrolls to the next match after the cursor
// (the cursor does not move yet), and the matches on screen get a letter (a label, as in
// the code: search_labels.odin) that goes there. Enter goes to the next match and keeps
// the query for n and N; Esc ends the typing with the cursor and the view as before.
// Backspace on an empty query ends it too.
//
// The cursor goes to a match's own byte. A match in a table's hidden link target shows
// on that link's label (md_table_cursor), and the status line shows the target; nothing
// opens. n and N go on from the match itself, so two links with the same label are two
// matches. The search reads only the transcript shown (the current thread's): never the
// message being typed, nor other threads. The matches are found once per transcript and
// query (chat_search_hits), not on each frame.

Chat_Search :: struct {
	typing: bool, // the / input has the keyboard
	input:  [dynamic]u8, // the query being typed
	query:  string, // owned: the last query confirmed (n, N)
	hidden: bool, // Esc hid the marks of `query`
	// Where the typing started: back there on Esc.
	from:      int, // the cursor (a byte of doc)
	scroll:    int,
	follow:    bool,
	rows_doc:  ^Document, // compared, never read: the wrap `scroll` belongs to
	rows_cols: int,
	// The match the cursor went to (n, N go on from it), and where the cursor was put
	// for it (a match in hidden bytes shows elsewhere). Used while the cursor stays
	// at match_cur.
	match, match_cur: int,
	// The matches of `hits_q` in `hits_doc`, byte ranges in order.
	hits:     [dynamic][2]int,
	hits_doc: ^Document,
	hits_q:   string, // owned
	// The labels while typing, and what they were worked out for.
	labels:     [dynamic]Search_Label,
	labels_key: [3]int, // scroll, rows_cols, view_rows
	labels_doc: ^Document,
	labels_q:   string, // owned
}

chat_search_typing :: proc(c: ^Chat) -> bool {
	return c.search.typing
}

// The query whose matches the transcript marks: the one typed, else the last one (none
// after Esc hid it).
chat_search_pattern :: proc(c: ^Chat) -> string {
	s := &c.search
	if s.typing {
		return string(s.input[:])
	}
	if s.hidden {
		return ""
	}
	return s.query
}

// The matches of `q` in the transcript, byte ranges (kept until the transcript or the
// query changes).
@(private)
chat_search_find :: proc(c: ^Chat, q: string) -> [][2]int {
	s := &c.search
	if c.doc == nil || len(q) == 0 {
		return nil
	}
	if s.hits_doc == c.doc && s.hits_q == q {
		return s.hits[:]
	}
	clear(&s.hits)
	delete(s.hits_q)
	s.hits_doc, s.hits_q = c.doc, strings.clone(q)
	text := string(c.doc.text)
	for off := 0; off + len(q) <= len(text); {
		i := strings.index(text[off:], q)
		if i < 0 {
			break
		}
		append(&s.hits, [2]int{off + i, off + i + len(q)})
		off += i + len(q)
	}
	return s.hits[:]
}

// The matches the transcript marks now.
chat_search_hits :: proc(c: ^Chat) -> [][2]int {
	return chat_search_find(c, chat_search_pattern(c))
}

// The transcript row that draws byte `pos` (in a table: the row of the cell it shows on).
chat_row_of :: proc(c: ^Chat, pos: int) -> int {
	row := chat_row_by_byte(c, pos)
	if t, k, ok := chat_row_table(c, row); ok {
		return row - k + md_table_row_of(t, pos)
	}
	return row
}

// The byte the cursor is put on for a match at `pos`: the byte, or in a table, where the
// table draws it (the start of a link's label for its target).
@(private)
chat_search_cursor :: proc(c: ^Chat, pos: int) -> int {
	if t, _, ok := chat_table_at(c, pos); ok {
		// In a link's hidden part: the start of its label, where the link begins.
		if k := md_table_link_at(t, pos); k >= 0 && md_table_glyph(t, pos) < 0 {
			if q := md_table_show(t, t.links[k].label[0], 1); md_table_link_at(t, q) == k {
				return q
			}
		}
		return md_table_cursor(t, pos)
	}
	return valid_cursor(c.doc, pos)
}

// The match after (before) `from`, wrapping; ok false when there is none.
@(private)
chat_search_next_from :: proc(c: ^Chat, q: string, from: int, forward: bool) -> (pos: int, wrapped, ok: bool) {
	if c.doc == nil {
		return
	}
	return find_literal(c.doc.text, q, from, forward)
}

// Where a search starts: the cursor, or the match it was put on for (n from a link's
// label goes on after its target).
@(private)
chat_search_origin :: proc(c: ^Chat, cursor: int) -> int {
	s := &c.search
	return s.match if cursor == s.match_cur else cursor
}

// /: starts typing a query. The cursor and the view are kept for Esc.
chat_search_start :: proc(c: ^Chat) {
	s := &c.search
	s.typing = true
	clear(&s.input)
	s.from, s.scroll, s.follow = c.tpos, c.scroll, c.follow
	s.rows_doc, s.rows_cols = c.rows_doc, c.rows_cols
	c.tvis = .None
	chat_set_status(c, "", false)
}

// Ends the typing: the cursor and the view as they were.
chat_search_cancel :: proc(c: ^Chat) {
	s := &c.search
	if !s.typing {
		return
	}
	s.typing = false
	clear(&s.labels)
	c.tpos = s.from
	if c.rows_doc == s.rows_doc && c.rows_cols == s.rows_cols {
		c.scroll, c.follow = s.scroll, s.follow
	} else {
		chat_trow_show(c) // the transcript changed meanwhile: the cursor in view
	}
}

// A key while the query is typed. Everything but Esc, Enter, Backspace, and text is
// ignored, as in the code's / input.
chat_search_key :: proc(app: ^App, ev: Event) {
	c := &app.chat
	s := &c.search
	switch e in ev {
	case rune:
		if chat_search_label_take(c, e) {
			return
		}
		if e >= 32 {
			buf, n := utf8.encode_rune(e)
			append(&s.input, ..buf[:n])
			chat_search_preview(c)
		}
	case Key:
		#partial switch e {
		case .Escape:
			chat_search_cancel(c)
		case .Backspace:
			if len(s.input) == 0 {
				chat_search_cancel(c)
			} else {
				pop_rune(&s.input)
				chat_search_preview(c)
			}
		case .Enter:
			q := strings.clone(string(s.input[:]), context.temp_allocator)
			chat_search_cancel(c) // back to the start: the search goes on from there
			if len(q) > 0 {
				delete(s.query)
				s.query = strings.clone(q)
			}
			chat_search_next(c, true)
		}
	}
}

// While typing: the view shows the next match after the cursor (the cursor stays).
@(private)
chat_search_preview :: proc(c: ^Chat) {
	s := &c.search
	q := string(s.input[:])
	pos, _, ok := chat_search_next_from(c, q, chat_search_origin(c, s.from), true)
	if !ok || len(c.rows) == 0 {
		c.scroll, c.follow = s.scroll, s.follow
		return
	}
	row := chat_row_of(c, pos)
	view := max(c.view_rows, 1)
	c.scroll, c.follow = s.scroll, false
	if row < c.scroll || row >= c.scroll + view {
		c.scroll = max(row - view / 2, 0)
	}
}

// n (forward) and N: the next match from the cursor, wrapping. From a match, from the
// match itself (its cursor may be on another byte: a link's label).
chat_search_next :: proc(c: ^Chat, forward: bool) {
	s := &c.search
	if len(s.query) == 0 {
		chat_set_status(c, "no previous search: / searches the transcript", false)
		return
	}
	s.hidden = false
	pos, wrapped, ok := chat_search_next_from(c, s.query, chat_search_origin(c, c.tpos), forward)
	if !ok {
		chat_set_status(c, fmt.tprintf("pattern not found: %s", s.query), true)
		return
	}
	chat_search_go(c, pos)
	hits := chat_search_find(c, s.query)
	k := 0
	for h, i in hits {
		if h[0] == pos {
			k = i + 1
		}
	}
	note := ""
	if wrapped {
		note = ", wrapped" if forward else ", wrapped to bottom"
	}
	chat_set_status(c, fmt.tprintf("/%s  %d/%d%s", s.query, k, len(hits), note), false)
}

// The cursor to the match at `pos`.
@(private)
chat_search_go :: proc(c: ^Chat, pos: int) {
	s := &c.search
	c.tvis = .None
	c.tpos = chat_search_cursor(c, pos)
	s.match, s.match_cur = pos, c.tpos
	if len(c.rows) > 0 {
		c.twant = chat_row_col(c, chat_row_of(c, c.tpos), c.tpos)
	}
	row := chat_row_of(c, c.tpos)
	view := max(c.view_rows, 1)
	if row < c.scroll || row >= c.scroll + view {
		c.scroll = max(row - view / 2, 0) // centered, as the code's search
	}
	c.follow = false
}

// The transcript changed (a reply streams in): the positions stay on their text.
@(private)
chat_search_remap :: proc(c: ^Chat, old, new: ^Document, df: Text_Diff) {
	s := &c.search
	if s.typing {
		s.from = map_offset(old, new, df, s.from)
	}
	s.match = map_offset(old, new, df, s.match)
	s.match_cur = map_offset(old, new, df, s.match_cur)
}

// Esc in VIEW with the marks shown: hides them (n or N shows them again). False when
// there were none.
chat_search_hide :: proc(c: ^Chat) -> bool {
	s := &c.search
	if s.hidden || len(s.query) == 0 {
		return false
	}
	s.hidden = true
	return true
}

// ---------------------------------------------------------------- labels

// The labels of the matches on screen while the query is typed: letters that follow no
// match anywhere in the transcript, so a label never takes a search away; the matches
// nearest the cursor get the easiest ones.
chat_search_labels :: proc(c: ^Chat) -> []Search_Label {
	s := &c.search
	q := string(s.input[:])
	if !s.typing || len(q) == 0 || c.doc == nil || len(c.rows) == 0 {
		clear(&s.labels)
		return nil
	}
	key := [3]int{c.scroll, c.rows_cols, c.view_rows}
	if s.labels_doc == c.doc && s.labels_key == key && s.labels_q == q {
		return s.labels[:]
	}
	delete(s.labels_q)
	s.labels_doc, s.labels_key, s.labels_q = c.doc, key, strings.clone(q)
	clear(&s.labels)
	text := string(c.doc.text)
	hits := chat_search_find(c, q)
	taken := make(map[rune]bool, 16, context.temp_allocator)
	for off := 0; off + len(q) <= len(text); {
		i := strings.index(text[off:], q)
		if i < 0 {
			break
		}
		if end := off + i + len(q); end < len(text) {
			r, _ := utf8.decode_rune(text[end:])
			taken[r] = true
		}
		off += i + 1
	}
	free_chars := make([dynamic]rune, context.temp_allocator)
	for r in SEARCH_LABEL_CHARS {
		if r not_in taken {
			append(&free_chars, r)
		}
	}
	Target :: struct {
		pos, dist: int,
	}
	targets := make([dynamic]Target, context.temp_allocator)
	view := max(c.view_rows, 1)
	cur_row := chat_row_of(c, s.from)
	for h in hits {
		row := chat_row_of(c, h[0])
		if row < c.scroll || row >= c.scroll + view {
			continue
		}
		append(&targets, Target{h[0], abs(row - cur_row) * 1000 + min(abs(h[0] - s.from), 999)})
	}
	for i in 1 ..< len(targets) {
		for j := i; j > 0 && targets[j].dist < targets[j - 1].dist; j -= 1 {
			targets[j], targets[j - 1] = targets[j - 1], targets[j]
		}
	}
	for t, k in targets {
		if k >= len(free_chars) {
			break
		}
		append(&s.labels, Search_Label{t.pos, free_chars[k]})
	}
	return s.labels[:]
}

// A label typed: its match, the query kept for n and N. False when `r` is not a label.
@(private)
chat_search_label_take :: proc(c: ^Chat, r: rune) -> bool {
	s := &c.search
	for l in chat_search_labels(c) {
		if l.ch != r {
			continue
		}
		q := strings.clone(string(s.input[:]), context.temp_allocator)
		chat_search_cancel(c)
		delete(s.query)
		s.query = strings.clone(q)
		s.hidden = false
		chat_search_go(c, l.pos)
		chat_set_status(c, fmt.tprintf("/%s", s.query), false)
		return true
	}
	return false
}

// Where a match's label is drawn: the byte the transcript shows it on.
chat_search_label_at :: proc(c: ^Chat, l: Search_Label) -> int {
	return chat_search_cursor(c, l.pos)
}

chat_search_free :: proc(c: ^Chat) {
	s := &c.search
	delete(s.input)
	delete(s.query)
	delete(s.hits)
	delete(s.hits_q)
	delete(s.labels)
	delete(s.labels_q)
	s^ = {}
}

// The status line while the query is typed: the query and how many matches.
chat_search_status :: proc(c: ^Chat) -> string {
	s := &c.search
	q := string(s.input[:])
	if len(q) == 0 {
		return "/"
	}
	n := len(chat_search_find(c, q))
	if n == 0 {
		return fmt.tprintf("/%s  no match", q)
	}
	return fmt.tprintf("/%s  %d %s  ·  Enter go · a letter: that match · Esc cancel", q, n, "match" if n == 1 else "matches")
}
