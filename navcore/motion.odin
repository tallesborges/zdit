package navcore

import "core:fmt"
import "core:unicode"
import "core:unicode/utf8"

import "../syntax"

// Word motions shared by the code reader and the chat input (w, b, e), as in Vim. A word
// is a run of letters, digits, and _, or a run of other non-blank characters. An empty
// line is a word of its own for w and b, not for e. With `chips`, a chat chip
// (SEL_CHIP_RUNE) is a word of one character. Positions are byte offsets at code point
// starts. The end of the text is len(text): each caller decides what it means (the
// reader's cursor goes to the last character; the chat's operators end their range
// there, and its Normal cursor is clamped onto a character).

Word_Class :: enum u8 {
	Blank,
	Punct,
	Word,
	Chip,
}

word_class :: proc(text: []u8, p: int, chips := false) -> Word_Class {
	if p < 0 || p >= len(text) {
		return .Blank
	}
	c := text[p]
	if c < 0x80 {
		switch {
		case c == ' ' || c == '\t' || c == '\n' || c == '\r':
			return .Blank
		case c == '_', c >= '0' && c <= '9', c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z':
			return .Word
		}
		return .Punct
	}
	r, _ := utf8.decode_rune(text[p:])
	switch {
	case chips && r == SEL_CHIP_RUNE:
		return .Chip
	case unicode.is_space(r):
		return .Blank
	case unicode.is_letter(r), unicode.is_digit(r), unicode.is_combining(r):
		return .Word
	}
	return .Punct
}

// An empty line counts as a word, as in Vim.
is_empty_line_at :: proc(text: []u8, p: int) -> bool {
	if p >= len(text) || (p > 0 && text[p - 1] != '\n') {
		return false
	}
	if text[p] == '\n' {
		return true
	}
	return text[p] == '\r' && p + 1 < len(text) && text[p + 1] == '\n'
}

// w: the start of the next word, or of the next empty line; len(text) when there is none.
next_word_start :: proc(text: []u8, from: int, chips := false) -> int {
	n := len(text)
	p := from
	if p >= n {
		return n
	}
	if k := word_class(text, p, chips); k == .Chip {
		p = next_cp(text, p)
	} else if k != .Blank {
		for p < n && word_class(text, p, chips) == k {
			p = next_cp(text, p)
		}
	}
	for p < n && word_class(text, p, chips) == .Blank {
		if p != from && is_empty_line_at(text, p) {
			return p
		}
		p = next_cp(text, p)
	}
	return p
}

// b: the start of the word before `from`, or of an empty line on the way; 0 at most.
prev_word_start :: proc(text: []u8, from: int, chips := false) -> int {
	if from <= 0 {
		return 0
	}
	p := prev_cp(text, from)
	for p > 0 && word_class(text, p, chips) == .Blank {
		if is_empty_line_at(text, p) {
			return p
		}
		p = prev_cp(text, p)
	}
	k := word_class(text, p, chips)
	if k == .Blank || k == .Chip {
		return p
	}
	for p > 0 {
		q := prev_cp(text, p)
		if word_class(text, q, chips) != k {
			break
		}
		p = q
	}
	return p
}

// e: the last character of the next word end after `from`; empty lines are passed
// over. The text's last character when there is none.
next_word_end :: proc(text: []u8, from: int, chips := false) -> int {
	n := len(text)
	if n == 0 {
		return 0
	}
	p := next_cp(text, from) if from < n else n
	for p < n && word_class(text, p, chips) == .Blank {
		p = next_cp(text, p)
	}
	if p >= n {
		return prev_cp(text, n)
	}
	return word_run_end(text, p, chips)
}

// The last character of the word at `p` (not blank): `p` itself on a chip.
word_run_end :: proc(text: []u8, p: int, chips := false) -> int {
	k := word_class(text, p, chips)
	if k == .Chip {
		return p
	}
	q := p
	for {
		r := next_cp(text, q)
		if r >= len(text) || word_class(text, r, chips) != k {
			break
		}
		q = r
	}
	return q
}

// The reader's w: on the last character when no word follows.
word_forward :: proc(d: ^Document, pos: int) -> int {
	if len(d.text) == 0 || d.binary {
		return 0
	}
	if p := next_word_start(d.text, pos); p < len(d.text) {
		return p
	}
	return last_char(d, line_count(d) - 1)
}

word_backward :: proc(d: ^Document, pos: int) -> int {
	if d.binary {
		return 0
	}
	return prev_word_start(d.text, pos)
}

// The reader's motions, shared by the code, the chat transcript (on its document), and
// the chat message (on its bytes, with `chips`: a chip is one character and one word):
// where the cursor goes from `pos` with a count `n`. h and l stay on the line; w, b,
// and e cross lines and stop where no word follows.

// The start of the line that holds byte `p`, by scanning (the chat message has no line
// index).
text_line_start :: proc(text: []u8, p: int) -> int {
	q := clamp(p, 0, len(text))
	for q > 0 && text[q - 1] != '\n' {
		q -= 1
	}
	return q
}

// The end of the line that holds byte `p`, before its "\n" (and a "\r" before it).
text_line_end :: proc(text: []u8, p: int) -> int {
	q := clamp(p, 0, len(text))
	for q < len(text) && text[q] != '\n' {
		q += 1
	}
	if q > 0 && q > text_line_start(text, p) && text[q - 1] == '\r' {
		q -= 1
	}
	return q
}

// h: `n` characters left, not past the line's start.
text_chars_left :: proc(text: []u8, pos, n: int) -> int {
	ls := text_line_start(text, pos)
	p := pos
	for _ in 0 ..< n {
		if p <= ls {
			break
		}
		p = prev_cp(text, p)
	}
	return p
}

// l: `n` characters right, not past the line's last character.
text_chars_right :: proc(text: []u8, pos, n: int) -> int {
	le := text_line_end(text, pos)
	p := pos
	for _ in 0 ..< n {
		next := next_cp(text, p)
		if next >= le {
			break
		}
		p = next
	}
	return p
}

// w (b with `back`): `n` word starts on; w stops on the last character when no word
// follows.
text_word_starts :: proc(text: []u8, pos, n: int, back := false, chips := false) -> int {
	p := pos
	for _ in 0 ..< n {
		next: int
		if back {
			next = prev_word_start(text, p, chips)
		} else if next = next_word_start(text, p, chips); next >= len(text) {
			le := text_line_end(text, len(text))
			next = max(prev_cp(text, le), text_line_start(text, le)) if le > 0 else 0
		}
		if next == p {
			break
		}
		p = next
	}
	return p
}

// e: `n` word ends on; the cursor stays when no word ends after it.
text_word_ends :: proc(text: []u8, pos, n: int, chips := false) -> int {
	p := pos
	for _ in 0 ..< n {
		next := next_word_end(text, p, chips)
		if next == p || word_class(text, next, chips) == .Blank {
			break
		}
		p = next
	}
	return p
}

// The same motions on a document (the reader, the transcript); a binary file does not
// move.
chars_left :: proc(d: ^Document, pos, n: int) -> int {
	return pos if d.binary else text_chars_left(d.text, pos, n)
}

chars_right :: proc(d: ^Document, pos, n: int) -> int {
	return pos if d.binary else text_chars_right(d.text, pos, n)
}

// w (b with `back`). Its end of text is the reader's word_forward's.
word_starts :: proc(d: ^Document, pos, n: int, back := false) -> int {
	p := pos
	for _ in 0 ..< n {
		next := word_backward(d, p) if back else word_forward(d, p)
		if next == p {
			break
		}
		p = next
	}
	return p
}

word_ends :: proc(d: ^Document, pos, n: int) -> int {
	return pos if d.binary else text_word_ends(d.text, pos, n)
}

// f, F, t, T in the reader: the character `ch` on the cursor's line.
Char_Find :: struct {
	kind: u8, // 'f', 'F', 't', 'T'; 0: none yet
	ch:   rune,
}

char_find_reverse :: proc(kind: u8) -> u8 {
	switch kind {
	case 'f':
		return 'F'
	case 'F':
		return 'f'
	case 't':
		return 'T'
	}
	return 't'
}

// Where `kind` with `ch` and count `n` goes from `pos` on its line, as in Vim: f to the
// n-th `ch` after the cursor, F before it, t just before that `ch`, T just after it.
// With `repeat` (; and ,), t and T skip the `ch` right next to the cursor, so they move.
// ok is false when the line has not that many: the cursor stays.
char_find_target :: proc(text: []u8, ls, le, pos: int, kind: u8, ch: rune, n: int, repeat: bool) -> (int, bool) {
	fwd := kind == 'f' || kind == 't'
	till := kind == 't' || kind == 'T'
	from := pos
	if till && repeat {
		from = next_cp(text, pos) if fwd else prev_cp(text, pos)
	}
	found, q := 0, from
	for found < n {
		if fwd {
			if q >= le {
				return pos, false
			}
			q = next_cp(text, q)
			if q >= le {
				return pos, false
			}
		} else {
			if q <= ls {
				return pos, false
			}
			q = prev_cp(text, q)
		}
		r, _ := utf8.decode_rune(text[q:le])
		if r == ch {
			found += 1
		}
	}
	if till {
		return prev_cp(text, q) if fwd else next_cp(text, q), true
	}
	return q, true
}

// viw / vaw: the word at `pos` on its line, by the word classes of w, b, and e (letters,
// digits, and _; other non-blank characters; blanks). Inner: the run of one class at
// `pos` (a run of blanks too). Around: a word with the blanks after it on its line (none:
// those before it, but not the line's indentation); blanks with the word after them.
// .None on an empty line or at its end.
word_range :: proc(text: []u8, pos: int, inner: bool) -> (r: syntax.Syntax_Range, res: syntax.Object_Result) {
	if pos < 0 || pos >= len(text) || text[pos] == '\n' || (text[pos] == '\r' && pos + 1 < len(text) && text[pos + 1] == '\n') {
		return {}, .None
	}
	ls, le := text_line_start(text, pos), text_line_end(text, pos)
	run :: proc(text: []u8, ls, le, p: int) -> (s, e: int) {
		k := word_class(text, p)
		s, e = p, next_cp(text, p)
		for s > ls && word_class(text, prev_cp(text, s)) == k {
			s = prev_cp(text, s)
		}
		for e < le && word_class(text, e) == k {
			e = next_cp(text, e)
		}
		return
	}
	s, e := run(text, ls, le, pos)
	r = {s, e, "word"}
	if inner {
		return r, .Found
	}
	if word_class(text, pos) == .Blank {
		if e < le {
			_, r.end = run(text, ls, le, e) // the blanks and the word after them
		}
		return r, .Found
	}
	if e < le && word_class(text, e) == .Blank {
		_, r.end = run(text, ls, le, e)
	} else if s > ls && word_class(text, prev_cp(text, s)) == .Blank {
		bs, _ := run(text, ls, le, prev_cp(text, s))
		if bs > ls {
			r.start = bs // not the indentation
		}
	}
	return r, .Found
}

// ---------------------------------------------------------------- shared motion keys

// The motion keys the code reader, the chat transcript (VIEW), and the chat message
// (Normal mode, with or without a v / V selection) share, with one meaning: w b e, f F t
// T and the character typed after them, ; and , (the last f F t T of any of them:
// app.last_find), each with a count. Each view reads its key here, then puts its own
// cursor where shared_motion or shared_find says and does its own follow-up (the
// reader's column and scroll, the transcript's hidden table bytes, the message's chips
// and column). Operators (the message's dw, ce, ...) keep their own ranges.

Shared_Motion :: enum u8 {
	None,
	Word_Start, // w
	Word_Back, // b
	Word_End, // e
	Find, // f F t T: the character follows (shared_find)
	Repeat, // ;
	Repeat_Back, // ,
}

shared_motion_of :: proc(r: rune) -> Shared_Motion {
	switch r {
	case 'w':
		return .Word_Start
	case 'b':
		return .Word_Back
	case 'e':
		return .Word_End
	case 'f', 'F', 't', 'T':
		return .Find
	case ';':
		return .Repeat
	case ',':
		return .Repeat_Back
	}
	return .None
}

// The text a view moves in: a document (the reader, the transcript: w ends on its last
// character, a binary file does not move), else bytes (the message, where `chips` makes
// a chip one character and one word).
Motion_Text :: struct {
	doc:   ^Document,
	text:  []u8,
	chips: bool,
}

Motion_Result :: enum u8 {
	Moved, // `to` is where the cursor goes (it may be where it was)
	Wait_Char, // f F t T: the view keeps the kind until the next key
	Not_Found, // f F t T, ; , : not that many on the line; the cursor stays
	No_Repeat, // ; , before any f F t T
}

// Where a shared motion goes: the cursor's new place, and for a find the one tried.
Motion_Step :: struct {
	to:   int,
	res:  Motion_Result,
	find: Char_Find,
}

// Key `r` (a shared motion) with count `n` from `pos`.
shared_motion :: proc(mt: Motion_Text, last: Char_Find, r: rune, pos, n: int) -> Motion_Step {
	d := mt.doc
	switch shared_motion_of(r) {
	case .Word_Start, .Word_Back:
		if d != nil {
			return {to = word_starts(d, pos, n, back = r == 'b')}
		}
		return {to = text_word_starts(mt.text, pos, n, back = r == 'b', chips = mt.chips)}
	case .Word_End:
		if d != nil {
			return {to = word_ends(d, pos, n)}
		}
		return {to = text_word_ends(mt.text, pos, n, chips = mt.chips)}
	case .Find:
		return {to = pos, res = .Wait_Char, find = {u8(r), 0}}
	case .Repeat, .Repeat_Back:
		if last.kind == 0 {
			return {to = pos, res = .No_Repeat}
		}
		kind := last.kind if r == ';' else char_find_reverse(last.kind)
		return motion_find(mt, {kind, last.ch}, pos, n, true)
	case .None:
	}
	return {to = pos}
}

// The character typed after f F t T (`kind`): it becomes the last find (for ; and , in
// every view), then the cursor goes to it. A binary file neither moves nor records it.
shared_find :: proc(mt: Motion_Text, last: ^Char_Find, kind: u8, ch: rune, pos, n: int) -> Motion_Step {
	if mt.doc != nil && mt.doc.binary {
		return {to = pos}
	}
	last^ = {kind, ch}
	return motion_find(mt, last^, pos, n, false)
}

@(private = "file")
motion_find :: proc(mt: Motion_Text, f: Char_Find, pos, n: int, repeat: bool) -> Motion_Step {
	text := mt.text
	ls, le: int
	if d := mt.doc; d != nil {
		if d.binary {
			return {to = pos}
		}
		text = d.text
		line := line_of(d, pos)
		ls, le = line_start(d, line), line_end(d, line)
	} else {
		ls, le = text_line_start(text, pos), text_line_end(text, pos)
	}
	to, ok := char_find_target(text, ls, le, pos, f.kind, f.ch, n, repeat)
	return {to = to, res = .Moved if ok else .Not_Found, find = f}
}

// What a view says after key `r` when the motion did not move ("" when it did), as the
// reader says it: "fx: not found on this line", ";: no f, F, t, or T to repeat yet"
// (temp).
shared_motion_message :: proc(s: Motion_Step, r: rune) -> string {
	#partial switch s.res {
	case .Not_Found:
		return fmt.tprintf("%c%c: not found on this line", s.find.kind, s.find.ch)
	case .No_Repeat:
		return fmt.tprintf("%c: no f, F, t, or T to repeat yet", r)
	}
	return ""
}
