package navcore

import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

// Shortcuts from the Vim / Zed audit: reversible jump history (Ctrl-O / Ctrl-I),
// `*` / `#` whole-word search, and the Zed panel keys (Cmd-Shift-E, Cmd-W).

// ---------------------------------------------------------------- jump history
// app.jumps is a list with a position, like browser history. app.jump_pos == len means
// "at the newest place" (not stored). A new jump drops the entries after the position,
// so Ctrl-I only ever retraces the latest path.

@(private)
same_place :: proc(app: ^App, j: Jump) -> bool {
	return j.doc == app.doc && j.view.cursor == app.view.cursor
}

// Shows a stored place. A file that changed on disk is re-read first; reload_doc also
// maps the views stored for it, so the entry is read again afterwards.
@(private)
jump_go :: proc(app: ^App, i: int) {
	if d := app.jumps[i].doc; d.stale {
		reload_doc(app, d)
	}
	j := app.jumps[i]
	app.jump_pos = i
	switch_doc(app, j.doc, j.view)
	ensure_visible(app, false)
}

jump_forward :: proc(app: ^App) {
	n := len(app.jumps)
	if app.jump_pos >= n - 1 {
		set_message(app, "at the newest jump")
		return
	}
	if app.doc != nil && app.jumps[app.jump_pos].doc == app.doc {
		app.jumps[app.jump_pos] = Jump{app.doc, app.view} // Ctrl-O returns here exactly
	}
	i := app.jump_pos + 1
	for i < n - 1 && same_place(app, app.jumps[i]) {
		i += 1
	}
	jump_go(app, i)
}

// ---------------------------------------------------------------- * and #

// Letters, digits, and '_' (any script), as Vim's keyword characters for UTF-8 text.
is_word_rune :: proc(r: rune) -> bool {
	return r == '_' || unicode.is_letter(r) || unicode.is_digit(r)
}

// Whether text[start:start+n] is a whole word: no word character right before or after.
is_word_match :: proc(text: []u8, start, n: int) -> bool {
	if start > 0 {
		r, _ := utf8.decode_last_rune(text[:start])
		if is_word_rune(r) {
			return false
		}
	}
	if start + n < len(text) {
		r, _ := utf8.decode_rune(text[start + n:])
		if is_word_rune(r) {
			return false
		}
	}
	return true
}

// The word under the cursor, or the first word after it on the same line (as Vim's `*`).
word_at :: proc(d: ^Document, pos: int) -> (start, end: int, ok: bool) {
	if d.binary || len(d.text) == 0 {
		return
	}
	line := line_of(d, pos)
	ls, le := line_start(d, line), line_end(d, line)
	p := clamp(pos, ls, le)
	for p < le {
		r, w := utf8.decode_rune(d.text[p:le])
		if is_word_rune(r) {
			break
		}
		p += max(w, 1)
	}
	if p >= le {
		return
	}
	start = p
	for start > ls {
		r, w := utf8.decode_last_rune(d.text[ls:start])
		if !is_word_rune(r) {
			break
		}
		start -= max(w, 1)
	}
	end = p
	for end < le {
		r, w := utf8.decode_rune(d.text[end:le])
		if !is_word_rune(r) {
			break
		}
		end += max(w, 1)
	}
	return start, end, true
}

// Finds `pat` as a whole word after (or before) `from`, wrapping around the text.
find_word :: proc(text: []u8, pat: string, from: int, forward: bool) -> (pos: int, wrapped: bool, found: bool) {
	s := string(text)
	n := len(pat)
	if n == 0 || n > len(s) {
		return
	}
	// Whole-word occurrences in s[lo:hi], first or last.
	scan :: proc(text: []u8, s, pat: string, lo, hi: int, last: bool) -> (int, bool) {
		result := -1
		off := lo
		for off < hi {
			i := strings.index(s[off:hi], pat)
			if i < 0 {
				break
			}
			at := off + i
			if is_word_match(text, at, len(pat)) {
				if !last {
					return at, true
				}
				result = at
			}
			off = at + 1
		}
		return result, result >= 0
	}
	if forward {
		if p, ok := scan(text, s, pat, min(from + 1, len(s)), len(s), false); ok {
			return p, false, true
		}
		if p, ok := scan(text, s, pat, 0, min(from + n, len(s)), false); ok {
			return p, true, true
		}
	} else {
		if p, ok := scan(text, s, pat, 0, min(from + n - 1, len(s)), true); ok && p < from {
			return p, false, true
		}
		if p, ok := scan(text, s, pat, 0, len(s), true); ok {
			return p, true, true
		}
	}
	return
}

// `*` (forward) and `#` (backward): search for the word under the cursor as a whole
// word. n and N then repeat that search.
@(private)
search_word_under_cursor :: proc(app: ^App, forward: bool) {
	d := app.doc
	start, end, ok := word_at(d, app.view.cursor)
	if !ok {
		set_message(app, "no word under the cursor")
		return
	}
	delete(app.last_search)
	app.last_search = strings.clone(string(d.text[start:end]))
	app.search_word = true
	// Search from the word's start, so `*` finds the next occurrence, `#` the previous.
	app.view.cursor = start
	search_next(app, forward)
}

// ---------------------------------------------------------------- Zed panel keys

// Key.Files (Space f from the Cmd-P palette): opens the file picker, or closes it when it
// is open.
toggle_picker :: proc(app: ^App) {
	if app.mode == .Picker {
		picker_event(app, Key.Escape)
	} else {
		open_picker(app)
	}
}

// Cmd-Shift-E: shows the current file in the tree; from the tree it goes back to the code
// (Zed: pane::RevealInProjectPanel in the editor, project_panel::ToggleFocus in the panel).
reveal_toggle :: proc(app: ^App) {
	if app.mode == .Tree && app.doc != nil {
		app.mode = .Normal
		return
	}
	reveal_in_tree(app)
}

// Cmd-W: closes the focused panel (file picker, project search, Git changes, or the `/`
// input) the way Esc does. Returns false when no panel has focus, so the caller can close
// the window instead.
close_panel :: proc(app: ^App) -> bool {
	if app.projects.open {
		projects_close(app)
		return true
	}
	if app.keys.open {
		keys_close(app)
		return true
	}
	switch app.mode {
	case .Picker, .Grep, .Changes, .Search, .Symbols, .Locations, .Project_Symbols, .Project_Uses:
		handle_event(app, Key.Escape)
		return true
	case .Normal, .Tree:
	}
	return false
}
