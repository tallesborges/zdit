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
//
// The command palette (Cmd-P) is the same list with `run` set: only the commands of the
// view it was opened from (the table's chords and Cmd / Ctrl-Shift shortcuts there, one
// row for keys that do the same thing), and Enter or a click runs the selected one in
// that view, as its keys would. Esc closes it; the view is as it was.

Keys_Screen :: struct {
	open:   bool,
	run:    bool, // the command palette (Cmd-P)
	ctx:    Key_Context, // the view it was opened from
	target: Key_Target, // its selected row then: the view's part lists the keys for it
	query:  [dynamic]u8,
	rows:   [dynamic]Key_Row,
	here:   int, // keys of `ctx` (heading rows not counted)
	others: int, // keys of other views
	split:  int, // the first row of the other views' part (len(rows) when none)
	sel:    int, // never a heading row while there are keys
	scroll: int,
	// The palette's last close, for the app (palette_take): the command picked, whether
	// the app runs it (navcore cannot: Cmd-W, Cmd-Q, ...), or Esc.
	chosen:    Key_Action,
	app_only:  bool,
	cancelled: bool,
}

Key_Row :: struct {
	binding: i32, // index into BINDINGS; -1 for a group heading
	group:   Key_Group,
	here:    bool, // a key (or heading) of the view the list was opened from
}

keys_open :: proc(app: ^App) {
	screen_open(app, false)
}

// Opens the command palette over the view (Cmd-P).
palette_open :: proc(app: ^App) {
	screen_open(app, true)
}

@(private = "file")
screen_open :: proc(app: ^App, run: bool) {
	ks := &app.keys
	if ks.open {
		return
	}
	prefix_clear(app)
	ks.ctx = key_context(app)
	ks.target = key_target(app, ks.ctx)
	ks.open = true
	ks.run = run
	clear(&ks.query)
	keys_refilter(app)
}

keys_close :: proc(app: ^App) {
	app.keys.open = false
}

// What the last palette close left for the app: a command navcore does not run itself
// (app_only), the command picked, or Esc (cancelled). Read once.
palette_take :: proc(app: ^App) -> (act: Key_Action, app_only, cancelled: bool) {
	ks := &app.keys
	act, app_only, cancelled = ks.chosen, ks.app_only, ks.cancelled
	ks.chosen, ks.app_only, ks.cancelled = .None, false, false
	return
}

// Whether the palette lists `b`: a command (a chord or a shortcut) of the view. Not the
// palette itself, and not Space ? (Cmd-/ is the same list of keys).
@(private)
palette_lists :: proc(b: ^Binding, ctx: Key_Context) -> bool {
	return b.act != .None && b.act != .Palette_Toggle && b.act != .Keys_Open && ctx in b.ctx
}

// The bindings of the view that are the same command as BINDINGS[i] (its group and what
// it does), into `out`, in table order.
@(private = "file")
palette_same :: proc(i: int, ctx: Key_Context, out: ^[dynamic]int) {
	clear(out)
	for &b, j in BINDINGS {
		if palette_lists(&b, ctx) && b.group == BINDINGS[i].group && b.does == BINDINGS[i].does {
			append(out, j)
		}
	}
}

@(private = "file")
has_global_key :: proc(b: ^Binding) -> bool {
	for k in b.keys {
		if is_global_spec(k) {
			return true
		}
	}
	return false
}

// The keys of a palette row: the shortcuts first, then the chords ("Cmd-0,
// Ctrl-Shift-G").
palette_keys :: proc(app: ^App, row: Key_Row, allocator := context.temp_allocator) -> string {
	same := make([dynamic]int, context.temp_allocator)
	palette_same(int(row.binding), app.keys.ctx, &same)
	parts := make([dynamic]string, context.temp_allocator)
	for pass in 0 ..< 2 {
		for j in same {
			if has_global_key(&BINDINGS[j]) == (pass == 0) {
				append(&parts, binding_keys(&BINDINGS[j]))
			}
		}
	}
	return strings.join(parts[:], ", ", allocator)
}

// The palette's rows: one per command of the view, its row on the binding that runs it
// (a shortcut when there is one: it needs no count or prefix).
@(private = "file")
palette_refilter :: proc(app: ^App, words: []string) {
	ks := &app.keys
	part := make([dynamic]int, context.temp_allocator)
	same := make([dynamic]int, context.temp_allocator)
	for &b, i in BINDINGS {
		if !palette_lists(&b, ks.ctx) {
			continue
		}
		palette_same(i, ks.ctx, &same)
		pick := same[0]
		for j in same {
			if has_global_key(&BINDINGS[j]) {
				pick = j
				break
			}
		}
		if pick != i {
			continue
		}
		hay := make([dynamic]string, context.temp_allocator)
		for j in same {
			append(&hay, keys_haystack(j))
		}
		joined := strings.join(hay[:], " ", context.temp_allocator)
		ok := true
		for w in words {
			ok = ok && strings.contains(joined, w)
		}
		if ok {
			append(&part, i)
		}
	}
	key_sheet_sort(part[:])
	group := Key_Group.Unset
	for i in part {
		if g := BINDINGS[i].group; g != group {
			group = g
			append(&ks.rows, Key_Row{binding = -1, group = g, here = true})
		}
		append(&ks.rows, Key_Row{binding = i32(i), group = group, here = true})
	}
	ks.here, ks.others = len(part), 0
	ks.split = len(ks.rows)
}

// The row Enter runs at first: the first command whose text starts with the query, else
// has it, else the first row. Words match anywhere (keys, groups, other names), so this
// puts "quit" on Quit and not on the first tab command.
@(private = "file")
palette_best :: proc(app: ^App) -> int {
	ks := &app.keys
	q := strings.to_lower(strings.trim_space(string(ks.query[:])), context.temp_allocator)
	if len(q) == 0 {
		return 0
	}
	for pass in 0 ..< 2 {
		for row, i in ks.rows {
			if row.binding < 0 {
				continue
			}
			does := strings.to_lower(BINDINGS[row.binding].does, context.temp_allocator)
			if (pass == 0 && strings.has_prefix(does, q)) || (pass == 1 && strings.contains(does, q)) {
				return i
			}
		}
	}
	return 0
}

// A key in the palette. It closes with Esc, or with Enter on a command: that command is
// returned (picked), and handle_event runs it in the view.
@(private)
palette_event :: proc(app: ^App, ev: Event) -> (act: Key_Action, picked: bool) {
	ks := &app.keys
	if k, is_key := ev.(Key); is_key {
		#partial switch k {
		case .Escape:
			keys_close(app)
			ks.cancelled = true
			return .None, false
		case .Enter:
			if ks.sel < len(ks.rows) && ks.rows[ks.sel].binding >= 0 {
				act = BINDINGS[ks.rows[ks.sel].binding].act
				keys_close(app)
				ks.chosen = act
				return act, true
			}
			return .None, false
		}
	}
	keys_event(app, ev)
	return .None, false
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
	if ks.run {
		palette_refilter(app, words)
		ks.sel = palette_best(app)
		ks.scroll = 0
		keys_move(app, 0)
		return
	}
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
			if here && ks.ctx in b.ctx && !binding_for(&b, ks.target) {
				continue // a line for another row of this view
			}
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
