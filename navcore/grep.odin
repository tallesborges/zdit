package navcore

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"

// Project-wide literal search with ripgrep (rg). One background thread runs one rg at
// a time. rg searches in parallel (unsorted, much faster on large repos than
// --sort=path); the UI keeps the hits sorted by path and line as they arrive. Every query gets a generation number; a newer query kills the running rg,
// and results are only accepted when their generation is the current one, so results
// for an older query can never replace those of a newer one.

Grep_Hit :: struct {
	path: string, // relative to the root (heap allocator)
	line: int, // 1-based
	col:  int, // 1-based byte column of the first match
	text: string, // the matching line, possibly cut by rg (heap allocator)
}

MAX_GREP_HITS :: 2000

GREP_RG_MISSING :: "ripgrep (rg) is not installed: brew install ripgrep"

Grep_Worker :: struct {
	mutex:      sync.Mutex,
	cond:       sync.Cond,
	root:       string,
	rg:         string, // rg executable; "" when not found
	resolved:   bool,
	// Request (guarded by mutex).
	want_gen:   int,
	want_query: string, // heap allocator
	taken_gen:  int,
	quit:       bool,
	running:    bool, // `process` is a started, not yet reaped rg
	process:    os.Process,
	// Output (guarded by mutex): results of generation out_gen, taken by grep_poll.
	out_gen:    int,
	pending:    [dynamic]Grep_Hit, // heap allocator
	out_done:   bool,
	out_cut:    bool, // stopped at MAX_GREP_HITS
	out_error:  string, // static string
	worker:     ^thread.Thread,
	notify:     proc(),
}

Grep :: struct {
	query:     [dynamic]u8,
	gen:       int, // generation of `query`
	hits:      [dynamic]Grep_Hit,
	files:     int, // distinct paths in hits
	done:      bool,
	truncated: bool,
	error:     string,
	sel:       int,
	scroll:    int,
	ret:       Mode, // mode to return to on Escape
	changed_at: time.Tick, // when the query last changed
	follow:    bool, // the query changed: preview the first match when it arrives
	took_ms:   f64, // from that change to the final results (diagnostics)
	w:         Grep_Worker,
}

// Uses `path` as the rg executable (tests); "" means not installed.
grep_set_rg :: proc(app: ^App, path: string) {
	app.grep.w.rg = path
	app.grep.w.resolved = true
}

// $ZDIT_RG, else rg on $PATH, else the Homebrew locations (a Finder launch has a
// minimal PATH).
find_rg :: proc(allocator := context.allocator) -> string {
	if p, ok := os.lookup_env("ZDIT_RG", context.temp_allocator); ok {
		return strings.clone(p, allocator) if is_file(p) else ""
	}
	if path, ok := os.lookup_env("PATH", context.temp_allocator); ok {
		for dir in strings.split(path, ":", context.temp_allocator) {
			if len(dir) == 0 {
				continue
			}
			p := strings.concatenate({dir, "/rg"}, context.temp_allocator)
			if is_file(p) {
				return strings.clone(p, allocator)
			}
		}
	}
	for p in ([]string{"/opt/homebrew/bin/rg", "/usr/local/bin/rg"}) {
		if is_file(p) {
			return strings.clone(p, allocator)
		}
	}
	return ""
}

@(private)
is_file :: proc(p: string) -> bool {
	return os.exists(p) && !os.is_dir(p)
}

open_grep :: proc(app: ^App) {
	if !project_activate(app) {
		set_message(app, "open a folder to search in files")
		return
	}
	if app.mode != .Grep {
		app.grep.ret = app.mode
	}
	if app.mode != .Grep || !app.preview.active {
		preview_begin(app)
	}
	app.mode = .Grep
	g := &app.grep
	g.w.notify = app.hl.notify
	if !g.w.resolved {
		g.w.rg = find_rg()
		g.w.resolved = true
	}
	if len(g.w.rg) == 0 {
		g.error = GREP_RG_MISSING
		g.done = true
	}
}

@(private)
close_grep :: proc(app: ^App) {
	preview_end(app, true)
	switch {
	case app.grep.ret == .Tree && app.tree_shown:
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
grep_event :: proc(app: ^App, ev: Event) {
	g := &app.grep
	sel0 := g.sel
	defer if app.mode == .Grep && g.sel != sel0 && len(g.hits) > 0 {
		grep_preview(app)
	}
	switch e in ev {
	case rune:
		if e >= 32 && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&g.query, ..buf[:n])
			grep_query_changed(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			close_grep(app)
		case .Backspace:
			if len(g.query) > 0 {
				pop_rune(&g.query)
				grep_query_changed(app)
			}
		case .Up, .Ctrl_P:
			grep_move(app, -1)
		case .Down, .Ctrl_N:
			grep_move(app, 1)
		case .Page_Up:
			grep_move(app, -app.picker_rows)
		case .Page_Down:
			grep_move(app, app.picker_rows)
		case .Enter:
			grep_open_hit(app)
		}
	}
}

@(private)
grep_move :: proc(app: ^App, delta: int) {
	g := &app.grep
	if len(g.hits) == 0 {
		return
	}
	g.sel = clamp(g.sel + delta, 0, len(g.hits) - 1)
	if g.sel < g.scroll {
		g.scroll = g.sel
	} else if g.sel >= g.scroll + app.picker_rows {
		g.scroll = g.sel - app.picker_rows + 1
	}
}

@(private)
grep_free_hits :: proc(hits: ^[dynamic]Grep_Hit) {
	for h in hits {
		delete(h.path, runtime.heap_allocator())
		delete(h.text, runtime.heap_allocator())
	}
	clear(hits)
}

@(private)
grep_query_changed :: proc(app: ^App) {
	g := &app.grep
	g.gen += 1
	grep_free_hits(&g.hits)
	g.files = 0
	g.sel = 0
	g.scroll = 0
	g.truncated = false
	if len(g.w.rg) == 0 {
		g.error = GREP_RG_MISSING
		g.done = true
		return
	}
	g.error = ""
	g.done = len(g.query) == 0
	g.changed_at = time.tick_now()
	g.follow = true // the preview stays until the new matches come
	grep_request(&g.w, app.root, g.gen, string(g.query[:]))
}

// Asks the worker to search for `query` (an empty query only cancels).
@(private)
grep_request :: proc(w: ^Grep_Worker, root: string, gen: int, query: string) {
	sync.mutex_lock(&w.mutex)
	w.root = root
	w.want_gen = gen
	delete(w.want_query, runtime.heap_allocator())
	w.want_query = strings.clone(query, runtime.heap_allocator())
	if w.running {
		_ = os.process_kill(w.process)
	}
	sync.mutex_unlock(&w.mutex)
	sync.cond_signal(&w.cond)
	if w.worker == nil {
		w.worker = thread.create_and_start_with_poly_data(w, grep_worker)
	}
}

// Moves new results for the current query into app.grep. Returns true when they changed.
@(private)
grep_poll :: proc(app: ^App) -> bool {
	g := &app.grep
	w := &g.w
	if w.worker == nil {
		return false
	}
	changed := false
	sync.mutex_lock(&w.mutex)
	follow := false
	if w.out_gen == g.gen && len(g.query) > 0 {
		if len(w.pending) > 0 {
			// Once a match is previewed, later batches keep it selected.
			grep_merge(g, w.pending[:], app.preview.shown && !g.follow)
			clear(&w.pending)
			grep_move(app, 0) // keep the selection on screen
			changed = true
			follow = g.follow
		}
		if w.out_done && !g.done {
			g.done = true
			g.took_ms = time.duration_milliseconds(time.tick_since(g.changed_at))
			g.truncated = w.out_cut
			g.error = w.out_error
			changed = true
			follow |= g.follow && len(g.hits) == 0
		}
	} else if len(w.pending) > 0 {
		grep_free_hits(&w.pending)
	}
	sync.mutex_unlock(&w.mutex)
	if follow && app.mode == .Grep {
		g.follow = false
		grep_preview(app) // the first match of the new query, or the origin when none
	}
	return changed
}

// Adds `new` to the sorted hits. The selected hit stays selected while rows move (also
// the first one, with `keep`).
@(private)
grep_merge :: proc(g: ^Grep, new: []Grep_Hit, keep := false) {
	sel_path: string
	sel_line := -1
	if (g.sel > 0 || keep) && g.sel < len(g.hits) {
		sel_path = g.hits[g.sel].path
		sel_line = g.hits[g.sel].line
	}
	append(&g.hits, ..new)
	slice.sort_by(g.hits[:], proc(a, b: Grep_Hit) -> bool {
		if a.path != b.path {
			return a.path < b.path
		}
		if a.line != b.line {
			return a.line < b.line
		}
		return a.col < b.col
	})
	g.files = 0
	for h, i in g.hits {
		if i == 0 || g.hits[i - 1].path != h.path {
			g.files += 1
		}
		if h.line == sel_line && h.path == sel_path {
			g.sel = i
		}
	}
	if g.sel < g.scroll {
		g.scroll = g.sel
	}
}

grep_stop :: proc(g: ^Grep) {
	w := &g.w
	if w.worker != nil {
		sync.mutex_lock(&w.mutex)
		w.quit = true
		if w.running {
			_ = os.process_kill(w.process)
		}
		sync.mutex_unlock(&w.mutex)
		sync.cond_broadcast(&w.cond)
		thread.join(w.worker)
		thread.destroy(w.worker)
		w.worker = nil
	}
	grep_free_hits(&w.pending)
	delete(w.pending)
	delete(w.want_query, runtime.heap_allocator())
	delete(w.rg)
	grep_free_hits(&g.hits)
	delete(g.hits)
	delete(g.query)
}

// Opens the selected hit at its line and column. Ctrl-O returns to where it was opened.
@(private)
grep_open_hit :: proc(app: ^App) {
	g := &app.grep
	if g.sel >= len(g.hits) {
		return
	}
	h := g.hits[g.sel]
	preview_commit(app, h.path) // back to the origin first: the jump records it
	if app.doc != nil && app.doc.path == h.path {
		if app.doc.stale {
			reload_doc(app, app.doc)
		}
		push_jump(app)
	} else if !open_path(app, h.path) {
		g.error = "cannot read the file"
		return
	}
	d := app.doc
	app.view.cursor = hit_offset(d, h.line, h.col)
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	app.mode = .Normal
	// n/N and match highlights continue with the same text in the file.
	delete(app.last_search)
	app.last_search = strings.clone(string(g.query[:]))
	app.search_word = false
	app.search_hidden = false
	set_message(app, "%s:%d", h.path, h.line)
}

// Byte offset of a 1-based line and byte column, clamped to the document.
hit_offset :: proc(d: ^Document, line, col: int) -> int {
	if d.binary {
		return 0
	}
	l := clamp(line - 1, 0, line_count(d) - 1)
	off := line_start(d, l) + max(col - 1, 0)
	off = min(off, line_end(d, l))
	// Never inside a UTF-8 sequence.
	for off > line_start(d, l) && off < len(d.text) && d.text[off] & 0xC0 == 0x80 {
		off -= 1
	}
	return valid_cursor(d, off)
}

// ---------------------------------------------------------------- worker

@(private)
grep_worker :: proc(w: ^Grep_Worker) {
	context.allocator = runtime.heap_allocator()
	for {
		sync.mutex_lock(&w.mutex)
		for w.want_gen == w.taken_gen && !w.quit {
			sync.cond_wait(&w.cond, &w.mutex)
		}
		if w.quit {
			sync.mutex_unlock(&w.mutex)
			return
		}
		gen := w.want_gen
		w.taken_gen = gen
		query := strings.clone(w.want_query)
		root := strings.clone(w.root)
		sync.mutex_unlock(&w.mutex)

		// No debounce timer: a key typed while rg runs kills it and starts the next
		// query at once (starting rg takes a few ms; a sleep here was stretched to
		// ~100 ms by macOS timer coalescing when the window was in the background).
		if sync.atomic_load(&w.want_gen) == gen && len(query) > 0 {
			grep_run(w, gen, root, query)
		}
		delete(query)
		delete(root)
	}
}

@(private)
grep_is_current :: proc(w: ^Grep_Worker, gen: int) -> bool {
	return sync.atomic_load(&w.want_gen) == gen && !sync.atomic_load(&w.quit)
}

// Hands a batch of hits to the UI thread. Returns false when `gen` is no longer wanted.
@(private)
grep_publish :: proc(w: ^Grep_Worker, gen: int, batch: ^[dynamic]Grep_Hit, done: bool, cut: bool, err: string) -> bool {
	sync.mutex_lock(&w.mutex)
	current := w.want_gen == gen
	if current {
		if w.out_gen != gen {
			grep_free_hits(&w.pending)
			w.out_gen = gen
			w.out_done = false
			w.out_cut = false
			w.out_error = ""
		}
		append(&w.pending, ..batch[:])
		clear(batch)
		if done {
			w.out_done = true
			w.out_cut = cut
			w.out_error = err
		}
	}
	sync.mutex_unlock(&w.mutex)
	if !current {
		grep_free_hits(batch)
		return false
	}
	if w.notify != nil {
		w.notify()
	}
	return true
}

@(private)
grep_run :: proc(w: ^Grep_Worker, gen: int, root, query: string) {
	batch: [dynamic]Grep_Hit
	defer {
		grep_free_hits(&batch)
		delete(batch)
	}
	r, wr, perr := os.pipe()
	if perr != nil {
		grep_publish(w, gen, &batch, true, false, "cannot create a pipe for rg")
		return
	}
	defer os.close(r)
	// Lines longer than 400 bytes are cut by rg.
	cmd := []string {
		w.rg, "--null", "--line-number", "--column", "--no-heading", "--color=never",
		"--fixed-strings", "--case-sensitive", "--no-messages",
		"--max-columns=400", "--max-columns-preview", "--", query, ".",
	}
	process, serr := process_start({working_dir = root, command = cmd, stdout = wr})
	os.close(wr)
	if serr != nil {
		grep_publish(w, gen, &batch, true, false, "cannot run rg")
		return
	}
	sync.mutex_lock(&w.mutex)
	w.process = process
	w.running = true
	stale := w.want_gen != gen || w.quit
	if stale {
		_ = os.process_kill(process)
	}
	sync.mutex_unlock(&w.mutex)

	buf := make([dynamic]u8, 0, 64 * 1024)
	defer delete(buf)
	chunk: [64 * 1024]u8
	count := 0
	cut := false
	cancelled := stale
	read: for !cancelled {
		n, rerr := os.read(r, chunk[:])
		if n > 0 {
			append(&buf, ..chunk[:n])
			start := 0
			for {
				i := strings.index_byte(string(buf[start:]), '\n')
				if i < 0 {
					break
				}
				if h, ok := parse_rg_line(string(buf[start:start + i])); ok {
					append(&batch, h)
					count += 1
				}
				start += i + 1
				if count >= MAX_GREP_HITS {
					cut = true
					break
				}
			}
			remove_range(&buf, 0, start)
			if len(batch) > 0 && !grep_publish(w, gen, &batch, false, false, "") {
				cancelled = true
			}
			if cut {
				break read
			}
		}
		if rerr != nil || n == 0 {
			break
		}
		if !grep_is_current(w, gen) {
			cancelled = true
		}
	}
	sync.mutex_lock(&w.mutex)
	w.running = false
	if cut || cancelled {
		_ = os.process_kill(process)
	}
	sync.mutex_unlock(&w.mutex)
	state, _ := os.process_wait(process)
	if cancelled {
		return
	}
	err := ""
	// rg exits with 1 for "no matches" and 2 for errors (it may still have found matches).
	if !cut && state.exit_code >= 2 && count == 0 {
		err = "rg failed"
	}
	grep_publish(w, gen, &batch, true, cut, err)
}

// Parses "./path\x00line:col:text" (rg --null --line-number --column --no-heading).
@(private)
parse_rg_line :: proc(s: string) -> (h: Grep_Hit, ok: bool) {
	z := strings.index_byte(s, 0)
	if z < 0 {
		return
	}
	path := s[:z]
	if strings.has_prefix(path, "./") {
		path = path[2:]
	}
	rest := s[z + 1:]
	c1 := strings.index_byte(rest, ':')
	if c1 < 0 {
		return
	}
	c2 := strings.index_byte(rest[c1 + 1:], ':')
	if c2 < 0 {
		return
	}
	line, ok1 := strconv.parse_int(rest[:c1], 10)
	col, ok2 := strconv.parse_int(rest[c1 + 1:][:c2], 10)
	if !ok1 || !ok2 || len(path) == 0 {
		return
	}
	text := rest[c1 + 1 + c2 + 1:]
	text = strings.trim_right(text, "\r")
	return Grep_Hit{strings.clone(path), line, col, strings.clone(text)}, true
}
