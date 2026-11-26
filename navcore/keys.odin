package navcore

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"

// The Cmd-/ list (also Space ? where Space is a prefix): every key in BINDINGS, the
// view's own keys first, each part under its group headings (Move, Search, ...) in the
// order of the Space overview. Typing filters by the keys, what they do, other names,
// group names, and view names; Space is a letter here. It is drawn over the view and takes the keyboard while
// open; the view keeps its state, so Esc returns to it as it was (its input, selection,
// and preview). Showing the keys only: Enter does not run them.

Keys_Screen :: struct {
	open:   bool,
	ctx:    Key_Context, // the view it was opened from
	query:  [dynamic]u8,
	rows:   [dynamic]Key_Row,
	here:   int, // keys of `ctx` (heading rows not counted)
	others: int, // keys of other views
	split:  int, // the first row of the other views' part (len(rows) when none)
	sel:    int, // never a heading row while there are keys
	scroll: int,
}

Key_Row :: struct {
	binding: i32, // index into BINDINGS; -1 for a group heading
	group:   Key_Group,
	here:    bool, // a key (or heading) of the view the list was opened from
}

keys_open :: proc(app: ^App) {
	ks := &app.keys
	if ks.open {
		return
	}
	prefix_clear(app)
	ks.ctx = key_context(app)
	ks.open = true
	clear(&ks.query)
	keys_refilter(app)
}

keys_close :: proc(app: ^App) {
	app.keys.open = false
}

keys_toggle :: proc(app: ^App) {
	if app.keys.open {
		keys_close(app)
	} else {
		keys_open(app)
	}
}

@(private)
keys_destroy :: proc(ks: ^Keys_Screen) {
	delete(ks.query)
	delete(ks.rows)
}

// What each binding is found by, lowercase: its keys, what it does, its other names,
// and its views. Made on first use and kept (the table does not change).
@(private)
key_haystacks: [len(BINDINGS)]string

@(private)
keys_haystack :: proc(i: int) -> string {
	if len(key_haystacks[i]) == 0 {
		b := &BINDINGS[i]
		joined := strings.join({binding_keys(b), strings.join(b.keys, " ", context.temp_allocator), b.does, b.also, KEY_GROUP_NAMES[b.group], KEY_GROUP_ALSO[b.group], binding_where(b)}, " ", context.temp_allocator)
		key_haystacks[i] = strings.to_lower(joined, runtime.heap_allocator())
	}
	return key_haystacks[i]
}

// Rebuilds the rows for the query: each word of it must appear (any case) in the keys,
// what they do, their other names, their group, or their views. A heading row starts
// each group of each part.
@(private)
keys_refilter :: proc(app: ^App) {
	ks := &app.keys
	clear(&ks.rows)
	words := strings.fields(strings.to_lower(string(ks.query[:]), context.temp_allocator), context.temp_allocator)
	matches :: proc(i: int, words: []string) -> bool {
		hay := keys_haystack(i)
		for w in words {
			if !strings.contains(hay, w) {
				return false
			}
		}
		return true
	}
	ks.here, ks.others = 0, 0
	part := make([dynamic]int, context.temp_allocator)
	for pass in 0 ..< 2 {
		here := pass == 0
		if !here {
			ks.split = len(ks.rows)
		}
		clear(&part)
		for &b, i in BINDINGS {
			if (ks.ctx in b.ctx) == here && matches(i, words) {
				append(&part, i)
			}
		}
		key_sheet_sort(part[:])
		group := Key_Group.Unset
		for i in part {
			if g := BINDINGS[i].group; g != group {
				group = g
				append(&ks.rows, Key_Row{binding = -1, group = g, here = here})
			}
			append(&ks.rows, Key_Row{binding = i32(i), group = group, here = here})
		}
		if here {
			ks.here = len(part)
		} else {
			ks.others = len(part)
		}
	}
	ks.sel = 0
	ks.scroll = 0
	keys_move(app, 0)
}

// Moves the selection by `delta` rows, stepping over heading rows (in the direction of
// the move; 0 means down). The heading above the selection stays in view when it fits.
@(private)
keys_move :: proc(app: ^App, delta: int) {
	ks := &app.keys
	if len(ks.rows) == 0 {
		return
	}
	target := clamp(ks.sel + delta, 0, len(ks.rows) - 1)
	step := -1 if delta < 0 else 1
	sel := target
	for sel >= 0 && sel < len(ks.rows) && ks.rows[sel].binding < 0 {
		sel += step
	}
	if sel < 0 || sel >= len(ks.rows) {
		// Past the first or last key: the nearest key the other way (PgUp near the
		// top goes to the first key).
		sel = target
		for sel >= 0 && sel < len(ks.rows) && ks.rows[sel].binding < 0 {
			sel -= step
		}
		if sel < 0 || sel >= len(ks.rows) {
			return // only headings: nothing matches
		}
	}
	ks.sel = sel
	top := sel
	if top > 0 && ks.rows[top - 1].binding < 0 {
		top -= 1 // its heading
	}
	if top < ks.scroll {
		ks.scroll = top
	} else if sel >= ks.scroll + app.picker_rows {
		ks.scroll = sel - app.picker_rows + 1
	}
}

@(private)
keys_event :: proc(app: ^App, ev: Event) {
	ks := &app.keys
	switch e in ev {
	case rune:
		if e >= 32 && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&ks.query, ..buf[:n])
			keys_refilter(app)
		}
	case Key:
		#partial switch e {
		case .Escape, .Enter:
			keys_close(app)
		case .Backspace:
			if len(ks.query) > 0 {
				pop_rune(&ks.query)
				keys_refilter(app)
			}
		case .Up, .Ctrl_P:
			keys_move(app, -1)
		case .Down, .Ctrl_N:
			keys_move(app, 1)
		case .Page_Up:
			keys_move(app, -app.picker_rows)
		case .Page_Down:
			keys_move(app, app.picker_rows)
		}
	}
}
