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
	key:   string, // the file's path or the thread's id (borrowed: the list or the threads)
	title: string, // the thread's title (borrowed)
}

Ref_Picker :: struct {
	open:    bool,
	at:      int, // the @ in its field (bytes)
	sel:     int,
	rows:    [dynamic]Ref_Row,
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

// Opens the list for the @ at byte `at`; asks for the project's threads (once a list is
// on its way, not again).
ref_picker_open :: proc(app: ^App, p: ^Ref_Picker, at: int) {
	p.open, p.at, p.sel = true, at, 0
	c := &app.chat
	if !c.threads_loading && len(app.root) > 0 {
		if len(c.root) == 0 {
			c.root = app.root
		}
		chat_refresh_threads(app)
	}
	ref_picker_refilter(app, p, "")
}

ref_picker_close :: proc(p: ^Ref_Picker) {
	p.open = false
	clear(&p.rows)
}

ref_picker_destroy :: proc(p: ^Ref_Picker) {
	delete(p.rows)
	delete(p.matches)
	p^ = {}
}

// The rows for `query` (the text typed after the @).
ref_picker_refilter :: proc(app: ^App, p: ^Ref_Picker, query: string) {
	clear(&p.rows)
	lq := strings.to_lower(query, context.temp_allocator)
	for th in app.chat.threads {
		if len(p.rows) >= REF_THREAD_ROWS {
			break
		}
		if len(query) == 0 || strings.contains(strings.to_lower(th.title, context.temp_allocator), lq) {
			append(&p.rows, Ref_Row{.Thread, th.id, th.title})
		}
	}
	if app.snap != nil {
		fuzzy_filter(app.snap, nil, query, &p.matches)
		for m in p.matches {
			if len(p.rows) >= REF_ROWS {
				break
			}
			append(&p.rows, Ref_Row{kind = .File, key = app.snap.paths[m.index]})
		}
	}
	p.sel = clamp(p.sel, 0, max(len(p.rows) - 1, 0))
}

ref_picker_move :: proc(p: ^Ref_Picker, n: int) {
	if len(p.rows) > 0 {
		p.sel = (p.sel + n % len(p.rows) + len(p.rows)) % len(p.rows)
	}
}

// The selected row, if any.
ref_picker_row :: proc(p: ^Ref_Picker) -> (Ref_Row, bool) {
	if !p.open || p.sel >= len(p.rows) {
		return {}, false
	}
	return p.rows[p.sel], true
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
		ref_picker_close(&c.refs)
		return false
	}
	text := ref_chat_text(row)
	at := c.refs.at
	ref_picker_close(&c.refs)
	chat_input_remove(c, at, c.cur)
	c.cur = at
	chat_input_insert(c, text)
	return true
}
