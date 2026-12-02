package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"

import "../syntax"

// Selecting code by its syntax (syntax/select.odin):
//   vif, vaf  with a selection: the body of the function around it, or the whole function
//   vic, vac  the body of the class (struct, enum, interface, ...) around it, or all of it
//   via, vaa  the argument or list item, or it with its comma
//             (the same keys again: the next one out)
//   S         in the reader, no selection: a label on the ends of each syntax node around
//             the cursor (innermost first, as flash.nvim's Tree-sitter mode); the label's
//             letter selects that node, Esc (or any other letter) selects nothing
// Both end in an ordinary v / V selection (visual_select), so y, S, d, Cmd-L, and
// Ctrl-Enter work on it as on any other.
//
// A background thread parses a copy of the text; the tree is kept while the text stays
// the same, so later requests are immediate. A request made before the tree is ready
// runs when it is, if the document, the cursor, and the selection did not change.

// A request: the S picker, Option-Up (expand.odin), or a text object (i: `inner`, a:
// not).
Select_Kind :: struct {
	pick:  bool,
	grow:  bool,
	obj:   syntax.Text_Object,
	inner: bool,
}

SELECT_PICK :: Select_Kind{pick = true}
SELECT_GROW :: Select_Kind{grow = true}

@(private)
Select_Parse :: struct {
	text: []u8, // the parsed text (heap allocator)
	lang: syntax.Language,
	tree: ^syntax.TS_Tree, // nil when the parse failed
}

@(private)
Select_Job :: struct {
	parse:  ^Select_Parse,
	done:   bool, // atomic
	worker: ^thread.Thread,
	notify: proc(),
}

// One node the S picker offers.
Pick_Range :: struct {
	start, end: int,
	kind:       string, // the node type (static)
	label:      rune,
}

// Where a label is drawn: the first character of its node, or the cell just after its
// last one (at the end of a line: the cell after the line's text).
Pick_Mark :: struct {
	pos:   int,
	label: rune,
}

Syntax_Select :: struct {
	parse:          ^Select_Parse, // the last finished parse (may be for other text)
	job:            ^Select_Job,
	parses:         int, // parses started (tests and diagnostics)
	// A request waiting for the parse.
	pending:        bool,
	pending_of:     Select_Kind,
	pending_doc:    ^Document, // compared, never read
	pending_cursor: int,
	pending_visual: Visual,
	// The S picker while it is open.
	open:           bool,
	doc:            ^Document, // compared, never read
	cursor:         int,
	ranges:         [dynamic]Pick_Range, // innermost first
	marks:          [dynamic]Pick_Mark,
}

@(private)
select_cmd :: proc(kind: Select_Kind) -> string {
	if kind.pick {
		return "S"
	}
	if kind.grow {
		return "Option-Up"
	}
	letter := [syntax.Text_Object]string {
		.Function     = "f",
		.Class        = "c",
		.Argument     = "a",
		.Word         = "w",
		.Double_Quote = "\"",
		.Single_Quote = "'",
		.Backtick     = "`",
		.Paren        = "(",
		.Square       = "[",
		.Brace        = "{",
	}
	return fmt.tprintf("%s%s", "i" if kind.inner else "a", letter[kind.obj])
}

// What a text object is called in messages.
@(private)
OBJECT_NAMES := [syntax.Text_Object]string {
	.Function     = "function",
	.Class        = "class",
	.Argument     = "list item",
	.Word         = "word",
	.Double_Quote = "\" \" string",
	.Single_Quote = "' ' string",
	.Backtick     = "` ` string",
	.Paren        = "( ) pair",
	.Square       = "[ ] pair",
	.Brace        = "{ } pair",
}

// Words, quotes, and brackets: they work without a parse (by the text).
@(private)
by_text :: proc(kind: Select_Kind) -> bool {
	return !kind.pick && !kind.grow && kind.obj >= .Word
}

// Why `kind` cannot run on `d`, or "".
select_unavailable :: proc(d: ^Document, kind: Select_Kind) -> string {
	if d == nil {
		return "open a file first"
	}
	lang := syntax.language_for_file(d.path, d.text)
	switch {
	case d.binary:
		return "binary file"
	case len(d.text) == 0:
		return "empty file"
	case by_text(kind):
		return ""
	case !syntax.select_supported(lang):
		return "no syntax for this file type"
	case !kind.pick && !kind.grow && kind.obj == .Function && !syntax.object_supported(lang, .Function):
		return "no functions known for this file type (Odin, Rust, Go, Bash, Python, JavaScript, TypeScript, C++, Objective-C, Swift, Kotlin, Java, and Make have them)"
	case !kind.pick && !kind.grow && kind.obj == .Class && !syntax.object_supported(lang, .Class):
		return "no classes known for this file type (Odin, Rust, Go, Python, JavaScript, TypeScript, C++, Objective-C, Swift, Kotlin, Java, Markdown sections, and YAML keys have them)"
	case len(d.text) > syntax.MAX_BYTES:
		return "file too large"
	}
	return ""
}

// A text object (vif, vac, via, ...) or S at the cursor.
select_request :: proc(app: ^App, kind: Select_Kind) {
	d := app.doc
	if why := select_unavailable(d, kind); len(why) > 0 {
		set_message(app, "%s: %s", select_cmd(kind), why)
		return
	}
	s := &app.select
	lang := syntax.language_for_file(d.path, d.text)
	if select_parse_matches(s.parse, d) || kind.obj == .Word && !kind.pick && !kind.grow || by_text(kind) && (!syntax.select_supported(lang) || len(d.text) > syntax.MAX_BYTES) {
		select_run(app, kind) // a word needs no parse; nor does a file without a grammar
		return
	}
	s.pending = true
	s.pending_of = kind
	s.pending_doc = d
	s.pending_cursor = app.view.cursor
	s.pending_visual = app.visual
	if s.job == nil {
		select_start(app, d)
	}
	set_message(app, "%s: reading the syntax…", select_cmd(kind))
}

@(private)
select_parse_matches :: proc(p: ^Select_Parse, d: ^Document) -> bool {
	return p != nil && p.tree != nil && p.lang == syntax.language_for_file(d.path, d.text) && bytes.equal(p.text, d.text)
}

@(private)
select_start :: proc(app: ^App, d: ^Document) {
	s := &app.select
	p := new(Select_Parse)
	p.text = make([]u8, len(d.text), runtime.heap_allocator())
	copy(p.text, d.text)
	p.lang = syntax.language_for_file(d.path, d.text)
	job := new(Select_Job)
	job.parse = p
	job.notify = app.hl.notify
	job.worker = thread.create_and_start_with_poly_data(job, select_worker)
	if job.worker == nil {
		select_parse_destroy(p)
		free(job)
		s.pending = false
		set_message(app, "cannot start the syntax parser")
		return
	}
	s.parses += 1
	s.job = job
}

@(private)
select_worker :: proc(job: ^Select_Job) {
	context.allocator = runtime.heap_allocator()
	job.parse.tree = syntax.select_parse(job.parse.text, job.parse.lang)
	sync.atomic_store(&job.done, true)
	if job.notify != nil {
		job.notify()
	}
}

@(private)
select_parse_destroy :: proc(p: ^Select_Parse) {
	if p == nil {
		return
	}
	if p.tree != nil {
		syntax.ts_tree_delete(p.tree)
	}
	delete(p.text, runtime.heap_allocator())
	free(p)
}

// Takes a finished parse and runs a waiting request. Returns true when the screen may
// change.
@(private)
select_poll :: proc(app: ^App) -> bool {
	s := &app.select
	changed := false
	if s.job != nil && sync.atomic_load(&s.job.done) {
		job := s.job
		s.job = nil
		thread.join(job.worker)
		thread.destroy(job.worker)
		select_parse_destroy(s.parse)
		s.parse = job.parse
		free(job)
		changed = true
	}
	changed |= pick_check(app)
	if s.pending && s.job == nil {
		d := app.doc
		kind := s.pending_of
		switch {
		case d == nil || d != s.pending_doc || app.view.cursor != s.pending_cursor || app.visual != s.pending_visual || app.mode != .Normal || app.edit.insert:
			s.pending = false // the user moved on
		case select_parse_matches(s.parse, d):
			s.pending = false
			select_run(app, kind)
		case s.parse != nil && s.parse.tree == nil && bytes.equal(s.parse.text, d.text):
			s.pending = false
			if by_text(kind) {
				select_run(app, kind) // by the text
			} else {
				set_message(app, "%s: cannot parse this file", select_cmd(kind))
			}
		case len(select_unavailable(d, kind)) > 0:
			s.pending = false
			set_message(app, "%s: %s", select_cmd(kind), select_unavailable(d, kind))
		case:
			select_start(app, d) // parsed an older text: read the current one
		}
		changed = true
	}
	return changed
}

// Runs a request on the current parse (it matches the document's text).
@(private)
select_run :: proc(app: ^App, kind: Select_Kind) {
	s := &app.select
	d := app.doc
	p := s.parse
	cmd := select_cmd(kind)
	if kind.pick {
		pick_open(app)
		return
	}
	if kind.grow {
		expand_run(app, p.tree, p.text)
		return
	}
	lo, hi, has := visual_range(app)
	if !has {
		lo, hi = app.view.cursor, next_cp(d.text, app.view.cursor)
	}
	r: syntax.Syntax_Range
	res: syntax.Object_Result
	if kind.obj == .Word {
		r, res = word_range(d.text, app.view.cursor, kind.inner)
	} else {
		tree := p.tree if select_parse_matches(p, d) else nil // nil: by the text
		r, res = syntax.object_range(tree, syntax.language_for_file(d.path, d.text), d.text, lo, hi, kind.obj, kind.inner)
	}
	switch res {
	case .Found:
		visual_select(app, r.start, r.end)
		first, last := line_of(d, r.start) + 1, line_of(d, r.end - 1) + 1
		what: string
		switch {
		case kind.obj >= .Word:
			what = fmt.tprintf("%s %s", "inside the" if kind.inner && kind.obj != .Word else "the", OBJECT_NAMES[kind.obj])
			if kind.obj != .Word && !kind.inner {
				what = fmt.tprintf("the %s with its %s", OBJECT_NAMES[kind.obj], "quotes" if kind.obj <= .Backtick else "brackets")
			}
		case kind.obj == .Argument:
			what = fmt.tprintf("an item of %s%s", node_words(r.kind), "" if kind.inner else " with its comma")
		case kind.inner:
			what = fmt.tprintf("the body of %s", node_words(r.kind))
		case:
			what = node_words(r.kind)
		}
		if first == last {
			set_message(app, "%s: %s, line %d", cmd, what, first)
		} else {
			set_message(app, "%s: %s, lines %d-%d", cmd, what, first, last)
		}
	case .Empty_Body:
		if kind.obj >= .Word {
			set_message(app, "%s: nothing inside this %s", cmd, OBJECT_NAMES[kind.obj])
		} else {
			set_message(app, "%s: the body of this %s is empty", cmd, node_words(r.kind))
		}
	case .None:
		set_message(app, "%s: no %s around the %s", cmd, OBJECT_NAMES[kind.obj], "selection" if has else "cursor")
	case .Unsupported:
		set_message(app, "%s: %s", cmd, select_unavailable(d, kind))
	}
}

// A node type as words: "function_item" is "function item" (temp allocator).
node_words :: proc(kind: string) -> string {
	s, _ := strings.replace_all(kind, "_", " ", context.temp_allocator)
	return s
}

// ---------------------------------------------------------------- the S picker

@(private)
pick_open :: proc(app: ^App) {
	s := &app.select
	d := app.doc
	p := s.parse
	pick_close(app)
	found := make([dynamic]syntax.Syntax_Range, context.temp_allocator)
	c := app.view.cursor
	syntax.enclosing_ranges(p.tree, p.text, c, next_cp(p.text, c), &found)
	if len(found) == 0 {
		set_message(app, "S: no syntax node at the cursor")
		return
	}
	labels := SEARCH_LABEL_CHARS
	for r, i in found {
		if i >= len(labels) {
			break
		}
		append(&s.ranges, Pick_Range{r.start, r.end, r.kind, rune(labels[i])})
	}
	// A label on each end of its node that no smaller node shares: nodes nest, so each
	// has at least one end of its own.
	for r, i in s.ranges {
		start_own, end_own := true, true
		for q in s.ranges[:i] {
			start_own &&= q.start != r.start
			end_own &&= q.end != r.end
		}
		if start_own {
			append(&s.marks, Pick_Mark{r.start, r.label})
		}
		if end_own {
			append(&s.marks, Pick_Mark{r.end, r.label})
		}
	}
	s.open = true
	s.doc = d
	s.cursor = c
	app.message = ""
}

pick_close :: proc(app: ^App) {
	s := &app.select
	s.open = false
	s.doc = nil
	clear(&s.ranges)
	clear(&s.marks)
}

// The picker's labels, when it is open on the document shown.
pick_marks :: proc(app: ^App) -> []Pick_Mark {
	s := &app.select
	if !s.open || s.doc != app.doc {
		return nil
	}
	return s.marks[:]
}

// The picker's nodes, innermost first, when it is open on the document shown.
pick_ranges :: proc(app: ^App) -> []Pick_Range {
	s := &app.select
	if !s.open || s.doc != app.doc {
		return nil
	}
	return s.ranges[:]
}

// Closes a picker that no longer fits: another document, the cursor moved (a click),
// the keyboard left the code, or the text changed. Returns true when it closed.
@(private)
pick_check :: proc(app: ^App) -> bool {
	s := &app.select
	if !s.open {
		return false
	}
	if app.doc != s.doc || app.view.cursor != s.cursor || app.mode != .Normal || app.visual.kind != .None || app.edit.insert || app.chat.keys || app.assist.phase != .None || !select_parse_matches(s.parse, app.doc) {
		pick_close(app)
		return true
	}
	return false
}

// A key while the picker is open: a label selects its node; Esc or another letter
// closes the picker and selects nothing. Other keys (Space, arrows, ...) do nothing.
@(private)
pick_event :: proc(app: ^App, ev: Event) {
	s := &app.select
	switch e in ev {
	case Key:
		if e == .Escape {
			pick_close(app)
			app.message = ""
		}
	case rune:
		if e == ' ' {
			return
		}
		for r in s.ranges {
			if r.label != e {
				continue
			}
			pick_close(app)
			d := app.doc
			visual_select(app, r.start, r.end)
			first, last := line_of(d, r.start) + 1, line_of(d, r.end - 1) + 1
			if first == last {
				set_message(app, "S: %s, line %d", node_words(r.kind), first)
			} else {
				set_message(app, "S: %s, lines %d-%d", node_words(r.kind), first, last)
			}
			return
		}
		pick_close(app)
		set_message(app, "S: %c is not a label; nothing selected", e)
	}
}

select_stop :: proc(s: ^Syntax_Select) {
	if job := s.job; job != nil {
		thread.join(job.worker)
		thread.destroy(job.worker)
		select_parse_destroy(job.parse)
		free(job)
		s.job = nil
	}
	select_parse_destroy(s.parse)
	s.parse = nil
	delete(s.ranges)
	delete(s.marks)
	s^ = {}
}

// Ends the picker and drops a waiting request (tests, and a view reset).
select_cancel :: proc(app: ^App) {
	pick_close(app)
	app.select.pending = false
}

// For the status bar: "a identifier  s field expression  ..." (temp allocator).
pick_summary :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in pick_ranges(app) {
		if i > 0 {
			strings.write_string(&b, "  ")
		}
		fmt.sbprintf(&b, "%c %s", r.label, node_words(r.kind))
	}
	return strings.to_string(b)
}
