package navcore

import "core:unicode"
import "core:unicode/utf8"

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
