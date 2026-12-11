package navcore

import "base:runtime"
import "core:bytes"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

import "../syntax"

// Live refresh: applies FSEvents changes from the Watcher on the UI thread.
// - The open file is re-read at once; other cached files are marked stale and re-read
//   when they are shown again (open_path, jump_back).
// - A changed file becomes a new Document; the old one is retired, so a background
//   highlight of the old text cannot reach the new one.
// - Views (cursor, top line) on the file are mapped through the change: text before
//   and after the edited region keeps its place on screen.
// - Added or removed files start a new file list in the background (git ls-files or a
//   folder walk); the tree and picker switch to it when it is done.

// Common prefix and suffix of two versions of a text.
Text_Diff :: struct {
	prefix:       int, // bytes [0, prefix) are equal
	suffix_start: int, // old bytes [suffix_start, len) equal new bytes [suffix_start + delta, len)
	delta:        int, // len(new) - len(old)
}

text_diff :: proc(a, b: []u8) -> Text_Diff {
	n := min(len(a), len(b))
	p := 0
	for p < n && a[p] == b[p] {
		p += 1
	}
	s := 0
	for s < n - p && a[len(a) - 1 - s] == b[len(b) - 1 - s] {
		s += 1
	}
	return {p, len(a) - s, len(b) - len(a)}
}

// Maps a byte offset in `old` to the same text in `new`. Offsets inside the changed
// region keep their line and column.
map_offset :: proc(old, new: ^Document, df: Text_Diff, off: int) -> int {
	m: int
	if off < df.prefix {
		m = off
	} else if off >= df.suffix_start && off <= len(old.text) {
		m = off + df.delta
	} else {
		line := min(line_of(old, off), line_count(new) - 1)
		m = offset_at_col(new, line, visual_col(old, off))
	}
	return valid_cursor(new, m)
}

// Moves `off` onto a character the cursor can rest on.
valid_cursor :: proc(d: ^Document, off: int) -> int {
	if d.binary {
		return 0
	}
	o := clamp(off, 0, len(d.text))
	line := line_of(d, o)
	if o >= line_end(d, line) {
		return last_char(d, line)
	}
	return o
}

map_view :: proc(old, new: ^Document, df: Text_Diff, v: View_State) -> View_State {
	r := v
	r.cursor = map_offset(old, new, df, v.cursor)
	ts := line_start(old, min(v.top, line_count(old) - 1))
	if ts < df.prefix + 1 || ts >= df.suffix_start {
		nts := ts if ts < df.prefix + 1 else ts + df.delta
		r.top = line_of(new, clamp(nts, 0, len(new.text)))
	} else {
		r.top = min(v.top, line_count(new) - 1)
	}
	return r
}

// Spans of the previous version for the text that did not change, shown until the
// new version is highlighted. The changed region is plain meanwhile.
@(private)
doc_carry_spans :: proc(old, new: ^Document, df: Text_Diff) {
	src := doc_spans(old)
	if len(src) == 0 || new.lang == .None {
		return
	}
	out := make([dynamic]syntax.Span, 0, len(src), runtime.heap_allocator())
	for s in src {
		a, b := int(s.start), int(s.end)
		if a < df.prefix {
			append(&out, syntax.Span{u32(a), u32(min(b, df.prefix)), s.kind})
		}
		if b > df.suffix_start {
			a2 := max(a, df.suffix_start)
			append(&out, syntax.Span{u32(a2 + df.delta), u32(b + df.delta), s.kind})
		}
	}
	new.interim = out[:]
}

// A file that becomes empty is shown empty only when it has been empty this long: an
// in-place write (truncate, then write) is empty in between, and a read there would
// lose the reading place and the selection.
EMPTY_CONFIRM :: 0.25

// Re-reads `d` from disk. Returns the document to use from now on: `d` when the file
// is unchanged or cannot be read (then d.missing says whether it was deleted), or when
// it was just emptied (then d.stale is set and a re-read is scheduled).
reload_doc :: proc(app: ^App, d: ^Document) -> ^Document {
	if d.git_view {
		return d // not a file on disk
	}
	full := join_path(app.root, d.path)
	defer delete(full)
	data, err := os.read_entire_file(full, context.allocator)
	if err != nil {
		delete(data)
		d.stale = true // try again when it is shown next
		d.missing = !os.exists(full)
		if d.missing && d == app.doc {
			app.reload_tick = time.tick_now()
		}
		if !d.missing {
			set_message(app, "cannot read %s", d.path)
		}
		return d
	}
	if len(data) == 0 && len(d.text) > 0 {
		if mtime, merr := os.modification_time_by_path(full); merr == nil {
			// A modification time in the future (a clock change) is not a recent write.
			age := time.duration_seconds(time.since(mtime))
			if age >= 0 && age < EMPTY_CONFIRM {
				delete(data)
				d.stale = true
				d.missing = false
				file_watch_recheck(&app.file_watch, EMPTY_CONFIRM - age)
				return d
			}
		}
	}
	if !edit_allows_reload(app, d, data) {
		delete(data) // unsaved edits stay (edit.odin)
		d.stale, d.missing = false, false
		return d
	}
	d.stale = false
	d.missing = false
	if bytes.equal(data, d.text) {
		delete(data)
		return d
	}
	nd := doc_replace(app, d, data)
	nd.reloaded = true
	return nd
}

// Replaces `d` with a new version holding `data` (owned): a reload from disk, or an
// edit (edit.odin). Everything that points at `d` (tabs, jumps, the view, the
// selection, previews, folds, colors) moves to the same text in the new version; `d`
// is freed later.
doc_replace :: proc(app: ^App, d: ^Document, data: []u8) -> ^Document {
	nd := doc_from_bytes(strings.clone(d.path), data)
	df := text_diff(d.text, nd.text)
	nd.last = map_view(d, nd, df, d.last)
	nd.has_last = d.has_last
	nd.lang = syntax.language_for_file(nd.path, nd.text)
	if !nd.binary {
		doc_carry_spans(d, nd, df)
		fold_carry(d, nd, df)
	}

	delete_key(&app.docs, d.path)
	app.docs[nd.path] = nd
	for &p in app.mru {
		if p == d.path {
			p = nd.path
		}
	}
	for &j in app.jumps {
		if j.doc == d {
			j.doc = nd
			j.view = map_view(d, nd, df, j.view)
		}
	}
	tab_remap(app, d, nd)
	preview_remap(app, d, nd, df)
	changes_peek_remap(app, d, nd, df)
	if app.doc == d {
		app.reload_tick = time.tick_now()
		visual_remap(app, d, nd, df)
		app.doc = nd
		app.view = map_view(d, nd, df, app.view)
		ensure_visible(app, false)
	}
	highlight_request(&app.hl, nd)
	if app.doc == nd {
		highlight_prioritize(&app.hl, nd)
	}
	nav_doc_replaced(app, d)
	if app.changes.mark.doc == d {
		app.changes.mark = {} // `d` is freed later; its address may be reused
	}
	inline_doc_replaced(app, d, nd, df)
	md_reader_doc_replaced(app, d, nd, df)
	highlight_retire(&app.hl, d)
	return nd
}

// Applies the changes the watcher recorded. Returns true when the screen may change.
@(private)
apply_fs_changes :: proc(app: ^App) -> bool {
	changes, rescan_all := watcher_take(&app.watcher)
	defer watcher_free_changes(changes)
	file_changed := sync.atomic_exchange(&app.file_watch.changed, false)
	defer if app.doc != nil && !app.doc.git_view {
		file_watch_set(&app.file_watch, app.root, app.doc.path)
	}
	if len(changes) == 0 && !rescan_all && !file_changed {
		return false
	}
	reload_current := file_changed
	need_rescan := rescan_all
	for ch in changes {
		if d, ok := app.docs[ch.path]; ok {
			if d == app.doc {
				reload_current = true
			} else {
				d.stale = true
			}
		}
		psym_file_changed(app, ch.path)
		puses_file_changed(app, ch.path)
		if ch.path == ".gitignore" || strings.has_suffix(ch.path, "/.gitignore") {
			forget_ignored_dirs(app)
			need_rescan = true
		}
		if !need_rescan && ch.flags & (FS_ITEM_CREATED | FS_ITEM_REMOVED | FS_ITEM_RENAMED) != 0 {
			need_rescan = listing_changed(app, ch.path)
		}
		if (!app.changes.dirty || branches_status_shown(app)) && changes_event_counts(app, ch.path) {
			app.changes.dirty = true
			branches_status_stale(app)
		}
	}
	if rescan_all {
		app.changes.dirty = true
		branches_status_stale(app)
		inline_invalidate(app)
		for _, d in app.docs {
			d.stale = true
		}
		reload_current = app.doc != nil
		psym_recheck_all(app)
		puses_recheck_all(app)
	}
	if reload_current && app.doc != nil {
		reload_doc(app, app.doc)
	}
	if need_rescan {
		start_rescan(app)
	}
	return true
}

// Whether a created, removed, or renamed path changes the file list: it exists but is
// not listed, or is listed but gone. In a Git folder, new paths under an ignored folder
// (such as a build folder) are skipped; each unlisted folder is checked once with
// `git check-ignore`.
@(private)
listing_changed :: proc(app: ^App, rel: string) -> bool {
	if app.snap == nil {
		return true
	}
	_, is_file := app.snap.index_of[rel]
	_, is_dir := app.snap.dirs[rel]
	listed := is_file || is_dir
	full := join_path(app.root, rel)
	defer delete(full)
	exists := os.exists(full)
	if exists == listed {
		return false
	}
	if exists && !app.files.walked {
		start := 0
		for {
			i := strings.index_byte(rel[start:], '/')
			if i < 0 {
				break
			}
			dir := rel[:start + i]
			if dir not_in app.snap.dirs {
				return !dir_ignored(app, dir)
			}
			start += i + 1
		}
	}
	return true
}

@(private)
dir_ignored :: proc(app: ^App, dir: string) -> bool {
	if v, ok := app.ignored_dirs[dir]; ok {
		return v
	}
	arg := strings.concatenate({dir, "/"}, context.temp_allocator)
	state, out, errout, err := process_exec({working_dir = app.root, command = {"git", "check-ignore", "-q", "--", arg}}, context.allocator)
	delete(out)
	delete(errout)
	ignored := err == nil && state.exit_code == 0
	app.ignored_dirs[strings.clone(dir)] = ignored
	return ignored
}

@(private)
forget_ignored_dirs :: proc(app: ^App) {
	for k in app.ignored_dirs {
		delete(k)
	}
	clear(&app.ignored_dirs)
}

@(private)
start_rescan :: proc(app: ^App) {
	if app.rescan != nil || !app.files_done {
		app.rescan_again = true
		return
	}
	app.rescan_again = false
	app.rescans += 1
	app.rescan = new(File_List)
	file_list_start(app.rescan, app.root)
}

// Switches to a finished file list. Returns true when it was applied.
@(private)
finish_rescan :: proc(app: ^App) -> bool {
	if app.rescan == nil {
		if app.rescan_again && app.files_done {
			start_rescan(app)
		}
		return false
	}
	if !file_list_done(app.rescan) {
		return false
	}
	next := app.rescan
	app.rescan = nil
	file_list_wait(next)
	if file_list_latest(next) == nil {
		file_list_destroy(next)
		free(next)
		return false
	}
	old := app.files
	app.files = next^
	free(next)
	app.snap = file_list_latest(&app.files)
	tree_build(&app.tree, app.snap)
	psym_sync_snapshot(app)
	puses_sync_snapshot(app)
	p := &app.picker
	if app.mode == .Picker {
		refilter(app, keep_selection = true)
	} else {
		p.filtered = false
		p.snap = nil
		clear(&p.matches)
	}
	file_list_destroy(&old)
	app.rescan_tick = time.tick_now()
	// A renamed or removed folder sends no event for the files inside it.
	if app.doc != nil && app.doc.path not_in app.snap.index_of {
		reload_doc(app, app.doc)
	}
	if app.rescan_again {
		start_rescan(app)
	}
	return true
}

// Starts the watcher once the UI loop runs (so `notify` is set by then).
@(private)
watch_tick :: proc(app: ^App) -> bool {
	if !(app.has_files || app.lone) || app.watch_started {
		return false
	}
	app.watch_started = true
	file_watch_start(&app.file_watch, app.hl.notify)
	if app.lone {
		return false // the open file only; the folder once its project opens (project_activate)
	}
	if !watcher_start(&app.watcher, app.root, app.hl.notify) {
		set_message(app, "cannot watch %s: files will not refresh", app.root)
		return true
	}
	return false
}
