package navcore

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
make_env :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-nav-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		put(e, files[i], files[i + 1])
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 20, 100, 30)
	start := time.tick_now()
	for !(e.app.files_done && e.app.watch_started) && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&e.app)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
free_env :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
put :: proc(e: ^Env, rel, data: string) {
	if i := strings.last_index_byte(rel, '/'); i >= 0 {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", e.dir, rel[:i]))
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", e.dir, rel), data)
}

// Puts the cursor on the `n`th (1-based) occurrence of `word` in the open file.
@(private = "file")
cursor_on :: proc(app: ^App, word: string, n := 1) {
	text := string(app.doc.text)
	off := -1
	for _ in 0 ..< n {
		i := strings.index(text[off + 1:], word)
		assert(i >= 0, word)
		off += 1 + i
	}
	app.view.cursor = off
	app.view.want_col = visual_col(app.doc, off)
	ensure_visible(app, false)
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// Ticks until no gd / gr request waits (or 5 s pass).
@(private = "file")
settle :: proc(t: ^testing.T, e: ^Env, loc := #caller_location) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 20 { // debug builds, parallel tests
		app_tick(&e.app)
		if !e.app.nav.pending && e.app.nav.job == nil {
			return
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, false, "gd / gr did not finish in 20 s", loc = loc)
}

@(private = "file")
at :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return fmt.tprintf("%d:%s", l + 1, string(d.text[app.view.cursor:line_end(d, l)]))
}

@(private = "file")
loc_lines :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for l, i in app.nav.locs {
		fmt.sbprintf(&b, "%s%s %d %s\n", ">" if i == app.nav.sel else " ", l.tag, l.line + 1, l.label[l.name_start:l.name_end])
	}
	return strings.to_string(b)
}

@(private = "file")
RUST :: `struct Point { x: i32, y: i32 }

fn make(x: i32) -> Point {
    Point { x, y: 0 }
}

fn main() {
    let p = make(1);
    let total = p.x + p.y;
    println!("{}", total);
    {
        let total = 2;
        println!("{}", total);
    }
    let q = make(total);
}

mod a { pub fn run() {} }
mod b { pub fn run() {} }
fn call() { run(); }
`

@(test)
test_gd_gr_rust :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {"src/lib.rs", RUST, "notes.md", "# Notes\n", "big.rs", ""})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Normal

	// gd on a call: the first request waits for the parse, then jumps.
	cursor_on(app, "make(1)")
	before := app.view
	keys(app, "gd")
	testing.expect(t, app.nav.pending)
	testing.expect_value(t, app.message, "gd: reading names…")
	settle(t, &e)
	testing.expect_value(t, at(app), "3:make(x: i32) -> Point {")
	testing.expect_value(t, app.message, "gd: fn make, line 3")
	testing.expect_value(t, app.nav.parses, 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, before)
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, at(app), "3:make(x: i32) -> Point {")
	handle_event(app, Key.Ctrl_O)

	// Same text: immediate, no new parse. A field through p.x; a shadowing local.
	cursor_on(app, "p.x")
	app.view.cursor += 2
	keys(app, "gd")
	testing.expect(t, !app.nav.pending)
	testing.expect_value(t, at(app), "1:x: i32, y: i32 }")
	cursor_on(app, "total", 4) // println!("{}", total) in the inner block
	keys(app, "gd")
	testing.expect_value(t, at(app), "12:total = 2;")
	cursor_on(app, "total", 5) // make(total), after the block
	keys(app, "gd")
	testing.expect_value(t, at(app), "9:total = p.x + p.y;")
	testing.expect_value(t, app.nav.parses, 1)

	// Two declarations of run: a list; Enter jumps to the selected one, Ctrl-O back.
	cursor_on(app, "run();")
	before = app.view
	keys(app, "gd")
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, app.nav.title, "gd: 2 declarations of run")
	testing.expect_value(t, loc_lines(app), ">fn 18 run\n fn 19 run\n")
	handle_event(app, Key.Down)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, at(app), "19:run() {} }")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, before)
	// gd, then gr from there, Enter on a use: Ctrl-O twice is back where gd started.
	cursor_on(app, "total", 5)
	start_view := app.view
	keys(app, "gd") // 9: let total
	keys(app, "gr")
	testing.expect_value(t, app.mode, Mode.Locations)
	handle_event(app, Key.Down)
	handle_event(app, Key.Enter)
	testing.expect_value(t, at(app), "15:total);")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, at(app), "9:total = p.x + p.y;")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, start_view)
	cursor_on(app, "run();")
	// Esc closes the list without moving.
	keys(app, "gd")
	handle_event(app, Key.Down)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view, before)

	// gr on the outer total: its uses only (not the inner block's), starting after the
	// cursor; the declaration is not listed.
	cursor_on(app, "total", 1)
	keys(app, "gr")
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, app.nav.title, "gr: 2 uses of total in its scope")
	testing.expect_value(t, loc_lines(app), ">use 10 total\n use 15 total\n")
	handle_event(app, Key.Escape)
	// gr with one use: a jump. gr on a name with no uses: a message.
	cursor_on(app, "fn call")
	app.view.cursor += 3
	keys(app, "gr")
	testing.expect_value(t, app.message, "gr: no uses of call in this file")
	cursor_on(app, "make(total)") // the last use: the list wraps to the first
	keys(app, "gr")
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, loc_lines(app), ">use 8 make\n use 15 make\n")
	handle_event(app, Key.Escape)

	// Not found, on a declaration, no name.
	cursor_on(app, "println")
	keys(app, "gd")
	testing.expect_value(t, app.message, "gd: no declaration of println in this file")
	cursor_on(app, "fn main")
	app.view.cursor += 3
	keys(app, "gd")
	testing.expect_value(t, app.message, "gd: this is the declaration of main (gr lists its uses)")
	cursor_on(app, "}\n\nfn main")
	keys(app, "gd")
	testing.expect_value(t, app.message, "gd: no name under the cursor")

	// gg and g / are unchanged.
	keys(app, "gg")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 0)
	keys(app, "g/")
	testing.expect_value(t, app.mode, Mode.Grep)
	handle_event(app, Key.Escape)

	// Other file types and empty files.
	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	keys(app, "gd")
	testing.expect_value(t, app.message, "gd: no names for this file type (Rust, Go, Odin, Bash, Swift, Kotlin, and TypeScript have them)")
	testing.expect(t, open_path(app, "big.rs"))
	keys(app, "gr")
	settle(t, &e)
	testing.expect_value(t, app.message, "gr: no name under the cursor")
}

// A list is for one text: an edit on disk closes it, and the next gd reads the new text.
@(test)
test_gd_after_external_edit :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {"src/lib.rs", RUST})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Normal
	cursor_on(app, "run();")
	keys(app, "gd")
	settle(t, &e)
	testing.expect_value(t, app.mode, Mode.Locations)

	put(&e, "src/lib.rs", strings.concatenate({"fn run() {}\n", RUST}, context.temp_allocator))
	start := time.tick_now()
	for app.mode == .Locations && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.message, "the file changed: the list closed")
	testing.expect(t, strings.has_prefix(string(app.doc.text), "fn run() {}"))

	cursor_on(app, "run();")
	keys(app, "gd")
	testing.expect(t, app.nav.pending) // the cached index is for the old text
	settle(t, &e)
	testing.expect_value(t, app.nav.parses, 2)
	testing.expect_value(t, app.nav.title, "gd: 3 declarations of run")
	testing.expect_value(t, loc_lines(app), ">fn 1 run\n fn 19 run\n fn 20 run\n")
	handle_event(app, Key.Enter)
	testing.expect_value(t, at(app), "1:run() {}")
}

// A request whose cursor moved before the parse ended is dropped, not run elsewhere.
@(test)
test_gd_pending_dropped :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "package p\n\nfunc target() {}\n\n")
	for i in 0 ..< 3000 {
		fmt.sbprintf(&b, "func f%d() {{ target() }}\n", i)
	}
	e: Env
	make_env(t, &e, {"big.go", strings.to_string(b), "a.sh", "#!/bin/sh\nhi() { echo \"$1\"; }\nhi there\n"})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "big.go"))
	app.mode = .Normal
	cursor_on(app, "target()", 2)
	keys(app, "gd")
	testing.expect(t, app.nav.pending)
	handle_event(app, 'j') // moves before the (slow) parse ends
	settle(t, &e)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 5) // only the j
	keys(app, "gd")
	testing.expect_value(t, at(app), "3:target() {}")
	cursor_on(app, "target()", 2)
	keys(app, "gr")
	testing.expect_value(t, app.nav.title, "gr: 3000 uses of target")
	testing.expect_value(t, app.nav.sel, 1) // the first use after the cursor
	handle_event(app, Key.Escape)
	fmt.printfln("gd: %d names in big.go (%d KB), parsed in %.1f ms", len(app.nav.result.idx.names), len(app.doc.text) / 1024, app.nav.result.took_ms)

	// Bash: a function call.
	testing.expect(t, open_path(app, "a.sh"))
	cursor_on(app, "hi there")
	keys(app, "gd")
	settle(t, &e)
	testing.expect_value(t, at(app), "2:hi() { echo \"$1\"; }")
	testing.expect(t, syntax.navigation_supported(.Bash))
}

// Keys and focus around gd / gr: a g before a global shortcut does not prefix the next
// key; a list opened when the first parse ends takes the focus from a selection; a
// request is dropped when its file changes; Bash scripts without an extension work.
@(test)
test_gd_keys_and_focus :: proc(t: ^testing.T) {
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, "package p\n\nfunc run() {}\n\nfunc run2() {}\n\n")
	for i in 0 ..< 3000 {
		fmt.sbprintf(&big, "func f%d() {{ run() }}\n", i)
	}
	e: Env
	make_env(t, &e, {"src/lib.rs", RUST, "big.go", strings.to_string(big), "bin/tool", "#!/usr/bin/env bash\nhi() { :; }\nhi\n"})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "big.go"))
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Normal

	// g, then a tab switch, then d: no gd in the other tab.
	handle_event(app, 'g')
	handle_event(app, Key.Prev_Tab)
	testing.expect_value(t, app.doc.path, "big.go")
	handle_event(app, 'd')
	testing.expect(t, !app.nav.pending)
	testing.expect_value(t, app.message, "")
	handle_event(app, Key.Next_Tab)
	testing.expect_value(t, app.doc.path, "src/lib.rs")

	// A selection, then gd with two answers before the first parse ends: the list
	// opens on the next ticks and ends the selection; Esc then leaves no selection.
	cursor_on(app, "run();")
	handle_event(app, 'v')
	testing.expect(t, app.visual.kind != .None)
	keys(app, "gd")
	testing.expect(t, app.nav.pending)
	settle(t, &e)
	testing.expect_value(t, app.mode, Mode.Locations)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)

	// A request on a big file that changes before its parse ends: dropped, with a note.
	handle_event(app, Key.Prev_Tab)
	cursor_on(app, "run()", 3)
	keys(app, "gd")
	testing.expect(t, app.nav.pending)
	put(&e, "big.go", strings.concatenate({"// edited\n", strings.to_string(big)}, context.temp_allocator))
	start := time.tick_now()
	for !strings.has_prefix(string(app.doc.text), "// edited") && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, !app.nav.pending)
	testing.expect_value(t, app.message, "gd: the file changed; press it again")
	settle(t, &e)
	testing.expect_value(t, app.mode, Mode.Normal)
	// Pressed again: it reads the new text and jumps.
	cursor_on(app, "run()", 3)
	keys(app, "gd")
	settle(t, &e)
	testing.expect_value(t, at(app), "4:run() {}")

	// An extensionless script with a bash #! line.
	testing.expect(t, open_path(app, "bin/tool"))
	cursor_on(app, "hi\n", 1)
	app.view.cursor = strings.last_index(string(app.doc.text), "hi")
	keys(app, "gd")
	settle(t, &e)
	testing.expect_value(t, at(app), "2:hi() { :; }")
}
