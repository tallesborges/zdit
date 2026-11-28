package navcore

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

// Code attached to a chat message travels in the message's ordinary text, so any ZDX
// surface stores, shows, and continues it unchanged, and any client can read it back.
//
// Version 2 (what zdit writes). Each piece of code is a chip in the question, written
// as a Markdown link to its block, and the blocks follow the question in chip order,
// each part separated from the one before by a blank line:
//
//	Why does [src/cart.py:19-27](#zdit-sel-k3f9qz-1) round but
//	[src/refund.py:8-14](#zdit-sel-k3f9qz-2) does not?
//
//	<zdit-selection v="2" ref="k3f9qz-1" path="src/cart.py" start="19:5" end="27:3" bytes="210">
//	```py
//	…the selected text…
//	```
//	</zdit-selection>
//
//	<zdit-selection v="2" ref="k3f9qz-2" …>
//	…
//
// - A chip is `[LABEL](#zdit-sel-REF)`: LABEL is for people (the path and its lines,
//   without `[`, `]`, or a line break) and is not read back; REF names its block. REF
//   is a nonce of the message, then `-` and the chip's number from 1. The nonce is
//   chosen so `zdit-sel-NONCE` appears nowhere else in the message, so a chip cannot
//   be mistaken for text the user typed or code they selected.
// - A block's opening line has exactly these attributes in this order. `ref` is the
//   chip's REF (letters, digits, `-`). `path` is a JSON string (quotes and escapes as
//   JSON writes them), relative to the project. `start` is the first selected
//   character, `end` the place just after the last one, each `line:column` from 1, the
//   column counted in characters. `bytes` is the length of the excerpt as written
//   (UTF-8 bytes). An optional ` esc="html"` before `>` says the excerpt is written
//   with `&` as `&amp;` and `<` as `&lt;`: zdit writes it so only when the text holds
//   `<media` or `<followups`, which ZDX's thread view strips.
// - The next line opens a fence: three or more backticks, more than the longest run
//   of backticks in the excerpt, then the file's extension (none when it has none).
// - Then the excerpt: exactly `bytes` bytes. When it does not end with a line break,
//   one follows it, so the closing fence starts a line.
// - Then the closing fence (the same backticks) and `</zdit-selection>`, each on its
//   own line.
//
// Version 1 (zdit wrote it before chips were inline) has no `ref`
// (`<zdit-selection v="1" path=…`) and no chips: its blocks belong at the end of the
// question. A reader keeps reading it.
//
// A reader folds only blocks that match exactly (a known version, valid numbers, the
// byte count landing on the closing fence), and a chip only when its block is there;
// anything else stays text. A version 2 block with no chip in the question also goes
// at the end. Read as it is, the message is Markdown: links, a tag line, and a fenced
// code block, which a terminal or a model reads without zdit.

// A chip's place in a draft or a folded message: one character, so the caret steps
// over a chip and Backspace removes it at once. Never typed or pasted into a draft.
SEL_CHIP :: "\uFFFC"
SEL_CHIP_RUNE :: '\uFFFC'
SEL_V1_OPEN :: `<zdit-selection v="1" path=`
SEL_V2_OPEN :: `<zdit-selection v="2" ref="`
SEL_TEXT_CLOSE :: "</zdit-selection>"
SEL_ANCHOR :: "#zdit-sel-"

// The message text for `prose` (one SEL_CHIP per selection, in order) and its
// selections (temp allocator).
sel_text_compose :: proc(prose: string, sels: []Code_Sel) -> string {
	if len(sels) == 0 {
		return sel_text_strip_chips(prose)
	}
	nonce := sel_nonce(prose, sels)
	b := strings.builder_make(context.temp_allocator)
	k := 0
	for r in prose {
		if r != SEL_CHIP_RUNE {
			strings.write_rune(&b, r)
		} else if k < len(sels) {
			sel_text_chip(&b, sels[k], nonce, k)
			k += 1
		}
	}
	for ; k < len(sels); k += 1 {
		// More selections than chips (never from the composer): at the end.
		strings.write_string(&b, "\n" if k == 0 && len(b.buf) > 0 else " ")
		sel_text_chip(&b, sels[k], nonce, k)
	}
	for sel, i in sels {
		strings.write_string(&b, "\n\n")
		sel_text_block(&b, sel, sel_ref(nonce, i))
	}
	return strings.trim_left_space(strings.to_string(b))
}

// `prose` with each chip as its label, for people (a title, a notice; temp).
sel_text_plain :: proc(prose: string, sels: []Code_Sel) -> string {
	b := strings.builder_make(context.temp_allocator)
	k := 0
	for r in prose {
		if r != SEL_CHIP_RUNE {
			strings.write_rune(&b, r)
		} else if k < len(sels) {
			strings.write_string(&b, sel_token_label(sels[k]))
			k += 1
		}
	}
	return strings.to_string(b)
}

@(private = "file")
sel_text_strip_chips :: proc(s: string) -> string {
	out, _ := strings.remove_all(s, SEL_CHIP, context.temp_allocator)
	return out
}

@(private = "file")
sel_text_chip :: proc(b: ^strings.Builder, sel: Code_Sel, nonce: string, k: int) {
	strings.write_byte(b, '[')
	strings.write_string(b, sel_token_label(sel))
	strings.write_string(b, "](")
	strings.write_string(b, SEL_ANCHOR)
	strings.write_string(b, sel_ref(nonce, k))
	strings.write_byte(b, ')')
}

@(private = "file")
sel_ref :: proc(nonce: string, k: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, nonce)
	strings.write_byte(&b, '-')
	strings.write_int(&b, k + 1)
	return strings.to_string(b)
}

// A chip's label in the message: the path and its lines ("src/a.py:19-27").
@(private = "file")
sel_token_label :: proc(sel: Code_Sel) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in sel.path {
		switch r {
		case '[':
			strings.write_byte(&b, '(')
		case ']':
			strings.write_byte(&b, ')')
		case '\n', '\r':
			strings.write_byte(&b, ' ')
		case:
			strings.write_rune(&b, r)
		}
	}
	strings.write_byte(&b, ':')
	strings.write_int(&b, sel.start_line)
	if last := code_sel_last_line(sel); last != sel.start_line {
		strings.write_byte(&b, '-')
		strings.write_int(&b, last)
	}
	return strings.to_string(b)
}

// A nonce whose anchor appears nowhere in the message's text (temp).
@(private = "file")
sel_nonce :: proc(prose: string, sels: []Code_Sel) -> string {
	ALPHABET := "abcdefghijklmnopqrstuvwxyz0123456789"
	for {
		raw: [6]u8
		crypto.rand_bytes(raw[:])
		for &c in raw {
			c = ALPHABET[int(c) % len(ALPHABET)]
		}
		nonce := strings.clone(string(raw[:]), context.temp_allocator)
		anchor := strings.concatenate({"zdit-sel-", nonce}, context.temp_allocator)
		used := strings.contains(prose, anchor)
		for sel in sels {
			used ||= strings.contains(sel.text, anchor) || strings.contains(sel.path, anchor)
		}
		if !used {
			return nonce
		}
	}
}

// Writes one selection block: version 2 with `ref`, version 1 without.
sel_text_block :: proc(b: ^strings.Builder, sel: Code_Sel, ref: string) {
	text := sel.text
	esc := strings.contains(text, "<media") || strings.contains(text, "<followups")
	if esc {
		text, _ = strings.replace_all(text, "&", "&amp;", context.temp_allocator)
		text, _ = strings.replace_all(text, "<", "&lt;", context.temp_allocator)
	}
	if len(ref) > 0 {
		strings.write_string(b, SEL_V2_OPEN)
		strings.write_string(b, ref)
		strings.write_string(b, `" path=`)
	} else {
		strings.write_string(b, SEL_V1_OPEN)
	}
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

// Splits a message's text into the question and its valid selections. The question is
// the text with the blocks taken out and trimmed, each chip replaced with SEL_CHIP;
// the selections come in chip order, then those with no chip (version 1, a lost chip),
// whose SEL_CHIPs end the question. The question is in the temp allocator; the
// selections' strings are heap memory (code_sel_free).
sel_text_parse :: proc(text: string) -> (question: string, sels: [dynamic]Code_Sel) {
	Block :: struct {
		sel:  Code_Sel,
		ref:  string,
		used: bool,
	}
	blocks := make([dynamic]Block, context.temp_allocator)
	rest := strings.builder_make(context.temp_allocator)
	from := 0 // start of the text not taken yet
	for at := 0; at < len(text); {
		i := strings.index(text[at:], `<zdit-selection v="`)
		if i < 0 {
			break
		}
		start := at + i
		if start > 0 && text[start - 1] != '\n' {
			at = start + 1 // a block starts a line
			continue
		}
		sel, ref, end, ok := sel_text_parse_block(text, start)
		if !ok {
			at = start + 1
			continue
		}
		append(&blocks, Block{sel = sel, ref = ref})
		strings.write_string(&rest, text[from:start])
		from, at = end, end
	}
	strings.write_string(&rest, text[from:])
	prose := strings.trim_space(strings.to_string(rest))
	if len(blocks) == 0 {
		return prose, sels
	}
	// The chips: each version 2 block's link in the question.
	Chip :: struct {
		lo, hi, block: int,
	}
	chips := make([dynamic]Chip, context.temp_allocator)
	for &blk, bi in blocks {
		if len(blk.ref) == 0 {
			continue
		}
		needle := strings.concatenate({"](", SEL_ANCHOR, blk.ref, ")"}, context.temp_allocator)
		i := strings.index(prose, needle)
		if i < 0 {
			continue
		}
		lb := strings.last_index_byte(prose[:i], '[')
		if lb < 0 || strings.index_any(prose[lb + 1:i], "[]\n") >= 0 {
			continue
		}
		hi := i + len(needle)
		taken := false
		for ch in chips {
			taken ||= lb < ch.hi && ch.lo < hi
		}
		if taken {
			continue
		}
		blk.used = true
		append(&chips, Chip{lb, hi, bi})
	}
	for i in 1 ..< len(chips) {
		for j := i; j > 0 && chips[j - 1].lo > chips[j].lo; j -= 1 {
			chips[j - 1], chips[j] = chips[j], chips[j - 1]
		}
	}
	q := strings.builder_make(context.temp_allocator)
	p := 0
	for ch in chips {
		strings.write_string(&q, prose[p:ch.lo])
		strings.write_string(&q, SEL_CHIP)
		append(&sels, blocks[ch.block].sel)
		p = ch.hi
	}
	strings.write_string(&q, prose[p:])
	first := true
	for blk in blocks {
		if blk.used {
			continue
		}
		if first && len(q.buf) > 0 {
			strings.write_byte(&q, '\n')
		} else if !first {
			strings.write_byte(&q, ' ')
		}
		first = false
		strings.write_string(&q, SEL_CHIP)
		append(&sels, blk.sel)
	}
	return strings.to_string(q), sels
}

// One block that starts at text[start]: the selection, its ref ("" in version 1;
// temp), and the byte after the block.
@(private = "file")
sel_text_parse_block :: proc(text: string, start: int) -> (sel: Code_Sel, ref: string, end: int, ok: bool) {
	lit :: proc(text: string, p: ^int, s: string) -> bool {
		if !strings.has_prefix(text[p^:], s) {
			return false
		}
		p^ += len(s)
		return true
	}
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
	p := start
	switch {
	case lit(text, &p, SEL_V1_OPEN):
	case lit(text, &p, SEL_V2_OPEN):
		q := p
		for q < len(text) && (text[q] >= 'a' && text[q] <= 'z' || text[q] >= 'A' && text[q] <= 'Z' || text[q] >= '0' && text[q] <= '9' || text[q] == '-') {
			q += 1
		}
		if q == p || q - p > 64 {
			return
		}
		ref = text[p:q]
		p = q
		if !lit(text, &p, `" path=`) {
			return
		}
	case:
		return
	}
	path, pn, pok := json_string_at(text, p)
	if !pok {
		return
	}
	p += pn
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
	return sel, ref, p, true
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

// The last line a selection covers (an end at column 1 ends on the line before it).
code_sel_last_line :: proc(sel: Code_Sel) -> int {
	if sel.end_col == 1 && sel.end_line > sel.start_line {
		return sel.end_line - 1
	}
	return sel.end_line
}

// A chip as zdit shows it: the file's name and its lines ("cart.py:19–27"), spaces
// kept from breaking (temp allocator).
code_sel_chip :: proc(sel: Code_Sel) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r in sel.path[strings.last_index_byte(sel.path, '/') + 1:] {
		strings.write_rune(&b, '\u00A0' if r == ' ' else r)
	}
	strings.write_byte(&b, ':')
	strings.write_int(&b, sel.start_line)
	if last := code_sel_last_line(sel); last != sel.start_line {
		strings.write_rune(&b, '–')
		strings.write_int(&b, last)
	}
	return strings.to_string(b)
}

// The cells a chip of the draft takes: its label and a cell of padding on each side.
code_sel_chip_cells :: proc(sel: Code_Sel) -> int {
	return utf8.rune_count(code_sel_chip(sel)) + 2
}
