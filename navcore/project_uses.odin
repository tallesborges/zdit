package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../syntax"

// gR: candidate uses, in every listed file of the same language, of the name under the
// cursor. No language server: a row is a name with the same text in code (not in a
// comment or string), outside a declaration, that no local of its file shadows. It may
// refer to another declaration of the same name: rows are candidates, not resolved
// references. gr stays the resolved-by-scope list of the current file.
//
// - The search runs on worker threads; rows show while it runs. Files without the name
//   as a whole word are not parsed.
// - Scope: the files of the file list (git ls-files or the folder walk, so ignored files
//   are never read) whose language is the current file's (TypeScript and TSX count as
//   one, see syntax.navigation_shares_names). Files over syntax.MAX_BYTES,
//   binary files, and files whose queries run longer than PSYM_PARSE_BUDGET are skipped
//   and counted.
// - While the list is open, a changed file is read again and a file added to or removed
//   from the list is searched or dropped. Each request has a generation; a result is
//   used only when it is the newest one for its path and search, so a late result for an
//   old version or an old search never shows.
// - Rows keep the offset in the text that was read and its hash. Enter jumps there when
//   the file still has that text, else to the nearest whole-word occurrence of the name.
// - Closing the list (Esc, Enter, a click) ends the search; workers drop its results.

Use_Row :: struct {
	offset:               int, // the name, in the text that was read
	line:                 int, // 0-based
	label:                string, // the line without its indentation, at most MAX_LOCATION_LABEL bytes
	name_start, name_end: int, // the name, in label
	member:               bool, // p.x, a::b
}

Uses_File :: struct {
	path: string,
	hash: u64, // FNV-1a of the text that was read
	rank: u32, // 0 for the file gR ran in, else its place in the file list + 1
	rows: []Use_Row, // strings point into buf
	buf:  []u8,
}

Uses_Read :: enum u8 {
	Read, // parsed (with or without rows), or skipped by the whole-word check
	Other_Language, // no extension, and the #! line selects another language
	Too_Large,
	Binary,
	Too_Slow, // the queries ran out of PSYM_PARSE_BUDGET, or the parse failed
	Missing, // gone or unreadable
}

@(private)
Uses_Request :: struct {
	path:   string, // heap allocator
	gen:    u64,
	search: u64,
}

@(private)
Uses_Result :: struct {
	path:   string, // heap allocator
	gen:    u64,
	search: u64,
	read:   Uses_Read,
	file:   ^Uses_File, // rows; nil when there are none
}

@(private)
Uses_Workers :: struct {
	mutex:       sync.Mutex,
	cond:        sync.Cond,
	root:        string, // heap allocator
	// The current search (guarded by mutex).
	search:      u64,
	name:        string, // heap allocator
	lang:        syntax.Language,
	ns:          u8,
	member_side: bool,
	queue:       [dynamic]Uses_Request, // taken from the end
	done:        [dynamic]Uses_Result,
	busy:        int,
	quit:        bool,
	last_notify: time.Tick,
	threads:     [dynamic]^thread.Thread,
	notify:      proc(),
}

@(private)
Uses_Match :: struct {
	file: ^Uses_File,
	row:  i32,
	key:  u64,
}

Project_Uses :: struct {
	search:      u64, // the open list's search; 0 when closed
	next_search: u64,
	name:        string, // owned
	lang:        syntax.Language,
	ns:          u8,
	member_side: bool,
	origin:      string, // the file gR ran in (owned); its rows come first
	files:       map[string]^Uses_File, // files with rows, by path (key is file.path)
	read:        map[string]Uses_Read, // files read for this search (owned keys)
	counts:      [Uses_Read]int, // of `read`
	queued:      map[string]u64, // owned keys -> newest generation asked for
	next_gen:    u64,
	scope:       int, // listed files of the language (and files without an extension)
	matches:     [dynamic]Uses_Match,
	sel:         int,
	scroll:      int,
	ret:         Mode,
	started_at:  time.Tick,
	took_ms:     f64, // from gR to the end of the first pass (diagnostics)
	last_merge:  time.Tick,
	w:           Uses_Workers,
}

// Starts gR for the name `name` (namespace `ns`) of `app.doc`, in `lang` files.
@(private)
puses_start :: proc(app: ^App, name: string, lang: syntax.Language, ns: u8, member_side: bool) {
	if !project_activate(app) {
		set_message(app, "gR: open a folder to search all files (gr lists the uses in this file)")
		return
	}
	pu := &app.puses
	puses_end(app)
	if app.mode != .Project_Uses {
		pu.ret = app.mode
	}
	visual_cancel(app)
	pu.next_search += 1
	pu.search = pu.next_search
	pu.name = strings.clone(name)
	pu.lang, pu.ns, pu.member_side = lang, ns, member_side
	pu.origin = strings.clone(app.doc.path)
	pu.started_at = time.tick_now()
	pu.took_ms = 0
	w := &pu.w
	sync.mutex_lock(&w.mutex)
	w.search = pu.search
	delete(w.name, runtime.heap_allocator())
	w.name = strings.clone(name, runtime.heap_allocator())
	w.lang, w.ns, w.member_side = lang, ns, member_side
	sync.mutex_unlock(&w.mutex)
	if len(w.threads) == 0 {
		w.root = strings.clone(app.root, runtime.heap_allocator())
		w.notify = app.hl.notify
		n := clamp(os.get_processor_core_count() / 2, 1, PSYM_MAX_WORKERS)
		for _ in 0 ..< n {
			if t := thread.create_and_start_with_poly_data(w, puses_worker); t != nil {
				append(&w.threads, t)
			}
		}
		if len(w.threads) == 0 {
			set_message(app, "gR: cannot start the search")
			puses_end(app)
			return
		}
	}
	app.mode = .Project_Uses
	app.message = ""
	preview_begin(app) // opening does not move the reader; moving the selection does
	puses_sync_snapshot(app)
}

// Whether `path` is in the search's scope by its name: the language, or no extension
// (the worker checks the #! line).
@(private)
puses_candidate :: proc(pu: ^Project_Uses, path: string) -> bool {
	lang := syntax.language_for_path(path)
	if lang != .None {
		return syntax.navigation_shares_names(lang, pu.lang)
	}
	base := path[strings.last_index_byte(path, '/') + 1:]
	return strings.last_index_byte(base, '.') <= 0
}

// The search is over: nothing queued or being read.
puses_idle :: proc(app: ^App) -> bool {
	return app.puses.search != 0 && app.snap != nil && len(app.puses.queued) == 0
}

puses_match_count :: proc(app: ^App) -> int {
	return len(app.puses.matches)
}

// Row `i` of the list: its file and row.
puses_row :: proc(app: ^App, i: int) -> (path: string, r: Use_Row) {
	m := app.puses.matches[i]
	return m.file.path, m.file.rows[m.row]
}

// Files in scope (the language's), and how many of them were read or skipped so far.
puses_coverage :: proc(app: ^App) -> (scope, read, skipped: int) {
	pu := &app.puses
	c := pu.counts
	scope = pu.scope - c[.Other_Language]
	read = c[.Read]
	skipped = c[.Too_Large] + c[.Binary] + c[.Too_Slow] + c[.Missing]
	return
}

// Asks for the listed files of the scope that were not read yet, drops the ones that are
// no longer listed, and ranks the files in list order.
@(private)
puses_sync_snapshot :: proc(app: ^App) {
	pu := &app.puses
	snap := app.snap
	if pu.search == 0 || snap == nil {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	keep := puses_selection(app)
	gone := make([dynamic]string, context.temp_allocator)
	for path in pu.read {
		if path not_in snap.index_of {
			append(&gone, path)
		}
	}
	for path in pu.queued {
		if path not_in snap.index_of && path not_in pu.read {
			append(&gone, path)
		}
	}
	for path in gone {
		puses_forget(pu, path)
	}
	reqs := make([dynamic]Uses_Request, context.temp_allocator)
	pu.scope = 0
	origin_req: Maybe(Uses_Request)
	#reverse for path in snap.paths {
		if !puses_candidate(pu, path) {
			continue
		}
		pu.scope += 1
		if path in pu.read || path in pu.queued {
			continue
		}
		r := puses_request(pu, path)
		if path == pu.origin {
			origin_req = r
		} else {
			append(&reqs, r)
		}
	}
	if r, ok := origin_req.?; ok {
		append(&reqs, r) // taken first
	}
	puses_push(pu, reqs[:])
	for path, f in pu.files {
		f.rank = puses_rank(app, path)
	}
	for &m in pu.matches {
		m.key = u64(m.file.rank) << 32 | u64(m.row)
	}
	puses_sort(pu.matches[:])
	puses_restore(app, keep)
}

@(private)
puses_rank :: proc(app: ^App, path: string) -> u32 {
	if path == app.puses.origin {
		return 0
	}
	if app.snap != nil {
		if i, ok := app.snap.index_of[path]; ok {
			return u32(i) + 1
		}
	}
	return max(u32)
}

// Drops everything known about `path` for this search.
@(private)
puses_forget :: proc(pu: ^Project_Uses, path: string) {
	puses_drop_rows(pu, path)
	if r, ok := pu.read[path]; ok {
		pu.counts[r] -= 1
		key, _ := delete_key(&pu.read, path)
		delete(key)
	}
	if _, ok := pu.queued[path]; ok {
		key, _ := delete_key(&pu.queued, path)
		delete(key)
	}
}

@(private)
puses_drop_rows :: proc(pu: ^Project_Uses, path: string) {
	f, ok := pu.files[path]
	if !ok {
		return
	}
	delete_key(&pu.files, path)
	n := 0
	for m in pu.matches {
		if m.file != f {
			pu.matches[n] = m
			n += 1
		}
	}
	resize(&pu.matches, n)
	puses_free_file(f)
}

// FSEvents reported a change of `path`: read it again when it is in the open search.
@(private)
puses_file_changed :: proc(app: ^App, path: string) {
	pu := &app.puses
	if pu.search == 0 || app.snap == nil || path not_in app.snap.index_of || !puses_candidate(pu, path) {
		return
	}
	r := puses_request(pu, path)
	puses_push(pu, {r})
}

// Events were dropped: read every file of the open search again.
@(private)
puses_recheck_all :: proc(app: ^App) {
	pu := &app.puses
	if pu.search == 0 || app.snap == nil {
		return
	}
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	reqs := make([dynamic]Uses_Request, context.temp_allocator)
	#reverse for path in app.snap.paths {
		if puses_candidate(pu, path) {
			append(&reqs, puses_request(pu, path))
		}
	}
	puses_push(pu, reqs[:])
}

@(private)
puses_request :: proc(pu: ^Project_Uses, path: string) -> Uses_Request {
	pu.next_gen += 1
	if _, ok := pu.queued[path]; ok {
		pu.queued[path] = pu.next_gen
	} else {
		pu.queued[strings.clone(path)] = pu.next_gen
	}
	return {path = strings.clone(path, runtime.heap_allocator()), gen = pu.next_gen, search = pu.search}
}

@(private)
puses_push :: proc(pu: ^Project_Uses, reqs: []Uses_Request) {
	if len(reqs) == 0 {
		return
	}
	w := &pu.w
	sync.mutex_lock(&w.mutex)
	append(&w.queue, ..reqs)
	sync.mutex_unlock(&w.mutex)
	sync.cond_broadcast(&w.cond)
}

// Takes finished files from the workers. Returns true when the list may change.
@(private)
puses_poll :: proc(app: ^App) -> bool {
	pu := &app.puses
	w := &pu.w
	if len(w.threads) == 0 {
		return false
	}
	sync.mutex_lock(&w.mutex)
	if len(w.done) == 0 {
		sync.mutex_unlock(&w.mutex)
		return false
	}
	idle := w.busy == 0 && len(w.queue) == 0
	if !idle && time.tick_since(pu.last_merge) < PSYM_MERGE_INTERVAL {
		sync.mutex_unlock(&w.mutex)
		return false // the workers wake the UI again
	}
	done := w.done
	w.done = make([dynamic]Uses_Result, 0, 64, runtime.heap_allocator())
	sync.mutex_unlock(&w.mutex)
	defer delete(done)
	puses_merge(app, done[:])
	pu.last_merge = time.tick_now()
	if pu.search != 0 && len(pu.queued) == 0 && pu.took_ms == 0 {
		pu.took_ms = time.duration_milliseconds(time.tick_since(pu.started_at))
	}
	return true
}

// Applies worker results: only the newest generation of a path in the open search.
@(private)
puses_merge :: proc(app: ^App, results: []Uses_Result) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	pu := &app.puses
	keep := puses_selection(app)
	changed := false
	for r in results {
		defer delete(r.path, runtime.heap_allocator())
		gen, wanted := pu.queued[r.path]
		if r.search != pu.search || !wanted || gen != r.gen {
			puses_free_file(r.file) // an old search, an older version, or no longer listed
			continue
		}
		key, _ := delete_key(&pu.queued, r.path)
		delete(key)
		if old, had := pu.read[r.path]; had {
			pu.counts[old] -= 1
			pu.read[r.path] = r.read
		} else {
			pu.read[strings.clone(r.path)] = r.read
		}
		pu.counts[r.read] += 1
		if _, had := pu.files[r.path]; had {
			puses_drop_rows(pu, r.path)
			changed = true
		}
		f := r.file
		if f == nil {
			continue
		}
		f.rank = puses_rank(app, f.path)
		pu.files[f.path] = f
		for _, i in f.rows {
			append(&pu.matches, Uses_Match{f, i32(i), u64(f.rank) << 32 | u64(i)})
		}
		changed = true
	}
	if changed {
		puses_sort(pu.matches[:])
		puses_restore(app, keep)
	}
}

@(private)
puses_sort :: proc(ms: []Uses_Match) {
	slice.sort_by(ms, proc(a, b: Uses_Match) -> bool {return a.key < b.key})
}

@(private)
Uses_Keep :: struct {
	path:   string,
	offset: int,
	ok:     bool,
}

// The selected row, kept across merges once the user moved (or previewed): rows that
// arrive later do not move the selection or the preview.
@(private)
puses_selection :: proc(app: ^App) -> Uses_Keep {
	pu := &app.puses
	if (pu.sel <= 0 && !app.preview.shown) || pu.sel >= len(pu.matches) {
		return {}
	}
	m := pu.matches[pu.sel]
	return {strings.clone(m.file.path, context.temp_allocator), m.file.rows[m.row].offset, true}
}

@(private)
puses_restore :: proc(app: ^App, keep: Uses_Keep) {
	pu := &app.puses
	if keep.ok {
		for m, i in pu.matches {
			if m.file.rows[m.row].offset == keep.offset && m.file.path == keep.path {
				pu.sel = i
				break
			}
		}
	}
	puses_move(app, 0)
	if app.preview.shown {
		puses_preview(app) // the row's file may have been read again: its new place
	}
}

// Shows the selected use with its name marked, in its file (read when needed, not
// visited). A row whose file is gone or changed since it was read shows the nearest
// occurrence of the name in the current text, never the old offset.
@(private)
puses_preview :: proc(app: ^App) {
	pu := &app.puses
	if app.mode != .Project_Uses || !app.preview.active {
		return
	}
	if pu.sel >= len(pu.matches) {
		preview_origin(app)
		return
	}
	m := pu.matches[pu.sel]
	row := m.file.rows[m.row]
	d := preview_doc(app, m.file.path)
	if d == nil || d.missing || d.binary {
		preview_origin(app) // the search drops the file once the list catches up
		return
	}
	off := locate_word(d, m.file.hash, row.offset, row.line, pu.name)
	length := len(pu.name) if strings.has_prefix(string(d.text[off:]), pu.name) else 0
	preview_show(app, d, off, length)
}

puses_move :: proc(app: ^App, delta: int) {
	pu := &app.puses
	if len(pu.matches) == 0 {
		pu.sel = 0
		pu.scroll = 0
		return
	}
	rows := max(app.picker_rows, 1)
	pu.sel = clamp(pu.sel + delta, 0, len(pu.matches) - 1)
	if pu.sel < pu.scroll {
		pu.scroll = pu.sel
	} else if pu.sel >= pu.scroll + rows {
		pu.scroll = pu.sel - rows + 1
	}
	pu.scroll = clamp(pu.scroll, 0, max(len(pu.matches) - rows, 0))
}

@(private)
puses_event :: proc(app: ^App, ev: Event) {
	pu := &app.puses
	sel0 := pu.sel
	defer if app.mode == .Project_Uses && pu.sel != sel0 {
		puses_preview(app)
	}
	if key_prefix_event(app, ev, 0) {
		return
	}
	page := max(app.picker_rows - 1, 1)
	switch e in ev {
	case rune:
		switch e {
		case 'j':
			puses_move(app, 1)
		case 'k':
			puses_move(app, -1)
		case 'G':
			puses_move(app, len(pu.matches))
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true // Space ?, or a pause: the keys
		case 'q':
			puses_close(app)
		case 'l':
			puses_open_selected(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			puses_close(app)
		case .Enter, .Right:
			puses_open_selected(app)
		case .Up, .Ctrl_P:
			puses_move(app, -1)
		case .Down, .Ctrl_N:
			puses_move(app, 1)
		case .Page_Up, .Ctrl_U:
			puses_move(app, -page)
		case .Page_Down, .Ctrl_D:
			puses_move(app, page)
		}
	}
}

// Esc: closes the list, restores the reader, and ends the search.
@(private)
puses_close :: proc(app: ^App) {
	preview_end(app, true)
	puses_end(app)
	app.mode = .Tree if (app.puses.ret == .Tree || app.doc == nil) && app.tree_shown else .Normal
	app.pending_g = false
}

// Ends the search: workers drop its queued files and results.
@(private)
puses_end :: proc(app: ^App) {
	pu := &app.puses
	if pu.search == 0 {
		return
	}
	w := &pu.w
	sync.mutex_lock(&w.mutex)
	w.search = 0
	for r in w.queue {
		delete(r.path, runtime.heap_allocator())
	}
	clear(&w.queue)
	sync.mutex_unlock(&w.mutex)
	pu.search = 0
	for _, f in pu.files {
		puses_free_file(f)
	}
	clear(&pu.files)
	for k in pu.read {
		delete(k)
	}
	clear(&pu.read)
	for k in pu.queued {
		delete(k)
	}
	clear(&pu.queued)
	pu.counts = {}
	pu.scope = 0
	clear(&pu.matches)
	pu.sel, pu.scroll = 0, 0
	delete(pu.name)
	pu.name = ""
	delete(pu.origin)
	pu.origin = ""
}

// Enter: opens the selected use at the name. Ctrl-O returns to where gR ran.
@(private)
puses_open_selected :: proc(app: ^App) {
	pu := &app.puses
	if pu.sel >= len(pu.matches) {
		return
	}
	m := pu.matches[pu.sel]
	row := m.file.rows[m.row]
	path := strings.clone(m.file.path, context.temp_allocator)
	name := strings.clone(pu.name, context.temp_allocator)
	h := m.file.hash
	n, total := pu.sel + 1, len(pu.matches)
	preview_commit(app, path) // back to the origin first: the jump records it
	puses_close(app)
	if app.doc != nil && app.doc.path == path {
		if app.doc.stale {
			reload_doc(app, app.doc)
		}
		push_jump(app)
	} else if !open_path(app, path) {
		return // open_path set the message
	}
	d := app.doc
	app.view.cursor = locate_word(d, h, row.offset, row.line, name)
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	app.mode = .Normal
	set_message(app, "gR: %s:%d (%d of %d candidate uses of %s)", path, line_of(d, app.view.cursor) + 1, n, total, name)
}

// Where a name found in a version of `d` with hash `h` is now: its offset when `d`
// still has that text, else the whole-word occurrence nearest to its line, else that
// line.
@(private)
locate_word :: proc(d: ^Document, h: u64, offset, line: int, name: string, whole := true) -> int {
	if d.binary {
		return 0
	}
	if offset >= 0 && offset <= len(d.text) && hash.fnv64a(d.text) == h {
		return valid_cursor(d, offset)
	}
	want := clamp(line, 0, line_count(d) - 1)
	best, best_dist := -1, max(int)
	for i in word_offsets(d.text, name, context.temp_allocator, whole) {
		if dist := abs(line_of(d, i) - want); dist < best_dist {
			best, best_dist = i, dist
		}
	}
	if best >= 0 {
		return valid_cursor(d, best)
	}
	return first_non_blank(d, want)
}

// Offsets of `name` in `text` as a whole word: no letter, digit, `_`, or non-ASCII
// byte right before or after it. With `whole` false, every occurrence.
@(private)
word_offsets :: proc(text: []u8, name: string, allocator := context.allocator, whole := true) -> []int {
	out := make([dynamic]int, allocator)
	if len(name) == 0 {
		return out[:]
	}
	is_word :: proc(c: u8) -> bool {
		return c == '_' || c >= 0x80 || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
	}
	pat := transmute([]u8)name
	for off := 0; off < len(text); {
		i := bytes.index(text[off:], pat)
		if i < 0 {
			break
		}
		a := off + i
		b := a + len(pat)
		if !whole || ((a == 0 || !is_word(text[a - 1])) && (b >= len(text) || !is_word(text[b]))) {
			append(&out, a)
		}
		off = a + 1
	}
	return out[:]
}

@(private)
puses_free_file :: proc(f: ^Uses_File) {
	if f == nil {
		return
	}
	context.allocator = runtime.heap_allocator()
	delete(f.path)
	delete(f.rows)
	delete(f.buf)
	free(f)
}

puses_stop :: proc(app: ^App) {
	puses_end(app)
	pu := &app.puses
	w := &pu.w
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
	for r in w.done {
		delete(r.path, runtime.heap_allocator())
		puses_free_file(r.file)
	}
	delete(w.done)
	delete(w.root, runtime.heap_allocator())
	delete(w.name, runtime.heap_allocator())
	delete(pu.files)
	delete(pu.read)
	delete(pu.queued)
	delete(pu.matches)
}

// ---------------------------------------------------------------- workers

@(private)
puses_worker :: proc(w: ^Uses_Workers) {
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
		current := req.search == w.search
		name := strings.clone(w.name, context.temp_allocator)
		lang, ns, member_side := w.lang, w.ns, w.member_side
		w.busy += 1
		sync.mutex_unlock(&w.mutex)

		res := Uses_Result{path = req.path, gen = req.gen, search = req.search}
		if current {
			res.read, res.file = puses_read(&ctx, w.root, req.path, name, lang, ns, member_side)
		}
		free_all(context.temp_allocator)

		sync.mutex_lock(&w.mutex)
		if current && req.search == w.search {
			append(&w.done, res)
		} else {
			delete(res.path) // a search that ended meanwhile
			puses_free_file(res.file)
		}
		w.busy -= 1
		idle := w.busy == 0 && len(w.queue) == 0
		wake := current && (idle || time.tick_since(w.last_notify) >= PSYM_NOTIFY_INTERVAL)
		if wake {
			w.last_notify = time.tick_now()
		}
		sync.mutex_unlock(&w.mutex)
		if wake && w.notify != nil {
			w.notify()
		}
	}
}

// Reads one file and finds its candidate uses. Runs on a worker thread.
@(private)
puses_read :: proc(ctx: ^syntax.Symbol_Context, root, path, name: string, lang: syntax.Language, ns: u8, member_side: bool) -> (Uses_Read, ^Uses_File) {
	full := join_path(root, path)
	defer delete(full)
	info, serr := os.stat(full, context.temp_allocator)
	if serr != nil || info.type != .Regular {
		return .Missing, nil
	}
	if info.size > syntax.MAX_BYTES {
		return .Too_Large, nil
	}
	data, rerr := os.read_entire_file(full, context.temp_allocator)
	if rerr != nil {
		return .Missing, nil
	}
	if len(data) > syntax.MAX_BYTES {
		return .Too_Large, nil
	}
	if bytes.index_byte(data[:min(len(data), 8192)], 0) >= 0 {
		return .Binary, nil
	}
	file_lang := syntax.language_for_file(path, data)
	if !syntax.navigation_shares_names(file_lang, lang) {
		return .Other_Language, nil
	}
	if len(word_offsets(data, name, context.temp_allocator)) == 0 {
		return .Read, nil
	}
	idx, ok := syntax.navigation(ctx, data, file_lang, context.temp_allocator)
	if !ok {
		return .Too_Slow, nil
	}
	found := make([dynamic]int, context.temp_allocator)
	syntax.nav_name_uses(idx, data, name, ns, member_side, &found)
	if len(found) == 0 {
		return .Read, nil
	}
	f := new(Uses_File)
	f.path = strings.clone(path)
	f.hash = hash.fnv64a(data)
	rows := make([]Use_Row, len(found))
	labels := make([dynamic]u8, 0, 64 * len(found))
	spans := make([][2]int, len(found), context.temp_allocator)
	line, pos := 0, 0
	for j, k in found {
		nm := idx.names[j]
		off := int(nm.start)
		for pos < off {
			if data[pos] == '\n' {
				line += 1
			}
			pos += 1
		}
		ls := off
		for ls > 0 && data[ls - 1] != '\n' {
			ls -= 1
		}
		le := off
		for le < len(data) && data[le] != '\n' {
			le += 1
		}
		trim := ls
		for trim < off && (data[trim] == ' ' || data[trim] == '\t') {
			trim += 1
		}
		end := min(le, trim + MAX_LOCATION_LABEL)
		for end > trim && end < le && data[end] & 0xC0 == 0x80 {
			end -= 1
		}
		if end > trim && data[end - 1] == '\r' {
			end -= 1
		}
		spans[k] = {len(labels), len(labels) + end - trim}
		append(&labels, ..data[trim:end])
		rows[k] = Use_Row {
			offset     = off,
			line       = line,
			name_start = off - trim,
			name_end   = min(int(nm.end), end) - trim,
			member     = nm.member,
		}
	}
	f.buf = labels[:]
	for &r, k in rows {
		r.label = string(f.buf[spans[k][0]:spans[k][1]])
	}
	f.rows = rows
	return .Read, f
}

// The title of the open list.
puses_title :: proc(app: ^App, allocator := context.temp_allocator) -> string {
	pu := &app.puses
	files := len(pu.files)
	what := "member uses" if pu.member_side else "uses"
	return fmt.aprintf("gR: %d candidate %s of %s in %d %s (same name, not resolved)", len(pu.matches), what, pu.name, files, "file" if files == 1 else "files", allocator = allocator)
}
