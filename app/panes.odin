package main

import nav "../navcore"

// The window's panes for the leader (terminal_leader.odin): the folder tree, the code,
// the Git sidebar, the chat pane, and each group of the terminal panel, with the rects
// they take (device pixels; the terminal below the navigator). Ctrl-B h / j / k / l
// gives the keyboard to the pane at that side, as zmux does; Ctrl-B p to the pane that
// had it before (after Enter on a file reference in the chat: back to the chat). The
// chat gets the keyboard as it was left: the message or the transcript, with its
// cursor and scroll. Ctrl-B H / J / K / L moves the focused pane's divider at that side
// so the pane grows that way (zmux's resize), and only dividers the window shows: the
// tree's edge, the Git sidebar's and the chat's left edges, and the terminal's top. The
// tree and the chat, at the window's edges, move their one edge either way.

Pane_Kind :: enum u8 {
	None,
	Tree,
	Code,
	Sidebar,
	Chat,
	Term,
}

Pane_Id :: struct {
	kind:  Pane_Kind,
	group: int, // the terminal's group
}

Pane_Dir :: enum u8 {
	Left,
	Down,
	Up,
	Right,
}

RESIZE_CELLS :: 4 // a side pane grows or shrinks by this many cells a step
RESIZE_TERM_PT :: 40 // the terminal, by this many points (zmux's step)

// The pane with the keyboard.
pane_current :: proc(st: ^State) -> Pane_Id {
	t := &st.term
	switch {
	case t.keys && t.shown && t.ngroups > 0:
		return {.Term, t.focus}
	case st.app.chat.keys && st.app.chat.shown:
		return {.Chat, 0}
	case st.app.mode == .Tree:
		return {.Tree, 0}
	case st.app.mode == .Changes:
		return {.Sidebar, 0}
	}
	return {.Code, 0}
}

// The panes shown and their rects (temp allocator).
pane_rects :: proc(st: ^State) -> (ids: []Pane_Id, rects: [][4]int) {
	l := st.layout
	ids_d := make([dynamic]Pane_Id, context.temp_allocator)
	rects_d := make([dynamic][4]int, context.temp_allocator)
	add :: proc(ids: ^[dynamic]Pane_Id, rects: ^[dynamic][4]int, id: Pane_Id, r: [4]int) {
		if r[2] > 0 && r[3] > 0 {
			append(ids, id)
			append(rects, r)
		}
	}
	top := l.text_h
	if l.side_w > 0 {
		add(&ids_d, &rects_d, {.Tree, 0}, {0, 0, l.side_w, top})
	}
	right := l.code_r
	if l.pane[2] > 0 {
		right = min(right, l.pane[0])
	}
	if l.chat[2] > 0 {
		right = min(right, l.chat[0])
	}
	add(&ids_d, &rects_d, {.Code, 0}, {l.code_x, 0, right - l.code_x, top})
	if l.pane[2] > 0 {
		add(&ids_d, &rects_d, {.Sidebar, 0}, {l.pane[0], 0, l.pane[2], top})
	}
	if l.chat[2] > 0 {
		add(&ids_d, &rects_d, {.Chat, 0}, {l.chat[0], 0, l.chat[2], top})
	}
	t := &st.term
	if t.shown && t.ngroups > 0 {
		// Below the navigator, as wide as the window, the groups side by side.
		w := l.w if l.w > 0 else 1000 // no frame yet (tests): only the order matters
		for gi in 0 ..< t.ngroups {
			x0, x1 := w * gi / t.ngroups, w * (gi + 1) / t.ngroups
			add(&ids_d, &rects_d, {.Term, gi}, {x0, l.h, x1 - x0, max(l.h / 2, 100)})
		}
	}
	return ids_d[:], rects_d[:]
}

// The pane at side `dir` of `from`: the nearest one whose rect lies past that side and
// overlaps it across; among equals, the pane that had the keyboard before, else the
// one that overlaps most.
pane_neighbor :: proc(st: ^State, from: Pane_Id, dir: Pane_Dir) -> (Pane_Id, bool) {
	ids, rects := pane_rects(st)
	fi := -1
	for id, i in ids {
		if id == from {
			fi = i
		}
	}
	if fi < 0 {
		return {}, false
	}
	f := rects[fi]
	best, best_d, best_o := -1, max(int), -1
	for r, i in rects {
		if i == fi {
			continue
		}
		d, o := -1, 0
		switch dir {
		case .Right:
			d, o = r[0] - (f[0] + f[2]), overlap(r[1], r[3], f[1], f[3])
		case .Left:
			d, o = f[0] - (r[0] + r[2]), overlap(r[1], r[3], f[1], f[3])
		case .Down:
			d, o = r[1] - (f[1] + f[3]), overlap(r[0], r[2], f[0], f[2])
		case .Up:
			d, o = f[1] - (r[1] + r[3]), overlap(r[0], r[2], f[0], f[2])
		}
		if d < -2 || o <= 0 {
			continue
		}
		d = max(d, 0)
		prefer := ids[i] == st.pane_prev
		better := d < best_d || (d == best_d && (prefer || (best >= 0 && ids[best] != st.pane_prev && o > best_o)))
		if best < 0 || better {
			best, best_d, best_o = i, d, o
		}
	}
	if best < 0 {
		return {}, false
	}
	return ids[best], true
}

@(private = "file")
overlap :: proc(a, al, b, bl: int) -> int {
	return min(a + al, b + bl) - max(a, b)
}

// Whether `id` is shown.
pane_shown :: proc(st: ^State, id: Pane_Id) -> bool {
	ids, _ := pane_rects(st)
	for x in ids {
		if x == id {
			return true
		}
	}
	return false
}

// Gives `id` the keyboard. The chat comes back as it was left (the message or the
// transcript); a terminal group with its shown tab. An open list or panel of the code
// closes first; the code's Insert mode ends.
pane_focus :: proc(st: ^State, id: Pane_Id) -> bool {
	if !pane_shown(st, id) {
		return false
	}
	app := &st.app
	if app.edit.insert && id.kind != .Code {
		nav.insert_end(app)
	}
	if id.kind != .Chat && id.kind != .Term {
		for _ in 0 ..< 4 {
			if app.mode == .Normal || app.mode == .Tree || app.mode == .Changes || !nav.close_panel(app) {
				break
			}
		}
	}
	switch id.kind {
	case .None:
		return false
	case .Tree:
		terminal_keys(st, false)
		app.chat.keys = false
		app.mode = .Tree
	case .Code:
		terminal_keys(st, false)
		app.chat.keys = false
		app.mode = .Normal
	case .Sidebar:
		terminal_keys(st, false)
		app.chat.keys = false
		nav.focus_changes(app)
	case .Chat:
		chat_take_keys(st)
	case .Term:
		t := &st.term
		terminal_select(st, id.group, t.groups[id.group].active)
	}
	st.dirty = true
	pane_track(st)
	return true
}

// Remembers the pane that had the keyboard before the one that has it now (Ctrl-B p).
// Called after each key, click, and leader move.
pane_track :: proc(st: ^State) {
	cur := pane_current(st)
	if cur != st.pane_last {
		if st.pane_last.kind != .None {
			st.pane_prev = st.pane_last
		}
		st.pane_last = cur
	}
}

// Ctrl-B h / j / k / l.
pane_move :: proc(st: ^State, dir: Pane_Dir) {
	to, ok := pane_neighbor(st, pane_current(st), dir)
	if !ok || !pane_focus(st, to) {
		nav.set_message(&st.app, "no pane %s", PANE_DIR_NAMES[dir])
		st.dirty = true
	}
}

// Ctrl-B p: the pane that had the keyboard before.
pane_back :: proc(st: ^State) {
	if st.pane_prev.kind == .None || !pane_focus(st, st.pane_prev) {
		nav.set_message(&st.app, "no pane to go back to")
		st.dirty = true
	}
}

PANE_DIR_NAMES := [Pane_Dir]string {
	.Left  = "to the left",
	.Down  = "below",
	.Up    = "above",
	.Right = "to the right",
}

// Ctrl-B H / J / K / L: the focused pane's divider at that side moves one step so the
// pane grows that way. The tree and the chat have one edge each, at the window's middle
// side: there both keys move that edge, toward the key's side (in the tree H narrows it,
// in the chat L does). False (and said so) when it has no divider to move.
pane_resize :: proc(st: ^State, dir: Pane_Dir) -> bool {
	app := &st.app
	l := st.layout
	cur := pane_current(st)
	t := &st.term
	term := t.shown && t.ngroups > 0
	tree_cols := l.side_cols if l.side_w > 0 else 0
	step := RESIZE_CELLS
	tree :: proc(st: ^State, delta: int) {
		cw := max(st.r.gc.cell_w, 1)
		cols := st.app.tree_cols if st.app.tree_cols > 0 else st.layout.side_cols
		st.app.tree_cols = clamp(cols + delta, 12, max(12, st.px_w / cw - 30))
	}
	chat :: proc(st: ^State, delta, tree_cols: int) {
		cw := max(st.r.gc.cell_w, 1)
		cols := st.app.chat.cols if st.app.chat.cols > 0 else st.layout.chat[2] / cw
		st.app.chat.cols = nav.chat_drag_cols(st.px_w / cw, tree_cols, cols + delta)
	}
	sidebar :: proc(st: ^State, delta, tree_cols: int) {
		cw := max(st.r.gc.cell_w, 1)
		l := st.layout
		right := l.chat[0] if l.chat[2] > 0 else st.px_w
		cols := st.app.changes.cols if st.app.changes.cols > 0 else l.pane[2] / cw
		st.app.changes.cols = nav.changes_drag_cols(right / cw, tree_cols, cols + delta)
	}
	terminal :: proc(st: ^State, delta_pt: f64) {
		t := &st.term
		content_h := terminal_content_height(st)
		if content_h <= 0 {
			return
		}
		th := terminal_height(t.split, content_h) // points, within its limits
		t.split = terminal_height((th + delta_pt) / content_h, content_h) / content_h
		panes_layout(st)
	}
	did := true
	switch {
	case dir == .Down && cur.kind != .Term && term:
		terminal(st, -RESIZE_TERM_PT) // a pane above the terminal grows down
	case dir == .Up && cur.kind == .Term:
		terminal(st, RESIZE_TERM_PT)
	case cur.kind == .Tree && dir == .Right:
		tree(st, step)
	case cur.kind == .Tree && dir == .Left:
		tree(st, -step) // the tree's only edge is at its right: H narrows it
	case cur.kind == .Code && dir == .Left && l.side_w > 0:
		tree(st, -step)
	case cur.kind == .Code && dir == .Right && l.pane[2] > 0:
		sidebar(st, -step, tree_cols)
	case cur.kind == .Code && dir == .Right && l.chat[2] > 0:
		chat(st, -step, tree_cols)
	case cur.kind == .Sidebar && dir == .Left:
		sidebar(st, step, tree_cols)
	case cur.kind == .Sidebar && dir == .Right && l.chat[2] > 0:
		before := app.chat.cols
		chat(st, -step, tree_cols)
		if app.chat.cols != before {
			sidebar(st, step, tree_cols) // the shared edge moves right: the sidebar keeps its left edge
		}
	case cur.kind == .Chat && dir == .Left:
		chat(st, step, tree_cols)
	case cur.kind == .Chat && dir == .Right:
		chat(st, -step, tree_cols) // the chat's only edge is at its left: L narrows it
	case:
		did = false
	}
	if !did {
		nav.set_message(app, "no divider %s", PANE_DIR_NAMES[dir])
	}
	st.dirty = true
	return did
}

// The content height in points the terminal's share is of (the window's content view);
// 0 without a window.
terminal_content_height :: proc(st: ^State) -> f64 {
	if st.window == nil {
		return st.term_content_h // tests set it
	}
	content := st.window->contentView()
	if content == nil {
		return 0
	}
	return f64(content->bounds().size.height)
}
