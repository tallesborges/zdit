package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:unicode/utf8"

// Small edits of the open file, as in Vim, and an explicit save. Nothing is written
// until Cmd-S: no autosave.
//
// Normal mode: i a I A o O start Insert mode (before, after the cursor, at the first
// non-blank, at the end, on a new line below, above); x deletes the character (3x:
// three; with a v / V selection: the selection); dd deletes the line (3dd: three);
// p / P put the clipboard after / before (text that ends with a line break: below /
// above the line); u undoes, Ctrl-R redoes. Insert mode: the typed text, Enter (the new
// line keeps the indentation), Backspace, Delete, Tab (the file's indent: a tab, or
// four spaces), the arrows and the page keys; Esc goes back to Normal mode. Cmd-V puts
// the clipboard at the cursor in both modes. A stretch of Insert mode is one undo step,
// as each Normal mode command is.
//
// What can be edited: a regular file of the folder (not a link), in UTF-8 text, that
// exists on disk. Binary files, a commit's diff, a file deleted on disk, the previews of
// the lists, and the chat's transcript stay read-only. The inline diff closes when an
// edit starts: its rows are not text of the file.
//
// The edits of a file stay with it while other files are shown (its tab is kept):
// - The tab, the status bar, and the title mark a file with unsaved edits.
// - Cmd-S writes the file in one step (a new file in the same folder, renamed over it),
//   with the old file's permissions; bytes not edited stay as they were (the line
//   breaks, the encoding). When the file changed on disk since the edits started, Cmd-S
//   asks before overwriting it (the app's question); a failed write keeps the edits.
// - A change on disk does not replace a file with unsaved edits: the edits stay, and
//   the file is marked as changed on disk.
// - Closing its tab, closing its project, and quitting ask first (the app).

Edit_File :: struct {
	base:     []u8, // the file on disk when the edits started or were saved (heap)
	dirty:    bool, // the text is not `base`
	conflict: bool, // the file changed on disk while it had unsaved edits
	undo:     [dynamic]Edit_Snap,
	redo:     [dynamic]Edit_Snap,
}

Edit_Snap :: struct {
	text:   []u8, // heap
	cursor: int,
}

Edits :: struct {
	files:  map[string]^Edit_File, // by path (owned keys)
	insert: bool, // Insert mode in the reader
	insert_path: string, // the file it is in (owned): another file shown ends it
	snaps:  int, // len(undo) when Insert mode started: its changes are one step
}

EDIT_UNDO_MAX :: 200

// Whether `d` has edits not saved.
doc_dirty :: proc(app: ^App, d: ^Document) -> bool {
	if d == nil {
		return false
	}
	ef := app.edit.files[d.path]
	return ef != nil && ef.dirty && app.docs[d.path] == d
}

// Whether the file at `path` has edits not saved (the tree, without its document).
path_dirty :: proc(app: ^App, path: string) -> bool {
	d, ok := app.docs[path]
	return ok && doc_dirty(app, d)
}

// Whether the file of `d` changed on disk while it had unsaved edits.
doc_conflict :: proc(app: ^App, d: ^Document) -> bool {
	ef := app.edit.files[d.path] if d != nil else nil
	return ef != nil && ef.dirty && ef.conflict
}

// The paths with unsaved edits, sorted (temp allocator).
edit_dirty_paths :: proc(app: ^App) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for path, ef in app.edit.files {
		if ef.dirty {
			append(&out, path)
		}
	}
	for i in 1 ..< len(out) {
		for j := i; j > 0 && out[j] < out[j - 1]; j -= 1 {
			out[j], out[j - 1] = out[j - 1], out[j]
		}
	}
	return out[:]
}

// Why the open file cannot be edited, or "".
edit_refused :: proc(app: ^App) -> string {
	d := app.doc
	switch {
	case d == nil:
		return "open a file to edit it"
	case d.git_view:
		return d.view_note if len(d.view_note) > 0 else "a commit's diff is read-only"
	case d.binary:
		return "a binary file is read-only"
	case d.missing:
		return "deleted on disk: read-only"
	case !utf8.valid_string(string(d.text)):
		return "not UTF-8 text: read-only"
	}
	full := join_path(app.root, d.path)
	defer delete(full)
	info, err := os.lstat(full, context.temp_allocator)
	switch {
	case err != nil:
		return "cannot read it on disk: read-only"
	case info.type == .Symlink:
		return "a link: zdit edits only regular files"
	case info.type != .Regular:
		return "not a regular file: read-only"
	}
	return ""
}

// Starts an edit of the open file: its undo step is taken. nil (with a message) when it
// cannot be edited.
@(private)
edit_begin :: proc(app: ^App, snap := true) -> ^Edit_File {
	if why := edit_refused(app); len(why) > 0 {
		set_message(app, "%s", why)
		return nil
	}
	d := app.doc
	if inline_on_here(app) {
		inline_close(app) // its rows are not text of the file
	}
	if tab_index(app, d) < 0 {
		tab_add(app, d) // edits stay with a tab
	}
	ef := app.edit.files[d.path]
	if ef == nil {
		if d.stale {
			d = reload_doc(app, d)
			app.doc = d
		}
		ef = new(Edit_File)
		ef.base = bytes.clone(d.text, runtime.heap_allocator())
		app.edit.files[strings.clone(d.path)] = ef
	}
	if snap {
		edit_snap(app, ef)
	}
	return ef
}

@(private = "file")
edit_snap :: proc(app: ^App, ef: ^Edit_File) {
	if len(ef.undo) >= EDIT_UNDO_MAX {
		delete(ef.undo[0].text, runtime.heap_allocator())
		ordered_remove(&ef.undo, 0)
		app.edit.snaps = max(app.edit.snaps - 1, 0)
	}
	append(&ef.undo, Edit_Snap{bytes.clone(app.doc.text, runtime.heap_allocator()), app.view.cursor})
	snaps_clear(&ef.redo)
}

@(private = "file")
snaps_clear :: proc(list: ^[dynamic]Edit_Snap) {
	for s in list {
		delete(s.text, runtime.heap_allocator())
	}
	clear(list)
}

// Replaces bytes [lo, hi) of the open file with `ins`; the cursor goes to `cursor`
// (an offset in the new text).
@(private)
edit_apply :: proc(app: ^App, from, to: int, ins: string, cursor: int) {
	d := app.doc
	lo, hi := clamp(from, 0, len(d.text)), clamp(to, 0, len(d.text))
	text := make([]u8, len(d.text) - (hi - lo) + len(ins))
	copy(text, d.text[:lo])
	copy(text[lo:], ins)
	copy(text[lo + len(ins):], d.text[hi:])
	edit_set_text(app, text, cursor)
}

// The open file's text becomes `text` (owned); the cursor goes to `cursor`.
@(private = "file")
edit_set_text :: proc(app: ^App, text: []u8, cursor: int) {
	d := app.doc
	ef := app.edit.files[d.path]
	nd := doc_replace(app, d, text)
	if app.visual.kind != .None {
		visual_cancel(app)
	}
	app.view.cursor = clamp(cursor, 0, len(nd.text))
	app.view.want_col = visual_col(nd, app.view.cursor)
	if ef != nil {
		ef.dirty = !bytes.equal(nd.text, ef.base)
	}
	ensure_visible(app, false)
}

// The line break the file uses: "\r\n" when its first line ends so, else "\n".
@(private = "file")
doc_newline :: proc(d: ^Document) -> string {
	if i := bytes.index_byte(d.text, '\n'); i > 0 && d.text[i - 1] == '\r' {
		return "\r\n"
	}
	return "\n"
}

// One level of indentation in the file: a tab when more lines start with one than
// with spaces, else four spaces.
@(private = "file")
doc_indent :: proc(d: ^Document) -> string {
	tabs, spaces := 0, 0
	for ls in d.line_starts {
		if ls < len(d.text) {
			switch d.text[ls] {
			case '\t':
				tabs += 1
			case ' ':
				spaces += 1
			}
		}
	}
	return "\t" if tabs > spaces else "    "
}

// `s` with its line breaks made the file's.
@(private = "file")
with_newlines :: proc(d: ^Document, s: string) -> string {
	t, _ := strings.replace_all(s, "\r\n", "\n", context.temp_allocator)
	if doc_newline(d) == "\r\n" {
		t, _ = strings.replace_all(t, "\n", "\r\n", context.temp_allocator)
	}
	return t
}

// The bytes of the line break that ends line `line` ("" for the last line without one).
@(private = "file")
line_break_after :: proc(d: ^Document, line: int) -> (lo, hi: int) {
	le := line_end(d, line)
	hi = line_start(d, line + 1) if line + 1 < line_count(d) else len(d.text)
	return le, hi
}

// ---------------------------------------------------------------- Insert mode

// i, a, I, A, o, O.
@(private)
insert_start :: proc(app: ^App, how: rune) {
	if app.visual.kind != .None {
		return
	}
	ef := edit_begin(app)
	if ef == nil {
		return
	}
	app.edit.snaps = len(ef.undo) - 1
	d := app.doc
	v := &app.view
	line := line_of(d, v.cursor)
	le := line_end(d, line)
	switch how {
	case 'a':
		if v.cursor < le {
			v.cursor = next_cp(d.text, v.cursor)
		}
	case 'I':
		v.cursor = first_non_blank(d, line)
	case 'A':
		v.cursor = le
	case 'o', 'O':
		nl := doc_newline(d)
		indent := leading_space(d, line)
		if how == 'o' {
			edit_apply(app, le, le, strings.concatenate({nl, indent}, context.temp_allocator), le + len(nl) + len(indent))
		} else {
			ls := line_start(d, line)
			edit_apply(app, ls, ls, strings.concatenate({indent, nl}, context.temp_allocator), ls + len(indent))
		}
	}
	app.edit.insert = true
	delete(app.edit.insert_path)
	app.edit.insert_path = strings.clone(app.doc.path)
	app.message = ""
	ensure_visible(app, false)
}

// The leading blanks of line `line`.
@(private = "file")
leading_space :: proc(d: ^Document, line: int) -> string {
	ls, le := line_start(d, line), line_end(d, line)
	p := ls
	for p < le && (d.text[p] == ' ' || d.text[p] == '\t') {
		p += 1
	}
	return strings.clone(string(d.text[ls:p]), context.temp_allocator)
}

// Esc, or the keyboard left the code: Normal mode. The cursor goes back a character
// (as in Vim), and a stretch that changed nothing is not an undo step.
insert_end :: proc(app: ^App) {
	if !app.edit.insert {
		return
	}
	app.edit.insert = false
	d := app.doc
	if d == nil {
		return
	}
	if ef := app.edit.files[d.path]; ef != nil && len(ef.undo) > app.edit.snaps && app.edit.snaps >= 0 {
		top := ef.undo[len(ef.undo) - 1]
		if len(ef.undo) == app.edit.snaps + 1 && bytes.equal(top.text, d.text) {
			delete(top.text, runtime.heap_allocator())
			pop(&ef.undo)
		}
	}
	v := &app.view
	if ls := line_start(d, line_of(d, v.cursor)); v.cursor > ls {
		v.cursor = prev_cp(d.text, v.cursor)
	}
	v.cursor = valid_cursor(d, v.cursor)
	v.want_col = visual_col(d, v.cursor)
}

// A key in Insert mode.
@(private)
insert_event :: proc(app: ^App, ev: Event) {
	d := app.doc
	v := &app.view
	line := line_of(d, v.cursor)
	ls, le := line_start(d, line), line_end(d, line)
	switch e in ev {
	case rune:
		if e == '\t' {
			insert_text(app, doc_indent(d))
			return
		}
		buf, n := utf8.encode_rune(e)
		insert_text(app, string(buf[:n]))
	case Key:
		#partial switch e {
		case .Escape:
			insert_end(app)
		case .Enter:
			nl := doc_newline(d)
			indent := leading_space(d, line)
			if len(indent) > v.cursor - ls {
				indent = indent[:v.cursor - ls]
			}
			insert_text(app, strings.concatenate({nl, indent}, context.temp_allocator))
		case .Tab:
			insert_text(app, doc_indent(d))
		case .Backspace:
			switch {
			case v.cursor > ls:
				p := prev_cp(d.text, v.cursor)
				edit_apply(app, p, v.cursor, "", p)
			case line > 0:
				lo, hi := line_break_after(d, line - 1)
				edit_apply(app, lo, hi, "", lo)
			}
		case .Delete:
			switch {
			case v.cursor < le:
				edit_apply(app, v.cursor, next_cp(d.text, v.cursor), "", v.cursor)
			case line + 1 < line_count(d):
				lo, hi := line_break_after(d, line)
				edit_apply(app, lo, hi, "", lo)
			}
		case .Left:
			if v.cursor > ls {
				v.cursor = prev_cp(d.text, v.cursor)
			}
			v.want_col = visual_col(d, v.cursor)
		case .Right:
			if v.cursor < le {
				v.cursor = next_cp(d.text, v.cursor)
			}
			v.want_col = visual_col(d, v.cursor)
		case .Up, .Down, .Page_Up, .Page_Down:
			step := 1 if e == .Down else -1 if e == .Up else max(app.rows - 2, 1) * (1 if e == .Page_Down else -1)
			want := v.want_col
			move_lines(app, step)
			nl := line_of(d, v.cursor)
			if want > visual_col(d, last_char(d, nl)) {
				v.cursor = line_end(d, nl) // past the line's last character, as typing would be
			}
			v.want_col = want
		}
	}
	ensure_visible(app, false)
}

// Types `s` at the cursor in Insert mode.
@(private = "file")
insert_text :: proc(app: ^App, s: string) {
	c := app.view.cursor
	edit_apply(app, c, c, s, c + len(s))
}

// After each event: Insert mode ends when the code no longer has the keyboard.
@(private)
edit_check :: proc(app: ^App) {
	if !app.edit.insert {
		return
	}
	if app.doc == nil || app.doc.path != app.edit.insert_path {
		app.edit.insert = false // another file is shown (a tab, a click): it is not edited
		return
	}
	if app.mode != .Normal || app.visual.kind != .None {
		insert_end(app)
	}
}

// ---------------------------------------------------------------- Normal mode

// x: the character under the cursor (n of them, on its line); with a selection (x, d),
// the selection: a V selection as dd deletes its lines.
@(private)
edit_delete_chars :: proc(app: ^App, n: int) {
	if lo, hi, ok := visual_range(app); ok && app.visual.kind == .Line {
		d := app.doc
		first, last := line_of(d, lo), line_of(d, max(hi - 1, lo))
		visual_cancel(app)
		app.view.cursor = line_start(d, first)
		edit_delete_lines(app, last - first + 1)
		return
	}
	if lo, hi, ok := visual_range(app); ok {
		if edit_begin(app) == nil {
			return
		}
		visual_cancel(app)
		edit_apply(app, lo, hi, "", lo)
		app.view.cursor = valid_cursor(app.doc, lo)
		return
	}
	d := app.doc
	if d != nil && !d.binary {
		line := line_of(d, app.view.cursor)
		if line_end(d, line) <= line_start(d, line) {
			return // an empty line: nothing to delete
		}
	}
	if edit_begin(app) == nil {
		return
	}
	d = app.doc
	c := app.view.cursor
	le := line_end(d, line_of(d, c))
	hi := c
	for _ in 0 ..< n {
		if hi >= le {
			break
		}
		hi = next_cp(d.text, hi)
	}
	edit_apply(app, c, hi, "", c)
	app.view.cursor = valid_cursor(app.doc, c)
}

// dd: n whole lines from the cursor's.
@(private)
edit_delete_lines :: proc(app: ^App, n: int) {
	if edit_begin(app) == nil {
		return
	}
	d := app.doc
	first := line_of(d, app.view.cursor)
	last := min(first + n - 1, line_count(d) - 1)
	lo := line_start(d, first)
	hi := line_start(d, last + 1) if last + 1 < line_count(d) else len(d.text)
	if last + 1 >= line_count(d) && first > 0 {
		lo, _ = line_break_after(d, first - 1) // the last lines: the break before them goes
	}
	edit_apply(app, lo, hi, "", lo)
	nd := app.doc
	app.view.cursor = first_non_blank(nd, min(first, line_count(nd) - 1))
	app.view.want_col = visual_col(nd, app.view.cursor)
	set_message(app, "%d %s deleted", last - first + 1, "line" if last == first else "lines")
}

// S then a character, with a v / V selection: the selection between that character's
// pair, as Zed's Vim mode does with its visual-mode surround binding (vim-surround).
// An opening bracket adds a space inside, ( [ { <; the closing one or its alias (b ) B
// } r ] a >) does not; a quote or any other character goes on both sides. With V the
// two go on lines of their own around the selected lines. One undo step; the cursor
// goes to the first one. Nothing is written until Cmd-S.
@(private)
edit_surround :: proc(app: ^App, ch: rune) {
	if _, _, ok := visual_range(app); !ok || ch <= ' ' || ch == 0x7f {
		return
	}
	kind := app.visual.kind
	ef := edit_begin(app)
	if ef == nil {
		return
	}
	lo, hi, _ := visual_range(app) // after edit_begin: it may read the file again
	ef.undo[len(ef.undo) - 1].cursor = lo // u puts the cursor where the change starts
	d := app.doc
	open, close := surround_pair(ch)
	text := string(d.text[lo:hi])
	ins: string
	if kind == .Line {
		nl := doc_newline(d)
		if strings.has_suffix(text, "\n") {
			ins = strings.concatenate({open, nl, text, close, nl}, context.temp_allocator)
		} else {
			ins = strings.concatenate({open, nl, text, nl, close}, context.temp_allocator) // the file's last line
		}
	} else {
		// A selection that ends on a line break: the pair closes before it.
		for hi > lo && (d.text[hi - 1] == '\n' || d.text[hi - 1] == '\r') {
			hi -= 1
		}
		text = string(d.text[lo:hi])
		ins = strings.concatenate({open, text, close}, context.temp_allocator)
	}
	edit_apply(app, lo, hi, ins, lo)
	set_message(app, "surrounded with %s %s", strings.trim_space(open), strings.trim_space(close))
}

// The two sides `ch` adds around a selection (Zed: bracket_pair_for_str_vim).
@(private = "file")
surround_pair :: proc(ch: rune) -> (open, close: string) {
	r := ch
	switch r {
	case 'b':
		r = ')'
	case 'B':
		r = '}'
	case 'r':
		r = ']'
	case 'a':
		r = '>'
	}
	PAIRS :: [?][2]rune{{'(', ')'}, {'[', ']'}, {'{', '}'}, {'<', '>'}}
	for p in PAIRS {
		switch r {
		case p[0]:
			return fmt.tprintf("%c ", p[0]), fmt.tprintf(" %c", p[1])
		case p[1]:
			return fmt.tprintf("%c", p[0]), fmt.tprintf("%c", p[1])
		}
	}
	s := fmt.tprintf("%c", r)
	return s, s
}

// p / P (after, before), and Cmd-V in Normal mode (before: at the cursor).
@(private)
edit_put :: proc(app: ^App, after: bool, n: int) {
	text, ok := edit_clipboard(app)
	if !ok {
		return
	}
	if edit_begin(app) == nil {
		return
	}
	d := app.doc
	s := with_newlines(d, text)
	nl := doc_newline(d)
	line := line_of(d, app.view.cursor)
	block := strings.repeat(s, max(n, 1), context.temp_allocator)
	if strings.has_suffix(s, nl) {
		// Whole lines: below or above the cursor's line.
		at := line_start(d, line)
		if after {
			lo, hi := line_break_after(d, line)
			if hi == lo {
				block = strings.concatenate({nl, block[:len(block) - len(nl)]}, context.temp_allocator)
				at = lo
			} else {
				at = hi
			}
		}
		edit_apply(app, at, at, block, at)
		nd := app.doc
		app.view.cursor = first_non_blank(nd, line_of(nd, at + (len(nl) if at == line_end(d, line) else 0)))
	} else {
		at := app.view.cursor
		if after && at < line_end(d, line) {
			at = next_cp(d.text, at)
		}
		edit_apply(app, at, at, block, at + len(block))
		app.view.cursor = valid_cursor(app.doc, prev_cp(app.doc.text, at + len(block)))
	}
	app.view.want_col = visual_col(app.doc, app.view.cursor)
}

// Cmd-V: in Insert mode, the clipboard at the cursor; in Normal mode, as P.
edit_paste :: proc(app: ^App) {
	if app.mode != .Normal || app.doc == nil {
		return
	}
	if !app.edit.insert {
		edit_put(app, false, 1)
		return
	}
	text, ok := edit_clipboard(app)
	if ok {
		insert_text(app, with_newlines(app.doc, text))
		ensure_visible(app, false)
	}
}

@(private = "file")
edit_clipboard :: proc(app: ^App) -> (string, bool) {
	text: string
	ok: bool
	if app.paste != nil {
		text, ok = app.paste(context.temp_allocator)
	}
	if !ok || len(text) == 0 {
		set_message(app, "nothing to put: the clipboard has no text")
		return "", false
	}
	return text, true
}

// u (redo: Ctrl-R).
@(private)
edit_undo :: proc(app: ^App, redo: bool) {
	d := app.doc
	ef := app.edit.files[d.path] if d != nil else nil
	from := &ef.redo if ef != nil && redo else &ef.undo if ef != nil else nil
	if from == nil || len(from) == 0 {
		set_message(app, "nothing to %s", "redo" if redo else "undo")
		return
	}
	if edit_refused(app) != "" {
		set_message(app, "%s", edit_refused(app))
		return
	}
	s := pop(from)
	to := &ef.undo if redo else &ef.redo
	append(to, Edit_Snap{bytes.clone(d.text, runtime.heap_allocator()), app.view.cursor})
	// Snapshots live on the heap; a document's text is context.allocator memory
	// (doc_destroy frees it so).
	text := bytes.clone(s.text)
	delete(s.text, runtime.heap_allocator())
	edit_set_text(app, text, s.cursor)
	app.view.cursor = valid_cursor(app.doc, s.cursor)
	app.view.want_col = visual_col(app.doc, app.view.cursor)
	set_message(app, "%s%s", "redone" if redo else "undone", ": no unsaved edits" if !ef.dirty else "")
}

// ---------------------------------------------------------------- saving

Save_Result :: enum u8 {
	Saved,
	Nothing, // no unsaved edits
	Conflict, // the file changed on disk since the edits started: ask, then force
	Failed, // the edits stay (a message says why)
}

// Cmd-S: writes the open file. Without `force`, a file changed on disk since the
// edits started is not overwritten (Conflict).
edit_save :: proc(app: ^App, force := false) -> Save_Result {
	insert_end(app)
	d := app.doc
	if d == nil || !doc_dirty(app, d) {
		set_message(app, "nothing to save" if d == nil || app.edit.files[d.path] == nil else "%s: no unsaved edits", d.path if d != nil else "")
		return .Nothing
	}
	ef := app.edit.files[d.path]
	full := join_path(app.root, d.path)
	defer delete(full)
	info, serr := os.lstat(full, context.temp_allocator)
	exists := serr == nil
	if exists && info.type != .Regular {
		set_message(app, "cannot save %s: no longer a regular file; the edits stay", d.path)
		return .Failed
	}
	if !force {
		disk, rerr := os.read_entire_file(full, context.temp_allocator)
		if rerr != nil || !bytes.equal(disk, ef.base) {
			ef.conflict = true
			return .Conflict
		}
	}
	// A new file next to it, renamed over it: the file is never half written.
	dir := full[:max(strings.last_index_byte(full, '/'), 0)]
	name := full[strings.last_index_byte(full, '/') + 1:]
	tmp := fmt.tprintf("%s/.%s.zdit-save-%d", dir, name, os.get_pid())
	perm := info.mode if exists else os.Permissions_Read_All + {.Write_User}
	if err := write_file_synced(tmp, d.text, perm); err != nil {
		_ = os.remove(tmp)
		set_message(app, "cannot save %s: %v; the edits stay", d.path, err)
		return .Failed
	}
	if err := os.rename(tmp, full); err != nil {
		_ = os.remove(tmp)
		set_message(app, "cannot save %s: %v; the edits stay", d.path, err)
		return .Failed
	}
	delete(ef.base, runtime.heap_allocator())
	ef.base = bytes.clone(d.text, runtime.heap_allocator())
	ef.dirty, ef.conflict = false, false
	d.stale, d.missing = false, false
	set_message(app, "saved %s (%d lines)", d.path, line_count(d))
	return .Saved
}

@(private = "file")
write_file_synced :: proc(path: string, data: []u8, perm: os.Permissions) -> os.Error {
	f := os.open(path, os.O_WRONLY | os.O_CREATE | os.O_EXCL, perm) or_return
	_, werr := os.write(f, data)
	serr := os.sync(f)
	cerr := os.close(f)
	if werr != nil {
		return werr
	}
	if serr != nil {
		return serr
	}
	if cerr != nil {
		return cerr
	}
	return os.chmod(path, perm) // the umask may have narrowed it
}

// Drops the unsaved edits of `d`: it shows the file as it was before them (or as it is
// on disk now, when it changed there).
edit_discard :: proc(app: ^App, d: ^Document) {
	ef := app.edit.files[d.path]
	if ef == nil {
		return
	}
	if app.doc == d {
		app.edit.insert = false
	}
	if ef.dirty {
		nd := doc_replace(app, d, bytes.clone(ef.base))
		nd.stale = ef.conflict // read the new version from disk when it is shown
	}
	edit_forget(app, d.path)
}

@(private)
edit_forget :: proc(app: ^App, path: string) {
	key, ef := delete_key(&app.edit.files, path)
	if ef == nil {
		return
	}
	delete(key)
	edit_file_free(ef)
}

@(private = "file")
edit_file_free :: proc(ef: ^Edit_File) {
	delete(ef.base, runtime.heap_allocator())
	snaps_clear(&ef.undo)
	snaps_clear(&ef.redo)
	delete(ef.undo)
	delete(ef.redo)
	free(ef)
}

edits_destroy :: proc(app: ^App) {
	delete(app.edit.insert_path)
	for k, ef in app.edit.files {
		delete(k)
		edit_file_free(ef)
	}
	delete(app.edit.files)
}

// reload_doc asks before replacing `d` with the version on disk: false keeps `d` (it has
// unsaved edits; a different version on disk is a conflict). A file without unsaved
// edits forgets its undo steps: they are for the text before the change.
@(private)
edit_allows_reload :: proc(app: ^App, d: ^Document, disk: []u8) -> bool {
	ef := app.edit.files[d.path]
	if ef == nil {
		return true
	}
	if !ef.dirty {
		if !bytes.equal(disk, d.text) {
			edit_forget(app, d.path)
		}
		return true
	}
	if !bytes.equal(disk, ef.base) && !ef.conflict {
		ef.conflict = true
		set_message(app, "%s changed on disk; your unsaved edits stay (Cmd-S asks before overwriting)", d.path)
	}
	return false
}
