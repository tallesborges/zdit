package navcore

import "base:runtime"
import "core:bytes"
import "core:os"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../syntax"

TAB_WIDTH :: 4

Document :: struct {
	path:        string, // repo-relative
	text:        []u8,
	line_starts: [dynamic]int,
	binary:      bool,
	// Last view of this document, restored when it is opened again.
	last:        View_State,
	has_last:    bool,
	// Syntax highlighting, filled by the Highlighter thread. Read spans via doc_spans.
	lang:        syntax.Language,
	hl_state:    Highlight_State, // atomic
	spans:       []syntax.Span, // heap allocator; valid once hl_state is Ready
	interim:     []syntax.Span, // heap allocator: spans carried over from the previous version
	// Live refresh (main thread only).
	stale:       bool, // changed on disk; reload before it is shown again
	missing:     bool, // deleted on disk; the last version stays on screen
	max_cols:    int, // widest line in cells plus one; 0 until doc_max_cols (main thread)
	git_view:    bool, // a commit's diff (history.odin), a PR overview (prs.odin): not a file on disk, never re-read
	view_note:   string, // static: why a git_view cannot be edited ("": a commit's diff)
	diff:        ^Diff_View, // a diff view's document (diff_view.odin): its rows; nil for others
	born:        time.Tick, // when this version was read
	reloaded:    bool, // it replaced an older version that changed on disk (refresh.odin)
	// Closed folds (fold.odin): [first, last] lines; the first stays shown. `hidden` are
	// the lines they hide, merged and sorted (fold_changed keeps it in step).
	folds:       [dynamic][2]int,
	hidden:      [dynamic][2]int,
}

View_State :: struct {
	cursor:   int,
	want_col: int,
	top:      int,
	left:     int,
}

doc_from_bytes :: proc(path: string, text: []u8) -> ^Document {
	d := new(Document)
	d.path = path
	d.text = text
	d.born = time.tick_now()
	probe := text[:min(len(text), 8192)]
	d.binary = bytes.index_byte(probe, 0) >= 0
	build_line_index(d)
	return d
}

doc_load :: proc(root, rel: string) -> (^Document, bool) {
	full := join_path(root, rel)
	defer delete(full)
	data, err := os.read_entire_file(full, context.allocator)
	if err != nil {
		return nil, false
	}
	return doc_from_bytes(strings.clone(rel), data), true
}

doc_destroy :: proc(d: ^Document) {
	delete(d.spans, runtime.heap_allocator())
	delete(d.interim, runtime.heap_allocator())
	delete(d.text)
	delete(d.line_starts)
	delete(d.folds)
	delete(d.hidden)
	delete(d.path)
	free(d)
}

build_line_index :: proc(d: ^Document) {
	clear(&d.line_starts)
	append(&d.line_starts, 0)
	if d.binary {
		return
	}
	text := d.text
	off := 0
	for {
		i := bytes.index_byte(text[off:], '\n')
		if i < 0 {
			break
		}
		next := off + i + 1
		if next >= len(text) {
			break // a trailing newline does not start a new line
		}
		append(&d.line_starts, next)
		off = next
	}
}

line_count :: proc(d: ^Document) -> int {
	return len(d.line_starts)
}

line_start :: proc(d: ^Document, line: int) -> int {
	return d.line_starts[line]
}

// End of the line content: excludes "\n" and a "\r" before it.
line_end :: proc(d: ^Document, line: int) -> int {
	if d.binary {
		return 0
	}
	e: int
	if line + 1 < len(d.line_starts) {
		e = d.line_starts[line + 1] - 1
	} else {
		e = len(d.text)
		if e > 0 && d.text[e - 1] == '\n' {
			e -= 1
		}
	}
	if e > d.line_starts[line] && d.text[e - 1] == '\r' {
		e -= 1
	}
	return e
}

line_of :: proc(d: ^Document, pos: int) -> int {
	lo, hi := 0, len(d.line_starts) - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if d.line_starts[mid] <= pos {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

next_cp :: proc(text: []u8, pos: int) -> int {
	if pos >= len(text) {
		return len(text)
	}
	_, w := utf8.decode_rune(text[pos:])
	return pos + max(w, 1)
}

prev_cp :: proc(text: []u8, pos: int) -> int {
	if pos <= 0 {
		return 0
	}
	p := pos - 1
	for p > 0 && pos - p < 4 && (text[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

// Visual column of byte offset `pos` on its line (tabs expanded, one cell per codepoint).
visual_col :: proc(d: ^Document, pos: int) -> int {
	ls := line_start(d, line_of(d, pos))
	col := 0
	p := ls
	for p < pos {
		if d.text[p] == '\t' {
			col += TAB_WIDTH - col % TAB_WIDTH
		} else {
			col += 1
		}
		p = next_cp(d.text, p)
	}
	return col
}

// Byte offset on `line` at the cell nearest to `col`, never past the last character.
offset_at_col :: proc(d: ^Document, line: int, col: int) -> int {
	ls := line_start(d, line)
	le := line_end(d, line)
	if le <= ls {
		return ls
	}
	p := ls
	c := 0
	for p < le {
		w := 1
		if d.text[p] == '\t' {
			w = TAB_WIDTH - c % TAB_WIDTH
		}
		if c + w > col {
			return p
		}
		n := next_cp(d.text, p)
		if n >= le {
			return p
		}
		c += w
		p = n
	}
	return p
}

last_char :: proc(d: ^Document, line: int) -> int {
	ls := line_start(d, line)
	le := line_end(d, line)
	if le <= ls {
		return ls
	}
	return prev_cp(d.text, le)
}

first_non_blank :: proc(d: ^Document, line: int) -> int {
	ls := line_start(d, line)
	le := line_end(d, line)
	p := ls
	for p < le && (d.text[p] == ' ' || d.text[p] == '\t') {
		p += 1
	}
	if p >= le {
		return last_char(d, line)
	}
	return p
}

join_path :: proc(a, b: string) -> string {
	if len(a) == 0 {
		return strings.clone(b)
	}
	if a[len(a) - 1] == '/' {
		return strings.concatenate({a, b})
	}
	return strings.concatenate({a, "/", b})
}
