package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../syntax"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
put :: proc(e: ^Env, rel, data: string) {
	if i := strings.last_index_byte(rel, '/'); i >= 0 {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", e.dir, rel[:i]))
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", e.dir, rel), data)
}

@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-pvlists-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		put(e, files[i], files[i + 1])
	}
	state, out, errout, _ := os.process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.allocator)
	delete(out)
	delete(errout)
	_ = state
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 12, 100, 10)
	until(e, proc(app: ^App) -> bool {return app.files_done && app.watch_started})
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

// Ticks until `pred` holds, for at most 20 s (a bound for a hang, not a delay).
@(private = "file")
until :: proc(e: ^Env, pred: proc(app: ^App) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 20 {
		app_tick(&e.app)
		if pred(&e.app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	fmt.eprintfln("%v: condition not reached in 20 s", loc)
	return false
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
cursor_on :: proc(app: ^App, word: string) {
	i := strings.index(string(app.doc.text), word)
	assert(i >= 0, word)
	app.view.cursor = i
	app.view.want_col = visual_col(app.doc, i)
	ensure_visible(app, false)
}

@(private = "file")
at :: proc(app: ^App) -> string {
	d := app.doc
	if d == nil {
		return "(no file)"
	}
	l := line_of(d, app.view.cursor)
	return fmt.tprintf("%s:%d: %s", d.path, l + 1, string(d.text[app.view.cursor:line_end(d, l)]))
}

@(private = "file")
marked :: proc(app: ^App) -> string {
	lo, hi, ok := preview_mark(app)
	return string(app.doc.text[lo:hi]) if ok else "-"
}

@(private = "file")
filler :: proc(tag: string, n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		fmt.sbprintf(&b, "// %s %d\n", tag, i)
	}
	return strings.to_string(b)
}

@(private = "file")
Trace :: struct {
	tabs, jumps, jump_pos: int,
	mru:                   string,
}

@(private = "file")
trace :: proc(app: ^App) -> Trace {
	return {len(app.tabs), len(app.jumps), app.jump_pos, strings.join(app.mru[:], ",", context.temp_allocator)}
}

@(private = "file")
SRC :: `fn origin() {}

fn helper_one() { needle(); }

fn helper_two() { needle(); }

fn needle() {}
`

// The query, the selected row, and the place in the reader, for one list.
@(private = "file")
State_Of :: struct {
	query: string,
	sel:   int,
}

@(private = "file")
list_state :: proc(app: ^App) -> State_Of {
	#partial switch app.mode {
	case .Picker:
		return {strings.clone(string(app.picker.query[:]), context.temp_allocator), app.picker.sel}
	case .Grep:
		return {strings.clone(string(app.grep.query[:]), context.temp_allocator), app.grep.sel}
	case .Symbols:
		return {strings.clone(string(app.symbols.query[:]), context.temp_allocator), app.symbols.sel}
	case .Project_Symbols:
		return {strings.clone(string(app.psym.query[:]), context.temp_allocator), app.psym.sel}
	case .Locations:
		return {"", app.nav.sel}
	case .Project_Uses:
		return {"", app.puses.sel}
	}
	return {}
}

// Cmd-Option-P (Key.Preview_Toggle) in each list: flips that list's switch only, keeps
// the query, the selected row, and the focus; off goes back to the origin, on shows the
// selected row at once. Outside a list it does nothing (not the file picker either).
@(test)
test_preview_switch_in_every_list :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"src/main.rs", strings.concatenate({SRC, filler("pad", 40)}, context.temp_allocator),
		"src/other.rs", strings.concatenate({filler("o", 30), "fn needle_other() { needle(); }\n"}, context.temp_allocator),
		"README.md", "# Readme\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect_value(t, app.preview_on, PREVIEW_DEFAULTS)
	testing.expect(t, !app.preview_on[.Files] && app.preview_on[.Text] && app.preview_on[.Symbols] && app.preview_on[.Project_Symbols] && app.preview_on[.Names] && app.preview_on[.Project_Uses])
	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	cursor_on(app, "origin")
	origin := app.view
	origin_doc := app.doc
	before := trace(app)

	// Outside a list: nothing.
	handle_event(app, Key.Preview_Toggle)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.preview_on, PREVIEW_DEFAULTS)

	Case :: struct {
		list: Preview_List,
		open: proc(e: ^Env) -> bool,
		query: string, // typed after opening
	}
	has_rg := len(find_rg(context.temp_allocator)) > 0
	cases := []Case {
		{.Files, proc(e: ^Env) -> bool {handle_event(&e.app, Key.Files); return e.app.mode == .Picker}, "rs"},
		{.Symbols, proc(e: ^Env) -> bool {handle_event(&e.app, Key.Symbols); return until(e, symbols_ready)}, "help"},
		{.Project_Symbols, proc(e: ^Env) -> bool {handle_event(&e.app, Key.Project_Symbols); return until(e, psym_idle)}, "needle"},
		{.Names, proc(e: ^Env) -> bool {
				cursor_on(&e.app, "needle() {}")
				type(&e.app, "gr")
				return until(e, proc(app: ^App) -> bool {return app.mode == .Locations})
			}, ""},
		{.Project_Uses, proc(e: ^Env) -> bool {
				cursor_on(&e.app, "needle() {}")
				type(&e.app, "gR")
				return until(e, proc(app: ^App) -> bool {return app.mode == .Project_Uses && puses_idle(app)})
			}, ""},
		{.Text, proc(e: ^Env) -> bool {handle_event(&e.app, Key.Grep); return e.app.mode == .Grep}, "needle"},
	}
	for c in cases {
		if c.list == .Text && !has_rg {
			continue
		}
		app.doc, app.view = origin_doc, origin
		testing.expectf(t, c.open(&e), "%v: the list did not open", c.list)
		here := app.view // gr and gR move the cursor to the name first
		mode := app.mode
		l, _ := preview_list(mode)
		testing.expect_value(t, l, c.list)
		type(app, c.query)
		if c.list == .Text {
			until(&e, proc(app: ^App) -> bool {return app.grep.done})
		}
		handle_event(app, Key.Down)
		on := app.preview_on[c.list]
		st := list_state(app)
		if on {
			testing.expectf(t, app.preview.shown, "%v: no preview while on", c.list)
		} else {
			testing.expect_value(t, app.view, here)
		}
		was_shown := at(app)

		// Off (or on): the switch flips, the list, query, and row stay.
		handle_event(app, Key.Preview_Toggle)
		testing.expect_value(t, app.preview_on[c.list], !on)
		testing.expect_value(t, app.mode, mode)
		testing.expect_value(t, list_state(app), st)
		if on {
			testing.expect_value(t, app.doc, origin_doc)
			testing.expect_value(t, app.view, here)
		} else {
			testing.expectf(t, app.preview.shown, "%v: no preview when turned on", c.list)
		}
		// Back: the selected row is shown at once (on), or the origin (off).
		handle_event(app, Key.Preview_Toggle)
		testing.expect_value(t, app.preview_on[c.list], on)
		testing.expect_value(t, list_state(app), st)
		if on {
			testing.expect_value(t, at(app), was_shown)
		} else {
			testing.expect_value(t, app.view, here)
		}
		// The other lists did not change.
		defaults := PREVIEW_DEFAULTS
		for other in Preview_List {
			if other != c.list {
				testing.expect_value(t, app.preview_on[other], defaults[other])
			}
		}
		// Focus stays in the list: a typed letter goes to the query where there is one.
		if len(c.query) > 0 {
			type(app, "x")
			testing.expect_value(t, list_state(app).query, strings.concatenate({st.query, "x"}, context.temp_allocator))
		}
		handle_event(app, Key.Escape)
		testing.expect_value(t, app.doc, origin_doc)
		testing.expect_value(t, app.view, here)
		testing.expect_value(t, trace(app), before)
	}
}

// Files (Ctrl-P) with Preview on: the file at its last view or the top, not visited;
// Esc restores; Enter opens it once from the origin. Files over 8 MiB are not read.
@(test)
test_preview_files :: proc(t: ^testing.T) {
	big := strings.builder_make(context.temp_allocator)
	for strings.builder_len(big) <= syntax.MAX_BYTES {
		strings.write_string(&big, "// padding padding padding padding padding padding padding\n")
	}
	e: Env
	setup(t, &e, {
		"a.rs", strings.concatenate({"fn a() {}\n", filler("a", 60)}, context.temp_allocator),
		"b.rs", strings.concatenate({"fn b() {}\n", filler("b", 60), "fn b_end() {}\n"}, context.temp_allocator),
		"c.rs", "fn c() {}\n",
		"huge.txt", strings.to_string(big),
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "b.rs"))
	app.mode = .Normal
	cursor_on(app, "b_end")
	testing.expect(t, open_path(app, "a.rs")) // b.rs keeps its last view
	app.mode = .Normal
	origin := app.view
	before := trace(app)
	docs := len(app.docs)

	handle_event(app, Key.Files)
	handle_event(app, Key.Preview_Toggle) // on for files
	testing.expect(t, app.preview_on[.Files])
	type(app, "b.rs")
	testing.expect_value(t, at(app), "b.rs:62: b_end() {}") // its last view
	clear(&app.picker.query)
	type(app, "c.rs")
	testing.expect_value(t, at(app), "c.rs:1: fn c() {}") // the top
	testing.expect_value(t, marked(app), "-")
	testing.expect_value(t, trace(app), before)
	testing.expect_value(t, tab_index(app, app.doc), -1)
	for len(app.picker.query) > 0 {
		handle_event(app, Key.Backspace)
	}
	type(app, "huge")
	testing.expect_value(t, at(app), "a.rs:1: fn a() {}") // not read: the origin
	testing.expect(t, "huge.txt" not_in app.docs)

	handle_event(app, Key.Escape)
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, trace(app), before)
	testing.expect_value(t, len(app.docs), docs)

	// Enter after a preview: one jump; Ctrl-O back to a.rs.
	handle_event(app, Key.Files)
	type(app, "c.rs")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "c.rs")
	testing.expect_value(t, len(app.jumps), before.jumps + 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "a.rs")
	testing.expect_value(t, app.view.cursor, origin.cursor)
}

// Project text search with Preview on (the default): the match itself is marked; rows
// that arrive later keep the selection; a file changed after rg read it shows the match
// nearest to its line; Esc restores; Enter jumps once.
@(test)
test_preview_text_search :: proc(t: ^testing.T) {
	if len(find_rg(context.temp_allocator)) == 0 {
		return // needs rg (as the other project search tests)
	}
	e: Env
	setup(t, &e, {
		"notes.md", "# Notes\n",
		"a.go", strings.concatenate({"package a\n\n", filler("a", 30), "// marker here, marker again\n"}, context.temp_allocator),
		"b.go", strings.concatenate({"package a\n\n", filler("b", 40), "// one marker\n"}, context.temp_allocator),
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	origin := app.view
	before := trace(app)

	handle_event(app, Key.Grep)
	testing.expect_value(t, app.view, origin) // opening alone
	type(app, "marker")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.grep.done && len(app.grep.hits) == 2}))
	testing.expect_value(t, at(app), "a.go:33: marker here, marker again") // the first match
	testing.expect_value(t, marked(app), "marker") // that one only
	handle_event(app, Key.Down)
	testing.expect_value(t, at(app), "b.go:43: marker")
	testing.expect_value(t, trace(app), before)

	// A batch with a hit that sorts first: the previewed hit stays selected.
	g := &app.grep
	path := g.hits[g.sel].path
	hit :: proc(path: string) -> Grep_Hit {
		h := runtime.heap_allocator() // as rg's results: grep_free_hits frees them there
		return {strings.clone(path, h), 1, 1, strings.clone("marker", h)}
	}
	extra := hit("0.go")
	grep_merge(g, {extra}, true)
	testing.expect_value(t, g.hits[g.sel].path, path)
	// The first row too; without `keep` a new first hit would take its place.
	g.sel = 0
	grep_merge(g, {hit("!b.go")}, false)
	testing.expect_value(t, g.hits[g.sel].path, "!b.go")
	grep_merge(g, {hit("!a.go")}, true)
	testing.expect_value(t, g.hits[g.sel].path, "!b.go")
	for h, i in g.hits {
		if h.path == "b.go" {
			g.sel = i
		}
	}

	// b.go changed after rg read it: two lines more above the match.
	put(&e, "b.go", strings.concatenate({"package a\n\n// new\n// new\n", filler("b", 40), "// one marker\n"}, context.temp_allocator))
	app.docs["b.go"].stale = true
	handle_event(app, Key.Up)
	handle_event(app, Key.Down)
	testing.expect_value(t, at(app), "b.go:45: marker")
	testing.expect_value(t, marked(app), "marker")

	handle_event(app, Key.Escape)
	testing.expect_value(t, app.doc.path, "notes.md")
	testing.expect_value(t, app.view, origin)
	testing.expect_value(t, trace(app), before)

	// Enter: one jump from the origin.
	handle_event(app, Key.Grep)
	for len(app.grep.query) > 0 {
		handle_event(app, Key.Backspace)
	}
	type(app, "one marker")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return app.grep.done && len(app.grep.hits) == 1}))
	handle_event(app, Key.Enter)
	testing.expect_value(t, at(app), "b.go:45: one marker")
	testing.expect_value(t, len(app.jumps), before.jumps + 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "notes.md")
}

// The switches are saved and read back; a missing or odd file keeps the defaults; no
// path saves nothing.
@(test)
test_preview_prefs :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-prefs-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	path := fmt.tprintf("%s/sub/preferences", dir)

	a: App
	app_init_viewer(&a, dir)
	prefs_load(&a, path) // no file yet
	testing.expect_value(t, a.preview_on, PREVIEW_DEFAULTS)
	a.mode = .Picker
	testing.expect(t, preview_toggle(&a))
	a.mode = .Project_Uses
	testing.expect(t, preview_toggle(&a))
	a.mode = .Normal
	testing.expect(t, !preview_toggle(&a))
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect(t, strings.contains(string(data), "preview.files=on\n"))
	testing.expect(t, strings.contains(string(data), "preview.project_uses=off\n"))
	testing.expect(t, strings.contains(string(data), "preview.symbols=on\n"))
	app_destroy(&a)

	b: App
	app_init_viewer(&b, dir)
	prefs_load(&b, path)
	want := PREVIEW_DEFAULTS
	want[.Files] = true
	want[.Project_Uses] = false
	testing.expect_value(t, b.preview_on, want)
	app_destroy(&b)

	// Odd lines are ignored; a known key with a bad value too.
	_ = os.write_entire_file(path, "junk\npreview.text=maybe\n=on\npreview.names = off\nother.key=on\n")
	c: App
	app_init_viewer(&c, dir)
	prefs_load(&c, path)
	want = PREVIEW_DEFAULTS
	want[.Names] = false
	testing.expect_value(t, c.preview_on, want)
	app_destroy(&c)

	// No path: toggles do not write.
	n: App
	app_init_viewer(&n, dir)
	n.mode = .Symbols
	testing.expect(t, preview_toggle(&n))
	testing.expect(t, !os.exists(fmt.tprintf("%s/preferences", dir)))
	app_destroy(&n)
}

// A previewed symbol has its name marked, as a gr / gR use.
@(test)
test_preview_symbol_mark :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"src/main.rs", SRC})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	handle_event(app, Key.Symbols)
	testing.expect(t, until(&e, symbols_ready))
	type(app, "helper")
	testing.expect_value(t, marked(app), "helper_one")
	handle_event(app, Key.Down)
	testing.expect_value(t, marked(app), "helper_two")
	handle_event(app, Key.Escape)
	testing.expect_value(t, marked(app), "-")
}
