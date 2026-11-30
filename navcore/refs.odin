package navcore

import "core:strings"

// References a message names on purpose: a file of the project or a thread of it, picked
// with @ at the start of a word (in the chat message and the inline assistant's prompt).
// The list shows the project's threads (as the chat's Threads tab lists them) whose title
// has the typed text, then its files by name (as Space f finds them). Up/Down or Ctrl-N /
// Ctrl-P choose, Enter or Tab picks, Esc closes it and keeps the typed @ as text. Nothing
// is picked or sent without one of those keys: no other file or thread is read.
//
// What a pick puts in depends on who reads it. The chat's agent has its tools: the
// message gets the file's path, or the thread's id and title, as text it can read
// itself. The inline assistant's model has no tools: it gets the content (assist.odin),
// bounded, and its prompt line shows what goes and what is cut before anything is sent.

Ref_Kind :: enum u8 {
	File,
	Thread,
}

Ref_Row :: struct {
	kind:  Ref_Kind,
	key:   string, // owned: the file's path or the thread's id
	title: string, // owned: the thread's title
}

// The list keeps its own copy of what it shows: the engine's thread list can be replaced
// while it is open (the @ itself asks for a fresh one), and the file list can be read
// again. The threads are taken once, when the list opens (or, when none were read yet,
// when they first arrive), and their order stays while it is open: only typing filters
// them. The selection is the selected item (its kind and id or path), never a place in
// the list.
Ref_Picker :: struct {
	open:    bool,
	at:      int, // the @ in its field (bytes)
	sel:     int, // -1: nothing selected
	rows:    [dynamic]Ref_Row, // owned strings
	threads: [dynamic]Ref_Row, // owned: the threads as they were taken
	taken:   bool, // the threads were taken (possibly none)
	query:   string, // owned: the text the rows are for
	matches: [dynamic]Match,
}

REF_ROWS :: 8
REF_THREAD_ROWS :: 3

// Whether an @ at byte `at` of `text` starts a reference: at the start or after a blank.
ref_starts :: proc(text: []u8, at: int) -> bool {
	if at <= 0 {
		return true
	}
	b := text[at - 1]
	return b == ' ' || b == '\t' || b == '\n'
}

@(private = "file")
ref_rows_free :: proc(rows: ^[dynamic]Ref_Row) {
	for r in rows {
		delete(r.key)
		delete(r.title)
	}
	clear(rows)
}

// Takes the engine's thread list as it is now, when it has been read (or failed).
@(private = "file")
ref_take_threads :: proc(app: ^App, p: ^Ref_Picker) {
	c := &app.chat
	if p.taken || (len(c.threads) == 0 && c.threads_loading) {
		return
	}
	for th in c.threads {
		append(&p.threads, Ref_Row{.Thread, strings.clone(th.id), strings.clone(th.title)})
	}
	p.taken = true
}

// Opens the list for the @ at byte `at`. The thread list it shows is the one read so
// far; a fresh one is asked for (for the next @), and fills this list only when none
// was read before.
ref_picker_open :: proc(app: ^App, p: ^Ref_Picker, at: int) {
	ref_picker_close(p)
	p.open, p.at, p.sel = true, at, 0
	c := &app.chat
	if !c.threads_loading && len(app.root) > 0 {
		if len(c.root) == 0 {
			c.root = app.root
		}
		chat_refresh_threads(app)
	}
	ref_take_threads(app, p) // none read yet: they fill the list when they arrive
	ref_picker_refilter(app, p, "")
}

ref_picker_close :: proc(p: ^Ref_Picker) {
	p.open = false
	ref_rows_free(&p.rows)
	ref_rows_free(&p.threads)
	p.taken = false
	delete(p.query)
	p.query = ""
}

ref_picker_destroy :: proc(p: ^Ref_Picker) {
	ref_picker_close(p)
	delete(p.rows)
	delete(p.threads)
	delete(p.matches)
	p^ = {}
}

// The rows for `query` (the text typed after the @). A new query selects the first row;
// the same query again (the threads arriving) keeps the selected item, and selects
// nothing when it is not there any more.
ref_picker_refilter :: proc(app: ^App, p: ^Ref_Picker, query: string) {
	ref_take_threads(app, p)
	keep_kind, keep_key, had := Ref_Kind.File, "", false
	if query == p.query && p.sel >= 0 && p.sel < len(p.rows) {
		keep_kind, keep_key, had = p.rows[p.sel].kind, strings.clone(p.rows[p.sel].key, context.temp_allocator), true
	}
	same := query == p.query
	delete(p.query)
	p.query = strings.clone(query)
	ref_rows_free(&p.rows)
	lq := strings.to_lower(query, context.temp_allocator)
	n := 0
	for th in p.threads {
		if n >= REF_THREAD_ROWS {
			break
		}
		if len(query) == 0 || strings.contains(strings.to_lower(th.title, context.temp_allocator), lq) {
			append(&p.rows, Ref_Row{.Thread, strings.clone(th.key), strings.clone(th.title)})
			n += 1
		}
	}
	if app.snap != nil {
		fuzzy_filter(app.snap, nil, query, &p.matches)
		for m in p.matches {
			if len(p.rows) >= REF_ROWS {
				break
			}
			append(&p.rows, Ref_Row{kind = .File, key = strings.clone(app.snap.paths[m.index])})
		}
	}
	switch {
	case !same || !had:
		p.sel = 0 if len(p.rows) > 0 else -1
	case:
		p.sel = -1
		for r, i in p.rows {
			if r.kind == keep_kind && r.key == keep_key {
				p.sel = i
			}
		}
	}
}

// Whether the threads are still being read for this list (it shows so).
ref_picker_reading :: proc(app: ^App, p: ^Ref_Picker) -> bool {
	return p.open && !p.taken && app.chat.threads_loading
}

ref_picker_move :: proc(p: ^Ref_Picker, n: int) {
	if len(p.rows) > 0 {
		p.sel = (max(p.sel, 0) + n % len(p.rows) + len(p.rows)) % len(p.rows)
	}
}

// The selected row, if any.
ref_picker_row :: proc(p: ^Ref_Picker) -> (Ref_Row, bool) {
	if !p.open || p.sel < 0 || p.sel >= len(p.rows) {
		return {}, false
	}
	return p.rows[p.sel], true
}

// Each tick: a list opened before the threads were read takes them when they arrive.
refs_tick :: proc(app: ^App) -> bool {
	changed := false
	if p := &app.chat.refs; p.open && !p.taken && !app.chat.threads_loading {
		chat_ref_sync(app)
		changed = true
	}
	if p := &app.assist.picker; p.open && !p.taken && !app.chat.threads_loading {
		assist_picker_sync(app)
		changed = true
	}
	return changed
}

// The text a pick puts in a chat message: the file's path, or the thread's id and
// title, for the agent to read with its tools.
ref_chat_text :: proc(row: Ref_Row, allocator := context.temp_allocator) -> string {
	if row.kind == .File {
		return strings.concatenate({"`", row.key, "`"}, allocator)
	}
	return strings.concatenate({"thread `", row.key, "` (\"", row.title, "\")"}, allocator)
}

// ---------------------------------------------------------------- in the chat message

// The chat message's list after a change of its text or cursor: it follows the typed
// text after the @, and closes when the cursor leaves the word or a blank is typed.
chat_ref_sync :: proc(app: ^App) {
	c := &app.chat
	p := &c.refs
	if !p.open {
		return
	}
	if c.vim != .Insert || c.focus != .Draft || c.cur <= p.at || p.at >= len(c.input) || c.input[p.at] != '@' {
		ref_picker_close(p)
		return
	}
	q := string(c.input[p.at + 1:c.cur])
	if strings.index_any(q, " \t\n") >= 0 {
		ref_picker_close(p)
		return
	}
	ref_picker_refilter(app, p, q)
}

// Typing an @ in the chat message (Insert mode): at a word's start it opens the list.
chat_ref_typed :: proc(app: ^App, at: int) {
	c := &app.chat
	if at < len(c.input) && c.input[at] == '@' && ref_starts(c.input[:], at) {
		ref_picker_open(app, &c.refs, at)
		chat_ref_sync(app)
	}
}

// Enter or Tab on the list: the @ and the typed text become the reference's text.
chat_ref_pick :: proc(app: ^App) -> bool {
	c := &app.chat
	row, ok := ref_picker_row(&c.refs)
	if !ok {
		return false // nothing selected: the list stays
	}
	text := ref_chat_text(row) // a copy: closing frees the row
	at := c.refs.at
	ref_picker_close(&c.refs)
	chat_input_remove(c, at, c.cur)
	c.cur = at
	chat_input_insert(c, text)
	return true
}
