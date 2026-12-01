package navcore

import "../syntax"

// Option-Up and Option-Down in the code, as IntelliJ's Extend Selection and Shrink
// Selection: Option-Up selects the syntax node around the selection (from the cursor:
// the smallest), each time the next larger one (the S picker's ranges:
// syntax.enclosing_ranges); Option-Down goes back the same way, one step at a time, to
// the selection (or the cursor) before the first Option-Up. Each step is an ordinary v
// / V selection (visual_select).
//
// The steps are kept while the selection is the one the last step made, in the same
// document with the same text: a motion, an edit, Esc, or another file starts a new
// branch (Option-Down then has nothing to go back to).

Expand :: struct {
	doc:    ^Document, // compared, never read
	length: int, // len(doc.text) when the steps were made
	origin: Visual, // the selection before the first step (kind .None: the cursor)
	cursor: int,
	want:   int,
	steps:  [dynamic]Expand_Step, // smallest first
}

Expand_Step :: struct {
	node: [2]int, // the node's range
	sel:  [2]int, // the selection made of it (V: its whole lines)
}

// The range the last step selected, when the selection is still that one.
@(private)
expand_current :: proc(app: ^App) -> bool {
	e := &app.expand
	if len(e.steps) == 0 || e.doc != app.doc || app.doc == nil || len(app.doc.text) != e.length {
		return false
	}
	lo, hi, ok := visual_range(app)
	top := e.steps[len(e.steps) - 1]
	return ok && top.sel == {lo, hi}
}

// Option-Up: the next larger node, once the parse is ready (syntax_select.odin).
expand_grow :: proc(app: ^App) {
	if app.doc == nil {
		return
	}
	select_request(app, SELECT_GROW)
}

// Runs Option-Up on a parse of the document's text.
@(private)
expand_run :: proc(app: ^App, tree: ^syntax.TS_Tree, text: []u8) {
	d := app.doc
	e := &app.expand
	if !expand_current(app) {
		clear(&e.steps)
		e.doc, e.length = d, len(d.text)
		e.origin, e.cursor, e.want = app.visual, app.view.cursor, app.view.want_col
	}
	lo, hi, has := visual_range(app)
	fresh := len(e.steps) == 0
	if !fresh {
		lo, hi = e.steps[len(e.steps) - 1].node[0], e.steps[len(e.steps) - 1].node[1] // not the whole lines V took
	} else if !has {
		lo, hi = app.view.cursor, next_cp(d.text, app.view.cursor)
	}
	ranges := make([dynamic]syntax.Syntax_Range, context.temp_allocator)
	syntax.enclosing_ranges(tree, text, lo, hi, &ranges)
	// From the cursor (or one selected character), a node of that size counts; after a
	// step, only a larger one.
	same_ok := fresh && hi <= next_cp(text, lo)
	for r in ranges {
		if r.start > lo || r.end < hi || (!same_ok && r.start == lo && r.end == hi) {
			continue
		}
		visual_select(app, r.start, r.end)
		slo, shi, _ := visual_range(app)
		append(&e.steps, Expand_Step{{r.start, r.end}, {slo, shi}})
		first, last := line_of(d, r.start) + 1, line_of(d, r.end - 1) + 1
		if first == last {
			set_message(app, "Option-Up: %s, line %d (Option-Down: back)", node_words(r.kind), first)
		} else {
			set_message(app, "Option-Up: %s, lines %d-%d (Option-Down: back)", node_words(r.kind), first, last)
		}
		return
	}
	set_message(app, "Option-Up: nothing larger to select")
}

// Option-Down: back one step; past the first, the selection or cursor before it.
expand_shrink :: proc(app: ^App) {
	e := &app.expand
	if !expand_current(app) {
		clear(&e.steps)
		set_message(app, "Option-Down: nothing to go back to (Option-Up selects a larger node)")
		return
	}
	pop(&e.steps)
	if n := len(e.steps); n > 0 {
		r := e.steps[n - 1].node
		visual_select(app, r[0], r[1])
		set_message(app, "Option-Down: back a step (%d more to where it started)", n)
		return
	}
	app.visual = e.origin
	app.view.cursor, app.view.want_col = valid_cursor(app.doc, e.cursor), e.want
	ensure_visible(app, false)
	set_message(app, "Option-Down: back to where it started")
}

expand_destroy :: proc(e: ^Expand) {
	delete(e.steps)
	e^ = {}
}
