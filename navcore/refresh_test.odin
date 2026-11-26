package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../syntax"

@(private = "file")
doc_of :: proc(text: string) -> ^Document {
	return doc_from_bytes(strings.clone("x.rs"), transmute([]u8)strings.clone(text))
}

@(test)
test_text_diff_and_map :: proc(t: ^testing.T) {
	old := doc_of("a\nb\nc\nd\n")
	defer doc_destroy(old)
	// Two lines inserted above line "c": the cursor on "c" and the top line move down.
	ins := doc_of("a\nX\nY\nb\nc\nd\n")
	defer doc_destroy(ins)
	df := text_diff(old.text, ins.text)
	testing.expect_value(t, df, Text_Diff{2, 2, 4})
	v := map_view(old, ins, df, {cursor = 4, top = 2})
	testing.expect_value(t, ins.text[v.cursor], 'c')
	testing.expect_value(t, v.top, 4)
	// Above the change: unchanged.
	v = map_view(old, ins, df, {cursor = 0, top = 0})
	testing.expect_value(t, v.cursor, 0)
	testing.expect_value(t, v.top, 0)

	// Deleted text under the cursor: keep the line, clamp the column.
	del := doc_of("a\nd\n")
	defer doc_destroy(del)
	df = text_diff(old.text, del.text)
	v = map_view(old, del, df, {cursor = 4, top = 2})
	testing.expect(t, v.cursor < len(del.text) && v.top <= 1)
	testing.expect_value(t, v.cursor, valid_cursor(del, v.cursor))

	// Everything removed.
	empty := doc_of("")
	defer doc_destroy(empty)
	v = map_view(old, empty, text_diff(old.text, empty.text), {cursor = 6, top = 3})
	testing.expect_value(t, v, View_State{})

	// Multi-byte text: mapped offsets stay on character boundaries.
	u1 := doc_of("é = 1\nçã = 2\n")
	defer doc_destroy(u1)
	u2 := doc_of("é = 10\nçã = 2\n")
	defer doc_destroy(u2)
	v = map_view(u1, u2, text_diff(u1.text, u2.text), {cursor = 9}) // on 'ã'
	testing.expect_value(t, string(u2.text[v.cursor:v.cursor + 2]), "ã")
}

// ---------------------------------------------------------------- with FSEvents

@(private = "file")
Fixture :: struct {
	dir: string,
	app: App,
}

@(private = "file")
setup :: proc(t: ^testing.T, f: ^Fixture, files: []string, git := false) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-refresh-*", context.allocator)
	testing.expect(t, err == nil)
	f.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		put(f, files[i], files[i + 1])
	}
	if git {
		run_cmd(dir, "git", "init", "-q")
		run_cmd(dir, "git", "add", ".")
	}
	app_init(&f.app, dir)
	f.app.tree_rows = 20
	set_viewport(&f.app, 10, 80, 10)
	until(f, proc(f: ^Fixture) -> bool {return f.app.files_done && f.app.watch_started})
}

@(private = "file")
teardown :: proc(f: ^Fixture) {
	app_destroy(&f.app)
	_ = os.remove_all(f.dir)
	delete(f.dir)
}

@(private = "file")
run_cmd :: proc(dir: string, cmd: ..string) {
	state, out, errout, _ := os.process_exec({working_dir = dir, command = cmd}, context.allocator)
	delete(out)
	delete(errout)
	_ = state
}

@(private = "file")
full_path :: proc(f: ^Fixture, rel: string) -> string {
	return fmt.tprintf("%s/%s", f.dir, rel)
}

// Writes a file in place (same inode, truncated first), creating folders as needed.
@(private = "file")
put :: proc(f: ^Fixture, rel, data: string) {
	if i := strings.last_index_byte(rel, '/'); i >= 0 {
		_ = os.make_directory_all(full_path(f, rel[:i]))
	}
	_ = os.write_entire_file(full_path(f, rel), data)
}

// Writes a temporary file and renames it over `rel`, as many editors and agents do.
@(private = "file")
replace :: proc(f: ^Fixture, rel, data: string) {
	tmp := full_path(f, ".zdit-tmp")
	_ = os.write_entire_file(tmp, data)
	_ = os.rename(tmp, full_path(f, rel))
}

// Runs the UI tick until `pred` holds, for at most 5 seconds.
@(private = "file")
until :: proc(f: ^Fixture, pred: proc(f: ^Fixture) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&f.app)
		if pred(f) {
			return true
		}
		time.sleep(5 * time.Millisecond)
	}
	fmt.eprintfln("%v: condition not reached in 5 s", loc)
	return false
}

// Per test thread: tests run in parallel, and two of them set it.
@(private = "file", thread_local)
want_text: string

@(private = "file")
doc_has_text :: proc(f: ^Fixture) -> bool {
	return f.app.doc != nil && string(f.app.doc.text) == want_text
}

@(private = "file")
listed :: proc(f: ^Fixture, rel: string) -> bool {
	_, ok := f.app.snap.index_of[rel]
	return ok
}

@(private = "file")
lines :: proc(prefix: string, n: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< n {
		fmt.sbprintf(&b, "    let %s_%d = %d;\n", prefix, i, i)
	}
	return strings.to_string(b)
}

@(test)
test_refresh_open_file :: proc(t: ^testing.T) {
	f: Fixture
	body := strings.concatenate({"fn main() {\n", lines("v", 40), "}\n"}, context.temp_allocator)
	setup(t, &f, {"src/main.rs", body, "notes.md", "# Notes\n"})
	defer teardown(&f)
	app := &f.app

	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	for _ in 0 ..< 20 {
		handle_event(app, 'j')
	}
	handle_event(app, 'w')
	old_doc := app.doc
	until(&f, proc(f: ^Fixture) -> bool {return sync.atomic_load(&f.app.doc.hl_state) == .Ready})
	cur_line := line_of(app.doc, app.view.cursor)
	cur_text := string(app.doc.text[app.view.cursor:line_end(app.doc, cur_line)])
	top := app.view.top

	// 1. In-place write that adds three lines above the cursor.
	want_text = strings.concatenate({"// one\n// two\n// three\n", body}, context.temp_allocator)
	put(&f, "src/main.rs", want_text)
	testing.expect(t, until(&f, doc_has_text))
	d := app.doc
	testing.expect(t, d != old_doc)
	testing.expect_value(t, line_count(d), 45)
	testing.expect_value(t, line_of(d, app.view.cursor), cur_line + 3)
	testing.expect_value(t, string(d.text[app.view.cursor:line_end(d, cur_line + 3)]), cur_text)
	testing.expect_value(t, app.view.top, top + 3)
	testing.expect_value(t, app.mode, Mode.Normal)
	// Old colors stay on the unchanged text until the new ones arrive.
	testing.expect(t, len(doc_spans(d)) > 0)
	until(&f, proc(f: ^Fixture) -> bool {return sync.atomic_load(&f.app.doc.hl_state) == .Ready})
	sp := doc_spans(d)
	testing.expect(t, len(sp) > 0 && string(d.text[sp[0].start:sp[0].end]) == "// one")
	testing.expect_value(t, sp[0].kind, syntax.Kind.Comment)

	// 2. Atomic replacement (write a temp file, rename it over the file).
	want_text = strings.concatenate({"// one\n", body}, context.temp_allocator)
	replace(&f, "src/main.rs", want_text)
	testing.expect(t, until(&f, doc_has_text))
	testing.expect_value(t, string(app.doc.text[app.view.cursor:line_end(app.doc, cur_line + 1)]), cur_text)

	// 3. Delete: the last version stays; the file leaves the tree.
	_ = os.remove(full_path(&f, "src/main.rs"))
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {return f.app.doc.missing && !listed(f, "src/main.rs")}))
	testing.expect_value(t, string(app.doc.text), want_text)
	for r in app.tree.rows {
		testing.expect(t, app.tree.nodes[r].path != "src", "empty folder still in the tree")
	}

	// 4. Recreate: it is read again and listed again.
	want_text = "fn recreated() {}\n"
	put(&f, "src/main.rs", want_text)
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {return doc_has_text(f) && !f.app.doc.missing && listed(f, "src/main.rs")}))
	testing.expect_value(t, app.view.cursor, valid_cursor(app.doc, app.view.cursor))

	// 5. A new file shows up in the tree and the picker.
	put(&f, "src/extra.go", "package main\n")
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {return listed(f, "src/extra.go")}))
	handle_event(app, Key.Ctrl_P)
	for r in "extra" {
		handle_event(app, r)
	}
	testing.expect(t, len(app.picker.matches) > 0 && app.snap.paths[app.picker.matches[0].index] == "src/extra.go")
	handle_event(app, Key.Escape)
}

// A cached file that is not on screen is re-read when it is shown again.
@(test)
test_refresh_stale_cached :: proc(t: ^testing.T) {
	f: Fixture
	setup(t, &f, {"a.txt", "one\ntwo\nthree\n", "b.txt", "bee\n"})
	defer teardown(&f)
	app := &f.app
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	handle_event(app, 'j')
	handle_event(app, 'j') // on "three"
	testing.expect(t, open_path(app, "b.txt"))
	put(&f, "a.txt", "zero\none\ntwo\nthree\n")
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {return f.app.docs["a.txt"].stale}))
	handle_event(app, Key.Ctrl_O)
	d := app.doc
	testing.expect_value(t, d.path, "a.txt")
	testing.expect(t, !d.stale)
	testing.expect_value(t, string(d.text[app.view.cursor:app.view.cursor + 5]), "three")
}

// Many quick writes: the last version wins, and its colors match its text.
@(test)
test_refresh_burst :: proc(t: ^testing.T) {
	f: Fixture
	setup(t, &f, {"m.rs", "fn a() {}\n"})
	defer teardown(&f)
	app := &f.app
	testing.expect(t, open_path(app, "m.rs"))
	for i in 0 ..< 20 {
		text := fmt.tprintf("%sfn last_%d() {{ let s = \"x\"; }}\n", lines("w", 200 * (i % 3)), i)
		put(&f, "m.rs", text)
		if i == 19 {
			want_text = text
		}
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {
		return doc_has_text(f) && sync.atomic_load(&f.app.doc.hl_state) == .Ready
	}))
	d := app.doc
	sp := doc_spans(d)
	prev := u32(0)
	for s in sp {
		testing.expect(t, s.start >= prev && s.end <= u32(len(d.text)))
		prev = s.end
	}
	fn_at := strings.index(string(d.text), "last_19")
	testing.expect(t, fn_at > 0)
	for s in sp {
		if int(s.start) == fn_at {
			testing.expect_value(t, s.kind, syntax.Kind.Function)
		}
	}
	// Replaced documents are freed once the highlighter is done with them.
	until(&f, proc(f: ^Fixture) -> bool {return len(f.app.hl.retired) == 0})
	testing.expect_value(t, len(app.hl.retired), 0)
}

// In a Git folder, new files in ignored folders do not refresh the file list.
@(test)
test_refresh_git_ignored :: proc(t: ^testing.T) {
	f: Fixture
	setup(t, &f, {".gitignore", "target/\n", "src/lib.rs", "pub fn f() {}\n", "target/old.o", "x"}, git = true)
	defer teardown(&f)
	app := &f.app
	testing.expect(t, listed(&f, "src/lib.rs") && !listed(&f, "target/old.o"))
	before := app.rescans
	put(&f, "target/debug/deps/a.o", "x")
	put(&f, "target/debug/b.o", "x")
	deadline := time.tick_now()
	for time.duration_seconds(time.tick_since(deadline)) < 0.4 {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, app.rescans, before)
	// A new untracked file in a known folder is listed.
	put(&f, "src/new.rs", "fn n() {}\n")
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {return listed(f, "src/new.rs")}))
	testing.expect(t, !listed(&f, "target/debug/b.o"))
}

// The picker stays open across a file list refresh and keeps its selection.
@(test)
test_refresh_picker_open :: proc(t: ^testing.T) {
	f: Fixture
	setup(t, &f, {"lib/alpha.rs", "a\n", "lib/beta.rs", "b\n", "lib/gamma.rs", "c\n"})
	defer teardown(&f)
	app := &f.app
	handle_event(app, Key.Ctrl_P)
	for r in "lib" {
		handle_event(app, r)
	}
	handle_event(app, Key.Down)
	// Copy: the old file list (which owns this string) is freed by the refresh.
	selected := strings.clone(app.snap.paths[app.picker.matches[app.picker.sel].index], context.temp_allocator)
	before := app.rescans
	put(&f, "lib/aaa_new.rs", "n\n")
	testing.expect(t, until(&f, proc(f: ^Fixture) -> bool {return listed(f, "lib/aaa_new.rs")}))
	testing.expect(t, app.rescans > before)
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, len(app.picker.matches), 4)
	testing.expect_value(t, app.snap.paths[app.picker.matches[app.picker.sel].index], selected)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, selected)
}

// An in-place write truncates the file, then writes it. A read between the two sees an
// empty file; it must not replace the shown text (the reading place and the selection
// would be lost). A file that stays empty is shown empty soon after.
@(test)
test_refresh_truncate_then_write :: proc(t: ^testing.T) {
	f: Fixture
	body := lines("v", 40)
	setup(t, &f, {"src/main.rs", body})
	defer teardown(&f)
	app := &f.app
	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	for _ in 0 ..< 20 {
		handle_event(app, 'j')
	}
	handle_event(app, 'V')
	handle_event(app, 'j') // lines 21-22 selected
	line := line_of(app.doc, app.view.cursor)
	text := strings.clone(string(app.doc.text[line_start(app.doc, line):line_end(app.doc, line)]), context.temp_allocator)

	// The truncation, then a pause longer than the watchers' settle times.
	put(&f, "src/main.rs", "")
	start := time.tick_now()
	for time.duration_milliseconds(time.tick_since(start)) < 150 {
		app_tick(app)
		testing.expect(t, len(app.doc.text) > 0, "an empty read replaced the text")
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)

	// The write: three lines added above. The cursor and the selection stay on the text.
	want_text = strings.concatenate({"// a\n// b\n// c\n", body}, context.temp_allocator)
	put(&f, "src/main.rs", want_text)
	testing.expect(t, until(&f, doc_has_text))
	nl := line_of(app.doc, app.view.cursor)
	testing.expect_value(t, nl, line + 3)
	testing.expect_value(t, string(app.doc.text[line_start(app.doc, nl):line_end(app.doc, nl)]), text)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Line)
	testing.expect(t, app.visual.doc == app.doc)

	// Emptied for good: shown empty, the selection ends.
	want_text = ""
	put(&f, "src/main.rs", "")
	testing.expect(t, until(&f, doc_has_text))
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	testing.expect_value(t, app.view.cursor, 0)
}
