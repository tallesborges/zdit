package navcore

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../syntax"

@(private = "file")
make_doc :: proc(text: string) -> ^Document {
	return doc_from_bytes(strings.clone("x.txt"), transmute([]u8)strings.clone(text))
}

@(test)
test_line_index :: proc(t: ^testing.T) {
	d := make_doc("ab\ncd\n")
	defer doc_destroy(d)
	testing.expect_value(t, line_count(d), 2)
	testing.expect_value(t, line_end(d, 0), 2)
	testing.expect_value(t, line_start(d, 1), 3)
	testing.expect_value(t, line_end(d, 1), 5)
	testing.expect_value(t, line_of(d, 4), 1)

	e := make_doc("")
	defer doc_destroy(e)
	testing.expect_value(t, line_count(e), 1)
	testing.expect_value(t, line_end(e, 0), 0)

	c := make_doc("a\r\n\r\nb")
	defer doc_destroy(c)
	testing.expect_value(t, line_count(c), 3)
	testing.expect_value(t, line_end(c, 0), 1)
	testing.expect_value(t, line_end(c, 1), 3)
	testing.expect_value(t, line_end(c, 2), 6)
}

@(test)
test_columns_tabs_utf8 :: proc(t: ^testing.T) {
	d := make_doc("\tçé x\nab")
	defer doc_destroy(d)
	// "\t" -> cols 0..3, "ç" (2 bytes) col 4, "é" col 5, " " col 6, "x" col 7
	testing.expect_value(t, visual_col(d, 1), 4)
	testing.expect_value(t, visual_col(d, 3), 5)
	testing.expect_value(t, visual_col(d, 6), 7)
	testing.expect_value(t, offset_at_col(d, 0, 2), 0)
	testing.expect_value(t, offset_at_col(d, 0, 5), 3)
	testing.expect_value(t, offset_at_col(d, 0, 99), 6)
	testing.expect_value(t, offset_at_col(d, 1, 99), 9)
	testing.expect_value(t, prev_cp(d.text, 3), 1)
	testing.expect_value(t, next_cp(d.text, 1), 3)
}

@(test)
test_word_motions :: proc(t: ^testing.T) {
	//                 0123456789012345 6 7 89012
	d := make_doc("foo.bar(baz)  qux\n\n  end")
	defer doc_destroy(d)
	stops := []int{3, 4, 7, 8, 11, 14, 18, 21}
	p := 0
	for want in stops {
		p = word_forward(d, p)
		testing.expect_value(t, p, want)
	}
	testing.expect_value(t, word_forward(d, 21), 23) // end of text: last char
	back := []int{18, 14, 11, 8, 7, 4, 3, 0}
	p = 21
	for want in back {
		p = word_backward(d, p)
		testing.expect_value(t, p, want)
	}
}

@(test)
test_find_literal :: proc(t: ^testing.T) {
	text := transmute([]u8)string("ab ab ab")
	pos, wrapped, found := find_literal(text, "ab", 0, true)
	testing.expect(t, found && !wrapped && pos == 3)
	pos, wrapped, found = find_literal(text, "ab", 6, true)
	testing.expect(t, found && wrapped && pos == 0)
	pos, wrapped, found = find_literal(text, "ab", 3, false)
	testing.expect(t, found && !wrapped && pos == 0)
	pos, wrapped, found = find_literal(text, "ab", 0, false)
	testing.expect(t, found && wrapped && pos == 6)
	_, _, found = find_literal(text, "zz", 0, true)
	testing.expect(t, !found)
}

@(test)
test_fuzzy :: proc(t: ^testing.T) {
	_, ok := fuzzy_score("src/app.odin", "xyz")
	testing.expect(t, !ok)
	a, _ := fuzzy_score("src/main.odin", "main")
	b, _ := fuzzy_score("maintenance/src/other.odin", "main")
	testing.expectf(t, a > b, "basename match should win: %d vs %d", a, b)
	c, _ := fuzzy_score("navcore/app.odin", "app")
	e, _ := fuzzy_score("a/p/p/zzz.odin", "app")
	testing.expect(t, c > e)
	pos: [3]int
	_, ok = fuzzy_score("navcore/app.odin", "app", pos[:])
	testing.expect(t, ok && pos == {8, 9, 10})

	list := "docs/readme.md\x00src/main.odin\x00src/main_test.odin\x00build.sh\x00"
	snap := snapshot_make({transmute([]u8)strings.clone(list)})
	defer snapshot_destroy(snap)
	testing.expect_value(t, len(snap.paths), 4)
	testing.expect_value(t, snap.lower[0], "docs/readme.md")
	testing.expect_value(t, snap.base[1], 4)
	out: [dynamic]Match
	defer delete(out)
	fuzzy_filter(snap, nil, "Main", &out)
	testing.expect_value(t, len(out), 2)
	testing.expect_value(t, out[0].index, 1)
}

@(private = "file")
write_file :: proc(dir, rel, data: string) {
	full := join_path(dir, rel)
	defer delete(full)
	_ = os.write_entire_file(full, data)
}

@(private = "file")
run :: proc(dir: string, cmd: ..string) -> bool {
	state, out, errout, err := os.process_exec({working_dir = dir, command = cmd}, context.allocator)
	delete(out)
	delete(errout)
	return err == nil && state.exit_code == 0
}

@(private = "file")
wait_files :: proc(app: ^App) {
	deadline := time.tick_now()
	for !app.files_done {
		app_tick(app)
		time.sleep(time.Millisecond)
		if time.duration_seconds(time.tick_since(deadline)) > 5 {
			break
		}
	}
}

@(private = "file")
make_temp_dir :: proc() -> string {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-test-*", context.allocator)
	return dir
}

@(private = "file")
row_names :: proc(tr: ^Tree) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in tr.rows {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		strings.write_string(&b, tr.nodes[r].name)
	}
	return strings.to_string(b)
}

@(private = "file")
send :: proc(app: ^App, keys: string) {
	for r in keys {
		handle_event(app, r)
	}
}

// Drives the whole navigation workflow without a window.
@(test)
test_workflow :: proc(t: ^testing.T) {
	tmp, terr := os.temp_directory(context.allocator)
	testing.expect(t, terr == nil)
	defer delete(tmp)
	dir, derr := os.make_directory_temp(tmp, "zdit-test-*", context.allocator)
	testing.expect(t, derr == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(strings.concatenate({dir, "/src"}, context.temp_allocator))
	body := strings.builder_make(context.temp_allocator)
	strings.write_string(&body, "package demo\n\n")
	for i in 0 ..< 200 {
		if i == 150 {
			strings.write_string(&body, "needle_proc :: proc() {}\n")
		} else {
			strings.write_string(&body, "\tvalue := compute(1, 2) // filler\n")
		}
	}
	write_file(dir, "src/engine.odin", strings.to_string(body))
	write_file(dir, "README.md", "readme\n")
	write_file(dir, "ignored.log", "x\n")
	write_file(dir, ".gitignore", "*.log\n")
	testing.expect(t, run(dir, "git", "init", "-q"))
	testing.expect(t, run(dir, "git", "add", "README.md"))

	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	testing.expect_value(t, app.mode, Mode.Tree)
	wait_files(&app)
	testing.expect(t, app.snap != nil)
	testing.expect(t, !app.files.walked)
	// tracked + untracked, minus ignored files
	testing.expect_value(t, len(app.snap.paths), 3)
	_, has_log := app.snap.index_of["ignored.log"]
	testing.expect(t, !has_log)

	set_viewport(&app, 30, 80, 10)
	handle_event(&app, Key.Ctrl_P)
	send(&app, "engn")
	testing.expect(t, len(app.picker.matches) == 1)
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.doc != nil && app.doc.path == "src/engine.odin")

	// Move somewhere, then search.
	send(&app, "jjjww")
	before := app.view
	testing.expect_value(t, line_of(app.doc, before.cursor), 3)
	send(&app, "/needle_proc")
	testing.expect_value(t, app.mode, Mode.Search)
	handle_event(&app, Key.Enter)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 152)
	testing.expect(t, app.view.top > 100) // centered on the match

	send(&app, "n") // single match: wraps to itself
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 152)
	send(&app, "G")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), line_count(app.doc) - 1)
	send(&app, "gg")
	testing.expect_value(t, app.view.cursor, 0)

	// Open another file through the picker, then walk back.
	handle_event(&app, Key.Ctrl_P)
	send(&app, "readme")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.doc.path, "README.md")

	handle_event(&app, Key.Ctrl_O) // back to engine.odin at gg target
	testing.expect_value(t, app.doc.path, "src/engine.odin")
	testing.expect_value(t, app.view.cursor, 0)
	handle_event(&app, Key.Ctrl_O) // before gg: last line
	testing.expect_value(t, line_of(app.doc, app.view.cursor), line_count(app.doc) - 1)
	handle_event(&app, Key.Ctrl_O) // before G: the match
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 152)
	handle_event(&app, Key.Ctrl_O) // before the search: exact view
	testing.expect_value(t, app.view, before)
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, app.message, "at the oldest jump")

	// Empty picker query lists the most recent other file first.
	handle_event(&app, Key.Ctrl_P)
	testing.expect_value(t, app.snap.paths[app.picker.matches[0].index], "README.md")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
}

@(test)
test_tree :: proc(t: ^testing.T) {
	list := "b.txt\x00A/x.txt\x00src/z/q.odin\x00src/main.odin\x00README.md\x00src/Lib/a.odin\x00"
	snap := snapshot_make({transmute([]u8)strings.clone(list)})
	defer snapshot_destroy(snap)
	tr: Tree
	defer tree_destroy(&tr)
	tree_build(&tr, snap)
	testing.expect_value(t, row_names(&tr), "A src b.txt README.md")
	tr.sel = 1
	tree_set_expanded(&tr, tree_selected(&tr), true)
	testing.expect_value(t, row_names(&tr), "A src Lib z main.odin b.txt README.md")
	testing.expect(t, tree_reveal(&tr, "src/z/q.odin", 10))
	testing.expect_value(t, row_names(&tr), "A src Lib z q.odin main.odin b.txt README.md")
	testing.expect_value(t, tree_selected(&tr).path, "src/z/q.odin")
	testing.expect_value(t, tree_selected(&tr).depth, 2)
	testing.expect(t, !tree_reveal(&tr, "missing.txt", 10))
	// A rebuild keeps expanded folders and the selection.
	tree_build(&tr, snap)
	testing.expect_value(t, tree_selected(&tr).path, "src/z/q.odin")
	testing.expect_value(t, len(tr.rows), 8)
}

// A folder that is not a Git work tree: tree navigation, picker, jumps, sidebar.
@(test)
test_folder_without_git :: proc(t: ^testing.T) {
	dir := make_temp_dir()
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_ = os.make_directory(strings.concatenate({dir, "/docs"}, context.temp_allocator))
	_ = os.make_directory(strings.concatenate({dir, "/empty"}, context.temp_allocator))
	// An invalid .git folder: git fails, the walk must skip it.
	_ = os.make_directory(strings.concatenate({dir, "/.git"}, context.temp_allocator))
	write_file(dir, ".git/config", "x\n")
	body := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 50 {
		strings.write_string(&body, "line text\n")
		_ = i
	}
	write_file(dir, "docs/guide.md", strings.to_string(body))
	write_file(dir, "notes.txt", "one\ntwo\n")

	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	app.tree_rows = 20
	set_viewport(&app, 20, 80, 10)
	wait_files(&app)
	testing.expect(t, app.files.walked)
	testing.expect_value(t, len(app.snap.paths), 2)
	testing.expect_value(t, row_names(&app.tree), "docs notes.txt")
	testing.expect_value(t, app.mode, Mode.Tree)

	// Esc does nothing without an open file.
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
	// Expand docs, open guide.md.
	handle_event(&app, Key.Enter)
	testing.expect_value(t, row_names(&app.tree), "docs guide.md notes.txt")
	send(&app, "j")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "docs/guide.md")
	send(&app, "jjjjj")
	before := app.view

	// Picker from code, open notes.txt.
	handle_event(&app, Key.Ctrl_P)
	send(&app, "notes")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.doc.path, "notes.txt")
	// Ctrl-O restores the exact place in guide.md.
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "docs/guide.md")
	testing.expect_value(t, app.view, before)

	// Collapse docs from the tree, then Space e reveals the file again.
	handle_event(&app, Key.Escape) // no effect in code focus
	send(&app, " e")
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect_value(t, tree_selected(&app.tree).path, "docs/guide.md")
	send(&app, "hh")
	testing.expect_value(t, row_names(&app.tree), "docs notes.txt")
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	send(&app, " e")
	testing.expect_value(t, row_names(&app.tree), "docs guide.md notes.txt")
	testing.expect_value(t, tree_selected(&app.tree).path, "docs/guide.md")

	// The sidebar toggle moves focus to the code and back.
	handle_event(&app, Key.Toggle_Tree)
	testing.expect(t, !app.tree_shown)
	testing.expect_value(t, app.mode, Mode.Normal)
	handle_event(&app, Key.Toggle_Tree)
	testing.expect(t, app.tree_shown)

	// The picker returns to the tree when opened from it.
	send(&app, " e")
	handle_event(&app, Key.Ctrl_P)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
}

@(test)
test_empty_folder :: proc(t: ^testing.T) {
	dir := make_temp_dir()
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	wait_files(&app)
	testing.expect(t, app.snap != nil)
	testing.expect_value(t, len(app.snap.paths), 0)
	testing.expect_value(t, len(app.tree.rows), 0)
	for ev in ([]Event{Key.Enter, 'j', 'k', 'h', 'l', 'G', ' ', 'e', Key.Escape, Key.Ctrl_O, Key.Toggle_Tree, Key.Toggle_Tree, Key.Ctrl_P, 'x', Key.Enter, Key.Escape}) {
		handle_event(&app, ev)
	}
	testing.expect(t, app.doc == nil)
	testing.expect_value(t, app.mode, Mode.Tree)
}

// Opening a file shows it at once; spans arrive later from the worker thread.
@(test)
test_highlight_async :: proc(t: ^testing.T) {
	dir := make_temp_dir()
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	write_file(dir, "main.rs", "fn main() {\n    let s = \"héllo\";\n}\n")
	write_file(dir, "notes.txt", "fn is not a keyword here\n")
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	wait_files(&app)

	testing.expect(t, open_path(&app, "main.rs"))
	rs := app.doc
	app.mode = .Normal
	testing.expect_value(t, rs.lang, syntax.Language.Rust)
	// Navigation works while highlighting may still be running.
	send(&app, "jw")
	testing.expect_value(t, line_of(rs, app.view.cursor), 1)

	testing.expect(t, open_path(&app, "notes.txt"))
	txt := app.doc
	testing.expect_value(t, sync.atomic_load(&txt.hl_state), Highlight_State.None)
	testing.expect(t, doc_spans(txt) == nil)

	deadline := time.tick_now()
	for sync.atomic_load(&rs.hl_state) == .Pending && time.duration_seconds(time.tick_since(deadline)) < 5 {
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, sync.atomic_load(&rs.hl_state), Highlight_State.Ready)
	spans := doc_spans(rs)
	testing.expect(t, len(spans) > 0)
	if len(spans) > 0 {
		testing.expect_value(t, string(rs.text[spans[0].start:spans[0].end]), "fn")
		testing.expect_value(t, spans[0].kind, syntax.Kind.Keyword)
	}
	testing.expect(t, app_tick(&app)) // the finished job asks for a redraw
}

// An extensionless script with a Bash or Python #! line gets that language's colors and
// Cmd-R symbols; other interpreters stay plain.
@(test)
test_shebang_document :: proc(t: ^testing.T) {
	dir := make_temp_dir()
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	write_file(dir, "deploy", "#!/usr/bin/env bash\ndeploy() {\n  echo go\n}\n")
	write_file(dir, "tool", "#!/usr/bin/env python3\ndef main():\n    print(1)\n")
	write_file(dir, "report", "#!/usr/bin/perl\nprint 1;\n")
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	wait_files(&app)
	testing.expect(t, open_path(&app, "deploy"))
	testing.expect_value(t, app.doc.lang, syntax.Language.Bash)
	testing.expect(t, syntax.symbols_supported(syntax.language_for_file(app.doc.path, app.doc.text)))
	testing.expect(t, open_path(&app, "tool"))
	testing.expect_value(t, app.doc.lang, syntax.Language.Python)
	testing.expect(t, syntax.symbols_supported(syntax.language_for_file(app.doc.path, app.doc.text)))
	testing.expect(t, open_path(&app, "report"))
	testing.expect_value(t, app.doc.lang, syntax.Language.None)
}
