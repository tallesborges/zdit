// Signatures for the symbol list: the text a function or method declares between its
// name and its body (type parameters, parameters, result), from Symbol.sig_start and
// sig_end. Source text only: no inferred types and no language server.
package syntax

import "core:strings"

// Longer signatures are cut, with "…".
SIGNATURE_MAX_BYTES :: 300

// The signature of `s` on one line, or "" when it has none. Comments are dropped, each
// run of spaces and line breaks becomes one space (none just inside brackets), and the
// trailing comma of a list split over lines is dropped. Strings and characters are kept
// as written.
signature :: proc(text: []u8, s: Symbol, lang: Language, allocator := context.allocator) -> string {
	if s.sig_end <= s.sig_start || int(s.sig_end) > len(text) {
		return ""
	}
	src := text[s.sig_start:s.sig_end]
	nested := lang == .Rust || lang == .Odin || lang == .Swift || lang == .Kotlin // their block comments nest
	python := lang == .Python // # comments; // is floor division
	b := strings.builder_make(allocator)
	space, broke := false, false // a pending space; it held a line break or comment
	i := 0
	for i < len(src) {
		c := src[i]
		switch {
		case c == ' ' || c == '\t' || c == '\r' || c == '\n':
			space = true
			broke |= c == '\n'
			i += 1
			continue
		case python && c == '#', !python && c == '/' && i + 1 < len(src) && src[i + 1] == '/':
			for i < len(src) && src[i] != '\n' {
				i += 1
			}
			space, broke = true, true
			continue
		case !python && c == '/' && i + 1 < len(src) && src[i + 1] == '*':
			depth := 0
			for i < len(src) {
				if src[i] == '/' && i + 1 < len(src) && src[i + 1] == '*' && (nested || depth == 0) {
					depth += 1
					i += 2
				} else if src[i] == '*' && i + 1 < len(src) && src[i + 1] == '/' {
					depth -= 1
					i += 2
					if depth == 0 {
						break
					}
				} else {
					i += 1
				}
			}
			space, broke = true, true
			continue
		}
		if c & 0xC0 != 0x80 && strings.builder_len(b) >= SIGNATURE_MAX_BYTES {
			strings.write_string(&b, "…")
			break
		}
		out := b.buf[:]
		last: u8 = out[len(out) - 1] if len(out) > 0 else 0
		closer := c == ')' || c == ']' || c == '}'
		if (closer || c == '>') && last == ',' && broke {
			pop(&b.buf)
		} else if space && !closer && len(out) > 0 && last != '(' && last != '[' && last != '{' {
			strings.write_byte(&b, ' ')
		}
		space, broke = false, false
		n := literal_len(src[i:], lang)
		strings.write_bytes(&b, src[i:i + n])
		i += n
	}
	return strings.to_string(b)
}

// Bytes of the string or character literal at the start of `s` (all of it when it is not
// closed), or 1 for any other byte.
@(private = "file")
literal_len :: proc(s: []u8, lang: Language) -> int {
	switch s[0] {
	case '"':
		return quoted_len(s)
	case '`':
		if lang == .Go || lang == .Odin {
			for i := 1; i < len(s); i += 1 {
				if s[i] == '`' {
					return i + 1
				}
			}
			return len(s)
		}
	case '\'':
		if lang == .Python {
			return quoted_len(s)
		}
		// 'x' and '\n'; a Rust lifetime ('a) has no closing quote.
		if len(s) >= 3 && s[1] != '\\' && s[2] == '\'' {
			return 3
		}
		if len(s) >= 4 && s[1] == '\\' {
			for i := 3; i < len(s) && i < 12; i += 1 {
				if s[i] == '\'' {
					return i + 1
				}
			}
		}
	}
	return 1
}

// Bytes of the string at the start of `s` that ends with the quote it starts with (all
// of `s` when it is not closed), skipping backslash escapes.
@(private = "file")
quoted_len :: proc(s: []u8) -> int {
	for i := 1; i < len(s); i += 1 {
		if s[i] == '\\' {
			i += 1
		} else if s[i] == s[0] {
			return i + 1
		}
	}
	return len(s)
}
