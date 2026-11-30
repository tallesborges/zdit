package navcore

import "core:fmt"
import "core:slice"

// Code folding in the reader, as in Vim: za toggles the fold at the cursor, zo opens
// it, zc closes it, zM closes every fold of the file, zR opens them all. The folds are
// the file's multi-line declarations from the gs symbol query (syntax/symbols.odin):
// functions, types, impls, classes, modules, and Markdown sections (to the next
// heading of the same or a higher level); a fold nested in another is its own fold.
// Files without a symbol query have no folds.
//
// A closed fold shows its first line, marked with how many lines it hides. Folds are
// presentation only: the text, offsets, selections, search, and copy see every line.
// j / k and the scroll keys step over a closed fold; anything that puts the cursor on
// a hidden line (a search, a jump, a line number, a click on a reference) opens the
// folds that hide it. Each file keeps its folds while it stays open (tabs, Ctrl-O); a
// change on disk keeps them on the same text. While the inline diff (d o) shows, the
// file shows every line; a z fold command hides the inline diff first.

// Whether folds hide lines of the open document now.
fold_active :: proc(app: ^App) -> bool {
	return app.doc != nil && len(app.doc.hidden) > 0 && !inline_on_here(app)
}

// Rebuilds `d.hidden` from `d.folds`.
fold_changed :: proc(d: ^Document) {
	clear(&d.hidden)
	for f in d.folds {
		if f[1] > f[0] {
			append(&d.hidden, [2]int{f[0] + 1, f[1]})
		}
	}
	slice.sort_by(d.hidden[:], proc(a, b: [2]int) -> bool {return a[0] < b[0]})
	n := 0
	for h in d.hidden {
		if n > 0 && h[0] <= d.hidden[n - 1][1] + 1 {
			d.hidden[n - 1][1] = max(d.hidden[n - 1][1], h[1])
			continue
		}
		d.hidden[n] = h
		n += 1
	}
	resize(&d.hidden, n)
}

// The hidden lines around `line`, when it is hidden.
fold_hidden_at :: proc(d: ^Document, line: int) -> (first, last: int, ok: bool) {
	lo, hi := 0, len(d.hidden)
	for lo < hi {
		mid := (lo + hi) / 2
		if d.hidden[mid][1] < line {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	if lo < len(d.hidden) && d.hidden[lo][0] <= line {
		return d.hidden[lo][0], d.hidden[lo][1], true
	}
	return 0, 0, false
}

// The line shown for `line`: itself, or the first line of the closed fold it is in.
fold_shown_line :: proc(d: ^Document, line: int) -> int {
	if first, _, hidden := fold_hidden_at(d, line); hidden {
		return first - 1
	}
	return line
}

// Lines hidden under `line` (a closed fold's first line), or 0.
fold_hidden_below :: proc(d: ^Document, line: int) -> int {
	if first, last, hidden := fold_hidden_at(d, line + 1); hidden && first == line + 1 {
		return last - first + 1
	}
	return 0
}

// How many times j goes from shown line `a` to shown line `b` (negative: k), with
// each closed fold one line: the relative line numbers of the gutter.
shown_distance :: proc(app: ^App, a, b: int) -> int {
	if a > b {
		return -shown_distance(app, b, a)
	}
	n := b - a
	if fold_active(app) {
		for h in app.doc.hidden { // sorted, merged
			if h[0] >= b {
				break
			}
			lo, hi := max(h[0], a), min(h[1], b - 1)
			if hi >= lo {
				n -= hi - lo + 1
			}
		}
	}
	return n
}

// The shown line `n` shown lines below (n < 0: above) the shown line `line`, within
// the document.
fold_step :: proc(d: ^Document, line, n: int) -> int {
	last := line_count(d) - 1
	l := fold_shown_line(d, clamp(line, 0, last))
	for _ in 0 ..< abs(n) {
		if n > 0 {
			next := l + 1
			if _, b, hidden := fold_hidden_at(d, next); hidden {
				next = b + 1
			}
			if next > last {
				break
			}
			l = next
		} else {
			if l == 0 {
				break
			}
			l = fold_shown_line(d, l - 1)
		}
	}
	return l
}

// Shown lines from `top` (included) to `line` (not included); `line` >= `top`.
fold_rows_between :: proc(d: ^Document, top, line: int) -> int {
	n := line - top
	for h in d.hidden {
		lo, hi := max(h[0], top), min(h[1], line - 1)
		if hi >= lo {
			n -= hi - lo + 1
		}
	}
	return n
}

// How many lines the document shows.
fold_shown_count :: proc(d: ^Document) -> int {
	n := line_count(d)
	for h in d.hidden {
		n -= h[1] - h[0] + 1
	}
	return n
}

// Opens every closed fold that hides `line`. Returns true when one was opened.
fold_reveal :: proc(d: ^Document, line: int) -> bool {
	if _, _, hidden := fold_hidden_at(d, line); !hidden {
		return false
	}
	n := 0
	for f in d.folds {
		if !(f[0] < line && line <= f[1]) {
			d.folds[n] = f
			n += 1
		}
	}
	resize(&d.folds, n)
	fold_changed(d)
	return true
}

// The folds of `d`, from the outline parse of its text: [first, last] lines, sorted by
// first line, the larger fold first (temp allocator).
@(private)
fold_regions :: proc(app: ^App, d: ^Document) -> [][2]int {
	o := app.review.outline
	out := make([dynamic][2]int, context.temp_allocator)
	for s, i in o.syms {
		end := int(s.end)
		if s.kind == .Heading {
			// A Markdown section ends before the next heading of the same or a higher level.
			end = len(d.text)
			for t in o.syms[i + 1:] {
				if t.kind == .Heading && t.level <= s.level {
					end = int(t.start)
					break
				}
			}
		}
		first := line_of(d, int(s.start))
		last := line_of(d, max(end - 1, int(s.start)))
		for last > first && line_start(d, last) >= line_end(d, last) {
			last -= 1 // trailing empty lines stay shown
		}
		if last > first {
			append(&out, [2]int{first, last})
		}
	}
	slice.sort_by(out[:], proc(a, b: [2]int) -> bool {return a[0] < b[0] || a[0] == b[0] && a[1] > b[1]})
	n := 0
	for r in out {
		if n > 0 && r == out[n - 1] {
			continue
		}
		out[n] = r
		n += 1
	}
	return out[:n]
}

@(private)
fold_is_closed :: proc(d: ^Document, r: [2]int) -> bool {
	for f in d.folds {
		if f == r {
			return true
		}
	}
	return false
}

// zR: every fold of the open file open. Needs no parse.
fold_open_all :: proc(app: ^App) {
	d := app.doc
	if d == nil {
		return
	}
	n := len(d.folds)
	clear(&d.folds)
	fold_changed(d)
	if n == 0 {
		set_message(app, "zR: no closed folds")
	} else {
		set_message(app, "zR: %d %s opened", n, "fold" if n == 1 else "folds")
	}
}

// za, zo, zc, zM, with the outline of the open file ready (review_run).
@(private)
fold_run :: proc(app: ^App, m: Review_Motion) {
	d := app.doc
	if inline_on_here(app) {
		inline_close(app) // folds and the inline diff do not show together
	}
	cmd := motion_name(m)
	regions := fold_regions(app, d)
	if len(regions) == 0 {
		set_message(app, "%s: no folds in this file", cmd)
		return
	}
	line := fold_shown_line(d, line_of(d, app.view.cursor))
	switch m {
	case .Fold_Close_All:
		clear(&d.folds)
		append(&d.folds, ..regions)
		fold_changed(d)
		set_message(app, "zM: %d %s closed", len(regions), "fold" if len(regions) == 1 else "folds")
	case .Fold_Toggle, .Fold_Open, .Fold_Close:
		// The shown line is a closed fold's first line, or in no closed fold.
		outer := -1 // the largest closed fold starting here
		for f, i in d.folds {
			if f[0] == line && (outer < 0 || f[1] > d.folds[outer][1]) {
				outer = i
			}
		}
		if m == .Fold_Open || m == .Fold_Toggle && outer >= 0 {
			if outer < 0 {
				set_message(app, "%s: no closed fold here", cmd)
				return
			}
			f := d.folds[outer]
			ordered_remove(&d.folds, outer)
			fold_changed(d)
			set_message(app, "%s: lines %d-%d open", cmd, f[0] + 1, f[1] + 1)
			return
		}
		// Close the smallest open fold around the line, outside the closed ones here.
		pick := -1
		for r, i in regions {
			if r[0] > line || r[1] < line || fold_is_closed(d, r) {
				continue
			}
			inside := false
			for f in d.folds {
				inside ||= f[0] == line && f[0] <= r[0] && r[1] <= f[1]
			}
			if inside {
				continue
			}
			if pick < 0 || r[1] - r[0] <= regions[pick][1] - regions[pick][0] {
				pick = i
			}
		}
		if pick < 0 {
			set_message(app, "%s: no fold here", cmd)
			return
		}
		r := regions[pick]
		append(&d.folds, r)
		fold_changed(d)
		set_message(app, "%s: lines %d-%d closed (%d hidden)", cmd, r[0] + 1, r[1] + 1, r[1] - r[0])
	case .None, .Hunk_Next, .Hunk_Prev, .Func_Start_Next, .Func_Start_Prev, .Func_End_Next, .Func_End_Prev, .Section_Start_Next, .Section_Start_Prev, .Section_End_Next, .Section_End_Prev, .File_Next, .File_Prev, .Diff_Here:
	}
	// The cursor stays on a shown line: a closed fold's first line.
	if shown := fold_shown_line(d, line_of(d, app.view.cursor)); shown != line_of(d, app.view.cursor) {
		app.view.cursor = offset_at_col(d, shown, app.view.want_col)
	}
	ensure_visible(app, false)
}

// The folds of `old` on the text of `new` (a change on disk).
fold_carry :: proc(old, new: ^Document, df: Text_Diff) {
	if len(old.folds) == 0 || new.binary {
		return
	}
	for f in old.folds {
		a := line_of(new, map_offset(old, new, df, line_start(old, min(f[0], line_count(old) - 1))))
		b := line_of(new, map_offset(old, new, df, line_start(old, min(f[1], line_count(old) - 1))))
		if b > a {
			append(&new.folds, [2]int{a, b})
		}
	}
	fold_changed(new)
}

// A one-line summary for tests and diagnostics: the closed folds as "first-last".
fold_summary :: proc(d: ^Document) -> string {
	out := make([dynamic]string, context.temp_allocator)
	for f in d.folds {
		append(&out, fmt.tprintf("%d-%d", f[0] + 1, f[1] + 1))
	}
	return fmt.tprint(out[:])
}
