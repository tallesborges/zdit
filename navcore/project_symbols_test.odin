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
	dir, err := os.make_directory_temp(tmp, "zdit-psym-*", context.allocator)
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
	set_viewport(&e.app, 20, 100, 30)
	until(e, proc(app: ^App) -> bool {return app.files_done && app.watch_started})
}

@(private = "file")
teardown :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

// Ticks until `pred` holds, for at most `seconds` (a bound for a hang, not a delay).
@(private = "file")
until :: proc(e: ^Env, pred: proc(app: ^App) -> bool, seconds := 20.0, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		if pred(&e.app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	fmt.eprintfln("%v: condition not reached in %.0f s", loc, seconds)
	return false
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
clear_query :: proc(app: ^App) {
	for len(app.psym.query) > 0 {
		handle_event(app, Key.Backspace)
	}
}

// "kind label sig path:line" per row.
@(private = "file")
rows :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< psym_match_count(app) {
		path, e := psym_row(app, i)
		fmt.sbprintf(&b, "%s %s%s %s:%d\n", symbol_kind_tag(e), e.label, e.sig, path, e.line + 1)
	}
	return strings.to_string(b)
}

// Per test thread: the row a wait looks for.
@(private = "file", thread_local)
want_row: string

@(private = "file")
has_row :: proc(app: ^App) -> bool {
	return psym_idle(app) && strings.contains(rows(app), want_row)
}

@(private = "file")
lacks_row :: proc(app: ^App) -> bool {
	return psym_idle(app) && !strings.contains(rows(app), want_row)
}

// Cmd-Shift-R indexes the listed files of the supported languages, finds declarations
// by name with their file, line, and signature, and Enter opens the name; Ctrl-O goes
// back. Ignored, too large, and binary files are not indexed.
@(test)
test_project_symbols_index_and_jump :: proc(t: ^testing.T) {
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, "fn huge_marker() {}\n")
	for strings.builder_len(big) <= syntax.MAX_BYTES {
		strings.write_string(&big, "// padding padding padding padding padding padding padding\n")
	}
	e: Env
	setup(t, &e, {
		".gitignore", "build/\n",
		"src/lib.rs", "pub struct Store { n: u32 }\n\nimpl Store {\n    pub fn insert_item(&mut self, key: &str) -> bool { true }\n}\n",
		"src/net.go", "package net\n\nfunc DialTimeout(addr string, ms int) (Conn, error) { return nil, nil }\n",
		"core/util.odin", "package util\n\nclamp_value :: proc(x, lo, hi: int) -> int {\n\treturn x\n}\n",
		"tools/run", "#!/bin/bash\nsetup_env() {\n  :\n}\n",
		"README.md", "# Overview\n\n## Install steps\n",
		"build/gen.rs", "fn generated_item() {}\n",
		"data.rs", "fn binary_item() {}\x00\n",
		"huge.rs", strings.to_string(big),
		"notes.txt", "fn not_code() {}\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "README.md"))
	app.mode = .Normal
	before := app.view

	handle_event(app, Key.Project_Symbols)
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	testing.expect(t, until(&e, psym_idle))
	ps := &app.psym
	// Listed: 9 files (build/ is ignored); notes.txt has no symbol query. .gitignore and
	// tools/run have no extension, so their #! line is checked.
	testing.expect_value(t, len(ps.files), 8)
	testing.expect_value(t, ps.too_large, 1)
	testing.expect_value(t, rows(app), "") // nothing before a query

	type(app, "insert")
	testing.expect_value(t, rows(app), "fn Store.insert_item(&mut self, key: &str) -> bool src/lib.rs:4\n")
	clear_query(app)
	type(app, "dialt")
	testing.expect_value(t, rows(app), "fn DialTimeout(addr string, ms int) (Conn, error) src/net.go:3\n")
	clear_query(app)
	type(app, "clampv")
	testing.expect_value(t, rows(app), "fn clamp_value(x, lo, hi: int) -> int core/util.odin:3\n")
	clear_query(app)
	type(app, "setupenv")
	testing.expect_value(t, rows(app), "fn setup_env tools/run:2\n") // Bash: no signature
	clear_query(app)
	type(app, "install")
	testing.expect_value(t, rows(app), "h2 Install steps README.md:3\n")
	for q in ([]string{"generated", "binaryitem", "hugemarker", "notcode"}) {
		clear_query(app)
		type(app, q)
		testing.expectf(t, rows(app) == "", "%s: %q", q, rows(app))
	}

	// Narrowing and widening the query.
	clear_query(app)
	type(app, "i")
	wide := psym_match_count(app)
	type(app, "nsert")
	testing.expect_value(t, psym_match_count(app), 1)
	handle_event(app, Key.Backspace)
	handle_event(app, Key.Backspace)
	testing.expect(t, psym_match_count(app) >= 1 && psym_match_count(app) <= wide)

	// Enter opens the declaration's name in another file; Ctrl-O comes back.
	clear_query(app)
	type(app, "dialtimeout")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/net.go")
	testing.expect(t, strings.has_prefix(string(app.doc.text[app.view.cursor:]), "DialTimeout("))
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "README.md")
	testing.expect_value(t, app.view.cursor, before.cursor)

	// Reopening keeps the query; a jump inside the open file pushes a jump too.
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Normal
	handle_event(app, Key.Project_Symbols)
	clear_query(app)
	type(app, "insertitem")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "src/lib.rs")
	testing.expect(t, strings.has_prefix(string(app.doc.text[app.view.cursor:]), "insert_item("))
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view.cursor, 0)

	// Esc closes without moving; gs still lists the current file only.
	handle_event(app, Key.Project_Symbols)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view.cursor, 0)
	handle_event(app, Key.Symbols)
	testing.expect_value(t, app.mode, Mode.Symbols)
}

// Changed, added, and removed files update the index; the open panel follows.
@(test)
test_project_symbols_updates :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"src/a.rs", "fn first_alpha() {}\n",
		"src/b.go", "package b\n\nfunc SecondBeta() {}\n",
		"old/c.odin", "package c\n\nthird_gamma :: proc() {}\n",
	})
	defer teardown(&e)
	app := &e.app
	handle_event(app, Key.Project_Symbols)
	testing.expect(t, until(&e, psym_idle))
	type(app, "t")
	want_row = "fn first_alpha() src/a.rs:1"
	testing.expect(t, until(&e, has_row))

	// An edit renames the function and moves it down: the old name goes, the new one
	// shows at its new line.
	put(&e, "src/a.rs", "// moved\n\nfn first_renamed(n: u8) {}\n")
	want_row = "fn first_renamed(n: u8) src/a.rs:3"
	testing.expect(t, until(&e, has_row))
	want_row = "first_alpha"
	testing.expect(t, until(&e, lacks_row))

	// A new file is listed after the file list refresh, then indexed.
	put(&e, "src/d.rs", "fn fourth_delta() {}\n")
	want_row = "fn fourth_delta() src/d.rs:1"
	testing.expect(t, until(&e, has_row))

	// A removed file and a renamed folder.
	_ = os.remove(fmt.tprintf("%s/src/b.go", e.dir))
	want_row = "SecondBeta"
	testing.expect(t, until(&e, lacks_row))
	_ = os.rename(fmt.tprintf("%s/old", e.dir), fmt.tprintf("%s/new", e.dir))
	want_row = "fn third_gamma() new/c.odin:3"
	testing.expect(t, until(&e, has_row))
	want_row = "old/c.odin"
	testing.expect(t, until(&e, lacks_row))
	testing.expect_value(t, len(app.psym.files), 3)

	// A new ignore rule drops a file.
	put(&e, ".gitignore", "src/d.rs\n")
	want_row = "fourth_delta"
	testing.expect(t, until(&e, lacks_row))
}

// A result is used only for the newest request of its path: the parse of an older
// version, or of a file that is no longer listed, is dropped.
@(test)
test_project_symbols_stale_results :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, ".")
	defer app_destroy(&app)
	ps := &app.psym
	ps.started = true
	make_file :: proc(path, name: string) -> ^Proj_File {
		context.allocator = runtime.heap_allocator() // as on a worker thread
		f := new(Proj_File)
		f.path = strings.clone(path)
		label := strings.clone(name, context.temp_allocator)
		psym_pack(f, {{label = label, lower = label, kind = .Function}})
		return f
	}
	result :: proc(path: string, gen: u64, f: ^Proj_File) -> Psym_Result {
		return {path = strings.clone(path, runtime.heap_allocator()), gen = gen, file = f}
	}
	old := psym_request(ps, "a.rs", nil)
	newer := psym_request(ps, "a.rs", nil)
	defer delete(old.path, runtime.heap_allocator())
	defer delete(newer.path, runtime.heap_allocator())
	append(&ps.query, "name")
	psym_refilter(&app)

	// The newer request finishes first; the older one, finishing later, is dropped.
	psym_merge(&app, {result("a.rs", newer.gen, make_file("a.rs", "new_name"))})
	psym_merge(&app, {result("a.rs", old.gen, make_file("a.rs", "old_name"))})
	testing.expect_value(t, psym_match_count(&app), 1)
	_, e := psym_row(&app, 0)
	testing.expect_value(t, e.label, "new_name")
	testing.expect_value(t, len(ps.queued), 0)

	// A result for a path that is not queued (removed meanwhile) is dropped.
	psym_merge(&app, {result("gone.rs", 99, make_file("gone.rs", "gone_name"))})
	testing.expect_value(t, len(ps.files), 1)

	// A missing file (nil record) removes the entry and its matches.
	again := psym_request(ps, "a.rs", ps.files["a.rs"])
	defer delete(again.path, runtime.heap_allocator())
	testing.expect_value(t, again.size, 0)
	psym_merge(&app, {result("a.rs", again.gen, nil)})
	testing.expect_value(t, len(ps.files), 0)
	testing.expect_value(t, psym_match_count(&app), 0)
}

// Matches show while files are still being parsed. One file is held back (the workers
// park its request), so the index is unfinished for as long as the test checks it,
// whatever the timing; then it is released and the index completes.
@(test)
test_project_symbols_partial_results :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"src/a.rs", "fn target_a() {}\nfn other_a() {}\n",
		"src/b.rs", "fn target_b() {}\n",
		"src/held.rs", "fn target_held() {}\nfn other_held() {}\n",
	})
	defer teardown(&e)
	app := &e.app
	app.psym.w.hold = "src/held.rs"
	handle_event(app, Key.Project_Symbols)
	type(app, "target")
	testing.expect(t, until(&e, proc(app: ^App) -> bool {return psym_match_count(app) == 2}))
	// Unfinished: the held file is still pending, and the other files' matches show.
	testing.expect(t, !psym_idle(app))
	testing.expect_value(t, psym_pending(app), 1)
	testing.expect_value(t, app.psym.entries, 3)
	testing.expect_value(t, rows(app), "fn target_a() src/a.rs:1\nfn target_b() src/b.rs:1\n")

	psym_release_hold(&app.psym.w)
	testing.expect(t, until(&e, psym_idle))
	testing.expect_value(t, psym_pending(app), 0)
	testing.expect_value(t, app.psym.entries, 5)
	testing.expect_value(t, rows(app), "fn target_a() src/a.rs:1\nfn target_b() src/b.rs:1\nfn target_held() src/held.rs:1\n")
}

// A large index (120 files, 48k declarations), timed. Not in the everyday suite: run
// with -define:ZDIT_PSYM_WORKLOAD=true.
ZDIT_PSYM_WORKLOAD :: #config(ZDIT_PSYM_WORKLOAD, false)

@(test)
test_project_symbols_workload :: proc(t: ^testing.T) {
	when !ZDIT_PSYM_WORKLOAD {
		return
	}
	files := make([dynamic]string, context.temp_allocator)
	body := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 400 {
		fmt.sbprintf(&body, "fn helper_%d(a: u32, b: &str) -> Option<u8> {{ let x = %d; None }}\n", i, i)
	}
	for i in 0 ..< 120 {
		append(&files, fmt.tprintf("src/m%03d.rs", i), fmt.tprintf("fn target_%03d() {{}}\n%s", i, strings.to_string(body)))
	}
	e: Env
	setup(t, &e, files[:])
	defer teardown(&e)
	app := &e.app
	start := time.tick_now()
	handle_event(app, Key.Project_Symbols)
	type(app, "target")
	testing.expect(t, until(&e, psym_idle, 60))
	fmt.printfln("psym workload: %d declarations in %d files, indexed in %.0f ms (%d merges)", app.psym.entries, len(app.psym.files), time.duration_milliseconds(time.tick_since(start)), app.psym.merges)
	testing.expect_value(t, psym_match_count(app), 120)
	testing.expect_value(t, app.psym.entries, 120 * 401)
	path, row := psym_row(app, 0)
	testing.expect_value(t, path, "src/m000.rs") // equal scores: path order
	testing.expect_value(t, row.label, "target_000")
}

// gs and gS in the reader open this file's list and the Cmd-Shift-R one. Other g keys, s and S
// alone, and text typed in the lists are unchanged.
@(test)
test_gs_and_gS :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {"src/a.rs", "fn one() {}\nfn two() {}\nfn three() {}\n"})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/a.rs"))
	app.mode = .Normal

	type(app, "gs")
	testing.expect_value(t, app.mode, Mode.Symbols)
	testing.expect_value(t, len(app.symbols.query), 0)
	type(app, "gs") // typed in the list: the filter
	testing.expect_value(t, string(app.symbols.query[:]), "gs")
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)

	type(app, "gS")
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	type(app, "gS")
	testing.expect_value(t, string(app.psym.query[:]), "gS")
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)

	// s and S alone do nothing; a g followed by another key does not wait for s.
	type(app, "sS")
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view.cursor, 0)
	type(app, "gjs")
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	type(app, "gg")
	testing.expect_value(t, app.view.cursor, 0)

	// The file picker takes g and s as text.
	handle_event(app, Key.Ctrl_P)
	type(app, "gs")
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, string(app.picker.query[:]), "gs")
	handle_event(app, Key.Escape)

	// A selection ends when the list opens, as with Key.Symbols.
	type(app, "vl")
	testing.expect(t, app.visual.kind != .None)
	type(app, "gs")
	testing.expect_value(t, app.mode, Mode.Symbols)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	handle_event(app, Key.Escape)

	// The Cmd shortcuts still open the same lists.
	handle_event(app, Key.Symbols)
	testing.expect_value(t, app.mode, Mode.Symbols)
	handle_event(app, Key.Project_Symbols)
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
}

// Cmd-Shift-R (gS) indexes Swift, Objective-C, Kotlin (Gradle scripts too), and Java
// files, and .h files whose text is Objective-C. C++ (highlighting only), C headers,
// and Objective-C++ (.mm, not mapped) are not indexed.
@(test)
test_project_symbols_native_langs :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"ios/Point.swift", "struct Point {\n    func length(scale: Double) -> Double { scale }\n}\n",
		"ios/Shape.h", "#import <Foundation/Foundation.h>\n@interface Shape : NSObject\n- (void)drawIn:(CGRect)rect;\n@end\n",
		"ios/Shape.m", "@implementation Shape\n- (void)drawIn:(CGRect)rect {}\n@end\n",
		"ios/vec.h", "struct vec { int x; };\nint vec_len(struct vec v);\n",
		"ios/Mixed.mm", "@interface Mixed\n- (void)mixedOnly;\n@end\n",
		"android/App.kt", "class App {\n    fun launchMain(args: Array<String>): Int = 0\n}\n",
		"android/build.gradle.kts", "fun gradleHelper() {}\n",
		"android/Main.java", "class Main {\n    static void runTask(int n) {}\n}\n",
		"core/geo.cpp", "int cpp_only() { return 0; }\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "ios/Point.swift"))
	app.mode = .Normal
	handle_event(app, Key.Project_Symbols)
	testing.expect(t, until(&e, psym_idle))
	// Listed by name: the Swift, Objective-C, Kotlin, and Java files, and both .h files
	// (their text decides); geo.cpp and Mixed.mm are not.
	testing.expect_value(t, len(app.psym.files), 7)

	type(app, "length")
	testing.expect_value(t, rows(app), "method Point.length(scale: Double) -> Double ios/Point.swift:2\n")
	clear_query(app)
	type(app, "drawin")
	got := rows(app)
	testing.expectf(t, strings.contains(got, "method Shape.drawIn:(CGRect)rect ios/Shape.h:3\n"), "%q", got)
	testing.expectf(t, strings.contains(got, "method Shape.drawIn:(CGRect)rect ios/Shape.m:2\n"), "%q", got)
	clear_query(app)
	type(app, "launchmain")
	testing.expect_value(t, rows(app), "method App.launchMain(args: Array<String>): Int android/App.kt:2\n")
	clear_query(app)
	type(app, "gradlehelper")
	testing.expect_value(t, rows(app), "fn gradleHelper() android/build.gradle.kts:1\n")
	clear_query(app)
	type(app, "runtask")
	testing.expect_value(t, rows(app), "method Main.runTask(int n) android/Main.java:2\n")
	for q in ([]string{"cpponly", "veclen", "mixedonly"}) {
		clear_query(app)
		type(app, q)
		testing.expectf(t, rows(app) == "", "%s: %q", q, rows(app))
	}
}

// Every row's kind is a type kind (Go to type).
@(private = "file")
only_types :: proc(app: ^App) -> bool {
	for i in 0 ..< psym_match_count(app) {
		if _, e := psym_row(app, i); e.kind not_in TYPE_KINDS {
			return false
		}
	}
	return true
}

// Cmd-O (Key.Project_Types) is the Cmd-Shift-R list over the same index with only type
// declarations, also for results that arrive while it is open. Cmd-Option-O
// (Key.Project_Symbols) from it switches to all symbols with the same query, and back;
// gS after Go to type is unfiltered. Enter opens a type, Ctrl-O goes back, Esc restores
// the view and the file the preview showed.
@(test)
test_project_types :: proc(t: ^testing.T) {
	e: Env
	setup(t, &e, {
		"src/store.rs", "pub struct Store { n: u32 }\n\nimpl Store {\n    pub fn store_items(&self) -> u32 { self.n }\n}\n\npub enum StoreMode { On, Off }\n\npub trait StoreLike {}\n\ntype StoreId = u32;\n\nconst STORE_MAX: u32 = 4;\n\nfn store_count() -> u32 { 0 }\n",
		"net/conn.go", "package net\n\ntype StoreConn interface { Close() error }\n\nfunc StoreDial() {}\n",
		"app/model.py", "class StoreModel:\n    def store_save(self):\n        pass\n",
		"README.md", "# Store notes\n",
	})
	defer teardown(&e)
	app := &e.app
	testing.expect(t, open_path(app, "README.md"))
	app.mode = .Normal
	before := app.view

	// Typed before the index is built: the results that arrive are filtered too.
	handle_event(app, Key.Project_Types)
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	testing.expect(t, app.psym.types)
	type(app, "store")
	testing.expect(t, until(&e, psym_idle))
	types := rows(app)
	for want in ([]string{"struct Store src/store.rs:1", "enum StoreMode src/store.rs:7", "trait StoreLike src/store.rs:9", "type StoreId src/store.rs:11", "iface StoreConn net/conn.go:3", "class StoreModel app/model.py:1"}) {
		testing.expectf(t, strings.contains(types, want), "Go to type has no %q in:\n%s", want, types)
	}
	testing.expectf(t, only_types(app), "Go to type lists other kinds:\n%s", types)
	testing.expect_value(t, psym_match_count(app), 6)
	testing.expect_value(t, app.psym.type_count, 6)
	testing.expect(t, app.psym.entries > app.psym.type_count)

	// A longer query filters the type matches; the other list keeps the query.
	type(app, "m")
	narrow := rows(app)
	testing.expect(t, psym_match_count(app) == 2 && strings.contains(narrow, "enum StoreMode") && strings.contains(narrow, "class StoreModel"))
	handle_event(app, Key.Backspace)
	handle_event(app, Key.Project_Symbols) // Cmd-Option-O, Cmd-Shift-R
	testing.expect(t, !app.psym.types && app.mode == .Project_Symbols)
	testing.expect_value(t, string(app.psym.query[:]), "store")
	all := rows(app)
	testing.expect(t, strings.contains(all, "fn store_count") && strings.contains(all, "impl Store") && strings.contains(all, "struct Store src"))
	testing.expect(t, psym_match_count(app) > 6)
	handle_event(app, Key.Project_Types)
	testing.expect(t, app.psym.types)
	testing.expect_value(t, rows(app), types)

	// Esc: back to the reader as it was (the preview showed other files).
	handle_event(app, Key.Down)
	testing.expect(t, app.preview.shown && app.doc.path != "README.md")
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "README.md")
	testing.expect(t, app.view == before)

	// gS after Go to type: all symbols.
	type(app, "gS")
	testing.expect(t, app.mode == .Project_Symbols && !app.psym.types)
	testing.expect(t, strings.contains(rows(app), "fn store_count"))
	handle_event(app, Key.Escape)

	// Enter opens the type at its name; Ctrl-O comes back.
	handle_event(app, Key.Project_Types)
	clear_query(app)
	type(app, "storeconn")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "net/conn.go")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 2)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "README.md")
}
