package navcore

import "base:runtime"
import "core:bytes"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

import "../syntax"

// Symbols in all project files (gS; outside the code, the Cmd-P palette): the declarations of every
// listed file whose language has a symbol query (syntax/languages.manifest),
// fuzzy-filtered by name. Go to type (Cmd-O) is the same list over the same index with
// only the type declarations (TYPE_KINDS); `types` says which one is open, and opening
// the other one switches the filter and keeps the query.
// Moving the selection or filtering previews the declaration in the reader, in its file,
// without opening a tab (preview.odin). Enter opens the declaration's name; Ctrl-O goes
// back; Esc restores the view. No language server.
//
// The index starts the first time the panel opens and then follows the file list:
// - Worker threads parse files (one Symbol_Context each); the UI thread only merges
//   finished files and filters names, so typing never waits for a parse. Results show
//   while the index is still being built.
// - Paths come from the file list (git ls-files or the folder walk), so ignored files
//   and folders are never read. Files over syntax.MAX_BYTES, binary files, and files
//   whose symbol query runs longer than PSYM_PARSE_BUDGET are skipped.
// - A changed file (FSEvents) is parsed again; a new or removed file is added or
//   dropped when the file list is refreshed.
// - Each request has a generation number. A result is used only when its generation is
//   the newest one asked for that path, so the parse of an older version, or of a file
//   that was removed meanwhile, is dropped.

// One parsed file. Immutable once published; owned by the UI thread after the merge.
Proj_File :: struct {
	path:    string, // relative to the root
	size:    i64, // stamp of the parsed version
	mtime:   time.Time,
	hash:    u64, // FNV-1a of the parsed text, to check offsets before a jump
	rank:    u32, // position in the file list: the order of equal matches (UI thread)
	skip:    Psym_Skip,
	entries: []Symbol_Entry, // strings point into buf
	buf:     []u8,
}

Psym_Skip :: enum u8 {
	None,
	No_Symbols, // a language without a symbol query (found from the #! line), or empty
	Too_Large, // over syntax.MAX_BYTES
	Binary,
	Too_Slow, // the symbol query ran out of PSYM_PARSE_BUDGET
}

@(private)
Psym_Request :: struct {
	path:  string, // heap allocator
	gen:   u64,
	size:  i64, // stamp of the indexed version, to skip an unchanged file; -1: parse
	mtime: time.Time,
}

@(private)
Psym_Result :: struct {
	path:      string, // heap allocator
	gen:       u64,
	file:      ^Proj_File, // nil: the file is gone or cannot be read
	unchanged: bool, // same stamp as the indexed version: keep it
}

@(private)
Psym_Workers :: struct {
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	root:        string, // heap allocator
	queue:       [dynamic]Psym_Request, // taken from the end
	done:        [dynamic]Psym_Result,
	busy:        int, // requests being parsed now
	quit:        bool,
	last_notify: time.Tick,
	threads:     [dynamic]^thread.Thread,
	notify:      proc(),
	// Tests only: a worker that takes the request for this path parks it in `parked`
	// instead of parsing it, so the index stays unfinished until psym_release_hold.
	// Not owned. Empty in the app.
	hold:        string,
	parked:      [dynamic]Psym_Request,
}

@(private)
Psym_Match :: struct {
	file:  ^Proj_File,
	entry: i32,
	score: i32,
	key:   u64, // sort key: best score first, then file list order, then file order
}

Project_Symbols :: struct {
	started:    bool,
	files:      map[string]^Proj_File, // by path (the key is file.path)
	queued:     map[string]u64, // path (owned) -> newest generation asked for
	next_gen:   u64,
	entries:    int, // symbols in `files`
	type_count: int, // of them, type declarations (TYPE_KINDS)
	types:      bool, // Go to type: only TYPE_KINDS match
	exact:      bool, // gD: only declarations named exactly the query (project_decl.odin)
	too_large:  int, // files skipped for their size
	too_slow:   int, // files skipped because their query took too long
	query:      [dynamic]u8,
	last_query: [dynamic]u8, // the query `matches` were made for
	matches:    [dynamic]Psym_Match,
	scratch:    [dynamic]Psym_Match,
	sel:        int,
	scroll:     int,
	ret:        Mode,
	last_merge: time.Tick,
	merges:     int, // merges of worker results (tests and diagnostics)
	started_at: time.Tick,
	took_ms:    f64, // from the start to the first complete index (diagnostics)
	w:          Psym_Workers,
}

// Merges of worker results while the index is built are at least this far apart, so a
// large index does not re-sort the matches on every frame.
PSYM_MERGE_INTERVAL :: 100 * time.Millisecond
// Workers wake the UI at most this often while they keep parsing.
PSYM_NOTIFY_INTERVAL :: 50 * time.Millisecond
PSYM_MAX_WORKERS :: 4
// Longest symbol query per file. The largest Odin file measured (2 MB, 13k symbols)
// takes 0.8 s in an optimized build.
PSYM_PARSE_BUDGET :: 5 * time.Second

// Whether `path` may hold symbols: its name selects a language with a symbol query,
// or its text may select one (no extension: a #! line; .h: Objective-C).
psym_candidate :: proc(path: string) -> bool {
	lang := syntax.language_for_path(path)
	if lang != .None {
		return syntax.symbols_supported(lang)
	}
	return syntax.language_from_text(path)
}

// The kinds Go to type lists: declarations of types, not functions, values, impls,
// modules, or headings.
TYPE_KINDS :: bit_set[syntax.Symbol_Kind]{.Struct, .Enum, .Union, .Interface, .Trait, .Type, .Class}

// Opens the list of symbols in all files; `types`: only type declarations (Go to type);
// `exact`: only the declarations named exactly the query (gD sets the query first).
// From the other list, the filter changes and the query stays.
open_project_symbols :: proc(app: ^App, types := false, exact := false) {
	ps := &app.psym
	if ps.types != types || ps.exact != exact || exact {
		ps.types, ps.exact = types, exact
		clear(&ps.last_query) // the old matches are of the other filter
		psym_refilter(app)
	}
	preview_end(app, true)
	if !project_activate(app) {
		set_message(app, "open a folder to find symbols in all files")
		return
	}
	if app.mode != .Project_Symbols {
		ps.ret = app.mode
	}
	app.mode = .Project_Symbols
	app.message = ""
	preview_begin(app)
	if !ps.started {
		psym_start(app)
	}
	psym_move(app, 0)
}

@(private)
close_project_symbols :: proc(app: ^App) {
	preview_end(app, true)
	switch {
	case app.psym.ret == .Tree && app.tree_shown:
		app.mode = .Tree
	case app.doc != nil:
		app.mode = .Normal
	case app.tree_shown:
		app.mode = .Tree
	case:
		app.mode = .Normal
	}
}

@(private)
psym_start :: proc(app: ^App) {
	ps := &app.psym
	ps.started = true
	ps.started_at = time.tick_now()
	w := &ps.w
	w.root = strings.clone(app.root, runtime.heap_allocator())
	w.notify = app.hl.notify
	n := clamp(os.get_processor_core_count() / 2, 1, PSYM_MAX_WORKERS)
	for _ in 0 ..< n {
		if t := thread.create_and_start_with_poly_data(w, psym_worker); t != nil {
			append(&w.threads, t)
		}
	}
	if len(w.threads) == 0 {
		set_message(app, "cannot start the symbol index")
	}
	psym_sync_snapshot(app)
}

// The index is complete: nothing is queued or being parsed.
psym_idle :: proc(app: ^App) -> bool {
	return app.psym.started && app.snap != nil && len(app.psym.queued) == 0
}

// Files still to parse (for the panel).
psym_pending :: proc(app: ^App) -> int {
	return len(app.psym.queued)
}

// Brings the index in step with the file list: drops files that are no longer listed
// and asks for the listed candidates it does not have yet.
@(private)
psym_sync_snapshot :: proc(app: ^App) {
	ps := &app.psym
	snap := app.snap
	if !ps.started || snap == nil {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	keep := psym_selection(ps)
	gone := make([dynamic]string, context.temp_allocator)
	for path in ps.files {
		if path not_in snap.index_of {
			append(&gone, path)
		}
	}
	for path in gone {
		psym_remove_file(ps, path)
	}
	clear(&gone)
	for path in ps.queued {
		if path not_in snap.index_of {
			append(&gone, path)
		}
	}
	for path in gone {
		key, _ := delete_key(&ps.queued, path)
		delete(key)
	}
	reqs := make([dynamic]Psym_Request, context.temp_allocator)
	// Backwards: the workers take requests from the end, so files are read in list order.
	#reverse for path in snap.paths {
		if psym_candidate(path) && path not_in ps.files && path not_in ps.queued {
			append(&reqs, psym_request(ps, path, nil))
		}
	}
	psym_push(&ps.w, reqs[:])
	// The new list may order files differently: re-rank them and their matches.
	for path, f in ps.files {
		f.rank = u32(snap.index_of[path] or_else 0)
	}
	for &m in ps.matches {
		m.key = psym_key(m.file, int(m.entry), int(m.score))
	}
	psym_sort(ps.matches[:])
	psym_restore(app, keep)
}

// FSEvents reported a change of `path`: parse it again when it is indexed or listed.
@(private)
psym_file_changed :: proc(app: ^App, path: string) {
	ps := &app.psym
	if !ps.started || app.snap == nil || path not_in app.snap.index_of || !psym_candidate(path) {
		return
	}
	r := psym_request(ps, path, ps.files[path])
	psym_push(&ps.w, {r})
}

// Events were dropped (FSEvents asked for a full rescan): check every indexed file.
@(private)
psym_recheck_all :: proc(app: ^App) {
	ps := &app.psym
	if !ps.started || app.snap == nil {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	reqs := make([dynamic]Psym_Request, context.temp_allocator)
	#reverse for path in app.snap.paths {
		if psym_candidate(path) {
			append(&reqs, psym_request(ps, path, ps.files[path]))
		}
	}
	psym_push(&ps.w, reqs[:])
}

// A new generation for `path`; with `known`, the worker skips the parse when the file
// still has that version's size and modification time.
@(private)
psym_request :: proc(ps: ^Project_Symbols, path: string, known: ^Proj_File) -> Psym_Request {
	ps.next_gen += 1
	if _, ok := ps.queued[path]; ok {
		ps.queued[path] = ps.next_gen
	} else {
		ps.queued[strings.clone(path)] = ps.next_gen
	}
	r := Psym_Request{path = strings.clone(path, runtime.heap_allocator()), gen = ps.next_gen, size = -1}
	if known != nil {
		r.size, r.mtime = known.size, known.mtime
	}
	return r
}

@(private)
psym_push :: proc(w: ^Psym_Workers, reqs: []Psym_Request) {
	if len(reqs) == 0 {
		return
	}
	sync.mutex_lock(&w.mutex)
	append(&w.queue, ..reqs)
	sync.mutex_unlock(&w.mutex)
	sync.cond_broadcast(&w.cond)
}

// Takes finished files from the workers. Returns true when the panel may change.
@(private)
psym_poll :: proc(app: ^App) -> bool {
	ps := &app.psym
	if !ps.started {
		return false
	}
	w := &ps.w
	sync.mutex_lock(&w.mutex)
	if len(w.done) == 0 {
		sync.mutex_unlock(&w.mutex)
		return false
	}
	idle := w.busy == 0 && len(w.queue) == 0
	if !idle && time.tick_since(ps.last_merge) < PSYM_MERGE_INTERVAL {
		sync.mutex_unlock(&w.mutex)
		return false // the workers wake the UI again
	}
	done := w.done
	w.done = make([dynamic]Psym_Result, 0, 64, runtime.heap_allocator())
	sync.mutex_unlock(&w.mutex)
	defer delete(done)
	psym_merge(app, done[:])
	ps.last_merge = time.tick_now()
	if len(ps.queued) == 0 && ps.took_ms == 0 && app.snap != nil {
		ps.took_ms = time.duration_milliseconds(time.tick_since(ps.started_at))
	}
	return true
}

// Applies worker results: only the newest generation of each path counts.
@(private)
psym_merge :: proc(app: ^App, results: []Psym_Result) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	ps := &app.psym
	ps.merges += 1
	keep := psym_selection(ps)
	lquery := ascii_lower(string(ps.query[:]), context.temp_allocator)
	matching := len(ps.query) > 0
	changed := false
	for r in results {
		defer delete(r.path, runtime.heap_allocator())
		gen, wanted := ps.queued[r.path]
		if !wanted || gen != r.gen {
			psym_free_file(r.file) // an older version, or a file no longer listed
			continue
		}
		key, _ := delete_key(&ps.queued, r.path)
		delete(key)
		if r.unchanged {
			continue
		}
		if _, had := ps.files[r.path]; had {
			psym_remove_file(ps, r.path)
			changed = true
		}
		f := r.file
		if f == nil {
			continue
		}
		if app.snap != nil {
			f.rank = u32(app.snap.index_of[f.path] or_else 0)
		}
		ps.files[f.path] = f
		ps.entries += len(f.entries)
		ps.type_count += psym_types_in(f)
		ps.too_large += 1 if f.skip == .Too_Large else 0
		ps.too_slow += 1 if f.skip == .Too_Slow else 0
		if matching {
			for e, i in f.entries {
				if ps.exact {
					if decl_named(e, string(ps.query[:])) {
						append(&ps.matches, psym_match(f, i, 0))
						changed = true
					}
					continue
				}
				if ps.types && e.kind not_in TYPE_KINDS {
					continue
				}
				if score, ok := fuzzy_match(e.label, e.lower, e.base, string(ps.query[:]), lquery); ok {
					append(&ps.matches, psym_match(f, i, score))
					changed = true
				}
			}
		}
	}
	if changed {
		psym_sort(ps.matches[:])
		psym_restore(app, keep)
	}
}

// Drops the indexed file at `path` and its matches.
@(private)
psym_remove_file :: proc(ps: ^Project_Symbols, path: string) {
	f, ok := ps.files[path]
	if !ok {
		return
	}
	delete_key(&ps.files, path)
	ps.entries -= len(f.entries)
	ps.type_count -= psym_types_in(f)
	ps.too_large -= 1 if f.skip == .Too_Large else 0
	ps.too_slow -= 1 if f.skip == .Too_Slow else 0
	n := 0
	for m in ps.matches {
		if m.file != f {
			ps.matches[n] = m
			n += 1
		}
	}
	resize(&ps.matches, n)
	psym_free_file(f)
}

@(private)
psym_types_in :: proc(f: ^Proj_File) -> int {
	n := 0
	for e in f.entries {
		n += 1 if e.kind in TYPE_KINDS else 0
	}
	return n
}

@(private)
psym_free_file :: proc(f: ^Proj_File) {
	if f == nil {
		return
	}
	context.allocator = runtime.heap_allocator()
	delete(f.path)
	delete(f.entries)
	delete(f.buf)
	free(f)
}

@(private)
psym_match :: proc(f: ^Proj_File, entry, score: int) -> Psym_Match {
	return {f, i32(entry), i32(score), psym_key(f, entry, score)}
}

// Integer keys, so a sort of many matches does not compare paths: 16 bits of score,
// 20 of file rank, 20 of entry index (entries are in file order). 56 bits in all.
@(private)
psym_key :: proc(f: ^Proj_File, entry, score: int) -> u64 {
	s := u64(clamp((1 << 15) - score, 0, (1 << 16) - 1))
	return s << 40 | u64(min(f.rank, (1 << 20) - 1)) << 20 | u64(min(entry, (1 << 20) - 1))
}

// Best score first; equal scores in file list order, then line order. A radix sort on
// the key: a comparison sort of 85,000 matches took 60 ms, too slow for a keystroke.
@(private)
psym_sort :: proc(ms: []Psym_Match) {
	if len(ms) < 256 {
		slice.sort_by(ms, proc(a, b: Psym_Match) -> bool {return a.key < b.key})
		return
	}
	BITS :: 14
	MASK :: (1 << BITS) - 1
	src := ms
	dst := make([]Psym_Match, len(ms), context.temp_allocator)
	counts := make([]int, 1 << BITS, context.temp_allocator)
	for pass in 0 ..< 4 { // 4 * 14 bits cover the 56-bit key; an even count ends in ms
		shift := u64(pass * BITS)
		slice.zero(counts)
		for m in src {
			counts[(m.key >> shift) & MASK] += 1
		}
		sum := 0
		for &c in counts {
			n := c
			c = sum
			sum += n
		}
		for m in src {
			d := (m.key >> shift) & MASK
			dst[counts[d]] = m
			counts[d] += 1
		}
		src, dst = dst, src
	}
}

// The selected row, kept across a merge when the user moved off the first row.
@(private)
Psym_Keep :: struct {
	path, label: string,
	line:        int,
	ok:          bool,
}

@(private)
psym_selection :: proc(ps: ^Project_Symbols) -> Psym_Keep {
	if ps.sel <= 0 || ps.sel >= len(ps.matches) {
		return {}
	}
	m := ps.matches[ps.sel]
	e := m.file.entries[m.entry]
	return {strings.clone(m.file.path, context.temp_allocator), strings.clone(e.label, context.temp_allocator), e.line, true}
}

@(private)
psym_restore :: proc(app: ^App, keep: Psym_Keep) {
	ps := &app.psym
	if keep.ok {
		for m, i in ps.matches {
			e := m.file.entries[m.entry]
			if e.label == keep.label && e.line == keep.line && m.file.path == keep.path {
				ps.sel = i
				break
			}
		}
	}
	psym_move(app, 0)
	psym_preview(app) // new results may change the selected row
}

// Filters the index by the query. A longer query that starts with the previous one
// only filters the previous matches.
@(private)
psym_refilter :: proc(app: ^App) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	ps := &app.psym
	ps.sel = 0
	ps.scroll = 0
	query := string(ps.query[:])
	last := string(ps.last_query[:])
	defer {
		clear(&ps.last_query)
		append(&ps.last_query, ..ps.query[:])
	}
	if len(query) == 0 {
		clear(&ps.matches)
		return
	}
	clear(&ps.scratch)
	if ps.exact {
		for _, f in ps.files {
			for e, i in f.entries {
				if decl_named(e, query) {
					append(&ps.scratch, psym_match(f, i, 0))
				}
			}
		}
		ps.matches, ps.scratch = ps.scratch, ps.matches
		psym_sort(ps.matches[:])
		return
	}
	lquery := ascii_lower(query, context.temp_allocator)
	if len(last) > 0 && strings.has_prefix(query, last) {
		for m in ps.matches {
			e := m.file.entries[m.entry]
			if score, ok := fuzzy_match(e.label, e.lower, e.base, query, lquery); ok {
				append(&ps.scratch, psym_match(m.file, int(m.entry), score))
			}
		}
	} else {
		for _, f in ps.files {
			for e, i in f.entries {
				if ps.types && e.kind not_in TYPE_KINDS {
					continue
				}
				if score, ok := fuzzy_match(e.label, e.lower, e.base, query, lquery); ok {
					append(&ps.scratch, psym_match(f, i, score))
				}
			}
		}
	}
	ps.matches, ps.scratch = ps.scratch, ps.matches
	psym_sort(ps.matches[:])
}

@(private)
psym_move :: proc(app: ^App, delta: int) {
	ps := &app.psym
	if len(ps.matches) == 0 {
		ps.sel = 0
		ps.scroll = 0
		return
	}
	rows := max(app.picker_rows, 1)
	ps.sel = clamp(ps.sel + delta, 0, len(ps.matches) - 1)
	if ps.sel < ps.scroll {
		ps.scroll = ps.sel
	} else if ps.sel >= ps.scroll + rows {
		ps.scroll = ps.sel - rows + 1
	}
	ps.scroll = clamp(ps.scroll, 0, max(len(ps.matches) - rows, 0))
}

// Shows the selected declaration in the reader, once the user moved or filtered
// (`user` says this call is for such a key). Its file is read when needed, not visited.
@(private)
psym_preview :: proc(app: ^App, user := false) {
	p := &app.preview
	if !p.active || (!p.shown && !user) || app.mode != .Project_Symbols {
		return
	}
	ps := &app.psym
	if ps.sel >= len(ps.matches) {
		preview_origin(app)
		return
	}
	m := ps.matches[ps.sel]
	d := preview_doc(app, m.file.path)
	if d == nil {
		preview_origin(app) // removed or unreadable: the index catches up
		return
	}
	e := m.file.entries[m.entry]
	off := psym_locate(d, m.file.hash, e)
	preview_show(app, d, off, symbol_name_len(d, off, e))
}

@(private)
psym_event :: proc(app: ^App, ev: Event) {
	ps := &app.psym
	sel0, query0 := ps.sel, len(ps.query)
	defer if user_key(ev) && (app.preview.shown || ps.sel != sel0 || len(ps.query) != query0) {
		psym_preview(app, true)
	}
	switch e in ev {
	case rune:
		if e >= 32 && e != ' ' && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&ps.query, ..buf[:n])
			psym_by_name(ps)
			psym_refilter(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			close_project_symbols(app)
		case .Backspace:
			if len(ps.query) > 0 {
				pop_rune(&ps.query)
				psym_by_name(ps)
				psym_refilter(app)
			}
		case .Up, .Ctrl_P:
			psym_move(app, -1)
		case .Down, .Ctrl_N:
			psym_move(app, 1)
		case .Page_Up:
			psym_move(app, -app.picker_rows)
		case .Page_Down:
			psym_move(app, app.picker_rows)
		case .Enter:
			psym_open_selected(app)
		}
	}
}

// The row at `i` of the panel: the file and its entry.
psym_row :: proc(app: ^App, i: int) -> (path: string, e: Symbol_Entry) {
	m := app.psym.matches[i]
	return m.file.path, m.file.entries[m.entry]
}

psym_match_count :: proc(app: ^App) -> int {
	return len(app.psym.matches)
}

// Opens the selected declaration at its name. Ctrl-O returns to where the panel opened.
@(private)
psym_open_selected :: proc(app: ^App) {
	ps := &app.psym
	if ps.sel >= len(ps.matches) {
		return
	}
	m := ps.matches[ps.sel]
	f := m.file
	e := f.entries[m.entry]
	path := strings.clone(f.path, context.temp_allocator)
	preview_commit(app, path) // back to the origin first: the jump records it
	psym_goto(app, f, e)
}

// Typing in a gD list: it lists by name again, like gS.
@(private)
psym_by_name :: proc(ps: ^Project_Symbols) {
	if ps.exact {
		ps.exact = false
		clear(&ps.last_query) // the exact matches are not a fuzzy list to narrow
	}
}

// Opens declaration `e` of file `f` at its name, as a jump (Ctrl-O comes back).
@(private)
psym_goto :: proc(app: ^App, f: ^Proj_File, e: Symbol_Entry) {
	path := strings.clone(f.path, context.temp_allocator)
	h := f.hash
	if app.doc != nil && app.doc.path == path {
		if app.doc.stale {
			reload_doc(app, app.doc)
		}
		push_jump(app)
	} else if !open_path(app, path) {
		return // open_path set the message
	}
	d := app.doc
	app.view.cursor = psym_locate(d, h, e)
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	app.mode = .Normal
	set_message(app, "%s:%d: %s", path, line_of(d, app.view.cursor) + 1, e.label)
}

// Where the entry's name is in `d`: its offset when `d` is the parsed version, else the
// occurrence of the name nearest to its line, else that line.
@(private)
psym_locate :: proc(d: ^Document, h: u64, e: Symbol_Entry) -> int {
	if d.binary {
		return 0
	}
	if e.offset <= len(d.text) && hash.fnv64a(d.text) == h {
		return valid_cursor(d, e.offset)
	}
	line := clamp(e.line, 0, line_count(d) - 1)
	name := e.label[e.base:]
	if e.kind != .Impl && len(name) > 0 {
		text := string(d.text)
		best, best_dist := -1, max(int)
		for off := 0; off < len(text); {
			i := strings.index(text[off:], name)
			if i < 0 {
				break
			}
			if dist := abs(line_of(d, off + i) - line); dist < best_dist {
				best, best_dist = off + i, dist
			}
			off += i + len(name)
		}
		if best >= 0 {
			return valid_cursor(d, best)
		}
	}
	return first_non_blank(d, line)
}

psym_stop :: proc(ps: ^Project_Symbols) {
	w := &ps.w
	sync.mutex_lock(&w.mutex)
	w.quit = true
	sync.mutex_unlock(&w.mutex)
	sync.cond_broadcast(&w.cond)
	for t in w.threads {
		thread.join(t)
		thread.destroy(t)
	}
	delete(w.threads)
	for r in w.queue {
		delete(r.path, runtime.heap_allocator())
	}
	delete(w.queue)
	for r in w.parked {
		delete(r.path, runtime.heap_allocator())
	}
	delete(w.parked)
	for r in w.done {
		delete(r.path, runtime.heap_allocator())
		psym_free_file(r.file)
	}
	delete(w.done)
	delete(w.root, runtime.heap_allocator())
	for _, f in ps.files {
		psym_free_file(f)
	}
	delete(ps.files)
	for k in ps.queued {
		delete(k)
	}
	delete(ps.queued)
	delete(ps.query)
	delete(ps.last_query)
	delete(ps.matches)
	delete(ps.scratch)
}

// ---------------------------------------------------------------- workers

// Tests only: ends the hold (see Psym_Workers.hold) and queues the parked requests.
@(private)
psym_release_hold :: proc(w: ^Psym_Workers) {
	sync.mutex_lock(&w.mutex)
	w.hold = ""
	append(&w.queue, ..w.parked[:])
	clear(&w.parked)
	sync.mutex_unlock(&w.mutex)
	sync.cond_broadcast(&w.cond)
}

@(private)
psym_worker :: proc(w: ^Psym_Workers) {
	context.allocator = runtime.heap_allocator()
	ctx := syntax.Symbol_Context{budget = PSYM_PARSE_BUDGET}
	defer syntax.symbol_context_destroy(&ctx)
	for {
		sync.mutex_lock(&w.mutex)
		for len(w.queue) == 0 && !w.quit {
			sync.cond_wait(&w.cond, &w.mutex)
		}
		if w.quit {
			sync.mutex_unlock(&w.mutex)
			return
		}
		req := pop(&w.queue)
		if len(w.hold) > 0 && req.path == w.hold {
			append(&w.parked, req)
			sync.mutex_unlock(&w.mutex)
			continue
		}
		w.busy += 1
		sync.mutex_unlock(&w.mutex)

		res := psym_parse(&ctx, w.root, req)
		free_all(context.temp_allocator)

		sync.mutex_lock(&w.mutex)
		append(&w.done, res)
		w.busy -= 1
		idle := w.busy == 0 && len(w.queue) == 0
		wake := idle || time.tick_since(w.last_notify) >= PSYM_NOTIFY_INTERVAL
		if wake {
			w.last_notify = time.tick_now()
		}
		sync.mutex_unlock(&w.mutex)
		if wake && w.notify != nil {
			w.notify()
		}
	}
}

// Reads and parses one file. Runs on a worker thread; the record is heap allocated.
@(private)
psym_parse :: proc(ctx: ^syntax.Symbol_Context, root: string, req: Psym_Request) -> Psym_Result {
	res := Psym_Result{path = req.path, gen = req.gen}
	full := join_path(root, req.path)
	defer delete(full)
	info, serr := os.stat(full, context.temp_allocator)
	if serr != nil || info.type != .Regular {
		return res
	}
	if req.size >= 0 && req.size == info.size && req.mtime == info.modification_time {
		res.unchanged = true
		return res
	}
	f := new(Proj_File)
	f.path = strings.clone(req.path)
	f.size = info.size
	f.mtime = info.modification_time
	res.file = f
	if info.size > syntax.MAX_BYTES {
		f.skip = .Too_Large
		return res
	}
	data, rerr := os.read_entire_file(full, context.temp_allocator)
	if rerr != nil {
		psym_free_file(f)
		res.file = nil
		return res
	}
	if len(data) > syntax.MAX_BYTES {
		f.skip = .Too_Large
		return res
	}
	if bytes.index_byte(data[:min(len(data), 8192)], 0) >= 0 {
		f.skip = .Binary
		return res
	}
	lang := syntax.language_for_file(req.path, data)
	if !syntax.symbols_supported(lang) {
		f.skip = .No_Symbols
		return res
	}
	f.hash = hash.fnv64a(data)
	list, ok := syntax.symbols(ctx, data, lang, context.temp_allocator)
	if !ok || len(list) == 0 {
		f.skip = .Too_Slow if ctx.timed_out else .No_Symbols
		return res
	}
	built := make([dynamic]Symbol_Entry, 0, len(list), context.temp_allocator)
	{
		context.allocator = context.temp_allocator
		symbol_entries_build(data, lang, list, &built)
	}
	psym_pack(f, built[:])
	return res
}

// Copies entries into the record: one entry array and one buffer for their strings.
@(private)
psym_pack :: proc(f: ^Proj_File, src: []Symbol_Entry) {
	n := 0
	for e in src {
		n += len(e.label) + len(e.lower) + len(e.sig)
	}
	f.buf = make([]u8, n)
	f.entries = make([]Symbol_Entry, len(src))
	off := 0
	put :: proc(buf: []u8, off: ^int, s: string) -> string {
		copy(buf[off^:], s)
		out := string(buf[off^:off^ + len(s)])
		off^ += len(s)
		return out
	}
	for e, i in src {
		c := e
		c.label = put(f.buf, &off, e.label)
		c.lower = put(f.buf, &off, e.lower)
		c.sig = put(f.buf, &off, e.sig)
		f.entries[i] = c
	}
}
