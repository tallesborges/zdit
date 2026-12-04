package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../syntax"

// gd (go to declaration) and gr (list uses) in the current file, from the names of
// syntax/navigation.odin. No project index and no language server: names match by text
// and scope is syntax, so a jump is a good guess, not a resolved reference.
//
// A background thread parses a copy of the text; the last index is kept while the text
// stays the same, so later gd / gr are immediate. A request made before the index is
// ready runs when it is, if the document and the cursor did not change meanwhile.
// The location list (several declarations or uses) holds offsets into that text: it
// closes when the document is replaced (an edit on disk makes a new Document), and a
// waiting request is dropped then too (reload_doc calls nav_doc_replaced).

Nav_Kind :: enum u8 {
	Declaration, // gd
	Uses, // gr
	Project_Uses, // gR: candidate uses in all files (project_uses.odin)
}

Nav_Result :: struct {
	text:    []u8, // the parsed text (heap allocator)
	lang:    syntax.Language,
	idx:     syntax.Nav_Index, // heap allocator
	ok:      bool,
	took_ms: f64,
}

@(private)
Nav_Job :: struct {
	result: ^Nav_Result,
	done:   bool, // atomic
	worker: ^thread.Thread,
	notify: proc(),
}

Location :: struct {
	offset:     int, // byte offset of the name in the text
	line:       int, // 0-based
	label:      string, // the line, without its indentation, at most MAX_LOCATION_LABEL bytes (owned)
	name_start: int, // the name, in label (bytes)
	name_end:   int,
	length:     int, // bytes of the name in the text
	tag:        string, // "fn", "local", "field", "use", ...
	decl:       syntax.Nav_Decl, // .None for a use
	sym:        syntax.Symbol_Kind, // for .Global
}

MAX_LOCATION_LABEL :: 300

Navigation :: struct {
	result:      ^Nav_Result, // last finished parse (may be for other text)
	job:         ^Nav_Job,
	parses:      int, // parses started (tests and diagnostics)
	// A request waiting for the index.
	pending:     bool,
	pending_of:  Nav_Kind,
	pending_doc: ^Document, // compared, never read; cleared before it is freed
	pending_at:  int, // cursor offset
	// The location list (Mode.Locations).
	locs:        [dynamic]Location,
	doc:         ^Document, // the document the list is for
	sel:         int,
	scroll:      int,
	title_buf:   [128]u8,
	title:       string,
	ret:         Mode,
}

// Why gd / gr cannot run on `d`, or "".
nav_unavailable :: proc(d: ^Document) -> string {
	switch {
	case d == nil:
		return "open a file first"
	case d.binary:
		return "binary file"
	case !syntax.navigation_supported(syntax.language_for_file(d.path, d.text)):
		return "no names for this file type (Rust, Go, Odin, Bash, Swift, Kotlin, and TypeScript have them)"
	case len(d.text) > syntax.MAX_BYTES:
		return "file too large"
	}
	return ""
}

@(private)
nav_cmd :: proc(kind: Nav_Kind) -> string {
	switch kind {
	case .Declaration:
		return "gd"
	case .Uses:
		return "gr"
	case .Project_Uses:
		return "gR"
	}
	return ""
}

// gd / gr at the cursor.
nav_request :: proc(app: ^App, kind: Nav_Kind) {
	d := app.doc
	if why := nav_unavailable(d); len(why) > 0 {
		set_message(app, "%s: %s", nav_cmd(kind), why)
		return
	}
	n := &app.nav
	if nav_result_matches(n.result, d) {
		nav_run(app, kind)
		return
	}
	n.pending = true
	n.pending_of = kind
	n.pending_doc = d
	n.pending_at = app.view.cursor
	if n.job == nil {
		nav_start(app, d)
	}
	set_message(app, "%s: reading names…", nav_cmd(kind))
}

@(private)
nav_result_matches :: proc(r: ^Nav_Result, d: ^Document) -> bool {
	return r != nil && r.ok && r.lang == syntax.language_for_file(d.path, d.text) && bytes.equal(r.text, d.text)
}

@(private)
nav_start :: proc(app: ^App, d: ^Document) {
	n := &app.nav
	r := new(Nav_Result)
	r.text = make([]u8, len(d.text), runtime.heap_allocator())
	copy(r.text, d.text)
	r.lang = syntax.language_for_file(d.path, d.text)
	job := new(Nav_Job)
	job.result = r
	job.notify = app.hl.notify
	job.worker = thread.create_and_start_with_poly_data(job, nav_worker)
	if job.worker == nil {
		nav_result_destroy(r)
		free(job)
		n.pending = false
		set_message(app, "cannot start the name parser")
		return
	}
	n.parses += 1
	n.job = job
}

@(private)
nav_worker :: proc(job: ^Nav_Job) {
	context.allocator = runtime.heap_allocator()
	r := job.result
	t0 := time.tick_now()
	ctx: syntax.Symbol_Context
	r.idx, r.ok = syntax.navigation(&ctx, r.text, r.lang)
	syntax.symbol_context_destroy(&ctx)
	r.took_ms = time.duration_milliseconds(time.tick_since(t0))
	free_all(context.temp_allocator)
	sync.atomic_store(&job.done, true)
	if job.notify != nil {
		job.notify()
	}
}

@(private)
nav_result_destroy :: proc(r: ^Nav_Result) {
	if r == nil {
		return
	}
	syntax.nav_index_destroy(&r.idx, runtime.heap_allocator())
	delete(r.text, runtime.heap_allocator())
	free(r)
}

// Takes a finished parse, runs a waiting request, and closes a list whose document is
// gone. Returns true when the screen may change.
@(private)
nav_poll :: proc(app: ^App) -> bool {
	n := &app.nav
	changed := false
	if n.job != nil && sync.atomic_load(&n.job.done) {
		job := n.job
		n.job = nil
		thread.join(job.worker)
		thread.destroy(job.worker)
		nav_result_destroy(n.result)
		n.result = job.result
		free(job)
		changed = true
	}
	if app.mode == .Locations && app.doc != n.doc {
		close_locations(app) // another document is shown (nav_doc_replaced handles edits)
		changed = true
	}
	if n.pending && n.job == nil {
		d := app.doc
		switch {
		case d == nil || d != n.pending_doc || app.view.cursor != n.pending_at || app.mode != .Normal:
			n.pending = false // the user moved on
		case nav_result_matches(n.result, d):
			n.pending = false
			nav_run(app, n.pending_of)
		case n.result != nil && !n.result.ok && bytes.equal(n.result.text, d.text):
			n.pending = false
			set_message(app, "%s: cannot parse this file", nav_cmd(n.pending_of))
		case len(nav_unavailable(d)) > 0:
			n.pending = false
			set_message(app, "%s: %s", nav_cmd(n.pending_of), nav_unavailable(d))
		case:
			nav_start(app, d) // parsed an older text: read the current one
		}
		changed = true
	}
	return changed
}

nav_stop :: proc(n: ^Navigation) {
	if job := n.job; job != nil {
		thread.join(job.worker)
		thread.destroy(job.worker)
		nav_result_destroy(job.result)
		free(job)
		n.job = nil
	}
	nav_result_destroy(n.result)
	n.result = nil
	locations_clear(n)
	delete(n.locs)
}

@(private)
locations_clear :: proc(n: ^Navigation) {
	for l in n.locs {
		delete(l.label)
	}
	clear(&n.locs)
}

// `d` is being replaced by a new version (reload_doc): a list or a waiting request made
// on it is for its old text.
nav_doc_replaced :: proc(app: ^App, d: ^Document) {
	n := &app.nav
	pdecl_doc_replaced(app, d)
	if n.pending && n.pending_doc == d {
		n.pending = false
		if app.mode == .Normal {
			set_message(app, "%s: the file changed; press it again", nav_cmd(n.pending_of))
		}
	}
	if app.mode == .Locations && n.doc == d {
		close_locations(app)
		set_message(app, "the file changed: the list closed")
	}
}

// Runs gd / gr on the current index (it matches the document's text).
@(private)
nav_run :: proc(app: ^App, kind: Nav_Kind) {
	n := &app.nav
	r := n.result
	idx := r.idx
	cmd := nav_cmd(kind)
	i := syntax.nav_name_at(idx, r.text, app.view.cursor)
	if i < 0 {
		set_message(app, "%s: no name under the cursor", cmd)
		return
	}
	name := syntax.nav_text(idx, r.text, i)
	out := make([dynamic]int, context.temp_allocator)
	switch kind {
	case .Declaration:
		switch syntax.nav_declarations(idx, r.text, i, &out) {
		case .On_Declaration:
			set_message(app, "gd: this is the declaration of %s (gr lists its uses)", name)
		case .Found:
			j := out[0]
			nav_jump(app, int(idx.names[j].start))
			set_message(app, "gd: %s %s, line %d", nav_tag(idx.names[j]), name, line_of(app.doc, app.view.cursor) + 1)
		case .Choices:
			open_locations(app, out[:], -1, "gd: %d declarations of %s", len(out), name)
		case .Out_Of_Scope:
			open_locations(app, out[:], -1, "gd: %s is not declared in this scope; %d local %s elsewhere", name, len(out), "declaration" if len(out) == 1 else "declarations")
		case .Not_Found:
			set_message(app, "gd: no declaration of %s in this file", name)
		}
	case .Project_Uses:
		local := i if idx.names[i].decl == .Local else syntax.nav_visible_local(idx, r.text, i)
		if local >= 0 && idx.names[local].field {
			// A TypeScript parameter property: other files use it as a field (p.r).
			puses_start(app, name, r.lang, idx.names[i].ns, true)
			return
		}
		if local >= 0 {
			set_message(app, "gR: %s is local here, so no other file uses it (gr lists its uses)", name)
			return
		}
		puses_start(app, name, r.lang, idx.names[i].ns, syntax.nav_member_side(idx, r.text, i))
	case .Uses:
		local := syntax.nav_uses(idx, r.text, i, &out)
		scope := " in its scope" if local >= 0 else ""
		switch {
		case len(out) == 0:
			set_message(app, "gr: no uses of %s%s in this file", name, scope)
		case len(out) == 1 && out[0] == i:
			set_message(app, "gr: %s is used only here%s", name, scope)
		case len(out) == 1:
			nav_jump(app, int(idx.names[out[0]].start))
			set_message(app, "gr: the only use of %s%s, line %d", name, scope, line_of(app.doc, app.view.cursor) + 1)
		case:
			// Start on the first use after the cursor's name.
			first := 0
			for j, k in out {
				if idx.names[j].start > idx.names[i].start {
					first = k
					break
				}
			}
			open_locations(app, out[:], first, "gr: %d uses of %s%s", len(out), name, scope)
		}
	}
}

@(private)
nav_jump :: proc(app: ^App, offset: int) {
	jump_to(app, valid_cursor(app.doc, offset), true)
}

// Short tag for a name in the list and in messages.
nav_tag :: proc(n: syntax.Nav_Name) -> string {
	switch n.decl {
	case .None:
		return "use"
	case .Local:
		return "local"
	case .Member:
		return "prop" if n.implicit else "field"
	case .Definition:
		return "var" if n.ns == 1 else "decl"
	case .Global:
		switch n.sym {
		case .Function:
			return "fn"
		case .Method:
			return "method"
		case .Struct:
			return "struct"
		case .Class:
			return "class"
		case .Enum:
			return "enum"
		case .Union:
			return "union"
		case .Interface:
			return "iface"
		case .Trait:
			return "trait"
		case .Type:
			return "type"
		case .Impl:
			return "impl"
		case .Module:
			return "mod"
		case .Macro:
			return "macro"
		case .Constant:
			return "const"
		case .Variable:
			return "var"
		case .Heading:
			return "heading"
		}
	}
	return ""
}

// ---------------------------------------------------------------- location list

@(private)
open_locations :: proc(app: ^App, names: []int, first: int, format: string, args: ..any) {
	n := &app.nav
	r := n.result
	d := app.doc
	locations_clear(n)
	visual_cancel(app) // the list takes the focus, as other panels do
	for j in names {
		nm := r.idx.names[j]
		off := int(nm.start)
		line := line_of(d, off)
		ls, le := line_start(d, line), line_end(d, line)
		trim := ls
		for trim < off && (d.text[trim] == ' ' || d.text[trim] == '\t') {
			trim += 1
		}
		end := min(le, trim + MAX_LOCATION_LABEL)
		for end > trim && end < le && d.text[end] & 0xC0 == 0x80 {
			end -= 1 // not inside a UTF-8 sequence
		}
		append(&n.locs, Location {
			offset = off,
			line = line,
			label = strings.clone(string(d.text[trim:end])),
			name_start = off - trim,
			name_end = min(int(nm.end), end) - trim,
			length = int(nm.end - nm.start),
			tag = nav_tag(nm),
			decl = nm.decl,
			sym = nm.sym,
		})
	}
	n.title = fmt.bprintf(n.title_buf[:], format, ..args)
	n.doc = d
	if app.mode != .Locations {
		n.ret = app.mode
	}
	app.mode = .Locations
	app.message = ""
	preview_begin(app) // opening does not move the reader; moving the selection does
	n.sel = max(first, 0)
	n.scroll = 0
	locations_move(app, 0)
}

// Closing restores the reader (Esc, an edit of the file); Enter then jumps from there.
@(private)
close_locations :: proc(app: ^App) {
	preview_end(app, true)
	app.mode = .Tree if (app.nav.ret == .Tree || app.doc == nil) && app.tree_shown else .Normal
	app.nav.doc = nil
	app.pending_g = false
}

locations_move :: proc(app: ^App, delta: int) {
	n := &app.nav
	if len(n.locs) == 0 {
		return
	}
	rows := max(app.picker_rows, 1)
	n.sel = clamp(n.sel + delta, 0, len(n.locs) - 1)
	if n.sel < n.scroll {
		n.scroll = n.sel
	} else if n.sel >= n.scroll + rows {
		n.scroll = n.sel - rows + 1
	}
	n.scroll = clamp(n.scroll, 0, max(len(n.locs) - rows, 0))
}

// Shows the selected place, with its name marked.
@(private)
locations_preview :: proc(app: ^App) {
	n := &app.nav
	if app.mode != .Locations || !app.preview.active || n.doc == nil || n.sel >= len(n.locs) {
		return
	}
	loc := n.locs[n.sel]
	preview_show(app, n.doc, loc.offset, loc.length)
}

@(private)
locations_event :: proc(app: ^App, ev: Event) {
	n := &app.nav
	sel0 := n.sel
	defer if n.sel != sel0 {
		locations_preview(app)
	}
	if key_prefix_event(app, ev, 0) {
		return
	}
	page := max(app.picker_rows - 1, 1)
	switch e in ev {
	case rune:
		switch e {
		case 'j':
			locations_move(app, 1)
		case 'k':
			locations_move(app, -1)
		case 'G':
			locations_move(app, len(n.locs))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true // Space ?, or a pause: the keys
		case 'q':
			close_locations(app)
		case 'l':
			locations_open(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			close_locations(app)
		case .Enter, .Right:
			locations_open(app)
		case .Up, .Ctrl_P:
			locations_move(app, -1)
		case .Down, .Ctrl_N:
			locations_move(app, 1)
		case .Page_Up, .Ctrl_U:
			locations_move(app, -page)
		case .Page_Down, .Ctrl_D:
			locations_move(app, page)
		}
	}
}

@(private)
locations_open :: proc(app: ^App) {
	n := &app.nav
	if app.doc == nil || app.doc != n.doc || n.sel >= len(n.locs) {
		close_locations(app)
		return
	}
	loc := n.locs[n.sel]
	title := strings.clone(n.title, context.temp_allocator)
	close_locations(app)
	nav_jump(app, loc.offset)
	set_message(app, "%s: line %d (%d of %d)", title[:2], loc.line + 1, n.sel + 1, len(n.locs))
}
