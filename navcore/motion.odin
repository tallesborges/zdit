package navcore

char_class :: proc(text: []u8, p: int) -> int {
	if p >= len(text) {
		return 0
	}
	c := text[p]
	switch {
	case c == ' ' || c == '\t' || c == '\n' || c == '\r':
		return 0
	case c >= 0x80, c == '_', c >= '0' && c <= '9', c >= 'a' && c <= 'z', c >= 'A' && c <= 'Z':
		return 2
	}
	return 1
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

word_forward :: proc(d: ^Document, pos: int) -> int {
	text := d.text
	n := len(text)
	if n == 0 || d.binary {
		return 0
	}
	p := pos
	if c := char_class(text, p); c != 0 {
		for p < n && char_class(text, p) == c {
			p = next_cp(text, p)
		}
	}
	for p < n {
		if p != pos && is_empty_line_at(text, p) {
			return p
		}
		if char_class(text, p) != 0 {
			return p
		}
		p = next_cp(text, p)
	}
	return last_char(d, line_count(d) - 1)
}

word_backward :: proc(d: ^Document, pos: int) -> int {
	text := d.text
	if pos <= 0 || d.binary {
		return 0
	}
	p := prev_cp(text, pos)
	for p > 0 && char_class(text, p) == 0 {
		if is_empty_line_at(text, p) {
			return p
		}
		p = prev_cp(text, p)
	}
	c := char_class(text, p)
	if c == 0 {
		return p
	}
	for p > 0 {
		q := prev_cp(text, p)
		if char_class(text, q) != c {
			break
		}
		p = q
	}
	return p
}
