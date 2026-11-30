package navcore

import "core:strings"
import "core:unicode/utf8"

// Labels on the / search, as in flash.nvim: while the query is typed, the matches shown
// in the code get a letter each; typing that letter goes to that match. Typing anything
// else refines the query as before, and Enter, n/N, and Esc work as before.
//
// A label is never a letter that could extend the query: the search is literal and
// case-sensitive, so every character that follows a match anywhere in the file (also
// the ones not on screen) is left out of the labels. A label typed as a letter would
// make a query with no match, so a label never takes a search away. When too few
// letters are free, the matches nearest to the cursor get them and the others none.
//
// The labels are worked out once per query and view (search_labels keeps them), not
// on each frame. A label jump keeps the query as the search: n and N go on from there.

Search_Label :: struct {
	pos: int, // byte offset of the match in the document
	ch:  rune,
}

Search_Labels :: struct {
	labels: [dynamic]Search_Label,
	// What they were worked out for.
	doc:    ^Document, // compared, never read
	query:  string, // owned
	view:   View_State,
	rows:   int,
	cols:   int,
	folds:  int, // closed fold ranges
	inline: bool, // the inline diff shown
}

// The letters labels use, the easiest to type first.
SEARCH_LABEL_CHARS :: "asdfghjklqwertyuiopzxcvbnm"

// The query of the / input when labels apply: a / search (not the : line jump) with
// text, in a text file.
@(private = "file")
label_query :: proc(app: ^App) -> (string, bool) {
	if app.mode != .Search || app.search_line || len(app.search_input) == 0 || app.doc == nil || app.doc.binary {
		return "", false
	}
	return string(app.search_input[:]), true
}

// The labels of the matches shown now; empty when the / input is not typed.
search_labels :: proc(app: ^App) -> []Search_Label {
	sl := &app.search_labels
	q, ok := label_query(app)
	if !ok {
		clear(&sl.labels)
		return nil
	}
	d := app.doc
	inline := len(inline_blocks(app)) > 0
	folds := len(d.hidden) if fold_active(app) else 0
	if sl.doc == d && sl.query == q && sl.view == app.view && sl.rows == app.rows && sl.cols == app.cols && sl.folds == folds && sl.inline == inline {
		return sl.labels[:]
	}
	delete(sl.query)
	sl.doc, sl.query, sl.view, sl.rows, sl.cols, sl.folds, sl.inline = d, strings.clone(q), app.view, app.rows, app.cols, folds, inline
	clear(&sl.labels)
	search_labels_find(app, q)
	return sl.labels[:]
}

@(private = "file")
search_labels_find :: proc(app: ^App, q: string) {
	d := app.doc
	text := string(d.text)
	// Every match in the file: the characters that could follow the query.
	taken := make(map[rune]bool, 16, context.temp_allocator)
	for off := 0; off <= len(text) - len(q); {
		i := strings.index(text[off:], q)
		if i < 0 {
			break
		}
		at := off + i
		if end := at + len(q); end < len(text) {
			r, _ := utf8.decode_rune(text[end:])
			taken[r] = true
		}
		off = at + 1
	}
	free_chars := make([dynamic]rune, context.temp_allocator)
	for r in SEARCH_LABEL_CHARS {
		if r not_in taken {
			append(&free_chars, r)
		}
	}
	if len(free_chars) == 0 {
		return
	}
	// The matches on the lines shown, whole on screen (not past the right edge).
	Target :: struct {
		pos, dist: int,
	}
	targets := make([dynamic]Target, context.temp_allocator)
	v := app.view
	cur_line := line_of(d, v.cursor)
	cur_col := visual_col(d, v.cursor)
	for line in shown_lines(app) {
		ls, le := line_start(d, line), line_end(d, line)
		for off := ls; off < le; {
			i := strings.index(text[off:le], q)
			if i < 0 {
				break
			}
			at := off + i
			col := visual_col(d, at)
			if col >= v.left && col < v.left + app.cols {
				dist := abs(line - cur_line) * 1000 + abs(col - cur_col)
				append(&targets, Target{at, dist})
			}
			off = at + max(len(q), 1)
		}
	}
	// The nearest to the cursor get the easiest letters.
	for i in 1 ..< len(targets) {
		for j := i; j > 0 && targets[j].dist < targets[j - 1].dist; j -= 1 {
			targets[j], targets[j - 1] = targets[j - 1], targets[j]
		}
	}
	for t, k in targets {
		if k >= len(free_chars) {
			break
		}
		append(&app.search_labels.labels, Search_Label{t.pos, free_chars[k]})
	}
}

// The document lines on screen, in order: from the top line, closed folds as their
// first line, the inline diff's rows counted, only the rows that show whole.
@(private = "file")
shown_lines :: proc(app: ^App) -> []int {
	d := app.doc
	out := make([dynamic]int, context.temp_allocator)
	n := line_count(d)
	folds := fold_active(app)
	blocks := inline_blocks(app)
	row := 0
	start := fold_shown_line(d, clamp(app.view.top, 0, n - 1)) if folds else app.view.top
	for line := start; line < n && row < app.rows; line += 1 {
		if folds {
			if _, last, hidden := fold_hidden_at(d, line); hidden {
				line = last
				continue
			}
		}
		for b in blocks {
			if b.at == line {
				row += len(b.rows)
			}
		}
		if row >= app.rows {
			break
		}
		append(&out, line)
		row += 1
	}
	return out[:]
}

// A label typed in the / input: goes to its match and ends the input, the query kept as
// the search (n, N go on from there). False when `r` is not a label.
search_label_take :: proc(app: ^App, r: rune) -> bool {
	for l in search_labels(app) {
		if l.ch != r {
			continue
		}
		q := string(app.search_input[:])
		delete(app.last_search)
		app.last_search = strings.clone(q)
		app.search_word = false
		app.search_hidden = false
		app.mode = .Normal
		jump_to(app, l.pos, false)
		set_message(app, "/%s", app.last_search)
		return true
	}
	return false
}

search_labels_destroy :: proc(sl: ^Search_Labels) {
	delete(sl.labels)
	delete(sl.query)
}
