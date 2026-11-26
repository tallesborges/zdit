package navcore

import "base:runtime"
import "core:bytes"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

import "../syntax"

// Symbols in the current file (Cmd-R): declarations from a Tree-sitter query (see
// syntax/symbols.odin), fuzzy-filtered by name. Functions and methods also show the
// signature their source declares (syntax/signature.odin); it is not matched. Moving
// the selection or filtering previews the symbol in the reader (preview.odin). Enter
// jumps to the name (Ctrl-O goes back); Esc closes and restores the view. No project
// index: only the open file is parsed.
//
// A background thread parses a copy of the text. A result is shown only while its text
// is byte-for-byte the current document's text, so a file changed on disk or a switch
// to another file never shows the old list: the panel reads the new text instead.

Symbol_Entry :: struct {
	label:  string, // "scope.name" (scope: enclosing symbols); headings: the name only
	lower:  string, // ASCII-lowercased label, for matching
	base:   int, // byte offset of the name in label
	scope:  int, // bytes of label before the name that are the scope (dimmed)
	sig:    string, // functions and methods: the declared signature, one line; else ""
	kind:   syntax.Symbol_Kind,
	level:  int, // heading level (1-6)
	depth:  int, // nesting depth, for the unfiltered list
	offset: int, // byte offset of the name in the text
	line:   int, // 0-based line of the name
}

Symbols_Result :: struct {
	arena:   virtual.Arena, // owns entries and labels
	text:    []u8, // the parsed text (heap allocator)
	lang:    syntax.Language,
	entries: [dynamic]Symbol_Entry,
	ok:      bool, // the parse ran
	took_ms: f64,
}

@(private)
Symbols_Job :: struct {
	result: ^Symbols_Result,
	done:   bool, // atomic
	worker: ^thread.Thread,
	notify: proc(),
}

Symbols :: struct {
	result:   ^Symbols_Result, // last finished parse (may be for other text; see symbols_sync)
	job:      ^Symbols_Job,
	valid:    bool, // `result` holds the text of `doc` (checked each tick)
	doc:      ^Document, // the document `valid` was checked for
	query:    [dynamic]u8,
	matches:  [dynamic]Match, // index into result.entries
	sel:      int,
	scroll:   int,
	ret:      Mode,
	parses:   int, // parses started (tests and diagnostics)
	keep:     string, // label of the selection before the text changed (owned), or ""
	keep_nth: int, // which row with that label (0: the first)
}

SYMBOLS_UNSUPPORTED :: "no symbol list for this file type"

// Why `d` has no symbol list, or "" when it has one.
symbols_unavailable :: proc(d: ^Document) -> string {
	switch {
	case d == nil:
		return "open a file to list its symbols"
	case d.binary:
		return "binary file: no symbols"
	case !syntax.symbols_supported(syntax.language_for_file(d.path, d.text)):
		return SYMBOLS_UNSUPPORTED
	case len(d.text) > syntax.MAX_BYTES:
		return "file too large for the symbol list"
	}
	return ""
}

open_symbols :: proc(app: ^App) {
	preview_end(app, true) // from Cmd-Shift-R: back to the file it was opened from
	if why := symbols_unavailable(app.doc); len(why) > 0 {
		set_message(app, "%s", why)
		return
	}
	s := &app.symbols
	if app.mode != .Symbols {
		s.ret = app.mode
	}
	app.mode = .Symbols
	app.message = ""
	clear(&s.query)
	s.valid = false
	delete(s.keep)
	s.keep = ""
	preview_begin(app)
	symbols_sync(app)
}

@(private)
close_symbols :: proc(app: ^App) {
	preview_end(app, true)
	switch {
	case app.symbols.ret == .Tree && app.tree_shown:
		app.mode = .Tree
	case app.doc != nil:
		app.mode = .Normal
	case app.tree_shown:
		app.mode = .Tree
	case:
		app.mode = .Normal
	}
}

// The list matches the current document, so its rows and offsets can be used.
symbols_ready :: proc(app: ^App) -> bool {
	s := &app.symbols
	return s.valid && app.doc != nil && s.doc == app.doc
}

// Takes a finished parse and keeps the panel in step with the current document.
// Returns true when the panel changed.
@(private)
symbols_poll :: proc(app: ^App) -> bool {
	s := &app.symbols
	changed := false
	if s.job != nil && sync.atomic_load(&s.job.done) {
		job := s.job
		s.job = nil
		thread.join(job.worker)
		thread.destroy(job.worker)
		if s.valid && app.mode == .Symbols {
			symbols_result_destroy(job.result) // the shown list already matches the text
		} else {
			symbols_result_destroy(s.result)
			s.result = job.result
			s.valid = false
		}
		free(job)
		changed = true
	}
	if app.mode == .Symbols {
		was := s.valid
		symbols_sync(app)
		changed |= was != s.valid
	}
	return changed
}

// Checks `result` against the current document's text. When it matches, the list is
// built (selection: the same symbol as before a change, else the one at the cursor);
// when not, the list is emptied and the current text is parsed.
@(private)
symbols_sync :: proc(app: ^App) {
	s := &app.symbols
	d := app.doc
	if why := symbols_unavailable(d); len(why) > 0 {
		// The file was replaced by a binary or too large one, or another file is current.
		s.valid = false
		clear(&s.matches)
		if app.mode == .Symbols {
			close_symbols(app)
			set_message(app, "%s", why)
		}
		return
	}
	lang := syntax.language_for_file(d.path, d.text)
	r := s.result
	ok := r != nil && r.lang == lang && bytes.equal(r.text, d.text)
	if ok {
		s.doc = d
		if s.valid {
			return
		}
		s.valid = true
		symbols_refilter(app)
		found := false
		if len(s.keep) > 0 {
			nth := 0
			for m, i in s.matches {
				if r.entries[m.index].label != s.keep {
					continue
				}
				if nth == s.keep_nth || !found {
					s.sel = i
					found = true
				}
				if nth == s.keep_nth {
					break
				}
				nth += 1
			}
			delete(s.keep)
			s.keep = ""
		}
		if found {
			symbols_move(app, 0)
		} else {
			symbols_select_at_cursor(app)
		}
		symbols_preview(app) // the file changed: follow the selection
		return
	}
	if s.valid && s.sel < len(s.matches) && len(s.keep) == 0 && s.result != nil {
		label := s.result.entries[s.matches[s.sel].index].label
		s.keep = strings.clone(label)
		s.keep_nth = 0
		for m in s.matches[:s.sel] {
			if s.result.entries[m.index].label == label {
				s.keep_nth += 1
			}
		}
	}
	s.valid = false
	clear(&s.matches)
	s.sel = 0
	s.scroll = 0
	if s.job == nil {
		symbols_start(app, d, lang)
	}
}

@(private)
symbols_start :: proc(app: ^App, d: ^Document, lang: syntax.Language) {
	s := &app.symbols
	s.parses += 1
	job := new(Symbols_Job)
	job.notify = app.hl.notify
	r := new(Symbols_Result)
	r.text = make([]u8, len(d.text), runtime.heap_allocator())
	copy(r.text, d.text)
	r.lang = lang
	job.result = r
	job.worker = thread.create_and_start_with_poly_data(job, symbols_worker)
	if job.worker == nil {
		symbols_result_destroy(r)
		free(job)
		close_symbols(app)
		set_message(app, "cannot start the symbol parser")
		return
	}
	s.job = job
}

@(private)
symbols_worker :: proc(job: ^Symbols_Job) {
	context.allocator = runtime.heap_allocator()
	r := job.result
	t0 := time.tick_now()
	if virtual.arena_init_growing(&r.arena) == nil {
		ctx: syntax.Symbol_Context
		list, ok := syntax.symbols(&ctx, r.text, r.lang)
		syntax.symbol_context_destroy(&ctx)
		if ok {
			r.ok = true
			symbols_build(r, list)
		}
		delete(list)
	}
	r.took_ms = time.duration_milliseconds(time.tick_since(t0))
	free_all(context.temp_allocator)
	sync.atomic_store(&job.done, true)
	if job.notify != nil {
		job.notify()
	}
}

// Turns the parsed symbols into entries with labels and line numbers.
@(private)
symbols_build :: proc(r: ^Symbols_Result, list: []syntax.Symbol) {
	context.allocator = virtual.arena_allocator(&r.arena)
	r.entries = make([dynamic]Symbol_Entry, 0, len(list))
	symbol_entries_build(r.text, r.lang, list, &r.entries)
}

// Appends an entry per symbol of `text` to `out`: label, signature, and line. The
// strings come from context.allocator. Also used by the project symbol index.
@(private)
symbol_entries_build :: proc(text: []u8, lang: syntax.Language, list: []syntax.Symbol, out: ^[dynamic]Symbol_Entry) {
	short := make([]string, len(list), context.temp_allocator) // name used as a scope by children
	depth := make([]int, len(list), context.temp_allocator)
	line := 0
	pos := 0
	b := strings.builder_make(context.temp_allocator)
	for sym, i in list {
		name := clean_name(string(text[sym.name_start:sym.name_end]))
		short[i] = name
		if sym.kind == .Impl {
			// Children are scoped by the type, without generics: "Wrapper.area".
			if j := strings.index_byte(name, '<'); j > 0 {
				short[i] = name[:j]
			}
		}
		strings.builder_reset(&b)
		if sym.kind != .Heading {
			chain := make([dynamic]string, context.temp_allocator)
			for p := sym.parent; p >= 0; p = list[p].parent {
				inject_at(&chain, 0, short[p])
			}
			if sym.parent < 0 && sym.kind == .Method && sym.scope_end > sym.scope_start {
				append(&chain, string(text[sym.scope_start:sym.scope_end])) // Go receiver
			}
			for c in chain {
				strings.write_string(&b, c)
				strings.write_byte(&b, '.')
			}
		}
		scope := strings.builder_len(b)
		if sym.kind == .Impl {
			// The name is the whole "impl Trait for Type".
			strings.write_string(&b, "impl ")
			if sym.scope_end > sym.scope_start {
				strings.write_string(&b, clean_name(string(text[sym.scope_start:sym.scope_end])))
				strings.write_string(&b, " for ")
			}
		}
		strings.write_string(&b, name)
		base := scope
		label := strings.clone(strings.to_string(b))
		depth[i] = depth[sym.parent] + 1 if sym.parent >= 0 else 0
		for pos < int(sym.name_start) && pos < len(text) {
			if text[pos] == '\n' {
				line += 1
			}
			pos += 1
		}
		append(out, Symbol_Entry {
			label = label,
			lower = ascii_lower(label),
			base = base,
			scope = scope,
			sig = syntax.signature(text, sym, lang),
			kind = sym.kind,
			level = int(sym.level),
			depth = depth[i],
			offset = int(sym.name_start),
			line = line,
		})
	}
}

// One line, single spaces, at most 200 bytes (names can be long: headings, impl types).
@(private)
clean_name :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	space := false
	for r in s {
		if r == ' ' || r == '\t' || r == '\n' || r == '\r' {
			space = true
			continue
		}
		if space && strings.builder_len(b) > 0 {
			strings.write_byte(&b, ' ')
		}
		space = false
		if strings.builder_len(b) >= 200 {
			strings.write_string(&b, "…")
			break
		}
		strings.write_rune(&b, r)
	}
	return strings.to_string(b)
}

@(private)
symbols_result_destroy :: proc(r: ^Symbols_Result) {
	if r == nil {
		return
	}
	virtual.arena_destroy(&r.arena)
	delete(r.text, runtime.heap_allocator())
	free(r)
}

symbols_stop :: proc(s: ^Symbols) {
	if job := s.job; job != nil {
		thread.join(job.worker)
		thread.destroy(job.worker)
		symbols_result_destroy(job.result)
		free(job)
		s.job = nil
	}
	symbols_result_destroy(s.result)
	s.result = nil
	delete(s.query)
	delete(s.matches)
	delete(s.keep)
}

// Unfiltered: file order. Filtered: best match first, then file order.
@(private)
symbols_refilter :: proc(app: ^App) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	s := &app.symbols
	clear(&s.matches)
	s.sel = 0
	s.scroll = 0
	if !s.valid {
		return
	}
	query := string(s.query[:])
	lquery := ascii_lower(query, context.temp_allocator)
	for e, i in s.result.entries {
		if len(query) == 0 {
			append(&s.matches, Match{i32(i), 0})
		} else if score, ok := fuzzy_match(e.label, e.lower, e.base, query, lquery); ok {
			append(&s.matches, Match{i32(i), i32(score)})
		}
	}
	if len(query) > 0 {
		sort_matches(s.matches[:])
	}
}

// Selects the last symbol that starts at or before the cursor (unfiltered list).
@(private)
symbols_select_at_cursor :: proc(app: ^App) {
	s := &app.symbols
	if !s.valid || len(s.query) > 0 || app.doc == nil {
		return
	}
	cur := app.view.cursor
	if p := &app.preview; p.active && p.doc == app.doc {
		cur = p.view.cursor // where the list was opened, not the preview
	}
	for m, i in s.matches {
		if s.result.entries[m.index].offset > cur && i > 0 {
			break
		}
		s.sel = i
	}
	// Keep a few rows above the selection in view.
	s.scroll = max(0, s.sel - app.picker_rows / 3)
	symbols_move(app, 0)
}

@(private)
symbols_move :: proc(app: ^App, delta: int) {
	s := &app.symbols
	if len(s.matches) == 0 {
		s.sel = 0
		s.scroll = 0
		return
	}
	rows := max(app.picker_rows, 1)
	s.sel = clamp(s.sel + delta, 0, len(s.matches) - 1)
	if s.sel < s.scroll {
		s.scroll = s.sel
	} else if s.sel >= s.scroll + rows {
		s.scroll = s.sel - rows + 1
	}
	s.scroll = clamp(s.scroll, 0, max(len(s.matches) - rows, 0))
}

// Shows the selected symbol in the reader, once the user moved or filtered (`user`
// says this call is for such a key).
@(private)
symbols_preview :: proc(app: ^App, user := false) {
	p := &app.preview
	if !p.active || (!p.shown && !user) || app.mode != .Symbols || !symbols_ready(app) {
		return
	}
	s := &app.symbols
	if s.sel >= len(s.matches) {
		preview_origin(app)
		return
	}
	e := s.result.entries[s.matches[s.sel].index]
	preview_show(app, app.doc, e.offset, symbol_name_len(app.doc, e.offset, e))
}

@(private)
symbols_event :: proc(app: ^App, ev: Event) {
	s := &app.symbols
	sel0, query0 := s.sel, len(s.query)
	defer if user_key(ev) && (app.preview.shown || s.sel != sel0 || len(s.query) != query0) {
		symbols_preview(app, true)
	}
	switch e in ev {
	case rune:
		if e >= 32 && e != ' ' && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&s.query, ..buf[:n])
			symbols_refilter(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			close_symbols(app)
		case .Backspace:
			if len(s.query) > 0 {
				pop_rune(&s.query)
				symbols_refilter(app)
				if len(s.query) == 0 {
					symbols_select_at_cursor(app)
				}
			}
		case .Up, .Ctrl_P:
			symbols_move(app, -1)
		case .Down, .Ctrl_N:
			symbols_move(app, 1)
		case .Page_Up:
			symbols_move(app, -app.picker_rows)
		case .Page_Down:
			symbols_move(app, app.picker_rows)
		case .Enter:
			symbols_open_selected(app)
		}
	}
}

// Jumps to the selected symbol's name. Ctrl-O returns to where the list was opened.
@(private)
symbols_open_selected :: proc(app: ^App) {
	s := &app.symbols
	symbols_sync(app) // the file may have changed since the last tick
	if !symbols_ready(app) || s.sel >= len(s.matches) {
		return
	}
	e := s.result.entries[s.matches[s.sel].index]
	preview_commit(app, "") // back to the origin first: the jump records it
	jump_to(app, valid_cursor(app.doc, e.offset), true)
	app.mode = .Normal
	set_message(app, "%s:%d: %s", app.doc.path, e.line + 1, e.label)
}

// Short kind tag shown in the list.
symbol_kind_tag :: proc(e: Symbol_Entry) -> string {
	switch e.kind {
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
		tags := [6]string{"h1", "h2", "h3", "h4", "h5", "h6"}
		return tags[clamp(e.level - 1, 0, 5)]
	}
	return ""
}
