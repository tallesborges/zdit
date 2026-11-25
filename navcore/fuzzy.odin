package navcore

import "core:slice"
import "core:strings"

Match :: struct {
	index: i32,
	score: i32,
}

BASENAME_BONUS :: 24

@(private)
lower_byte :: #force_inline proc(c: u8) -> u8 {
	return c + 32 if c >= 'A' && c <= 'Z' else c
}

@(private)
is_sep :: #force_inline proc(c: u8) -> bool {
	return c == '/' || c == '_' || c == '-' || c == '.' || c == ' '
}

ascii_lower :: proc(s: string, allocator := context.allocator) -> string {
	buf := make([]u8, len(s), allocator)
	for i in 0 ..< len(s) {
		buf[i] = lower_byte(s[i])
	}
	return string(buf)
}

basename_offset :: proc(path: string) -> int {
	i := strings.last_index_byte(path, '/')
	return i + 1
}

// Case-insensitive subsequence match with a score. Higher is better.
// `lpath` and `lquery` are ASCII-lowercased copies of `path` and `query`; `base` is the
// basename offset. A match inside the basename wins over a match across directories.
// When `positions` is not nil, it receives the matched byte offsets (len(query) entries).
fuzzy_match :: proc(path, lpath: string, base: int, query, lquery: string, positions: []int = nil) -> (score: int, ok: bool) {
	if len(query) == 0 {
		return 0, true
	}
	if end := match_end(lpath, lquery, base); end >= 0 {
		return score_window(path, lpath, query, lquery, base, end, positions) + BASENAME_BONUS - len(path) / 16, true
	}
	if base == 0 {
		return 0, false
	}
	end := match_end(lpath, lquery, 0)
	if end < 0 {
		return 0, false
	}
	return score_window(path, lpath, query, lquery, 0, end, positions) - len(path) / 16, true
}

// Convenience form that lowercases on the fly (used for the few rows on screen and in tests).
fuzzy_score :: proc(path, query: string, positions: []int = nil) -> (score: int, ok: bool) {
	lpath := ascii_lower(path, context.temp_allocator)
	lquery := ascii_lower(query, context.temp_allocator)
	return fuzzy_match(path, lpath, basename_offset(path), query, lquery, positions)
}

// End of the earliest subsequence match of `lquery` in `lpath[from:]`, or -1.
@(private)
match_end :: proc(lpath, lquery: string, from: int) -> int {
	pos := from
	for i in 0 ..< len(lquery) {
		j := strings.index_byte(lpath[pos:], lquery[i])
		if j < 0 {
			return -1
		}
		pos += j + 1
	}
	return pos - 1
}

@(private)
score_window :: proc(path, lpath, query, lquery: string, from, end: int, positions: []int) -> int {
	// Tighten the start of the window with a backward pass.
	qi := len(lquery) - 1
	start := end
	for i := end; i >= from; i -= 1 {
		if lpath[i] == lquery[qi] {
			qi -= 1
			if qi < 0 {
				start = i
				break
			}
		}
	}
	score := 0
	prev := -2
	qi = 0
	for i in start ..= end {
		if qi >= len(lquery) {
			break
		}
		if lpath[i] != lquery[qi] {
			continue
		}
		c := path[i]
		score += 16
		if c == query[qi] {
			score += 1
		}
		if i == 0 {
			score += 12
		} else {
			p := path[i - 1]
			if p == '/' {
				score += 12
			} else if is_sep(p) {
				score += 9
			} else if p >= 'a' && p <= 'z' && c >= 'A' && c <= 'Z' {
				score += 8
			}
		}
		if prev == i - 1 {
			score += 8
		} else if prev >= 0 {
			score -= 3 + min(i - prev - 1, 12)
		}
		if positions != nil {
			positions[qi] = i
		}
		prev = i
		qi += 1
	}
	return score
}

// Filters the snapshot paths (all, or only `candidates`) by `query` into `out`, best first.
fuzzy_filter :: proc(snap: ^Snapshot, candidates: []Match, query: string, out: ^[dynamic]Match) {
	clear(out)
	lquery := ascii_lower(query, context.temp_allocator)
	if candidates == nil {
		for p, i in snap.paths {
			if s, ok := fuzzy_match(p, snap.lower[i], int(snap.base[i]), query, lquery); ok {
				append(out, Match{i32(i), i32(s)})
			}
		}
	} else {
		for m in candidates {
			i := m.index
			if s, ok := fuzzy_match(snap.paths[i], snap.lower[i], int(snap.base[i]), query, lquery); ok {
				append(out, Match{i, i32(s)})
			}
		}
	}
	sort_matches(out[:])
}

// Best score first, then path order. Sorting packed integer keys is much faster than a
// comparison callback.
sort_matches :: proc(ms: []Match) {
	keys := make([]u64, len(ms), context.temp_allocator)
	for m, i in ms {
		keys[i] = u64(u32(max(i32) - m.score)) << 32 | u64(u32(m.index))
	}
	slice.sort(keys)
	for k, i in keys {
		idx := i32(u32(k))
		ms[i] = Match{idx, max(i32) - i32(u32(k >> 32))}
	}
}
