package navcore

import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

// Two ways to look for a name in the folder tree (the left sidebar):
//
//   /  filter: the tree shows only the files and folders whose name contains the text,
//      with the folders above them, open. It looks at every listed path, also inside
//      closed folders. Ignored folders that were never opened are not read. The
//      folders the user opened or closed stay as they were: Esc shows the tree as it
//      was, with the same selection and scroll.
//   f  find: the rows stay as they are; the selection moves to a shown row whose name
//      contains the text.
//
// Both start with a typing step: every letter goes into the text (j, n, and Space
// too), Down / Up (Ctrl-N / Ctrl-P) move, and Enter ends the typing. Then the filter
// is browsed with j / k (Enter or l opens the file, or shows the folder in the whole
// tree; / edits the text), and the find goes on with n / N (Enter opens a file; the
// other tree keys work as usual). Esc cancels either one, in both steps. Names match
// without ASCII case. Leaving the tree ends them: the filter as Esc does, the find
// where its selection is.

Tree_Query_Kind :: enum u8 {
	None,
	Filter,
	Find,
}

Tree_Query :: struct {
	kind:         Tree_Query_Kind,
	typing:       bool, // the text has the keyboard
	text:         [dynamic]u8, // as typed
	lower:        [dynamic]u8, // ASCII lowercase: matched against Tree_Node.lname
	saved_path:   string, // owned: the selected path when it started
	saved_sel:    int,
	saved_scroll: int,
}

@(private)
tree_query_free :: proc(q: ^Tree_Query) {
	delete(q.text)
	delete(q.lower)
	delete(q.saved_path)
	q^ = {}
}

// Whether the tree shows filtered rows (a filter with text).
tree_filtering :: proc(t: ^Tree) -> bool {
	return t.q.kind == .Filter && len(t.q.lower) > 0
}

// Where the name of `n` contains the text of the filter or find, in bytes of n.name.
tree_name_match :: proc(t: ^Tree, n: ^Tree_Node) -> (lo, hi: int, ok: bool) {
	if t.q.kind == .None || len(t.q.lower) == 0 {
		return
	}
	i := strings.index(n.lname, string(t.q.lower[:]))
	if i < 0 || len(n.lname) != len(n.name) {
		return
	}
	return i, i + len(t.q.lower), true
}

// Whether row `i` shows an open folder: an expanded one, or in a filter, a folder above
// a match.
tree_row_open :: proc(t: ^Tree, i: int) -> bool {
	if i < 0 || i >= len(t.rows) {
		return false
	}
	n := &t.nodes[t.rows[i]]
	if !n.is_dir {
		return false
	}
	if tree_filtering(t) {
		return i + 1 < len(t.rows) && t.nodes[t.rows[i + 1]].parent == t.rows[i]
	}
	return t.expanded[n.path]
}

// The filtered rows: every node whose name matches, and the folders above it.
@(private)
tree_add_filtered :: proc(t: ^Tree) {
	keep := make([]bool, len(t.nodes), context.temp_allocator)
	for i in 1 ..< len(t.nodes) {
		if keep[i] {
			continue
		}
		if _, _, ok := tree_name_match(t, &t.nodes[i]); !ok {
			continue
		}
		for p := i32(i); p > 0 && !keep[p]; p = t.nodes[p].parent {
			keep[p] = true
		}
	}
	stack := make([dynamic]i32, context.temp_allocator)
	append(&stack, 0)
	for len(stack) > 0 {
		idx := pop(&stack)
		if idx != 0 {
			append(&t.rows, idx)
		}
		kids := t.nodes[idx].kids
		for k := len(kids) - 1; k >= 0; k -= 1 {
			if keep[kids[k]] {
				append(&stack, kids[k])
			}
		}
	}
}

// What the tree header shows while a filter or find runs: its label and how many
// names match (filter: all of them; find: the shown rows).
tree_query_info :: proc(app: ^App) -> (label, info: string, ok: bool) {
	t := &app.tree
	if t.q.kind == .None {
		return
	}
	text := string(t.q.text[:])
	label = fmt.tprintf("%s %q", "filter" if t.q.kind == .Filter else "find", text)
	n := len(tree_matches(t))
	switch {
	case len(text) == 0:
		info = "type a name"
	case n == 0:
		info = "no match"
	case t.q.kind == .Find:
		info = fmt.tprintf("%d/%d", tree_match_index(t) + 1, n) if tree_match_index(t) >= 0 else fmt.tprintf("%d shown", n)
	case:
		info = fmt.tprintf("%d %s", n, "match" if n == 1 else "matches")
	}
	return label, info, true
}

// The rows whose name matches (temp allocator).
@(private)
tree_matches :: proc(t: ^Tree) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	if len(t.q.lower) == 0 {
		return nil
	}
	for r, i in t.rows {
		if _, _, ok := tree_name_match(t, &t.nodes[r]); ok {
			append(&out, i)
		}
	}
	return out[:]
}

// The position of the selected row among the matches, or -1.
@(private)
tree_match_index :: proc(t: ^Tree) -> int {
	for m, i in tree_matches(t) {
		if m == t.sel {
			return i
		}
	}
	return -1
}

// `/` or `f` in the tree: starts typing the text.
@(private)
tree_query_start :: proc(app: ^App, kind: Tree_Query_Kind) {
	t := &app.tree
	tree_query_end(t)
	t.q.kind = kind
	t.q.typing = true
	t.q.saved_path = strings.clone(tree_selected_path(t))
	t.q.saved_sel = t.sel
	t.q.saved_scroll = t.scroll
	if kind == .Filter {
		set_message(app, "filter: type a name; Enter ends the typing, Esc shows the whole tree")
	} else {
		set_message(app, "find: type a name; Enter ends the typing, then n / N go on, Esc goes back")
	}
}

// Ends the filter or find, leaving the selection where it is.
@(private)
tree_query_end :: proc(t: ^Tree) {
	if t.q.kind == .None {
		return
	}
	was := tree_filtering(t)
	q := t.q
	t.q = {}
	t.q.text, t.q.lower = q.text, q.lower // the buffers are kept
	clear(&t.q.text)
	clear(&t.q.lower)
	delete(q.saved_path)
	if was {
		tree_refresh(t)
	}
}

// Esc: ends it, with the selection and scroll from before.
@(private)
tree_query_cancel :: proc(app: ^App) {
	t := &app.tree
	kind := t.q.kind
	path := strings.clone(t.q.saved_path, context.temp_allocator)
	sel, scroll := t.q.saved_sel, t.q.saved_scroll
	tree_query_end(t)
	tree_restore_place(t, path, sel, scroll, app.tree_rows)
	set_message(app, "filter off: the whole tree" if kind == .Filter else "find cancelled")
}

@(private)
tree_restore_place :: proc(t: ^Tree, path: string, sel, scroll, visible_rows: int) {
	if len(path) == 0 || !tree_select_path(t, path) {
		t.sel = clamp(sel, 0, max(len(t.rows) - 1, 0))
	}
	t.scroll = clamp(scroll, 0, max(len(t.rows) - max(visible_rows, 1), 0))
	tree_scroll_to_sel(t, visible_rows)
}

// Called after each event and frame: leaving the tree ends a filter (as Esc) or a
// find (where it is).
@(private)
tree_query_check :: proc(app: ^App) {
	t := &app.tree
	if t.q.kind == .None || app.mode == .Tree {
		return
	}
	if t.q.kind == .Filter {
		path := strings.clone(t.q.saved_path, context.temp_allocator)
		sel, scroll := t.q.saved_sel, t.q.saved_scroll
		tree_query_end(t)
		tree_restore_place(t, path, sel, scroll, app.tree_rows)
	} else {
		tree_query_end(t)
	}
}

// Keys while the text has the keyboard.
@(private)
tree_query_input :: proc(app: ^App, ev: Event) {
	t := &app.tree
	q := &t.q
	switch e in ev {
	case rune:
		if e >= 32 {
			buf, n := utf8.encode_rune(e)
			append(&q.text, ..buf[:n])
			tree_query_changed(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			tree_query_cancel(app)
		case .Backspace:
			if len(q.text) == 0 {
				tree_query_cancel(app)
			} else {
				pop_rune(&q.text)
				tree_query_changed(app)
			}
		case .Enter:
			tree_query_enter(app)
		case .Down, .Ctrl_N:
			tree_query_step(app, true)
		case .Up, .Ctrl_P:
			tree_query_step(app, false)
		}
	}
}

// Down / Up while typing: the next row of the filter, or the next match of the find.
@(private)
tree_query_step :: proc(app: ^App, fwd: bool) {
	t := &app.tree
	if t.q.kind == .Filter {
		tree_move(t, 1 if fwd else -1, app.tree_rows)
		return
	}
	tree_find_step(app, fwd, false)
}

@(private)
tree_query_changed :: proc(app: ^App) {
	t := &app.tree
	q := &t.q
	clear(&q.lower)
	for c in q.text {
		append(&q.lower, lower_byte(c))
	}
	text := string(q.text[:])
	if q.kind == .Find {
		// From the row where f was typed, that row included.
		start := q.saved_sel
		if len(q.saved_path) > 0 {
			for r, i in t.rows {
				if t.nodes[r].path == q.saved_path {
					start = i
					break
				}
			}
		}
		t.sel = clamp(start, 0, max(len(t.rows) - 1, 0))
		if len(text) == 0 {
			t.scroll = clamp(q.saved_scroll, 0, max(len(t.rows) - max(app.tree_rows, 1), 0))
			set_message(app, "find: type a name")
			return
		}
		if !tree_find_step(app, true, true) {
			t.scroll = clamp(q.saved_scroll, 0, max(len(t.rows) - max(app.tree_rows, 1), 0))
			tree_scroll_to_sel(t, app.tree_rows)
		}
		return
	}
	keep := strings.clone(tree_selected_path(t), context.temp_allocator)
	tree_refresh(t)
	if len(text) == 0 {
		tree_restore_place(t, q.saved_path, q.saved_sel, q.saved_scroll, app.tree_rows)
		set_message(app, "filter: type a name")
		return
	}
	// The selection stays on a match; else the first match.
	sel := -1
	for r, i in t.rows {
		if t.nodes[r].path == keep {
			if _, _, ok := tree_name_match(t, &t.nodes[r]); ok {
				sel = i
			}
			break
		}
	}
	matches := tree_matches(t)
	if sel < 0 && len(matches) > 0 {
		sel = matches[0]
	}
	t.sel = max(sel, 0)
	t.scroll = 0
	tree_scroll_to_sel(t, app.tree_rows)
	if len(matches) == 0 {
		set_message(app, "filter %q: no file or folder name contains it", text)
	} else {
		set_message(app, "filter %q: %d %s", text, len(matches), "match" if len(matches) == 1 else "matches")
	}
}

// Enter while typing: the typing ends. With no text the filter or find ends; a find
// with no match ends too. A filter with no match keeps the keyboard.
@(private)
tree_query_enter :: proc(app: ^App) {
	t := &app.tree
	q := &t.q
	text := string(q.text[:])
	if len(text) == 0 {
		tree_query_cancel(app)
		return
	}
	n := len(tree_matches(t))
	if q.kind == .Filter {
		if n == 0 {
			set_message(app, "filter %q: no match; change the text, or Esc", text)
			return
		}
		q.typing = false
		set_message(app, "filter %q: %d %s. j / k move, Enter opens, / edits, Esc: whole tree", text, n, "match" if n == 1 else "matches")
		return
	}
	if n == 0 {
		msg := fmt.tprintf("find %q: no shown name contains it (/ filters all files)", text)
		tree_query_cancel(app)
		set_message(app, "%s", msg)
		return
	}
	q.typing = false
	set_message(app, "find %q: %d/%d. n / N next / previous, Enter opens, Esc goes back", text, tree_match_index(t) + 1, n)
}

// The next (or previous) shown row whose name matches, from the selection (`here`:
// the selected row counts). Wraps. Returns false when no row matches.
@(private)
tree_find_step :: proc(app: ^App, fwd, here: bool) -> bool {
	t := &app.tree
	text := string(t.q.text[:])
	matches := tree_matches(t)
	if len(matches) == 0 {
		set_message(app, "find %q: no shown name contains it (/ filters all files)", text)
		return false
	}
	pick := -1
	wrapped := false
	if fwd {
		for m, i in matches {
			if m > t.sel || (here && m == t.sel) {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = 0, true
		}
	} else {
		for i := len(matches) - 1; i >= 0; i -= 1 {
			if matches[i] < t.sel || (here && matches[i] == t.sel) {
				pick = i
				break
			}
		}
		if pick < 0 {
			pick, wrapped = len(matches) - 1, true
		}
	}
	t.sel = matches[pick]
	tree_scroll_to_sel(t, app.tree_rows)
	set_message(app, "find %q: %d/%d %s%s", text, pick + 1, len(matches), t.nodes[t.rows[t.sel]].path, ", wrapped" if wrapped else "")
	return true
}

// Keys of a find after the typing, before the usual tree keys. Returns true when used.
@(private)
tree_find_key :: proc(app: ^App, ev: Event) -> bool {
	t := &app.tree
	switch e in ev {
	case rune:
		switch e {
		case 'n':
			tree_find_step(app, true, false)
			return true
		case 'N':
			tree_find_step(app, false, false)
			return true
		}
	case Key:
		#partial switch e {
		case .Escape:
			tree_query_cancel(app)
			return true
		case .Enter:
			if n := tree_selected(t); n != nil && !n.is_dir {
				tree_query_end(t) // the file opens; a folder opens or closes and the find goes on
			}
		}
	}
	return false
}

// Keys of a filter after the typing. Prefixes (g, Space) were handled before.
@(private)
tree_filter_key :: proc(app: ^App, ev: Event) {
	t := &app.tree
	page := max(app.tree_rows - 2, 1)
	switch e in ev {
	case rune:
		switch e {
		case 'j':
			tree_move(t, 1, app.tree_rows)
		case 'k':
			tree_move(t, -1, app.tree_rows)
		case 'G':
			tree_move(t, len(t.rows), app.tree_rows)
		case 'h':
			tree_filter_parent(app)
		case 'l':
			tree_filter_open(app, t.sel)
		case '/':
			t.q.typing = true
			set_message(app, "filter: edit the name; Enter ends the typing")
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		}
	case Key:
		#partial switch e {
		case .Escape:
			tree_query_cancel(app)
		case .Enter, .Right:
			tree_filter_open(app, t.sel)
		case .Left:
			tree_filter_parent(app)
		case .Down:
			tree_move(t, 1, app.tree_rows)
		case .Up:
			tree_move(t, -1, app.tree_rows)
		case .Page_Down, .Ctrl_D:
			tree_move(t, page, app.tree_rows)
		case .Page_Up, .Ctrl_U:
			tree_move(t, -page, app.tree_rows)
		}
	}
}

// h in a filter: the folder above the selected row.
@(private)
tree_filter_parent :: proc(app: ^App) {
	t := &app.tree
	n := tree_selected(t)
	if n == nil || n.parent <= 0 {
		return
	}
	for r, i in t.rows {
		if r == n.parent {
			t.sel = i
			tree_scroll_to_sel(t, app.tree_rows)
			return
		}
	}
}

// Enter, l, or a click on row `row` of a filter: the filter ends and the whole tree
// shows that row, its folders open; a file opens in the code, a folder opens.
@(private)
tree_filter_open :: proc(app: ^App, row: int) {
	t := &app.tree
	if row < 0 || row >= len(t.rows) {
		return
	}
	n := t.nodes[t.rows[row]]
	path := strings.clone(n.path, context.temp_allocator)
	dirs := make([dynamic]string, context.temp_allocator)
	for p := n.parent; p > 0; p = t.nodes[p].parent {
		append(&dirs, strings.clone(t.nodes[p].path, context.temp_allocator))
	}
	tree_query_end(t)
	for d in dirs {
		tree_expand(t, d)
	}
	if n.is_dir {
		tree_expand(t, path)
	}
	if n.is_dir && n.lazy {
		tree_build(t, t.snap) // an ignored folder: read it from disk, as a click does
	} else {
		tree_refresh(t)
	}
	tree_select_path(t, path)
	t.scroll = max(0, t.sel - max(app.tree_rows, 1) / 3)
	tree_scroll_to_sel(t, app.tree_rows)
	if n.is_dir {
		set_message(app, "%s: shown open in the whole tree", path)
		return
	}
	if open_path(app, path) {
		app.mode = .Normal
	}
}
