package navcore

import "base:runtime"
import "core:encoding/json"
import "core:strconv"
import "core:strings"

// Code attached to a chat message travels in the message's ordinary text, so any ZDX
// surface stores, shows, and continues it unchanged, and any client can read it back.
// Format, version 1 (one block per selection, after the question, each part separated
// from the one before by a blank line):
//
//	<zdit-selection v="1" path="src/cart.py" start="2:12" end="2:28" bytes="16">
//	```py
//	round(sum(items)
//	```
//	</zdit-selection>
//
// - The opening line has exactly these attributes in this order. `path` is a JSON
//   string (quotes and escapes as JSON writes them), relative to the project.
//   `start` is the first selected character, `end` the place just after the last one,
//   each `line:column` from 1, the column counted in characters. `bytes` is the length
//   of the excerpt as written (UTF-8 bytes). An optional ` esc="html"` before `>` says
//   the excerpt is written with `&` as `&amp;` and `<` as `&lt;`: zdit writes it so
//   only when the text holds `<media` or `<followups`, which ZDX's thread view strips.
// - The next line opens a fence: three or more backticks, more than the longest run
//   of backticks in the excerpt, then the file's extension (none when it has none).
// - Then the excerpt: exactly `bytes` bytes. When it does not end with a line break,
//   one follows it, so the closing fence starts a line.
// - Then the closing fence (the same backticks) and `</zdit-selection>`, each on its
//   own line.
//
// A reader folds only blocks that match this exactly (its own version, valid numbers,
// the byte count landing on the closing fence); anything else stays text. The block is
// Markdown a terminal or a model reads as it is: a tag line and a fenced code block.

SEL_TEXT_OPEN :: `<zdit-selection v="1" path=`
SEL_TEXT_CLOSE :: "</zdit-selection>"

// The message text for `question` and its attached code (temp allocator).
sel_text_compose :: proc(question: string, sels: []Code_Sel) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, question)
	for sel in sels {
		if len(b.buf) > 0 {
			strings.write_string(&b, "\n\n")
		}
		sel_text_block(&b, sel)
	}
	return strings.to_string(b)
}

// Writes one selection block.
sel_text_block :: proc(b: ^strings.Builder, sel: Code_Sel) {
	text := sel.text
	esc := strings.contains(text, "<media") || strings.contains(text, "<followups")
	if esc {
		text, _ = strings.replace_all(text, "&", "&amp;", context.temp_allocator)
		text, _ = strings.replace_all(text, "<", "&lt;", context.temp_allocator)
	}
	strings.write_string(b, SEL_TEXT_OPEN)
	json_quote(b, sel.path)
	strings.write_string(b, ` start="`)
	strings.write_int(b, sel.start_line)
	strings.write_byte(b, ':')
	strings.write_int(b, sel.start_col)
	strings.write_string(b, `" end="`)
	strings.write_int(b, sel.end_line)
	strings.write_byte(b, ':')
	strings.write_int(b, sel.end_col)
	strings.write_string(b, `" bytes="`)
	strings.write_int(b, len(text))
	strings.write_byte(b, '"')
	if esc {
		strings.write_string(b, ` esc="html"`)
	}
	strings.write_string(b, ">\n")
	fence := sel_fence(text)
	strings.write_string(b, fence)
	strings.write_string(b, sel_fence_lang(sel.path))
	strings.write_byte(b, '\n')
	strings.write_string(b, text)
	if !strings.has_suffix(text, "\n") {
		strings.write_byte(b, '\n')
	}
	strings.write_string(b, fence)
	strings.write_byte(b, '\n')
	strings.write_string(b, SEL_TEXT_CLOSE)
}

// Splits a message's text into the question and its valid selection blocks. The
// question is the text with the blocks taken out, trimmed (temp allocator); the
// selections' strings are heap memory (code_sel_free).
sel_text_parse :: proc(text: string) -> (question: string, sels: [dynamic]Code_Sel) {
	rest := strings.builder_make(context.temp_allocator)
	from := 0 // start of the text not taken yet
	for at := 0; at < len(text); {
		i := strings.index(text[at:], SEL_TEXT_OPEN)
		if i < 0 {
			break
		}
		start := at + i
		if start > 0 && text[start - 1] != '\n' {
			at = start + 1 // a block starts a line
			continue
		}
		sel, end, ok := sel_text_parse_block(text, start)
		if !ok {
			at = start + 1
			continue
		}
		append(&sels, sel)
		strings.write_string(&rest, text[from:start])
		from, at = end, end
	}
	strings.write_string(&rest, text[from:])
	return strings.trim_space(strings.to_string(rest)), sels
}

// One block that starts at text[start]: the selection and the byte after the block.
@(private = "file")
sel_text_parse_block :: proc(text: string, start: int) -> (sel: Code_Sel, end: int, ok: bool) {
	p := start + len(SEL_TEXT_OPEN)
	path, pn, pok := json_string_at(text, p)
	if !pok {
		return
	}
	p += pn
	num :: proc(text: string, p: ^int) -> (int, bool) {
		q := p^
		for q < len(text) && text[q] >= '0' && text[q] <= '9' {
			q += 1
		}
		if q == p^ || q - p^ > 9 {
			return 0, false
		}
		n, _ := strconv.parse_int(text[p^:q])
		p^ = q
		return n, true
	}
	lit :: proc(text: string, p: ^int, s: string) -> bool {
		if !strings.has_prefix(text[p^:], s) {
			return false
		}
		p^ += len(s)
		return true
	}
	sl, sc, el, ec, n: int
	g1, g2, g3, g4, g5: bool
	if !lit(text, &p, ` start="`) {
		return
	}
	if sl, g1 = num(text, &p); !g1 || !lit(text, &p, ":") {
		return
	}
	if sc, g2 = num(text, &p); !g2 || !lit(text, &p, `" end="`) {
		return
	}
	if el, g3 = num(text, &p); !g3 || !lit(text, &p, ":") {
		return
	}
	if ec, g4 = num(text, &p); !g4 || !lit(text, &p, `" bytes="`) {
		return
	}
	if n, g5 = num(text, &p); !g5 || !lit(text, &p, `"`) {
		return
	}
	if sl < 1 || sc < 1 || el < 1 || ec < 1 || el < sl || el == sl && ec < sc {
		return
	}
	esc := lit(text, &p, ` esc="html"`)
	if !lit(text, &p, ">\n") {
		return
	}
	// The fence line: backticks, then the info string.
	f := p
	for p < len(text) && text[p] == '`' {
		p += 1
	}
	fence := text[f:p]
	if len(fence) < 3 {
		return
	}
	nl := strings.index_byte(text[p:], '\n')
	if nl < 0 || strings.index_byte(text[p:p + nl], '`') >= 0 {
		return
	}
	p += nl + 1
	if p + n > len(text) || n == 0 {
		return
	}
	body := text[p:p + n]
	p += n
	if !strings.has_suffix(body, "\n") && !lit(text, &p, "\n") {
		return
	}
	if !lit(text, &p, fence) || !lit(text, &p, "\n") || !lit(text, &p, SEL_TEXT_CLOSE) {
		return
	}
	if p < len(text) && text[p] != '\n' {
		return // the closing tag ends its line
	}
	if esc {
		body, _ = strings.replace_all(body, "&lt;", "<", context.temp_allocator)
		body, _ = strings.replace_all(body, "&amp;", "&", context.temp_allocator)
	}
	sel = Code_Sel{strings.clone(path, runtime.heap_allocator()), sl, sc, el, ec, strings.clone(body, runtime.heap_allocator())}
	return sel, p, true
}

// A JSON string literal at text[p]: its value (temp allocator) and its length.
@(private = "file")
json_string_at :: proc(text: string, p: int) -> (value: string, n: int, ok: bool) {
	if p >= len(text) || text[p] != '"' {
		return
	}
	q := p + 1
	for q < len(text) && text[q] != '"' {
		if text[q] == '\n' {
			return
		}
		if text[q] == '\\' {
			q += 1
		}
		q += 1
	}
	if q >= len(text) {
		return
	}
	v, vok := json_line(text[p:q + 1], context.temp_allocator)
	s, is := v.(json.String)
	if !vok || !is || len(s) == 0 {
		return
	}
	return s, q + 1 - p, true
}

// A fence of backticks longer than any run in `text` (at least three; temp).
sel_fence :: proc(text: string) -> string {
	longest, run := 0, 0
	for i in 0 ..< len(text) {
		if text[i] == '`' {
			run += 1
			longest = max(longest, run)
		} else {
			run = 0
		}
	}
	return strings.repeat("`", max(3, longest + 1), context.temp_allocator)
}

// A fence's info string: the file's extension, so the block gets its colors.
sel_fence_lang :: proc(path: string) -> string {
	base := path[strings.last_index_byte(path, '/') + 1:]
	if dot := strings.last_index_byte(base, '.'); dot > 0 {
		lang := base[dot + 1:]
		if strings.index_any(lang, "` \t") < 0 {
			return lang
		}
	}
	return ""
}
