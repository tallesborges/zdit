package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The diff view (diff_view.odin): the aligned rows for Inline and Split (insertions,
// deletions, uneven replacements, new and deleted files, hidden unchanged lines, bad
// hunks), the hunk parser, and the flow from the Git sidebar: d opens a file's diff at
// the hunk, d s switches the mode and keeps the line, Enter shows hidden lines and opens
// the file, ]c steps, and a change on disk reads the view again.

// The rows as "kind old new" (1-based; - for none; a gap: "gap old new count").
@(private = "file")
rows_text :: proc(rows: []Diff_Row) -> string {
	b := strings.builder_make(context.temp_allocator)
	num :: proc(n: int) -> string {
		return "-" if n < 0 else fmt.tprint(n + 1)
	}
	for r in rows {
		if r.kind == .Gap {
			fmt.sbprintf(&b, "gap %s %s %d\n", num(r.old_line), num(r.new_line), r.count)
			continue
		}
		fmt.sbprintf(&b, "%v %s %s\n", r.kind, num(r.old_line), num(r.new_line))
	}
	return strings.to_string(b)
}

@(private = "file")
align :: proc(t: ^testing.T, old_n, new_n: int, hunks: []Diff_Hunk, mode: Diff_Mode, open: []bool = nil, loc := #caller_location) -> string {
	rows, ok := diff_align(old_n, new_n, hunks, mode, 3, open, context.temp_allocator)
	testing.expect(t, ok, "the hunks do not fit", loc = loc)
	return rows_text(rows[:])
}

@(test)
test_diff_align_inline_and_split :: proc(t: ^testing.T) {
	// 20 lines; line 10 replaced by two lines; line 15 removed.
	hunks := []Diff_Hunk{{10, 1, 10, 2}, {15, 1, 15, 0}}
	inline := align(t, 20, 20, hunks, .Inline)
	testing.expect_value(t, inline, `gap 1 1 6
Context 7 7
Context 8 8
Context 9 9
Removed 10 -
Added - 10
Added - 11
Context 11 12
Context 12 13
Context 13 14
Context 14 15
Removed 15 -
Context 16 16
Context 17 17
Context 18 18
gap 19 19 2
`)
	split := align(t, 20, 20, hunks, .Split)
	testing.expect_value(t, split, `gap 1 1 6
Context 7 7
Context 8 8
Context 9 9
Changed 10 10
Added - 11
Context 11 12
Context 12 13
Context 13 14
Context 14 15
Removed 15 -
Context 16 16
Context 17 17
Context 18 18
gap 19 19 2
`)
	// Every old and new line is on exactly one row (a gap counts its lines), in order.
	for mode in Diff_Mode {
		rows, _ := diff_align(20, 20, hunks, mode, 3, nil, context.temp_allocator)
		next_old, next_new := 0, 0
		for r in rows {
			if r.kind == .Gap {
				testing.expect_value(t, r.old_line, next_old)
				testing.expect_value(t, r.new_line, next_new)
				next_old += r.count
				next_new += r.count
				continue
			}
			if r.old_line >= 0 {
				testing.expect_value(t, r.old_line, next_old)
				next_old += 1
			}
			if r.new_line >= 0 {
				testing.expect_value(t, r.new_line, next_new)
				next_new += 1
			}
		}
		testing.expect_value(t, next_old, 20)
		testing.expect_value(t, next_new, 20)
	}
	// An open gap shows its lines.
	open := []bool{true, false, false}
	testing.expect(t, strings.has_prefix(align(t, 20, 20, hunks, .Split, open), "Context 1 1\nContext 2 2\n"))
}

@(test)
test_diff_align_edges :: proc(t: ^testing.T) {
	// A new file and a deleted one.
	testing.expect_value(t, align(t, 0, 2, {{0, 0, 1, 2}}, .Split), "Added - 1\nAdded - 2\n")
	testing.expect_value(t, align(t, 2, 0, {{1, 2, 0, 0}}, .Inline), "Removed 1 -\nRemoved 2 -\n")
	// An insertion at the top and a removal at the end.
	testing.expect_value(t, align(t, 3, 4, {{0, 0, 1, 1}}, .Inline), "Added - 1\nContext 1 2\nContext 2 3\nContext 3 4\n")
	testing.expect_value(t, align(t, 3, 2, {{3, 1, 2, 0}}, .Split), "Context 1 1\nContext 2 2\nRemoved 3 -\n")
	// Three removed lines replaced by one: the extra old lines face empty space.
	testing.expect_value(t, align(t, 3, 1, {{1, 3, 1, 1}}, .Split), "Changed 1 1\nRemoved 2 -\nRemoved 3 -\n")
	// One hidden line is shown, not a gap; no hunks: all unchanged lines are one gap.
	testing.expect_value(t, align(t, 4, 4, {{4, 1, 4, 1}}, .Inline), "Context 1 1\nContext 2 2\nContext 3 3\nRemoved 4 -\nAdded - 4\n")
	testing.expect_value(t, align(t, 9, 9, nil, .Split), "gap 1 1 9\n")
	testing.expect_value(t, align(t, 0, 0, nil, .Inline), "")
	// Hunks that do not fit the texts.
	for bad in ([][]Diff_Hunk{{{5, 1, 5, 1}}, {{2, 1, 3, 1}}, {{2, 1, 2, 1}, {1, 1, 1, 1}}}) {
		_, ok := diff_align(3, 3, bad, .Inline, 3, nil, context.temp_allocator)
		testing.expect(t, !ok)
	}
}

@(test)
test_diff_parse_hunks :: proc(t: ^testing.T) {
	text := "diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -3 +3,2 @@ fn x\n-a\n+b\n+c\n@@ -9,0 +11 @@\n+d\n"
	hunks, binary, ok := diff_parse_hunks(text, context.temp_allocator)
	testing.expect(t, ok && !binary)
	testing.expect_value(t, len(hunks), 2)
	if len(hunks) == 2 {
		testing.expect_value(t, hunks[0], Diff_Hunk{3, 1, 3, 2})
		testing.expect_value(t, hunks[1], Diff_Hunk{9, 0, 11, 1})
	}
	_, binary, ok = diff_parse_hunks("Binary files a/x and b/x differ\n", context.temp_allocator)
	testing.expect(t, ok && binary)
	_, _, ok = diff_parse_hunks("@@@ -1 -1 +1 @@@\n", context.temp_allocator)
	testing.expect(t, !ok)
}

// ---------------------------------------------------------------- the flow

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
FIXTURE :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
mkdir src
i=1; while [ $i -le 30 ]; do echo "fn line_$i() {}"; i=$((i+1)); done > src/main.rs
git add -A && git commit -q -m base
awk 'NR==5{print "fn staged() {}"; next} {print}' src/main.rs > .t && cat .t > src/main.rs
git add src/main.rs
awk 'NR==20{print "fn twenty_a() {}"; print "fn twenty_b() {}"; next} NR==25{next} {print}' src/main.rs > .t && cat .t > src/main.rs
printf 'one\ntwo\n' > new.txt
rm .t
`

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-diffview-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	state, out, errout, perr := process_exec({working_dir = dir, command = {"/bin/sh", "-c", FIXTURE}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup: %s%s", string(out), string(errout)) {
		return false
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 30
	set_viewport(&e.app, 20, 100, 20)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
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
wait :: proc(t: ^testing.T, app: ^App, cond: proc(app: ^App) -> bool, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if cond(app) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	testing.expect(t, false, "timed out", loc = loc)
	return false
}

@(private = "file")
loaded :: proc(app: ^App) -> bool {
	v := diff_view_shown(app)
	return v != nil && v.loaded && len(app.diff.jobs) == 0
}

// Selects the Git sidebar's row of `path` in `section` (a hunk row with `hunk` >= 0:
// that hunk of the file, opening it).
@(private = "file")
select_change :: proc(t: ^testing.T, app: ^App, section: Change_Section, path: string, hunk := -1, loc := #caller_location) -> bool {
	c := &app.changes
	for row, i in c.rows {
		if row.kind == .File && row.section == section && row.path == path {
			c.sel = i
			if hunk < 0 {
				return true
			}
			changes_set_selected_open(app, true)
			c.sel = i + 1 + hunk
			return testing.expect(t, c.sel < len(c.rows) && c.rows[c.sel].kind == .Hunk, loc = loc)
		}
	}
	testing.expectf(t, false, "no row for %s", path, loc = loc)
	return false
}

@(private = "file")
cur_line :: proc(app: ^App) -> int {
	return line_of(app.doc, app.view.cursor)
}

@(private = "file")
cur_row :: proc(app: ^App) -> Diff_Row {
	return diff_row_at(diff_view_shown(app), cur_line(app))
}

@(private = "file")
line_text :: proc(d: ^Document, line: int) -> string {
	return string(d.text[line_start(d, line):line_end(d, line)])
}

@(test)
test_diff_view_flow :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	app := &e.app
	open_changes(app)
	if !wait(t, app, proc(app: ^App) -> bool {return app.changes.result != nil && app.changes.job == nil}) {
		return
	}
	// d on the second unstaged hunk (the removal of line 25): an Inline view there.
	if !select_change(t, app, .Unstaged, "src/main.rs", 1) {
		return
	}
	handle_event(app, 'd')
	testing.expect_value(t, app.mode, Mode.Normal)
	if !wait(t, app, loaded) {
		return
	}
	v := diff_view_shown(app)
	d := app.doc
	testing.expect_value(t, d.path, "src/main.rs @unstaged")
	testing.expect(t, d.git_view)
	testing.expect_value(t, v.mode, Diff_Mode.Inline)
	testing.expect_value(t, v.added, 2)
	testing.expect_value(t, v.removed, 2)
	testing.expect(t, strings.has_prefix(line_text(d, 0), "[Inline]  Split   d s: switch   unstaged: index → working tree  +2 −2  src/main.rs"))
	row := cur_row(app)
	testing.expect_value(t, row.kind, Diff_Row_Kind.Removed)
	testing.expect_value(t, row.old_line, 24)
	testing.expect_value(t, line_text(d, cur_line(app)), "fn line_25() {}")
	// The reader's line is the side's text, colored by that side's highlighting.
	testing.expect(t, len(d.spans) > 0)

	// ]c / [c step between the two changes (wrapping).
	keys(app, "[c")
	testing.expect_value(t, cur_row(app).kind, Diff_Row_Kind.Removed)
	testing.expect_value(t, cur_row(app).old_line, 19) // the old line 20 that two lines replaced
	keys(app, "[c")
	testing.expect_value(t, cur_row(app).old_line, 24)

	// d s: Split; the cursor stays on the same old line.
	keys(app, "ds")
	testing.expect_value(t, v.mode, Diff_Mode.Split)
	testing.expect_value(t, app.diff.mode, Diff_Mode.Split)
	testing.expect_value(t, cur_row(app).kind, Diff_Row_Kind.Removed)
	testing.expect_value(t, cur_row(app).old_line, 24)
	// Line 20 replaced by two lines: one Changed row, then an Added row across empty space.
	keys(app, "[c")
	testing.expect_value(t, cur_row(app), Diff_Row{kind = .Changed, old_line = 19, new_line = 19, gap = -1, hunk = 0})
	testing.expect_value(t, line_text(d, cur_line(app)), "fn twenty_a() {}") // the new side's text
	keys(app, "j")
	testing.expect_value(t, cur_row(app), Diff_Row{kind = .Added, old_line = -1, new_line = 20, gap = -1, hunk = 0})
	keys(app, "ds")
	testing.expect_value(t, v.mode, Diff_Mode.Inline)
	testing.expect_value(t, cur_row(app).kind, Diff_Row_Kind.Added)
	testing.expect_value(t, cur_row(app).new_line, 20)

	// The first rows: the title, then a gap of the unchanged lines above the change.
	keys(app, "gg")
	testing.expect_value(t, cur_row(app).kind, Diff_Row_Kind.Title)
	keys(app, "j")
	gap := cur_row(app)
	testing.expect_value(t, gap.kind, Diff_Row_Kind.Gap)
	testing.expect_value(t, gap.count, 16)
	testing.expect(t, strings.has_prefix(line_text(d, 1), "⋯ 16 unchanged lines"))
	n := line_count(d)
	handle_event(app, Key.Enter)
	testing.expect_value(t, line_count(d), n + 15)
	testing.expect_value(t, cur_row(app), Diff_Row{kind = .Context, old_line = 0, new_line = 0, gap = -1, hunk = -1})
	testing.expect_value(t, line_text(d, cur_line(app)), "fn line_1() {}")

	// Enter on a code line opens the file on disk at that line.
	keys(app, "]c")
	keys(app, "j") // the first added line, new line 20
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "src/main.rs")
	testing.expect_value(t, cur_line(app), 19)
	handle_event(app, Key.Ctrl_O)
	testing.expect(t, app.doc == d)

	// A change on disk: the view reads again, and the cursor stays on its new line.
	keys(app, "gg")
	keys(app, "]c")
	keys(app, "j")
	at := cur_row(app).new_line
	testing.expect_value(t, at, 19)
	_ = os.write_entire_file(fmt.tprintf("%s/src/main.rs", e.dir), "fn line_1() {}\n")
	changes_refresh(app)
	if !wait(t, app, proc(app: ^App) -> bool {
		v := diff_view_shown(app)
		return v != nil && v.loaded && len(app.diff.jobs) == 0 && app.changes.job == nil && v.added == 0
	}) {
		return
	}
	testing.expect(t, app.doc == d)
	testing.expect_value(t, v.removed, 29)
}

@(test)
test_diff_view_staged_and_new :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	app := &e.app
	open_changes(app)
	if !wait(t, app, proc(app: ^App) -> bool {return app.changes.result != nil && app.changes.job == nil}) {
		return
	}
	// Staged: HEAD → index, at its hunk.
	if !select_change(t, app, .Staged, "src/main.rs") {
		return
	}
	handle_event(app, 'd')
	if !wait(t, app, loaded) {
		return
	}
	testing.expect_value(t, app.doc.path, "src/main.rs @staged")
	testing.expect_value(t, cur_row(app), Diff_Row{kind = .Removed, old_line = 4, new_line = -1, gap = -1, hunk = 0})
	keys(app, "j")
	testing.expect_value(t, line_text(app.doc, cur_line(app)), "fn staged() {}")

	// d on the unstaged file's row (not a hunk): all its unstaged hunks, none of the
	// staged one, the cursor at the first.
	open_changes(app)
	if !select_change(t, app, .Unstaged, "src/main.rs") {
		return
	}
	handle_event(app, 'd')
	if !wait(t, app, loaded) {
		return
	}
	uv := diff_view_shown(app)
	testing.expect_value(t, app.doc.path, "src/main.rs @unstaged")
	testing.expect_value(t, uv.added, 2)
	testing.expect_value(t, uv.removed, 2)
	testing.expect_value(t, cur_row(app).old_line, 19)
	hunks := map[int]bool{}
	defer delete(hunks)
	for r in uv.rows {
		if r.hunk >= 0 {
			hunks[r.hunk] = true
		}
	}
	testing.expect_value(t, len(hunks), 2)

	// Untracked: all lines added, nothing on the old side.
	open_changes(app)
	if !select_change(t, app, .Untracked, "new.txt") {
		return
	}
	handle_event(app, 'd')
	if !wait(t, app, loaded) {
		return
	}
	v := diff_view_shown(app)
	testing.expect_value(t, app.doc.path, "new.txt @untracked")
	testing.expect_value(t, rows_text(v.rows[1:]), "Added - 1\nAdded - 2\n")
	keys(app, "ds")
	testing.expect_value(t, rows_text(v.rows[1:]), "Added - 1\nAdded - 2\n")

	// The view is read-only: an edit key changes nothing.
	before := string(app.doc.text)
	before = strings.clone(before, context.temp_allocator)
	keys(app, "x")
	testing.expect_value(t, string(app.doc.text), before)

	// d s outside a diff view only says so.
	testing.expect(t, open_path(app, "src/main.rs"))
	app.mode = .Normal
	keys(app, "ds")
	testing.expect(t, strings.has_prefix(app.message, "ds: not a diff view"))
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}
