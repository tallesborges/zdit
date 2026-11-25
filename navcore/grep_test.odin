package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, files: []string, git := true) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-grep-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		write(e, files[i], files[i + 1])
	}
	if git {
		state, out, errout, _ := os.process_exec({working_dir = dir, command = {"git", "init", "-q"}}, context.allocator)
		delete(out)
		delete(errout)
		_ = state
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 20, 100, 10)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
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
write :: proc(e: ^Env, rel, data: string) {
	if i := strings.last_index_byte(rel, '/'); i >= 0 {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", e.dir, rel[:i]))
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", e.dir, rel), data)
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
erase :: proc(app: ^App, n: int) {
	for _ in 0 ..< n {
		handle_event(app, Key.Backspace)
	}
}

// Ticks until the search for the current query is done.
@(private = "file")
wait_done :: proc(e: ^Env, seconds := 5.0) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		if e.app.grep.done {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
tick_for :: proc(e: ^Env, seconds: f64) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		time.sleep(5 * time.Millisecond)
	}
}

@(test)
test_grep_search_and_jump :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {
		".gitignore", "build/\n",
		"src/a.rs", "fn one() {}\n\n// é needle here\nfn two() {}\n\n\n    let needle = 1;\n",
		"src/b.go", "package b\n// Needle with a capital N is not a match\nvar needle = 2\n",
		"build/out.txt", "needle in an ignored folder\n",
		"notes.md", "plain\n",
	})
	defer free_env(&e)
	app := &e.app
	if !testing.expect(t, len(find_rg(context.temp_allocator)) > 0, "these tests need rg") {
		return
	}
	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	before := app.view

	handle_event(app, Key.Grep)
	testing.expect_value(t, app.mode, Mode.Grep)
	type(app, "needle")
	testing.expect(t, wait_done(&e))
	g := &app.grep
	testing.expect_value(t, g.error, "")
	testing.expect_value(t, len(g.hits), 3)
	testing.expect_value(t, g.files, 2)
	want := []struct {
		path:      string,
		line, col: int,
	}{{"src/a.rs", 3, 7}, {"src/a.rs", 7, 9}, {"src/b.go", 3, 5}}
	for w, i in want {
		if i >= len(g.hits) {
			break
		}
		h := g.hits[i]
		testing.expectf(t, h.path == w.path && h.line == w.line && h.col == w.col, "hit %d: got %s:%d:%d, want %s:%d:%d", i, h.path, h.line, h.col, w.path, w.line, w.col)
	}
	if len(g.hits) > 0 {
		testing.expect_value(t, g.hits[0].text, "// é needle here")
	}

	// Enter opens the second hit at the match.
	handle_event(app, Key.Down)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/a.rs")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 6)
	testing.expect_value(t, string(app.doc.text[app.view.cursor:][:6]), "needle")
	testing.expect_value(t, app.last_search, "needle")

	// The UTF-8 hit: the byte column lands on the match after "é".
	handle_event(app, Key.Grep)
	testing.expect_value(t, app.mode, Mode.Grep)
	testing.expect_value(t, string(g.query[:]), "needle") // kept
	testing.expect_value(t, g.sel, 1)
	handle_event(app, Key.Up)
	handle_event(app, Key.Enter) // same file: still a jump
	testing.expect_value(t, string(app.doc.text[app.view.cursor:][:6]), "needle")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 2)

	// Ctrl-O walks back: line 7 of a.rs, then notes.md exactly as it was.
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 6)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "notes.md")
	testing.expect_value(t, app.view, before)

	// Esc returns to the tree when the search was opened from it.
	app.mode = .Tree
	handle_event(app, Key.Grep)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)

	// Ctrl-P and / are still their own features.
	app.mode = .Normal
	handle_event(app, Key.Ctrl_P)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	handle_event(app, '/')
	testing.expect_value(t, app.mode, Mode.Search)
}

// Fast typing: only the final query's results are shown, never an earlier one's.
@(test)
test_grep_fast_typing :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 3000 {
		fmt.sbprintf(&b, "alpha line %d\n", i)
	}
	strings.write_string(&b, "alpha beta gamma\n")
	e: Env
	make_env(t, &e, {"big.txt", strings.to_string(b), "other.txt", "alpha beta gamma too\n"})
	defer free_env(&e)
	app := &e.app
	handle_event(app, Key.Grep)
	type(app, "alpha")
	testing.expect(t, wait_done(&e))
	testing.expect(t, app.grep.truncated)
	testing.expect_value(t, len(app.grep.hits), MAX_GREP_HITS)
	// Narrow with ticks between keys, as a person types.
	for r in " beta gamma" {
		handle_event(app, r)
		app_tick(app)
		time.sleep(3 * time.Millisecond)
	}
	testing.expect(t, wait_done(&e))
	tick_for(&e, 0.2)
	testing.expect_value(t, len(app.grep.hits), 2)
	for h in app.grep.hits {
		testing.expect(t, strings.contains(h.text, "alpha beta gamma"))
	}
	testing.expect(t, !app.grep.truncated)
	// Backspace back to a broad query, then to nothing.
	erase(app, len(" beta gamma"))
	testing.expect(t, wait_done(&e))
	testing.expect_value(t, len(app.grep.hits), MAX_GREP_HITS)
	erase(app, 5)
	tick_for(&e, 0.1)
	testing.expect_value(t, len(app.grep.hits), 0)
	testing.expect(t, app.grep.done)
	// No matches.
	type(app, "zq9-no-such-text")
	testing.expect(t, wait_done(&e))
	testing.expect_value(t, len(app.grep.hits), 0)
	testing.expect_value(t, app.grep.error, "")
}

// A slow search for an older query must not replace the results of a newer one, even
// when its process cannot be killed in time.
@(test)
test_grep_stale_results :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {"slow.txt", "slow\n", "fast.txt", "fast\n"}, git = false)
	defer free_env(&e)
	app := &e.app
	// A fake rg: "slow" answers after 400 ms and ignores SIGTERM; anything else at once.
	script := fmt.tprintf("%s/fake-rg", e.dir)
	_ = os.write_entire_file(script, `#!/bin/sh
trap '' TERM
for a; do q="$prev"; prev="$a"; done
if [ "$q" = "slow" ]; then sleep 0.4; printf './slow.txt\0001:1:slow\n'; else printf './fast.txt\0001:1:%s\n' "$q"; fi
`)
	_ = os.chmod(script, {.Read_User, .Write_User, .Execute_User})
	grep_set_rg(app, strings.clone(script))
	handle_event(app, Key.Grep)
	type(app, "slow")
	time.sleep(60 * time.Millisecond) // the slow search starts
	erase(app, 4)
	type(app, "fast")
	testing.expect(t, wait_done(&e))
	tick_for(&e, 0.7) // the slow answer arrives meanwhile
	testing.expect_value(t, len(app.grep.hits), 1)
	if len(app.grep.hits) == 1 {
		testing.expect_value(t, app.grep.hits[0].path, "fast.txt")
	}
}

@(test)
test_grep_rg_missing :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {"a.txt", "text\n"}, git = false)
	defer free_env(&e)
	app := &e.app
	grep_set_rg(app, "")
	handle_event(app, Key.Grep)
	testing.expect_value(t, app.mode, Mode.Grep)
	testing.expect_value(t, app.grep.error, GREP_RG_MISSING)
	type(app, "text")
	tick_for(&e, 0.05)
	testing.expect_value(t, app.grep.error, GREP_RG_MISSING)
	testing.expect_value(t, len(app.grep.hits), 0)
	handle_event(app, Key.Enter) // nothing to open
	handle_event(app, Key.Escape)
	testing.expect(t, app.mode != .Grep)
}

@(test)
test_parse_rg_line :: proc(t: ^testing.T) {
	h, ok := parse_rg_line("./dir/a b.rs\x0012:5:  let x: i32 = 1;")
	testing.expect(t, ok)
	testing.expect_value(t, h.path, "dir/a b.rs")
	testing.expect_value(t, h.line, 12)
	testing.expect_value(t, h.col, 5)
	testing.expect_value(t, h.text, "  let x: i32 = 1;")
	delete(h.path)
	delete(h.text)
	_, ok = parse_rg_line("no nul here:1:2:x")
	testing.expect(t, !ok)
	_, ok = parse_rg_line("./a\x00x:2:y")
	testing.expect(t, !ok)

	d := doc_from_bytes(strings.clone("x"), transmute([]u8)strings.clone("ab\nçé needle\n"))
	defer doc_destroy(d)
	testing.expect_value(t, string(d.text[hit_offset(d, 2, 6):][:6]), "needle")
	testing.expect_value(t, hit_offset(d, 99, 99), valid_cursor(d, len(d.text)))
	testing.expect_value(t, hit_offset(d, 2, 2), 3) // inside "ç": back to its start
}

// The generation guard on its own: a batch for an older query is dropped by the
// worker side, and output of another generation is ignored by the UI side.
@(test)
test_grep_generation_guard :: proc(t: ^testing.T) {
	app: App
	defer grep_stop(&app.grep)
	w := &app.grep.w
	w.worker = (^thread.Thread)(uintptr(1)) // pretend the worker runs (no thread is started)
	defer w.worker = nil
	w.want_gen = 2
	batch: [dynamic]Grep_Hit
	defer delete(batch)
	// Hits are heap-allocated, as on the worker thread.
	context.allocator = runtime.heap_allocator()
	h, _ := parse_rg_line("./old.txt\x001:1:old")
	append(&batch, h)
	testing.expect(t, !grep_publish(w, 1, &batch, true, false, ""))
	testing.expect_value(t, len(w.pending), 0)
	testing.expect_value(t, len(batch), 0)

	// Output for generation 2 while the UI already shows generation 3.
	h, _ = parse_rg_line("./two.txt\x001:1:two")
	append(&batch, h)
	testing.expect(t, grep_publish(w, 2, &batch, true, false, ""))
	append(&app.grep.query, "x")
	app.grep.gen = 3
	testing.expect(t, !grep_poll(&app))
	testing.expect_value(t, len(app.grep.hits), 0)
	testing.expect_value(t, len(w.pending), 0)
}
