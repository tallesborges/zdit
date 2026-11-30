package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-review-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	state, out, errout, perr := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return false
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 30
	set_viewport(&e.app, 20, 100, 20)
	start := time.tick_now()
	for !(e.app.files_done && e.app.watch_started) && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&e.app)
		time.sleep(time.Millisecond)
	}
	return true
}

@(private = "file")
free_env :: proc(e: ^Env) {
	if len(e.app.root) > 0 {
		app_destroy(&e.app)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// Ticks until no review motion waits (or 10 s pass).
@(private = "file")
settle :: proc(t: ^testing.T, e: ^Env, loc := #caller_location) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&e.app)
		if e.app.review.pending == .None && e.app.review.job == nil && e.app.changes.job == nil {
			return
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, false, "a review motion did not finish in 10 s", loc = loc)
}

@(private = "file")
line_text :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return fmt.tprintf("%d:%s", l + 1, string(d.text[app.view.cursor:line_end(d, l)]))
}

@(private = "file")
GIT_INIT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
`

// ]c [c walk the Git hunks of the open file: unstaged and staged (in working-tree
// lines), wrapping, centered, marked; each a jump. The sidebar stays hidden and git
// is read in the background, once, then kept fresh; nothing writes the index.
@(test)
test_review_hunks :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
i=1; while [ $i -le 60 ]; do echo "line $i"; i=$((i+1)); done > a.txt
printf 'x\n' > other.txt
git add -A && git commit -q -m base
sed 's/^line 10$/STAGED 10/' a.txt > .t && cat .t > a.txt && rm .t
git add a.txt
awk 'NR==30{print "UNSTAGED 30"; next} NR==50{next} {print}' a.txt > .t && cat .t > a.txt && rm .t
printf 'y\n' > other.txt
sleep 1.1
touch a.txt
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	index := func_out(e.dir, "shasum .git/index")
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	before := app.view

	keys(app, "]c")
	testing.expect_value(t, app.message, "]c: reading the Git changes…")
	testing.expect(t, app.review.pending == .Hunk_Next)
	settle(t, &e)
	testing.expect(t, !app.changes.shown) // the sidebar stays hidden
	testing.expect_value(t, line_text(app), "10:STAGED 10")
	testing.expect_value(t, app.message, "]c: hunk 1/3, line 10, staged, +1 −1")
	first, last, removed, marked := change_mark_for(app, app.doc)
	testing.expect(t, marked && first == 9 && last == 9 && !removed)
	refreshes := app.changes.refreshes

	keys(app, "]c")
	testing.expect_value(t, line_text(app), "30:UNSTAGED 30")
	keys(app, "]c")
	// A removal: on the line before it, marked as removed.
	testing.expect_value(t, line_text(app), "49:line 49")
	testing.expect_value(t, app.message, "]c: hunk 3/3, line 49, unstaged, 1 line removed")
	_, _, removed, marked = change_mark_for(app, app.doc)
	testing.expect(t, marked && removed)
	keys(app, "]c")
	testing.expect_value(t, line_text(app), "10:STAGED 10")
	testing.expect(t, strings.has_suffix(app.message, ", wrapped"))
	keys(app, "[c")
	testing.expect_value(t, line_text(app), "49:line 49")
	testing.expect(t, strings.has_suffix(app.message, ", wrapped"))
	keys(app, "[c")
	testing.expect_value(t, line_text(app), "30:UNSTAGED 30")
	testing.expect_value(t, app.changes.refreshes, refreshes) // no git per motion

	// Each was a jump: Ctrl-O walks back to where it started.
	for _ in 0 ..< 6 {
		handle_event(app, Key.Ctrl_O)
	}
	testing.expect_value(t, app.view, before)

	// An edit on disk: the hidden data refreshes by itself; the next ]c sees it.
	put(e.dir, "a.txt", strings.concatenate({"top\n", string(app.doc.text)}, context.temp_allocator))
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 && !strings.has_prefix(string(app.doc.text), "top") {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	settle(t, &e)
	testing.expect(t, app.changes.refreshes > refreshes)
	app.view.cursor = 0
	keys(app, "]c")
	settle(t, &e)
	testing.expect_value(t, line_text(app), "11:STAGED 10")
	testing.expect_value(t, app.message, "]c: hunk 2/4, line 11, staged, +1 −1")

	// A file without changes, then a clean count.
	put(e.dir, "clean.txt", "c\n")
	testing.expect(t, open_path(app, "other.txt"))
	keys(app, "]c")
	settle(t, &e)
	testing.expect_value(t, line_text(app), "1:y")

	// Read-only: the index is the same.
	testing.expect_value(t, func_out(e.dir, "shasum .git/index"), index)
}

@(private = "file")
func_out :: proc(dir, script: string) -> string {
	_, out, _, _ := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return string(out)
}

@(private = "file")
put :: proc(dir, rel, data: string) {
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, rel), data)
}

// ]c [c in the tree: the changed files in tree order (folders first), revealed and
// selected, with their status; the tree shows status letters once Git is read.
@(test)
test_review_tree_files :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
mkdir -p src/core docs
for f in src/core/a.rs src/core/b.rs src/main.rs docs/x.md top.txt; do printf 'one\n' > $f; done
git add -A && git commit -q -m base
printf 'two\n' >> src/core/b.rs
printf 'two\n' >> top.txt
git add top.txt
printf 'new\n' > docs/new.md
git rm -q src/main.rs
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	testing.expect_value(t, app.mode, Mode.Tree)
	_, _, shown := change_status_of(app, "src/core/b.rs")
	testing.expect(t, !shown) // no Git read yet

	keys(app, "]c")
	settle(t, &e)
	testing.expect_value(t, tree_selected_path(&app.tree), "docs/new.md")
	testing.expect_value(t, app.message, "]c: changed file 1/3: docs/new.md (untracked, untracked file)")
	keys(app, "]c")
	testing.expect_value(t, tree_selected_path(&app.tree), "src/core/b.rs")
	testing.expect_value(t, app.message, "]c: changed file 2/3: src/core/b.rs (modified, unstaged, +1 −0)")
	keys(app, "]c")
	testing.expect_value(t, tree_selected_path(&app.tree), "top.txt")
	keys(app, "]c")
	testing.expect_value(t, tree_selected_path(&app.tree), "docs/new.md")
	testing.expect(t, strings.has_suffix(app.message, ", wrapped"))
	keys(app, "[c")
	testing.expect_value(t, tree_selected_path(&app.tree), "top.txt")
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect(t, !app.changes.shown)

	// Status for the tree rows, also with the sidebar hidden, after ]c.
	status, sections, ok := change_status_of(app, "src/core/b.rs")
	testing.expect(t, ok && status == .Modified && sections == {.Unstaged})
	status, sections, ok = change_status_of(app, "top.txt")
	testing.expect(t, ok && sections == {.Staged})
	_, _, ok = change_status_of(app, "src/core/a.rs")
	testing.expect(t, !ok)

	// Enter opens it; ]c in the reader then walks its hunks.
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "top.txt")
	keys(app, "]c")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
}

// ]m [m ]M [M and ]] [[ ][ []: starts and ends from the symbol ranges; each a jump.
@(test)
test_review_functions :: proc(t: ^testing.T) {
	e: Env
	src := `use std::fmt;

struct Point {
    x: i32,
}

impl Point {
    fn new() -> Self {
        Point { x: 0 }
    }

    fn get(&self) -> i32 {
        self.x
    }
}

fn main() {
    let p = Point::new();
}
`
	defer free_env(&e)
	if !make_env(t, &e, "true") {
		return
	}
	put(e.dir, "lib.rs", src)
	put(e.dir, "notes.md", "# One\n\ntext\n\n## Two\n\nmore\n\n# Three\n\nend\n")
	put(e.dir, "plain.txt", "x\n")
	app := &e.app
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 && !(app.snap != nil && "notes.md" in app.snap.index_of) {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, open_path(app, "lib.rs"))
	app.mode = .Normal
	before := app.view

	keys(app, "]m")
	testing.expect_value(t, app.message, "]m: reading the file…")
	settle(t, &e)
	testing.expect_value(t, line_text(app), "8:fn new() -> Self {")
	testing.expect_value(t, app.message, "]m: new, line 8 (1/3)")
	testing.expect_value(t, app.review.parses, 1)
	keys(app, "]m")
	testing.expect_value(t, line_text(app), "12:fn get(&self) -> i32 {")
	keys(app, "]M")
	testing.expect_value(t, line_text(app), "14:}") // the end of get
	keys(app, "[m")
	testing.expect_value(t, line_text(app), "12:fn get(&self) -> i32 {") // the start of get
	keys(app, "[M")
	testing.expect_value(t, line_text(app), "10:}") // the end of new
	keys(app, "]m")
	keys(app, "]m")
	testing.expect_value(t, line_text(app), "17:fn main() {")
	keys(app, "]m")
	testing.expect_value(t, app.message, "]m: no function below")
	testing.expect_value(t, line_text(app), "17:fn main() {")

	// Sections: top-level declarations (struct, impl, fn).
	app.view.cursor = 0
	keys(app, "]]")
	testing.expect_value(t, line_text(app), "3:struct Point {")
	keys(app, "]]")
	testing.expect_value(t, line_text(app), "7:impl Point {")
	keys(app, "][")
	testing.expect_value(t, line_text(app), "15:}") // the end of the impl
	keys(app, "[]")
	testing.expect_value(t, line_text(app), "5:}") // the end of the struct
	keys(app, "[[")
	testing.expect_value(t, line_text(app), "3:struct Point {")
	keys(app, "[[")
	testing.expect_value(t, app.message, "[[: no section above")
	testing.expect_value(t, app.review.parses, 1) // one parse for the same text

	// Jumps: Ctrl-O walks back to the start.
	for _ in 0 ..< 12 {
		handle_event(app, Key.Ctrl_O)
	}
	testing.expect_value(t, app.view, before)

	// Markdown: headings are the sections; a section ends before the next heading of
	// the same or a higher level.
	testing.expect(t, open_path(app, "notes.md"))
	keys(app, "]]")
	settle(t, &e)
	testing.expect_value(t, line_text(app), "5:## Two")
	keys(app, "][")
	testing.expect_value(t, line_text(app), "7:e") // the last character of "more"
	keys(app, "]m")
	testing.expect_value(t, app.message, "]m: no functions in this file")

	// A file type without symbols.
	testing.expect(t, open_path(app, "plain.txt"))
	keys(app, "]m")
	testing.expect_value(t, app.message, "]m: no functions or sections for this file type")
}

// The [ ] prefix: cancelled by Esc and other keys; not read in pickers or the / input;
// ]b [b ]B [B follow the tab order; gO, Space s, Space S open the symbol lists; gg, g /
// and the other g keys still work.
@(test)
test_review_keys :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, "printf 'fn a() {}\\nfn b() {}\\n' > a.rs; printf 'b\\n' > b.txt; printf 'c\\n' > c.txt; printf 'x\\n' > 'x[1].txt'") {
		return
	}
	app := &e.app
	testing.expect(t, open_path(app, "a.rs"))
	testing.expect(t, open_path(app, "b.txt"))
	testing.expect(t, open_path(app, "c.txt"))
	app.mode = .Normal

	// Tabs: a.rs b.txt c.txt (c.txt shown).
	keys(app, "[b")
	testing.expect_value(t, app.doc.path, "b.txt")
	keys(app, "[B")
	testing.expect_value(t, app.doc.path, "a.rs")
	keys(app, "]B")
	testing.expect_value(t, app.doc.path, "c.txt")
	keys(app, "]b") // wraps
	testing.expect_value(t, app.doc.path, "a.rs")
	jumps := len(app.jumps)
	keys(app, "]b")
	testing.expect_value(t, len(app.jumps), jumps) // tab order, not jumps
	testing.expect_value(t, app.doc.path, "b.txt")

	// Cancelled: Esc, an unknown key, a global shortcut.
	keys(app, "]")
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.pending_bracket, u8(0))
	keys(app, "j")
	testing.expect_value(t, app.doc.path, "b.txt")
	keys(app, "]x")
	testing.expect_value(t, app.message, "]x: not a motion")
	keys(app, "]")
	handle_event(app, Key.Next_Tab)
	testing.expect_value(t, app.pending_bracket, u8(0))
	testing.expect_value(t, app.doc.path, "c.txt")

	// Pickers and the / input take [ and ] as text.
	handle_event(app, Key.Files)
	keys(app, "x[1]")
	testing.expect_value(t, string(app.picker.query[:]), "x[1]")
	testing.expect_value(t, app.pending_bracket, u8(0))
	handle_event(app, Key.Escape)
	keys(app, "/[a]")
	testing.expect_value(t, string(app.search_input[:]), "[a]")
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)

	// gO, gS: the symbol lists (Space s and Space S are not symbol keys); gg still goes
	// to the top.
	testing.expect(t, open_path(app, "a.rs"))
	keys(app, "j")
	keys(app, "gO")
	testing.expect_value(t, app.mode, Mode.Symbols)
	handle_event(app, Key.Escape)
	keys(app, "gS")
	testing.expect_value(t, app.mode, Mode.Project_Symbols)
	handle_event(app, Key.Escape)
	keys(app, " s")
	testing.expect_value(t, app.mode, Mode.Normal)
	handle_event(app, Key.Escape)
	keys(app, "gg")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 0)
	keys(app, "g/")
	testing.expect_value(t, app.mode, Mode.Grep)
	handle_event(app, Key.Escape)

	// A waiting motion is dropped when the cursor moves first.
	keys(app, "]m")
	testing.expect(t, app.review.pending != .None)
	keys(app, "j")
	settle(t, &e)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	testing.expect_value(t, app.review.pending, Review_Motion.None)

	// The tree: [ ] work there too; Space s with no file opens nothing.
	app.mode = .Tree
	keys(app, "]b")
	testing.expect_value(t, app.mode, Mode.Tree)
	keys(app, "]m")
	testing.expect_value(t, app.message, "]m: not a motion in the tree")
}

// Ticks until `pred` holds (at most 10 s, a bound for a hang).
@(private = "file")
tick_until :: proc(t: ^testing.T, e: ^Env, pred: proc(app: ^App) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(&e.app)
		if e.app.changes.job == nil && pred(&e.app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return testing.expect(t, false, "condition not reached in 10 s", loc = loc)
}

// The hunk marker follows Git, not only the file: after an outside commit that leaves the
// working file as it is, the marker of a hunk that is gone goes away with the next Git
// read, while a hunk that is still there keeps it. A different hunk at the same lines is
// not the marked one. A failed read keeps it. With the inline diff on, both go.
@(test)
test_hunk_mark_follows_git :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
i=1; while [ $i -le 40 ]; do echo "line $i"; i=$((i+1)); done > a.txt
git add -A && git commit -q -m base
sed -e 's/^line 10$/EDIT 10/' -e 's/^line 30$/EDIT 30/' a.txt > .t && cat .t > a.txt && rm .t
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	keys(app, "]c")
	settle(t, &e)
	testing.expect_value(t, line_text(app), "10:EDIT 10")
	first, last, _, marked := change_mark_for(app, app.doc)
	testing.expect(t, marked && first == 9 && last == 9)
	doc := app.doc

	// A failed read says nothing about the hunk: the marker stays.
	r := app.changes.result
	r.error = "git failed"
	change_mark_reconcile(app)
	r.error = ""
	_, _, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, marked)

	// Outside: commit only the change at line 30 (index from a blob, no work-tree write).
	// The hunk at line 10 is the same hunk: the marker stays on it.
	commit_30 := `set -e
git show HEAD:a.txt | sed 's/^line 30$/EDIT 30/' > ../idx.txt
git update-index --cacheinfo 100644,$(git hash-object -w ../idx.txt),a.txt
git commit -q -m thirty
rm ../idx.txt`
	sh_ok(t, e.dir, commit_30)
	testing.expect(t, tick_until(t, &e, proc(app: ^App) -> bool {return len(review_hunks(app, "a.txt")) == 1}))
	first, last, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, marked && first == 9 && last == 9)
	testing.expect(t, app.doc == doc && string(app.doc.text[:]) == func_out(e.dir, "cat a.txt"))

	// Outside: the index's line 10 becomes another text. An unstaged hunk is still at
	// line 10, but it is not the marked one (its diff differs): the marker goes.
	other_10 := `set -e
git show HEAD:a.txt | sed 's/^line 10$/OTHER 10/' > ../idx.txt
git update-index --cacheinfo 100644,$(git hash-object -w ../idx.txt),a.txt
rm ../idx.txt`
	sh_ok(t, e.dir, other_10)
	testing.expect(t, tick_until(t, &e, proc(app: ^App) -> bool {
		hs := review_hunks(app, "a.txt")
		return len(hs) == 1 && hs[0].sections == {.Staged, .Unstaged}
	}))
	_, _, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, !marked)

	// ]c again marks the stop (staged and unstaged); d o shows it. Outside: commit all.
	// The file is the same, the sidebar shows no changes, and no marker or inline diff
	// stays.
	keys(app, "]c")
	settle(t, &e)
	_, _, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, marked && app.changes.mark.n_keys == 2)
	keys(app, "do")
	settle(t, &e)
	testing.expect(t, inline_on_here(app))
	handle_event(app, Key.Changes) // the sidebar, then the code gets the keyboard back
	testing.expect(t, tick_until(t, &e, proc(app: ^App) -> bool {return app.changes.result != nil}))
	handle_event(app, Key.Escape)
	testing.expect(t, app.changes.shown && app.mode == .Normal)
	sh_ok(t, e.dir, "git add a.txt && git commit -q -m all")
	testing.expect(t, tick_until(t, &e, proc(app: ^App) -> bool {
		r := app.changes.result
		return r != nil && len(r.files) == 0
	}))
	testing.expect_value(t, len(app.changes.rows), 0)
	testing.expect(t, app.doc == doc)
	_, _, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, !marked)
	testing.expect(t, !app.inline.on)
}

@(private = "file")
sh_ok :: proc(t: ^testing.T, dir, script: string) -> bool {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	ok := err == nil && state.exit_code == 0
	testing.expectf(t, ok, "shell failed: %s\n%s%s", script, string(out), string(errout))
	return ok
}
