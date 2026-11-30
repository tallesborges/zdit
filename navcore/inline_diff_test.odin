package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The inline diff (d o): what it shows for unstaged, staged, overlapping, removed-only,
// and large hunks; how it follows ]c, hides, scrolls, and waits for Git after an edit
// on disk or a change of the index. It never changes the document or the index.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

@(private = "file")
FIXTURE :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
i=1; while [ $i -le 40 ]; do echo "line $i"; i=$((i+1)); done > a.txt
i=1; while [ $i -le 10 ]; do echo "b $i"; i=$((i+1)); done > b.txt
i=1; while [ $i -le 10 ]; do echo "c $i"; i=$((i+1)); done > c.txt
i=1; while [ $i -le 60 ]; do echo "big $i"; i=$((i+1)); done > big.txt
git add -A && git commit -q -m base
sed 's/^line 5$/five staged/' a.txt > .t && cat .t > a.txt
git add a.txt
awk 'NR==10{print "ten new"; print "ten more"; next} NR==20||NR==21{next} {print}' a.txt > .t && cat .t > a.txt
sed 's/^b 3$/three staged/' b.txt > .t && cat .t > b.txt
git add b.txt
sed 's/^three staged$/three worktree/' b.txt > .t && cat .t > b.txt
sed 's/^c 2$/two staged/' c.txt > .t && cat .t > c.txt
git add c.txt
awk 'NR==5{print "small"} NR>=5&&NR<=54{next} {print}' big.txt > .t && cat .t > big.txt
printf 'new\n' > new.txt
rm .t
sleep 1.1
touch a.txt b.txt c.txt big.txt
`

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-inline-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if out, ok := sh(dir, FIXTURE); !testing.expectf(t, ok, "setup failed: %s", out) {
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

// Ticks until no motion waits and no Git read runs (at most 10 s).
@(private = "file")
settle :: proc(t: ^testing.T, app: ^App, loc := #caller_location) {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if app.review.pending == .None && app.changes.job == nil && !app.changes.dirty {
			return
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, false, "did not settle in 10 s", loc = loc)
}

// The blocks as text: "@line kind text" rows and the tinted lines, 1-based.
@(private = "file")
shown :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for blk in inline_blocks(app) {
		fmt.sbprintf(&b, "@%d", blk.at + 1)
		if blk.tint_last >= blk.tint_first {
			fmt.sbprintf(&b, " tint %d-%d", blk.tint_first + 1, blk.tint_last + 1)
		}
		strings.write_byte(&b, '\n')
		for r in blk.rows {
			fmt.sbprintf(&b, "%v %s\n", r.kind, r.text)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
cursor_line :: proc(app: ^App) -> int {
	return line_of(app.doc, app.view.cursor) + 1
}

@(private = "file")
open_at :: proc(t: ^testing.T, app: ^App, path: string, line: int) {
	testing.expect(t, open_path(app, path))
	app.mode = .Normal
	app.view.cursor = line_start(app.doc, line - 1)
	app.view.want_col = 0
	ensure_visible(app, false)
}

@(test)
test_inline_diff :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	app := &e.app
	index, _ := sh(e.dir, "shasum .git/index")
	open_at(t, app, "a.txt", 1)
	text := strings.clone(string(app.doc.text), context.temp_allocator)

	// No change on the line: nothing shown, and the message says where to go.
	keys(app, "do")
	testing.expect_value(t, app.message, "do: reading the Git changes…")
	settle(t, app)
	testing.expect_value(t, app.message, "do: no Git change on this line (3 in this file: ]c goes to the next)")
	testing.expect(t, !app.inline.on)

	// A staged hunk of a file that also has unstaged edits: the index side is shown as
	// rows, not as the working tree.
	keys(app, "]c")
	testing.expect_value(t, cursor_line(app), 5)
	view, jumps := app.view, len(app.jumps)
	keys(app, "do")
	testing.expect_value(t, app.message, "do: change 1/3, staged; do or Esc hides it")
	testing.expect_value(t, shown(app), `@5
Header staged: HEAD → index, −1 +1 (the file has unstaged edits)  ·  do: hide, ]c: next
Removed line 5
Added five staged
`)
	testing.expect_value(t, app.view.cursor, view.cursor) // presentation only
	testing.expect_value(t, len(app.jumps), jumps)
	testing.expect_value(t, string(app.doc.text), text)

	// ]c moves it: an unstaged change, the added lines tinted where they are.
	keys(app, "]c")
	testing.expect_value(t, cursor_line(app), 10)
	testing.expect_value(t, shown(app), `@10 tint 10-11
Header unstaged: index → working tree, −1 +2  ·  do: hide, ]c: next
Removed line 10
`)
	// Screen rows: the header and the removed line are above line 10.
	blocks := inline_blocks(app)
	top := app.view.top
	row := inline_row_of(blocks, top, 9)
	testing.expect_value(t, row, 9 - top + 2)
	testing.expect_value(t, reader_line_at(app, row), 9)
	testing.expect_value(t, reader_line_at(app, row - 1), 9) // a diff row: the line below it
	testing.expect_value(t, reader_line_at(app, row - 1, above = true), 8)
	testing.expect_value(t, reader_line_at(app, row + 1), 10)
	testing.expect_value(t, reader_line_at(app, row - 3), 8 if top <= 8 else top)

	// A removal: below the line before it, and on screen with the cursor.
	keys(app, "]c")
	testing.expect_value(t, cursor_line(app), 20)
	testing.expect_value(t, shown(app), `@21
Header unstaged: index → working tree, 2 lines removed  ·  do: hide, ]c: next
Removed line 20
Removed line 21
`)
	blocks = inline_blocks(app)
	testing.expect(t, inline_row_of(blocks, app.view.top, 20) - 1 <= app.rows - 1)

	// zt / zb keep the margins with the rows counted.
	keys(app, "zt")
	testing.expect_value(t, inline_row_of(blocks, app.view.top, 19), 3)
	keys(app, "zb")
	testing.expect_value(t, inline_row_of(blocks, app.view.top, 19), app.rows - 1 - 3)
	keys(app, "zz")

	// Esc hides it; d o shows it again; d o again hides it.
	handle_event(app, Key.Escape)
	testing.expect(t, !app.inline.on)
	testing.expect_value(t, app.message, "inline diff hidden")
	testing.expect_value(t, shown(app), "")
	keys(app, "do")
	testing.expect(t, app.inline.on && len(inline_blocks(app)) == 1)
	keys(app, "do")
	testing.expect(t, !app.inline.on)
	testing.expect_value(t, app.message, "do: inline diff hidden")

	// A staged and an unstaged change on one line: both, unstaged first, each labeled
	// with its sides; the staged one is near, under the unstaged edit.
	open_at(t, app, "b.txt", 3)
	keys(app, "do")
	testing.expect_value(t, app.message, "do: change 1/1, staged and unstaged; do or Esc hides it")
	testing.expect_value(t, shown(app), `@3 tint 3-3
Header unstaged: index → working tree, −1 +1  ·  do: hide, ]c: next
Removed three staged
@3
Header staged: HEAD → index, −1 +1 (near: unstaged edits moved it)
Removed b 3
Added three staged
`)

	// Staged only: the index is the working tree, so the added line is tinted in place.
	// Another file's d o replaces the one shown.
	open_at(t, app, "c.txt", 2)
	keys(app, "do")
	testing.expect_value(t, shown(app), `@2 tint 2-2
Header staged: HEAD → index, −1 +1  ·  do: hide, ]c: next
Removed c 2
`)
	// Too short a window: nothing is shown; it shows again with room.
	set_viewport(app, 6, 100, 20)
	testing.expect_value(t, shown(app), "")
	handle_event(app, Key.Escape)
	keys(app, "do")
	testing.expect_value(t, app.message, "do: the window is too short to show the diff here")
	set_viewport(app, 20, 100, 20)

	// A large hunk: as many rows as fit, then how many are left out.
	open_at(t, app, "big.txt", 5)
	keys(app, "do")
	blocks = inline_blocks(app)
	testing.expect_value(t, len(blocks), 1)
	testing.expect_value(t, len(blocks[0].rows), 20 - 2 * 3 - 2)
	testing.expect_value(t, blocks[0].rows[1].text, "big 5")
	testing.expect_value(t, blocks[0].rows[len(blocks[0].rows) - 1], Inline_Row{.More, "… 40 more removed lines"})
	testing.expect(t, inline_row_of(blocks, app.view.top, 4) <= app.rows - 1)

	// An untracked file has nothing to compare.
	open_at(t, app, "new.txt", 1)
	keys(app, "do")
	testing.expect_value(t, app.message, "do: untracked file: every line is new, nothing to compare")
	testing.expect(t, !inline_on_here(app))

	// Read-only so far: the index is the same.
	after, _ := sh(e.dir, "shasum .git/index")
	testing.expect_value(t, after, index)

	// An edit on disk: nothing is shown until Git is read again, then the change is
	// shown where it moved.
	open_at(t, app, "a.txt", 10)
	keys(app, "do")
	settle(t, app)
	testing.expect(t, len(inline_blocks(app)) == 1)
	old := app.doc
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", e.dir), strings.concatenate({"top\n", string(app.doc.text)}, context.temp_allocator))
	start := time.tick_now()
	for app.doc == old && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, app.doc != old)
	testing.expect_value(t, app.inline.line, 11)
	testing.expect_value(t, shown(app), "") // the Git read is older than the text
	settle(t, app)
	testing.expect_value(t, shown(app), `@11 tint 11-12
Header unstaged: index → working tree, −1 +2  ·  do: hide, ]c: next
Removed line 10
`)

	// Staged from outside: the same place is now a staged change, in place (no
	// unstaged edits are left).
	gen := app.inline.min_gen
	if out, ok := sh(e.dir, "git add a.txt"); !testing.expectf(t, ok, "git add: %s", out) {
		return
	}
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 && !(app.inline.min_gen > gen && app.changes.result_gen >= app.inline.min_gen && app.changes.job == nil) {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, shown(app), `@11 tint 11-12
Header staged: HEAD → index, −1 +2  ·  do: hide, ]c: next
Removed line 10
`)

	// The change goes away: the inline diff hides itself and says so.
	if out, ok := sh(e.dir, "git checkout -q HEAD -- a.txt"); !testing.expectf(t, ok, "git checkout: %s", out) {
		return
	}
	start = time.tick_now()
	for app.inline.on && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, !app.inline.on)
	testing.expect(t, strings.has_prefix(app.message, "do: no Git change at line "), app.message)
}

// The hunk lines are kept with their marks, each hunk's own; a body over the limit
// stops after a whole line.
@(test)
test_inline_diff_bodies :: proc(t: ^testing.T) {
	diff := `diff --git a/x.txt b/x.txt
index 1..2 100644
--- a/x.txt
+++ b/x.txt
@@ -2 +2,2 @@
-old
+new
+more
@@ -9,0 +11 @@
+tail
\ No newline at end of file
diff --git a/y.txt b/y.txt
--- a/y.txt
+++ b/y.txt
@@ -1,2 +0,0 @@
-gone 1
-gone 2
`
	r := new(Changes_Result)
	_ = virtual.arena_init_growing(&r.arena)
	defer changes_result_destroy(r)
	context.allocator = virtual.arena_allocator(&r.arena)
	r.files = make([dynamic]Change_File)
	r.hunks = make([dynamic]Change_Hunk)
	parse_diff(r, .Unstaged, diff)
	testing.expect_value(t, len(r.hunks), 3)
	testing.expect_value(t, r.hunks[0].body, "-old\n+new\n+more\n")
	testing.expect_value(t, r.hunks[1].body, "+tail\n\\ No newline at end of file\n")
	testing.expect_value(t, r.hunks[2].body, "-gone 1\n-gone 2\n")
	testing.expect(t, !r.hunks[0].body_cut && !r.hunks[2].body_cut)
}

@(test)
test_inline_diff_body_limit :: proc(t: ^testing.T) {
	big := strings.builder_make(context.temp_allocator)
	strings.write_string(&big, "diff --git a/z.txt b/z.txt\n--- a/z.txt\n+++ b/z.txt\n@@ -1,9000 +0,0 @@\n")
	for i in 0 ..< 9000 {
		fmt.sbprintf(&big, "-removed line %d\n", i)
	}
	r2 := new(Changes_Result)
	_ = virtual.arena_init_growing(&r2.arena)
	defer changes_result_destroy(r2)
	context.allocator = virtual.arena_allocator(&r2.arena)
	r2.files = make([dynamic]Change_File)
	r2.hunks = make([dynamic]Change_Hunk)
	parse_diff(r2, .Unstaged, strings.to_string(big))
	h := r2.hunks[0]
	testing.expect(t, h.body_cut)
	testing.expect(t, len(h.body) <= MAX_HUNK_BODY && strings.has_suffix(h.body, "\n"))
	testing.expect(t, strings.has_prefix(h.body, "-removed line 0\n"))
}

// Space h p is d o: the same toggle, one row in the hints, Cmd-/, and Cmd-P. Space h
// waits for its key (a pause shows p); Esc, another key, or a focus change ends it. Bare
// h still moves, and typed text keeps Space and h.
@(test)
test_inline_diff_space_h_p :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	app := &e.app
	open_at(t, app, "a.txt", 10)
	keys(app, " hp")
	settle(t, app)
	testing.expect(t, inline_on_here(app), app.message)
	want := shown(app)
	testing.expect(t, len(want) > 0)
	keys(app, " hp")
	testing.expect(t, !app.inline.on)
	testing.expect_value(t, app.message, "do: inline diff hidden")
	keys(app, "do") // the same toggle either way
	testing.expect_value(t, shown(app), want)
	keys(app, " hp")
	testing.expect(t, !app.inline.on)
	keys(app, " hp")
	handle_event(app, Key.Escape)
	testing.expect(t, !app.inline.on)

	// Space h waits; a pause shows one key, p, on the d o row.
	view := app.view
	keys(app, " h")
	testing.expect_value(t, key_pending(app), Key_Prefix.Space_H)
	testing.expect_value(t, app.view, view) // h did not move
	rows := make([dynamic]int, context.temp_allocator)
	key_hint_rows(app, &rows)
	testing.expect_value(t, len(rows), 1)
	testing.expect_value(t, BINDINGS[rows[0]].act, Key_Action.Inline_Diff)
	testing.expect_value(t, binding_after(&BINDINGS[rows[0]], .Space_H), "p")
	testing.expect_value(t, binding_keys(&BINDINGS[rows[0]]), "d o, Space h p")
	// Esc ends it; another key ends it with a message; neither moves or toggles.
	handle_event(app, Key.Escape)
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
	keys(app, " hj")
	testing.expect_value(t, app.message, "Space h j: not a command")
	testing.expect_value(t, app.view, view)
	// A focus change ends it: the p after it is not a chord.
	keys(app, " h")
	handle_event(app, Key.Toggle_Tree)
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
	app.mode = .Normal
	keys(app, "p")
	testing.expect(t, !app.inline.on)
	// The Space overview lists the row once, with both keys.
	keys(app, " ")
	key_hint_rows(app, &rows)
	n := 0
	for i in rows {
		n += 1 if BINDINGS[i].act == .Inline_Diff else 0
	}
	testing.expect_value(t, n, 1)
	handle_event(app, Key.Escape)

	// Bare h moves left.
	app.view.cursor = line_start(app.doc, 9) + 3
	keys(app, "h")
	testing.expect_value(t, app.view.cursor, line_start(app.doc, 9) + 2)
	// In / Space is text, not the Space h prefix. (A letter after it may be a search
	// label, search_labels.odin, when it follows no space in the file.)
	keys(app, "/ ")
	testing.expect_value(t, string(app.search_input[:]), " ")
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
	handle_event(app, Key.Escape)
	testing.expect(t, !app.inline.on && key_pending(app) == .None)
	// In the tree Space h is not a group: h works there as before.
	app.mode = .Tree
	keys(app, " h")
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
	app.mode = .Normal

	// Cmd-/: one row for "preview hunk". Cmd-P: one row with both keys; Enter toggles it.
	keys_open(app)
	for r in "preview hunk" {
		handle_event(app, r)
	}
	n = 0
	for row in app.keys.rows {
		n += 1 if row.binding >= 0 && BINDINGS[row.binding].act == .Inline_Diff else 0
	}
	testing.expect_value(t, n, 1)
	handle_event(app, Key.Escape)
	app.view.cursor = line_start(app.doc, 9)
	handle_event(app, Key.Palette)
	for r in "preview hunk" {
		handle_event(app, r)
	}
	testing.expect(t, app.keys.sel < len(app.keys.rows) && app.keys.rows[app.keys.sel].binding >= 0)
	row := app.keys.rows[app.keys.sel]
	testing.expect_value(t, BINDINGS[row.binding].act, Key_Action.Inline_Diff)
	testing.expect_value(t, palette_keys(app, row), "d o, Space h p")
	handle_event(app, Key.Enter)
	settle(t, app)
	testing.expect(t, inline_on_here(app), app.message)
	testing.expect_value(t, shown(app), want)
}
