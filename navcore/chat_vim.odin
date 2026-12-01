package navcore

import "base:runtime"
import "core:strings"
import "core:unicode/utf8"

// The chat input's modes, a small part of Vim (not all of it). The pane starts in
// Insert mode: keys type. Esc gives Normal mode, where keys move and edit the message
// being typed; Esc again gives the keyboard to the code. Cmd-L (also from the code)
// and a click in the input come back in Insert mode, the cursor where it was.
//
// Normal mode, in the message (a chip is one character and one word):
//   h l  Left Right  Backspace   a character; j k  Down Up   a line (k on the first
//                                line goes up to the transcript)
//   f F t T ; ,                  a character on the line (h l w b e 0 $ f t are the
//                                code reader's motions: motion.odin)
//   v V, then y d x c (X D Y C S: whole lines), Cmd-C, Esc
//                                select as in the code (text_span); y copies to the
//                                chat's register, Cmd-C to the clipboard
//   w b e  0 ^ $  gg G           words (as the code reader's: motion.odin; w and b stop
//                                on an empty line), the line's start, first non-blank,
//                                end; first and last line (12G: line 12)
//   x X  D C  s S                delete a character after / before, to the line's end
//                                (C, s, S then type)
//   d c y + a motion, dd cc yy   delete, change, copy (w b e 0 ^ $ h l j k); a count
//                                before the operator or the motion repeats it (2dw)
//   p P                          put what was deleted or copied after / before (chips
//                                too; dd/yy put whole lines)
//   u  Ctrl-R                    undo, redo (Insert mode text is one change)
//   i a I A o O                  Insert mode before, after, at the first non-blank, at
//                                the end, on a new line below, above
//   Enter                        send
// The transcript (sent messages and replies), read-only, with a cursor on a character
// (VIEW; the code reader's motions, on the transcript's lines; in a pipe table, on the
// characters it draws: chat_tset skips the bytes it hides):
//   h l  w b e  0 ^ $  f F t T ; ,      move as in the code (a count repeats)
//   j k  Down Up  Ctrl-D Ctrl-U          move by the rows shown, keeping the column (j on
//                                       the last row: back to the message)
//   gg G                                the first, the last row (12G: row 12)
//   v V  y  Cmd-C  Esc                  select characters or lines (across wrapped
//                                       rows), copy to the clipboard, cancel
//   Enter                               open the file reference (or chip) under the
//                                       cursor, else the next one on its row; on a
//                                       table's link, its target (chat_open_md_link)
//   za                                  show or hide the code of that chip
//   yy                                  copy the cursor's line to the clipboard
//   i a I A o O                         back to the message, in Insert mode
//   / n N                               find text in the transcript (chat_search.odin)
// Shift-Tab (chat_view_toggle) goes from the message, in either mode, to the transcript
// at the place last read in the thread, and back to the message as it was.
// Ctrl-D and Ctrl-U scroll the transcript half a page from the message too. Deleted and
// copied text stays in the chat's own register, not the clipboard. Sent messages are
// never changed.

Chat_Vim :: enum u8 {
	Insert,
	Normal,
}

Chat_Focus :: enum u8 {
	Draft, // the message being typed
	Transcript,
}

// Text a d, c, or y took: SEL_CHIP for each chip, `chips` the chips in order.
Chat_Register :: struct {
	text:     string, // heap
	chips:    [dynamic]Code_Sel, // heap strings
	linewise: bool, // whole lines (dd, yy, cc), without their last line break
}

// The message being typed at one moment, for u and Ctrl-R.
@(private)
Chat_Snap :: struct {
	text:  []u8, // heap
	chips: [dynamic]Code_Sel, // heap strings
	cur:   int,
}

CHAT_UNDO_MAX :: 200

// Insert mode in the message; with `snap`, the message now is an undo step (what this
// stretch of typing changes undoes as one).
chat_insert_mode :: proc(c: ^Chat, snap := true) {
	if snap {
		chat_snap(c)
	}
	c.vim, c.focus, c.dvis = .Insert, .Draft, .None
	chat_vim_reset(c)
}

// Coming back from the code (Cmd-L, a chip from the code): Insert mode where typing
// stopped when nothing moved or changed in Normal mode since, else at the cursor.
chat_resume_insert :: proc(c: ^Chat) {
	if c.vim == .Normal && c.cur == c.ins_at && len(c.input) == c.ins_len {
		c.cur = c.ins_cur
	}
	c.vim, c.focus, c.dvis = .Insert, .Draft, .None
	chat_vim_reset(c)
}

// Esc in Insert mode: Normal mode, the cursor one character left (as in Vim).
chat_normal_mode :: proc(c: ^Chat) {
	c.vim, c.focus, c.dvis = .Normal, .Draft, .None
	chat_vim_reset(c)
	c.ins_cur, c.ins_len = c.cur, len(c.input)
	defer c.ins_at = c.cur
	if c.cur > chat_ls(c, c.cur) {
		c.cur = prev_cp(c.input[:], c.cur)
	}
	chat_vim_clamp(c)
	c.want = chat_col(c, c.cur)
}

@(private = "file")
chat_vim_reset :: proc(c: ^Chat) {
	c.vim_count, c.vim_op, c.vim_op_count, c.vim_g, c.vim_z, c.vim_find = 0, 0, 0, false, false, 0
}

// ---------------------------------------------------------------- the message's lines

@(private = "file")
chat_ls :: proc(c: ^Chat, p: int) -> int {
	q := clamp(p, 0, len(c.input))
	for q > 0 && c.input[q - 1] != '\n' {
		q -= 1
	}
	return q
}

@(private = "file")
chat_le :: proc(c: ^Chat, p: int) -> int {
	q := clamp(p, 0, len(c.input))
	for q < len(c.input) && c.input[q] != '\n' {
		q += 1
	}
	return q
}

// The column of `p` in characters (a chip is one).
@(private = "file")
chat_col :: proc(c: ^Chat, p: int) -> int {
	return utf8.rune_count(c.input[chat_ls(c, p):p])
}

// The byte at column `col` of the line that starts at `ls`, never past its end.
@(private = "file")
chat_at_col :: proc(c: ^Chat, ls, col: int) -> int {
	le := chat_le(c, ls)
	p := ls
	for _ in 0 ..< col {
		if p >= le {
			break
		}
		p = next_cp(c.input[:], p)
	}
	return p
}

@(private = "file")
chat_first_non_blank :: proc(c: ^Chat, ls: int) -> int {
	p := ls
	for p < len(c.input) && (c.input[p] == ' ' || c.input[p] == '\t') {
		p += 1
	}
	return p
}

// In Normal mode the cursor is on a character: not after the line's last one.
chat_vim_clamp :: proc(c: ^Chat) {
	c.cur = clamp(c.cur, 0, len(c.input))
	if c.vim != .Normal {
		return
	}
	if (c.cur == len(c.input) || c.input[c.cur] == '\n') && c.cur > chat_ls(c, c.cur) {
		c.cur = prev_cp(c.input[:], c.cur)
	}
}

// The line `n` lines below (n < 0: above) the one of `p`: its start.
@(private = "file")
chat_line_step :: proc(c: ^Chat, p, n: int) -> int {
	ls := chat_ls(c, p)
	for _ in 0 ..< abs(n) {
		if n > 0 {
			le := chat_le(c, ls)
			if le >= len(c.input) {
				break
			}
			ls = le + 1
		} else {
			if ls == 0 {
				break
			}
			ls = chat_ls(c, ls - 1)
		}
	}
	return ls
}

@(private = "file")
chat_line_index :: proc(c: ^Chat, p: int) -> int {
	return strings.count(string(c.input[:chat_ls(c, p)]), "\n")
}

// ---------------------------------------------------------------- words

// The message's words: the shared motions (motion.odin), a chip a word of its own.
@(private = "file")
chat_w :: proc(c: ^Chat, from: int) -> int {
	return next_word_start(c.input[:], from, chips = true)
}

@(private = "file")
chat_b :: proc(c: ^Chat, from: int) -> int {
	return prev_word_start(c.input[:], from, chips = true)
}

@(private = "file")
chat_e :: proc(c: ^Chat, from: int) -> int {
	return next_word_end(c.input[:], from, chips = true)
}

// ---------------------------------------------------------------- register, undo

@(private = "file")
chat_reg_free :: proc(r: ^Chat_Register) {
	delete(r.text, runtime.heap_allocator())
	code_sels_free(&r.chips)
	delete(r.chips)
	r^ = {}
}

@(private = "file")
chat_reg_set :: proc(c: ^Chat, lo, hi: int, linewise: bool) {
	chat_reg_free(&c.reg)
	text := string(c.input[lo:hi])
	k := chat_chips_before(c, lo)
	n := strings.count(text, SEL_CHIP)
	c.reg.text = strings.clone(text, runtime.heap_allocator())
	for i in k ..< k + n {
		append(&c.reg.chips, code_sel_clone(c.draft[i]))
	}
	c.reg.linewise = linewise
}

// Inserts `text` (SEL_CHIP for each of `chips`, cloned) at byte `pos`.
@(private = "file")
chat_input_put :: proc(c: ^Chat, pos: int, text: string, chips: []Code_Sel) {
	k := chat_chips_before(c, pos)
	inject_at(&c.input, pos, ..transmute([]u8)text)
	for sel, i in chips {
		inject_at(&c.draft, k + i, code_sel_clone(sel))
	}
}

@(private = "file")
chat_snap_make :: proc(c: ^Chat) -> Chat_Snap {
	s := Chat_Snap{text = make([]u8, len(c.input), runtime.heap_allocator()), cur = c.cur}
	copy(s.text, c.input[:])
	for sel in c.draft {
		append(&s.chips, code_sel_clone(sel))
	}
	return s
}

@(private = "file")
chat_snap_free :: proc(s: ^Chat_Snap) {
	delete(s.text, runtime.heap_allocator())
	code_sels_free(&s.chips)
	delete(s.chips)
}

@(private = "file")
chat_snap_same :: proc(c: ^Chat, s: Chat_Snap) -> bool {
	if string(s.text) != string(c.input[:]) || len(s.chips) != len(c.draft) {
		return false
	}
	for a, i in s.chips {
		b := c.draft[i]
		if a.path != b.path || a.text != b.text || a.start_line != b.start_line || a.start_col != b.start_col || a.end_line != b.end_line || a.end_col != b.end_col {
			return false
		}
	}
	return true
}

// The message now is an undo step (before a change).
chat_snap :: proc(c: ^Chat) {
	if n := len(c.undo); n > 0 && chat_snap_same(c, c.undo[n - 1]) {
		return
	}
	append(&c.undo, chat_snap_make(c))
	if len(c.undo) > CHAT_UNDO_MAX {
		chat_snap_free(&c.undo[0])
		ordered_remove(&c.undo, 0)
	}
	chat_snaps_clear(&c.redo)
}

@(private)
chat_snaps_clear :: proc(list: ^[dynamic]Chat_Snap) {
	for &s in list {
		chat_snap_free(&s)
	}
	clear(list)
}

@(private = "file")
chat_snap_apply :: proc(c: ^Chat, s: ^Chat_Snap) {
	code_sels_free(&c.draft)
	clear(&c.input)
	append(&c.input, ..s.text)
	for sel in s.chips {
		append(&c.draft, code_sel_clone(sel))
	}
	c.cur = s.cur
	c.peek = 0
	c.dvis = .None
}

// u (redo: Ctrl-R).
@(private = "file")
chat_undo :: proc(c: ^Chat, redo: bool) {
	from, to := &c.undo, &c.redo
	if redo {
		from, to = &c.redo, &c.undo
	}
	for len(from) > 0 && chat_snap_same(c, from[len(from) - 1]) {
		s := pop(from)
		chat_snap_free(&s)
	}
	if len(from) == 0 {
		chat_set_status(c, "already at the newest change" if redo else "already at the oldest change", false)
		return
	}
	s := pop(from)
	append(to, chat_snap_make(c))
	chat_snap_apply(c, &s)
	chat_snap_free(&s)
	chat_vim_clamp(c)
	chat_set_status(c, "", false)
}

// Frees the modes' state (chat_stop).
chat_vim_free :: proc(c: ^Chat) {
	for k in c.tmarks {
		delete(k)
	}
	delete(c.tmarks)
	chat_reg_free(&c.reg)
	chat_snaps_clear(&c.undo)
	delete(c.undo)
	chat_snaps_clear(&c.redo)
	delete(c.redo)
}

// ---------------------------------------------------------------- operators

// d, c, or y over bytes [lo, hi) of the message.
@(private = "file")
chat_vim_apply :: proc(c: ^Chat, op: u8, from, to: int) {
	lo, hi := clamp(from, 0, len(c.input)), clamp(to, 0, len(c.input))
	if hi <= lo {
		if op == 'c' {
			chat_insert_mode(c)
		}
		return
	}
	switch op {
	case 'y':
		chat_reg_set(c, lo, hi, false)
		c.cur = lo
	case 'd', 'c':
		chat_snap(c)
		chat_reg_set(c, lo, hi, false)
		chat_input_remove(c, lo, hi)
		c.cur = lo
		if op == 'c' {
			chat_insert_mode(c, false)
		}
	}
}

// dd, cc, yy (and d j, d k): `n` whole lines from the cursor's.
@(private = "file")
chat_vim_lines :: proc(c: ^Chat, op: u8, n: int) {
	first := chat_ls(c, c.cur)
	last := chat_le(c, chat_line_step(c, c.cur, n - 1))
	switch op {
	case 'y':
		chat_reg_set(c, first, last, true)
	case 'c':
		chat_snap(c)
		chat_reg_set(c, first, last, true)
		chat_input_remove(c, first, last) // the lines' text; one empty line stays
		c.cur = first
		chat_insert_mode(c, false)
	case 'd':
		chat_snap(c)
		chat_reg_set(c, first, last, true)
		lo, hi := first, last
		if hi < len(c.input) {
			hi += 1 // its line break
		} else if lo > 0 {
			lo -= 1 // the last line: the break before it
		}
		chat_input_remove(c, lo, hi)
		c.cur = chat_first_non_blank(c, chat_ls(c, lo if lo < len(c.input) else max(lo - 1, 0)))
	}
}

// p (after) and P (before).
@(private = "file")
chat_vim_put :: proc(c: ^Chat, after: bool, n: int) {
	if len(c.reg.text) == 0 && !c.reg.linewise {
		chat_set_status(c, "nothing to put: d, c, or y first", false)
		return
	}
	chat_snap(c)
	for _ in 0 ..< n {
		if c.reg.linewise {
			if after {
				le := chat_le(c, c.cur)
				chat_input_put(c, le, "\n", nil)
				chat_input_put(c, le + 1, c.reg.text, c.reg.chips[:])
				c.cur = le + 1
			} else {
				ls := chat_ls(c, c.cur)
				chat_input_put(c, ls, c.reg.text, c.reg.chips[:])
				chat_input_put(c, ls + len(c.reg.text), "\n", nil)
				c.cur = ls
			}
			continue
		}
		at := c.cur
		if after && at < len(c.input) && c.input[at] != '\n' {
			at = next_cp(c.input[:], at)
		}
		chat_input_put(c, at, c.reg.text, c.reg.chips[:])
		c.cur = at + len(c.reg.text)
		if c.cur > at {
			c.cur = prev_cp(c.input[:], c.cur) // on the last character put
		}
	}
	chat_vim_clamp(c)
}

// The range a motion key covers from the cursor for an operator; ok is false for a key
// that is not a motion.
@(private = "file")
chat_vim_range :: proc(c: ^Chat, op: u8, r: rune, n: int) -> (lo, hi: int, ok: bool) {
	cur := c.cur
	switch r {
	case 'w':
		if op == 'c' && is_empty_line_at(c.input[:], cur) {
			return cur, cur, true // cw on an empty line: nothing to change, as in Vim
		}
		if op == 'c' && word_class(c.input[:], cur, chips = true) != .Blank {
			return cur, next_cp(c.input[:], chat_cw_end(c, cur, n)), true // cw is ce
		}
		p := cur
		for _ in 0 ..< n {
			p = chat_w(c, p)
		}
		// dw at the line's last word (or before an empty line) stops at the line's end,
		// as in Vim.
		if le := chat_le(c, cur); p > le && le > cur {
			p = le
		}
		return cur, p, true
	case 'b':
		p := cur
		for _ in 0 ..< n {
			p = chat_b(c, p)
		}
		return p, cur, true
	case 'e':
		p := cur
		for _ in 0 ..< n {
			p = chat_e(c, p)
		}
		return cur, next_cp(c.input[:], p), true
	case '$':
		return cur, chat_le(c, cur), true
	case '0':
		return chat_ls(c, cur), cur, true
	case '^':
		f := chat_first_non_blank(c, chat_ls(c, cur))
		return min(f, cur), max(f, cur), true
	case 'h':
		p := cur
		ls := chat_ls(c, cur)
		for _ in 0 ..< n {
			if p <= ls {
				break
			}
			p = prev_cp(c.input[:], p)
		}
		return p, cur, true
	case 'l':
		p := cur
		le := chat_le(c, cur)
		for _ in 0 ..< n {
			if p >= le {
				break
			}
			p = next_cp(c.input[:], p)
		}
		return cur, p, true
	}
	return 0, 0, false
}

// cw on a word: to the end of the n-th word (as ce), not over the space after it.
@(private = "file")
chat_cw_end :: proc(c: ^Chat, cur, n: int) -> int {
	p := word_run_end(c.input[:], cur, chips = true)
	for _ in 1 ..< n {
		p = chat_e(c, p)
	}
	return p
}

// ---------------------------------------------------------------- keys

// One key of Normal mode (the app calls it for every key but the Ctrl and Cmd ones:
// chat_vim_ctrl). Esc with nothing pending gives the keyboard to the code.
chat_vim_key :: proc(app: ^App, ev: Event) {
	c := &app.chat
	if c.focus == .Transcript {
		chat_vim_transcript(app, ev)
		return
	}
	defer {
		chat_vim_clamp(c)
	}
	switch e in ev {
	case Key:
		#partial switch e {
		case .Escape:
			if c.vim_op != 0 || c.vim_count > 0 || c.vim_g || c.vim_find != 0 {
				chat_vim_reset(c)
				return
			}
			if c.dvis != .None {
				c.dvis = .None // Esc ends the selection first
				return
			}
			c.keys = false
		case .Enter:
			chat_vim_reset(c)
			chat_send(app)
		case .Backspace, .Left:
			chat_vim_rune(app, 'h')
		case .Right:
			chat_vim_rune(app, 'l')
		case .Down:
			chat_vim_rune(app, 'j')
		case .Up:
			chat_vim_rune(app, 'k')
		}
	case rune:
		chat_vim_rune(app, e)
	}
}

@(private = "file")
chat_vim_rune :: proc(app: ^App, r: rune) {
	c := &app.chat
	if c.vim_find != 0 {
		// f, F, t, T: this key is the character.
		kind := c.vim_find
		n := max(c.vim_count, 1)
		c.vim_find, c.vim_count = 0, 0
		app.last_find = {kind, r}
		chat_dfind(c, kind, r, n, false)
		return
	}
	if (r >= '1' && r <= '9') || (r == '0' && c.vim_count > 0) {
		c.vim_count = min(c.vim_count * 10 + int(r - '0'), 9999)
		return
	}
	count := c.vim_count
	n := max(count, 1)
	c.vim_count = 0
	if c.vim_g {
		c.vim_g = false
		op := c.vim_op
		c.vim_op = 0
		if r == 'g' && op == 0 {
			ls := chat_line_step(c, 0, n - 1)
			c.cur = chat_first_non_blank(c, ls)
		}
		return
	}
	if c.dvis != .None && chat_dvisual_key(app, r, n) {
		return
	}
	if c.vim_op != 0 {
		op := c.vim_op
		n *= max(c.vim_op_count, 1)
		c.vim_op, c.vim_op_count = 0, 0
		switch {
		case rune(op) == r:
			chat_vim_lines(c, op, n)
		case r == 'j':
			chat_vim_lines(c, op, n + 1)
		case r == 'k':
			c.cur = chat_line_step(c, c.cur, -n)
			chat_vim_lines(c, op, n + 1)
		case:
			if lo, hi, ok := chat_vim_range(c, op, r, n); ok {
				chat_vim_apply(c, op, lo, hi)
			}
		}
		c.want = chat_col(c, c.cur)
		return
	}
	switch r {
	case 'h', 'l', 'w', 'b', 'e', '0', '^', '$':
		// The code reader's motions (motion.odin), on the message: a chip is one
		// character and one word.
		text := c.input[:]
		switch r {
		case 'h':
			c.cur = text_chars_left(text, c.cur, n)
		case 'l':
			c.cur = text_chars_right(text, c.cur, n)
		case 'w', 'b':
			c.cur = text_word_starts(text, c.cur, n, back = r == 'b', chips = true)
		case 'e':
			c.cur = text_word_ends(text, c.cur, n, chips = true)
		case '0':
			c.cur = text_line_start(text, c.cur)
		case '^':
			c.cur = chat_first_non_blank(c, chat_ls(c, c.cur))
		case '$':
			c.cur = text_line_end(text, chat_line_step(c, c.cur, n - 1)) // 3$: two lines down
		}
		c.want = max(int) if r == '$' else chat_col(c, c.cur)
	case 'f', 'F', 't', 'T':
		c.vim_find, c.vim_count = u8(r), count
	case ';', ',':
		f := app.last_find
		if f.kind == 0 {
			chat_set_status(c, "no f, F, t, or T to repeat yet", false)
			return
		}
		chat_dfind(c, f.kind if r == ';' else char_find_reverse(f.kind), f.ch, n, true)
	case 'v', 'V':
		c.dvis, c.danchor = .Char if r == 'v' else .Line, c.cur
	case 'j', 'k':
		if r == 'k' && chat_line_index(c, c.cur) == 0 {
			if c.dvis == .None {
				chat_vim_enter_transcript(app)
			}
			return
		}
		ls := chat_line_step(c, c.cur, n if r == 'j' else -n)
		c.cur = chat_at_col(c, ls, c.want)
	case 'g':
		c.vim_g = true
		c.vim_count = count
	case 'G':
		lines := strings.count(string(c.input[:]), "\n") + 1
		line := min(count, lines) if count > 0 else lines
		c.cur = chat_first_non_blank(c, chat_line_step(c, 0, line - 1))
	case 'd', 'c', 'y':
		c.vim_op, c.vim_op_count = u8(r), count
	case 'x':
		lo, hi, _ := chat_vim_range(c, 'd', 'l', n)
		chat_vim_apply(c, 'd', lo, hi)
	case 'X':
		lo, hi, _ := chat_vim_range(c, 'd', 'h', n)
		chat_vim_apply(c, 'd', lo, hi)
	case 'D':
		chat_vim_apply(c, 'd', c.cur, chat_le(c, c.cur))
	case 'C':
		chat_vim_apply(c, 'c', c.cur, chat_le(c, c.cur))
	case 's':
		lo, hi, _ := chat_vim_range(c, 'c', 'l', n)
		chat_vim_apply(c, 'c', lo, hi)
	case 'S':
		chat_vim_lines(c, 'c', n)
	case 'p', 'P':
		chat_vim_put(c, r == 'p', n)
	case 'u':
		chat_undo(c, false)
	case 'i':
		chat_insert_mode(c)
	case 'a':
		chat_insert_mode(c)
		if c.cur < len(c.input) && c.input[c.cur] != '\n' {
			c.cur = next_cp(c.input[:], c.cur)
		}
	case 'I':
		chat_insert_mode(c)
		c.cur = chat_first_non_blank(c, chat_ls(c, c.cur))
	case 'A':
		chat_insert_mode(c)
		c.cur = chat_le(c, c.cur)
	case 'o', 'O':
		chat_insert_mode(c)
		at := chat_le(c, c.cur) if r == 'o' else chat_ls(c, c.cur)
		chat_input_put(c, at, "\n", nil)
		c.cur = at + 1 if r == 'o' else at
	}
}

// f, F, t, T in the message: on the cursor's line, as in the code (motion.odin).
@(private = "file")
chat_dfind :: proc(c: ^Chat, kind: u8, ch: rune, n: int, repeat: bool) {
	text := c.input[:]
	to, ok := char_find_target(text, text_line_start(text, c.cur), text_line_end(text, c.cur), c.cur, kind, ch, n, repeat)
	if !ok {
		chat_set_status(c, "not found on this line", false)
		return
	}
	c.cur = to
	c.want = chat_col(c, c.cur)
}

// The selection in the message: bytes [lo, hi) of c.input (as the code's: text_span).
chat_dselection :: proc(c: ^Chat) -> (lo, hi: int, ok: bool) {
	if c.focus != .Draft || c.vim != .Normal {
		return 0, 0, false
	}
	return text_span(c.input[:], c.dvis, c.danchor, c.cur)
}

// The selected text for the clipboard (Cmd-C): each chip as its reference
// (path:lines), as the chat's own register keeps chips whole.
chat_dselection_text :: proc(c: ^Chat, allocator := context.temp_allocator) -> (string, bool) {
	lo, hi, ok := chat_dselection(c)
	if !ok {
		return "", false
	}
	b := strings.builder_make(allocator)
	k := chat_chips_before(c, lo)
	for r in string(c.input[lo:hi]) {
		if r == SEL_CHIP_RUNE && k < len(c.draft) {
			strings.write_string(&b, code_sel_ref(c.draft[k]))
			k += 1
		} else {
			strings.write_rune(&b, r)
		}
	}
	return strings.to_string(b), true
}

// Cmd-C with a selection in the message: its text to the clipboard (chips as their
// references); the selection ends, the cursor at its start. False when none.
chat_dcopy :: proc(app: ^App) -> bool {
	c := &app.chat
	lo, _, ok := chat_dselection(c)
	text, has := chat_dselection_text(c)
	if !ok || !has {
		return false
	}
	if app.copy == nil || !app.copy(text) {
		chat_set_status(c, "cannot copy to the clipboard", true)
		return false
	}
	c.dvis = .None
	c.cur = lo
	c.want = chat_col(c, c.cur)
	chat_set_status(c, "copied to the clipboard", false)
	return true
}

// Keys on a selection in the message (v, V): y copies it to the chat's register (p
// puts it back, chips too), d x delete it, c s change it, and with V (or X D Y C S) whole
// lines; v and V switch or end it. Motions are not handled here: they move the cursor,
// so the selection follows. Returns true when the key was used.
@(private = "file")
chat_dvisual_key :: proc(app: ^App, r: rune, n: int) -> bool {
	c := &app.chat
	lo, hi, ok := chat_dselection(c)
	if !ok {
		c.dvis = .None
		return false
	}
	lines := c.dvis == .Line
	switch r {
	case 'v', 'V':
		kind := Visual_Kind.Char if r == 'v' else .Line
		c.dvis = .None if c.dvis == kind else kind
		return true
	case 'X', 'D', 'Y', 'C', 'S':
		lines = true
		lo = text_line_start(c.input[:], lo)
	case 'y', 'd', 'x', 'c', 's':
	case 'p', 'P', 'u', 'U', '~', 'r', 'J', '>', '<', '=':
		chat_set_status(c, "with a selection: y copies, d deletes, c changes (Esc ends it)", false)
		return true
	case:
		return false // a motion or an Insert key: as usual
	}
	c.dvis = .None
	count := strings.count(string(c.input[lo:max(hi - 1, lo)]), "\n") + 1 // lines it touches
	switch r {
	case 'y', 'Y':
		if lines {
			c.cur = lo
			chat_vim_lines(c, 'y', count)
		} else {
			chat_reg_set(c, lo, hi, false)
			c.cur = lo
		}
		chat_set_status(c, "copied to the chat's register: p puts it (Cmd-C copies to the clipboard)", false)
	case 'd', 'x', 'X', 'D':
		if lines {
			c.cur = lo
			chat_vim_lines(c, 'd', count)
		} else {
			chat_vim_apply(c, 'd', lo, hi)
		}
	case 'c', 's', 'C', 'S':
		if lines {
			c.cur = lo
			chat_vim_lines(c, 'c', count)
		} else {
			chat_vim_apply(c, 'c', lo, hi)
		}
	}
	c.want = chat_col(c, c.cur)
	return true
}

// Ctrl-R redo; Ctrl-D, Ctrl-U half a page of the transcript (its cursor row too while
// it has it). Returns false for other keys.
chat_vim_ctrl :: proc(app: ^App, r: rune) -> bool {
	c := &app.chat
	switch r {
	case 'r':
		if c.focus == .Draft {
			chat_undo(c, true)
		}
	case 'd', 'u':
		half := max(c.view_rows / 2, 1)
		n := half if r == 'd' else -half
		if c.focus == .Transcript {
			chat_trow_move(app, n)
			chat_tmark(c)
		} else {
			chat_scroll(c, n, len(c.rows))
		}
	case:
		return false
	}
	return true
}

// ---------------------------------------------------------------- the transcript

// The transcript (VIEW) is read-only text with a cursor on a character, a byte of
// c.doc. h l w b e 0 ^ $ f F t T ; , are the code reader's motions (motion.odin: the
// same procedures), on the transcript's lines; j k move by the rows shown, keeping a
// cell. v and V select as in the reader (visual_span), y copies the selection.

// Wraps again when the transcript changed since the last frame, so keys see its rows.
@(private = "file")
chat_trows :: proc(c: ^Chat) -> [][2]int {
	if c.rows_cols > 0 && c.rows_doc != c.doc {
		chat_wrap(c, c.rows_cols)
	}
	return c.rows[:]
}

// The transcript row its cursor is on (c.rows: the last wrap). The space where a row
// wraps belongs to the row before it. In a table, the row that draws the cursor's byte.
chat_trow :: proc(c: ^Chat) -> int {
	return chat_row_of(c, c.tpos)
}

// The cells from the start of row `row` to byte `pos` in it, as the pane draws them.
chat_row_col :: proc(c: ^Chat, row, pos: int) -> int {
	if t, _, ok := chat_row_table(c, row); ok {
		return md_table_col(t, pos)
	}
	r := c.rows[row]
	col, p := 0, r[0]
	for p < min(pos, r[1]) {
		col += TAB_WIDTH - col % TAB_WIDTH if c.doc.text[p] == '\t' else 1
		p = next_cp(c.doc.text, p)
	}
	return col
}

// The character of row `row` at cell `col`, never past its last one (in a table: the
// last character drawn at or before the cell).
chat_row_at :: proc(c: ^Chat, row, col: int) -> int {
	if t, k, ok := chat_row_table(c, row); ok {
		return md_table_at(t, k, col)
	}
	r := c.rows[row]
	text := c.doc.text
	p, cc := r[0], 0
	for p < r[1] {
		w := TAB_WIDTH - cc % TAB_WIDTH if text[p] == '\t' else 1
		n := next_cp(text, p)
		if cc + w > col || n >= r[1] {
			return p
		}
		cc += w
		p = n
	}
	return p
}

// Keeps the cursor row in view.
chat_trow_show :: proc(c: ^Chat) {
	if len(c.rows) == 0 {
		return
	}
	row := chat_trow(c)
	view := max(c.view_rows, 1)
	if row < c.scroll {
		c.scroll = row
	} else if row >= c.scroll + view {
		c.scroll = row - view + 1
	}
	c.follow = false
}

// The cursor to byte `pos` (a motion along the text): j and k keep its cell from now. In
// a table, a byte it hides gives the nearest one it shows, in the motion's direction.
@(private = "file")
chat_tset :: proc(c: ^Chat, pos: int) {
	dir := 1 if pos >= c.tpos else -1
	c.tpos = valid_cursor(c.doc, pos)
	if len(chat_trows(c)) > 0 {
		c.tpos = chat_shown(c, c.tpos, dir)
		c.twant = chat_row_col(c, chat_trow(c), c.tpos)
	}
	chat_trow_show(c)
}

// j, k, Ctrl-D, Ctrl-U: `n` rows down (up), at the kept cell. Past the last row: the
// message.
@(private = "file")
chat_trow_move :: proc(app: ^App, n: int) {
	c := &app.chat
	rows := chat_trows(c)
	if len(rows) == 0 || c.doc == nil {
		return
	}
	row := chat_trow(c) + n
	if row >= len(rows) {
		chat_tleave(c) // past the last row: the message
		return
	}
	c.tpos = chat_row_at(c, clamp(row, 0, len(rows) - 1), c.twant)
	chat_trow_show(c)
}

// The keyboard back to the message; a selection in the transcript ends.
@(private = "file")
chat_tleave :: proc(c: ^Chat) {
	chat_search_cancel(c)
	c.focus = .Draft
	c.tvis = .None
	c.vim_find = 0
}

@(private = "file")
chat_vim_enter_transcript :: proc(app: ^App) {
	c := &app.chat
	rows := chat_trows(c)
	if c.doc == nil || len(rows) == 0 || c.tab != .Chat {
		chat_set_status(c, "nothing above: the conversation is empty", false)
		return
	}
	last := len(rows) - 1
	row := max(min(c.scroll + max(c.view_rows, 1) - 1, last), 0) // the lowest row on screen
	c.twant = c.want // the message's column
	c.tpos = chat_row_at(c, row, c.twant)
	c.tvis = .None
	c.focus, c.tfrom = .Transcript, c.vim
	chat_trow_show(c)
	chat_tmark(c)
}

// Records the cursor as this thread's place last read in the transcript.
@(private = "file")
chat_tmark :: proc(c: ^Chat) {
	if c.doc == nil {
		return
	}
	if _, ok := c.tmarks[c.thread_id]; !ok {
		c.tmarks[strings.clone(c.thread_id)] = 0
	}
	c.tmarks[c.thread_id] = c.tpos
}

// Shift-Tab in the Chat tab. From the message (Insert or Normal mode, any line): the
// transcript, at the place last read in this thread, else (the first time) at the
// start of the lowest row on screen. From the transcript: the message, its cursor and
// mode as they were. An empty transcript keeps the keyboard in the message.
chat_view_toggle :: proc(app: ^App) {
	c := &app.chat
	if c.tab != .Chat || c.pick != .None {
		return
	}
	chat_vim_reset(c)
	c.vim_find = 0
	if c.focus == .Transcript {
		chat_tmark(c)
		chat_tleave(c)
		c.vim = c.tfrom
		chat_set_status(c, "", false)
		return
	}
	rows := chat_trows(c)
	if c.doc == nil || len(rows) == 0 {
		chat_set_status(c, "nothing to read yet: the conversation is empty", false)
		return
	}
	if pos, ok := c.tmarks[c.thread_id]; ok {
		c.tpos = chat_shown(c, valid_cursor(c.doc, pos), 1)
		c.twant = chat_row_col(c, chat_trow(c), c.tpos)
	} else {
		row := max(min(c.scroll + max(c.view_rows, 1) - 1, len(rows) - 1), 0)
		c.tpos, c.twant = chat_row_at(c, row, 0), 0
	}
	c.tvis = .None
	c.focus, c.tfrom, c.vim = .Transcript, c.vim, .Normal
	chat_trow_show(c)
	chat_tmark(c)
}

// The selection in the transcript: bytes [lo, hi) of c.doc.
chat_tselection :: proc(c: ^Chat) -> (lo, hi: int, ok: bool) {
	return visual_span(c.doc, c.tvis, c.tanchor, c.tpos)
}

// y or Cmd-C with a selection in the transcript: it goes to the clipboard and ends; the
// cursor goes to its start, as in the reader. False when nothing is selected.
chat_tcopy :: proc(app: ^App) -> bool {
	c := &app.chat
	lo, hi, ok := chat_tselection(c)
	if !ok {
		return false
	}
	buf := strings.builder_make(context.temp_allocator)
	text := visual_span_text(c.doc, c.tvis, lo, hi, &buf)
	if app.copy == nil || !app.copy(text) {
		chat_set_status(c, "cannot copy to the clipboard", true)
		return false
	}
	chat_set_status(c, visual_copied(c.doc, c.tvis, lo, hi, text), false)
	c.tvis = .None
	chat_tset(c, lo)
	return true
}

@(private = "file")
chat_vim_transcript :: proc(app: ^App, ev: Event) {
	c := &app.chat
	if c.doc == nil || len(chat_trows(c)) == 0 {
		chat_tleave(c)
		return
	}
	defer chat_tmark(c)
	d := c.doc
	if c.search.typing {
		chat_search_key(app, ev) // the / input (chat_search.odin)
		return
	}
	if c.vim_find != 0 {
		// f, F, t, T: this key is the character (another key cancels).
		kind := c.vim_find
		c.vim_find = 0
		n := max(c.vim_count, 1)
		c.vim_count = 0
		if r, ok := ev.(rune); ok {
			app.last_find = {kind, r}
			chat_tfind(c, kind, r, n, false)
		}
		return
	}
	switch e in ev {
	case Key:
		#partial switch e {
		case .Escape:
			switch {
			case c.vim_count > 0 || c.vim_g || c.vim_z || c.vim_op != 0:
				chat_vim_reset(c)
			case c.tvis != .None:
				c.tvis = .None
			case chat_search_hide(c):
				chat_set_status(c, "", false) // the / marks hidden; n or N shows them again
			case:
				c.keys = false
			}
		case .Enter:
			chat_trow_open(app)
		case .Down, .Up, .Left, .Right, .Backspace:
			r := 'j' if e == .Down else 'k' if e == .Up else 'l' if e == .Right else 'h'
			chat_vim_transcript(app, r) // with the count typed before
		}
		return
	case rune:
		r := e
		if (r >= '1' && r <= '9') || (r == '0' && c.vim_count > 0) {
			c.vim_count = min(c.vim_count * 10 + int(r - '0'), 9999)
			return
		}
		n := max(c.vim_count, 1)
		count := c.vim_count
		c.vim_count = 0
		switch {
		case c.vim_g:
			c.vim_g = false
			if r == 'g' {
				row := min(count - 1, len(c.rows) - 1) if count > 0 else 0
				c.tpos, c.twant = chat_row_at(c, row, 0), 0
				chat_trow_show(c)
			}
			return
		case c.vim_z:
			c.vim_z = false
			if r == 'a' || r == 'o' || r == 'c' {
				chat_trow_toggle(app)
			}
			return
		case c.vim_op == 'y':
			c.vim_op = 0
			if r == 'y' {
				chat_trow_copy(app)
			}
			return
		}
		switch r {
		case 'h':
			chat_tset(c, chars_left(d, c.tpos, n))
		case 'l':
			chat_tset(c, chars_right(d, c.tpos, n))
		case 'w', 'b':
			chat_tset(c, word_starts(d, c.tpos, n, back = r == 'b'))
		case 'e':
			chat_tset(c, word_ends(d, c.tpos, n))
		case '0':
			chat_tset(c, line_start(d, line_of(d, c.tpos)))
		case '^':
			chat_tset(c, first_non_blank(d, line_of(d, c.tpos)))
		case '$':
			line := min(line_of(d, c.tpos) + n - 1, line_count(d) - 1) // 3$: two lines down
			chat_tset(c, last_char(d, line))
			c.twant = max(int)
		case 'f', 'F', 't', 'T':
			c.vim_find = u8(r)
			c.vim_count = count
		case ';', ',':
			f := app.last_find
			if f.kind == 0 {
				chat_set_status(c, "no f, F, t, or T to repeat yet", false)
				return
			}
			chat_tfind(c, f.kind if r == ';' else char_find_reverse(f.kind), f.ch, n, true)
		case 'j':
			chat_trow_move(app, n)
		case 'k':
			chat_trow_move(app, -n)
		case 'g':
			c.vim_g = true
			c.vim_count = count
		case 'G':
			row := min(count - 1, len(c.rows) - 1) if count > 0 else len(c.rows) - 1
			c.tpos, c.twant = chat_row_at(c, row, 0), 0
			chat_trow_show(c)
		case 'v', 'V':
			kind := Visual_Kind.Char if r == 'v' else .Line
			switch {
			case c.tvis == kind:
				c.tvis = .None
			case c.tvis != .None:
				c.tvis = kind
			case:
				c.tvis, c.tanchor = kind, c.tpos
			}
		case '/':
			chat_search_start(c)
		case 'n', 'N':
			for _ in 0 ..< n {
				chat_search_next(c, r == 'n')
			}
		case 'z':
			c.vim_z = true
		case 'y':
			if c.tvis != .None {
				chat_tcopy(app)
			} else {
				c.vim_op = 'y'
			}
		case 'i', 'a', 'I', 'A', 'o', 'O':
			chat_tleave(c)
			chat_vim_rune(app, r)
		case 'x', 'X', 'd', 'D', 'c', 'C', 's', 'S', 'p', 'P', 'u':
			chat_set_status(c, "the transcript is read-only: i (or j on the last row) goes back to the message", false)
		}
	}
}

// f, F, t, T in the transcript: on the cursor's line, as in the reader.
@(private = "file")
chat_tfind :: proc(c: ^Chat, kind: u8, ch: rune, n: int, repeat: bool) {
	d := c.doc
	line := line_of(d, c.tpos)
	to, ok := char_find_target(d.text, line_start(d, line), line_end(d, line), c.tpos, kind, ch, n, repeat)
	if !ok {
		chat_set_status(c, "not found on this line", false)
		return
	}
	chat_tset(c, to)
}

// Of the ranges `starts`/`ends` on the cursor's row [lo, hi): the one under the cursor,
// else the first after it, else the first on the row; -1 when the row has none.
@(private = "file")
chat_tpick :: proc(c: ^Chat, lo, hi: int, starts, ends: []int) -> int {
	first, after := -1, -1
	for s, i in starts {
		if ends[i] <= lo || s >= hi {
			continue // not on the row (one that wraps onto it is)
		}
		if c.tpos >= s && c.tpos < ends[i] {
			return i
		}
		if first < 0 {
			first = i
		}
		if after < 0 && s > c.tpos {
			after = i
		}
	}
	return after if after >= 0 else first
}

// The cursor's row: the bytes it shows.
@(private = "file")
chat_trow_range :: proc(c: ^Chat) -> (lo, hi: int, ok: bool) {
	if len(c.rows) == 0 || c.doc == nil {
		return 0, 0, false
	}
	row := c.rows[chat_trow(c)]
	return row[0], max(row[1], row[0] + 1), true
}

@(private = "file")
chat_link_spans :: proc(c: ^Chat) -> (starts, ends: []int) {
	starts = make([]int, len(c.links), context.temp_allocator)
	ends = make([]int, len(c.links), context.temp_allocator)
	for l, i in c.links {
		starts[i], ends[i] = l.start, l.end
	}
	return
}

@(private = "file")
chat_chip_spans :: proc(c: ^Chat) -> (starts, ends: []int) {
	starts = make([]int, len(c.sel_rows), context.temp_allocator)
	ends = make([]int, len(c.sel_rows), context.temp_allocator)
	for s, i in c.sel_rows {
		starts[i], ends[i] = s.start, s.end
	}
	return
}

// Enter in the transcript: the file reference under the cursor (else the next one on
// its row, else the row's first), or the chip's code there the same way.
@(private = "file")
chat_trow_open :: proc(app: ^App) {
	c := &app.chat
	lo, hi, ok := chat_trow_range(c)
	if !ok {
		return
	}
	if _, dest, is_link := chat_md_link_at(c, c.tpos); is_link {
		chat_open_md_link(app, dest) // a table's [label](target) under the cursor
		return
	}
	ls, le := chat_link_spans(c)
	ss, se := chat_chip_spans(c)
	l := chat_tpick(c, lo, hi, ls, le)
	s := chat_tpick(c, lo, hi, ss, se)
	under :: proc(c: ^Chat, i: int, starts, ends: []int) -> bool {
		return i >= 0 && c.tpos >= starts[i] && c.tpos < ends[i]
	}
	switch {
	case under(c, s, ss, se) && !under(c, l, ls, le):
		chat_sel_toggle(c, c.sel_rows[s].item, c.sel_rows[s].sel) // the ▸ mark
	case l >= 0:
		chat_open_link(app, c.links[l])
	case s >= 0:
		chat_sel_toggle(c, c.sel_rows[s].item, c.sel_rows[s].sel)
	case:
		chat_set_status(c, "nothing to open on this line", false)
	}
}

// za in the transcript: shows or hides the code of the chip under the cursor (else on
// its row).
@(private = "file")
chat_trow_toggle :: proc(app: ^App) {
	c := &app.chat
	lo, hi, ok := chat_trow_range(c)
	if !ok {
		return
	}
	ss, se := chat_chip_spans(c)
	if s := chat_tpick(c, lo, hi, ss, se); s >= 0 {
		chat_sel_toggle(c, c.sel_rows[s].item, c.sel_rows[s].sel)
		return
	}
	chat_set_status(c, "no code chip on this line", false)
}

// yy in the transcript: the cursor's whole line to the clipboard.
@(private = "file")
chat_trow_copy :: proc(app: ^App) {
	c := &app.chat
	if c.doc == nil {
		return
	}
	d := c.doc
	line := line_of(d, c.tpos)
	text := string(d.text[line_start(d, line):line_end(d, line)])
	if app.copy == nil || !app.copy(text) {
		chat_set_status(c, "cannot copy to the clipboard", true)
		return
	}
	chat_set_status(c, "copied the line", false)
}
