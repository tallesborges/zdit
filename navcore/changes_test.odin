package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

// Makes a folder, runs `script` in it with /bin/sh, then opens `sub` of it in an App.
@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string, sub := "") -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-changes-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if !sh(t, dir, script) {
		return false
	}
	root := dir if len(sub) == 0 else fmt.tprintf("%s/%s", dir, sub)
	app_init(&e.app, root)
	e.app.tree_rows = 20
	set_viewport(&e.app, 20, 100, 30)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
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
sh :: proc(t: ^testing.T, dir, script: string) -> bool {
	state, out, errout, err := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	ok := err == nil && state.exit_code == 0
	testing.expectf(t, ok, "shell failed: %s\n%s%s", script, string(out), string(errout))
	return ok
}

@(private = "file")
sh_out :: proc(dir, script: string) -> string {
	_, out, _, _ := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return string(out)
}

// Ticks until the changes view has a result and no refresh runs.
@(private = "file")
wait_changes :: proc(e: ^Env, seconds := 5.0) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		if e.app.changes.result != nil && e.app.changes.job == nil {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
GIT_INIT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
`

// One line per row: "H staged", "F staged M src/a.rs", "h staged src/a.rs 13".
@(private = "file")
row_lines :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	r := app.changes.result
	names := [Change_Section]string{.Staged = "staged", .Unstaged = "unstaged", .Untracked = "untracked"}
	for row in app.changes.rows {
		sec := names[row.section]
		switch row.kind {
		case .Header:
			fmt.sbprintf(&b, "H %s\n", sec)
		case .File:
			f := r.files[row.index]
			fmt.sbprintf(&b, "F %s %v %s\n", sec, f.status, f.path)
		case .Hunk:
			h := r.hunks[row.index]
			fmt.sbprintf(&b, "h %s %s %s%d\n", sec, r.files[h.file].path, "" if h.exact else "~", h.line)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
select_row :: proc(app: ^App, want: string) -> bool {
	lines := strings.split_lines(row_lines(app), context.temp_allocator)
	for l, i in lines {
		if l == want {
			app.changes.sel = i
			return true
		}
	}
	return false
}

@(private = "file")
cursor_line_text :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return string(d.text[line_start(d, l):line_end(d, l)])
}

// Staged and unstaged edits in one file, plus added, deleted, renamed, binary, and
// untracked files. Checks the rows, the jumps, Ctrl-O, and that nothing is written.
@(test)
test_changes_view :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
mkdir -p src
i=1; while [ $i -le 30 ]; do echo "line $i"; i=$((i+1)); done > src/a.txt
printf 'keep\n' > notes.md
printf 'same\n' > same.txt
printf 'bye\n' > gone.txt
printf 'move me\nplease\n' > old_name.txt
printf 'x\000y' > blob.bin
git add -A && git commit -q -m base
# Staged: change line 20, rename, binary change.
sed 's/^line 20$/STAGED 20/' src/a.txt > .t && cat .t > src/a.txt && rm .t
git mv old_name.txt new_name.txt
printf 'x\000z' > blob.bin
git add src/a.txt blob.bin
# Unstaged: 2 lines added after line 5, line 10 removed, line 20 changed again.
awk 'NR==5{print; print "NEW A"; print "NEW B"; next} NR==10{next} NR==20{print "UNSTAGED 20"; next} {print}' src/a.txt > .t && cat .t > src/a.txt && rm .t
rm gone.txt
printf 'untracked\n' > fresh.txt
# A stat-only change: a plain "git diff" would rewrite the index to refresh it.
sleep 1.1
touch same.txt
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	// No git command that refreshes the index (git status, git diff) may run here.
	index_before := sh_out(e.dir, "ls -lT .git/index; shasum .git/index")

	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	before := app.view

	handle_event(app, Key.Changes)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, app.changes.result.error, "")
	testing.expect_value(t, row_lines(app), `H staged
F staged Modified blob.bin
F staged Renamed new_name.txt
F staged Modified src/a.txt
h staged src/a.txt ~21
H unstaged
F unstaged Deleted gone.txt
F unstaged Modified src/a.txt
h unstaged src/a.txt 6
h unstaged src/a.txt 11
h unstaged src/a.txt 21
H untracked
F untracked Untracked fresh.txt
`)
	r := app.changes.result
	testing.expect(t, r.files[0].binary)
	testing.expect_value(t, r.files[1].old_path, "old_name.txt")
	testing.expect(t, r.files[2].also)
	// The first hunk is selected first.
	testing.expect_value(t, app.changes.sel, 4)

	// Staged line 20 sits inside the unstaged change of the same line: near, not exact.
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/a.txt")
	testing.expect_value(t, cursor_line_text(app), "UNSTAGED 20")
	testing.expect(t, strings.contains(app.message, "near"))

	// Unstaged hunks: an insertion, a removal (cursor on the line after it), a change.
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, app.changes.sel, 4) // kept
	testing.expect(t, select_row(app, "h unstaged src/a.txt 6"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, cursor_line_text(app), "NEW A")
	first, last, removed, marked := change_mark_for(app, app.doc)
	testing.expect(t, marked && first == 5 && last == 6 && !removed)

	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect(t, select_row(app, "h unstaged src/a.txt 11"))
	handle_event(app, Key.Enter)
	// A removal: the cursor goes to the line before it.
	testing.expect_value(t, cursor_line_text(app), "line 9")
	first, last, removed, marked = change_mark_for(app, app.doc)
	testing.expect(t, marked && removed && first == last && first == 10)
	testing.expect_value(t, app.message, "src/a.txt:11: unstaged hunk, 1 line removed below")

	// Ctrl-O walks back through the jumps, then to notes.md as it was.
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, cursor_line_text(app), "NEW A")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, cursor_line_text(app), "UNSTAGED 20")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "notes.md")
	testing.expect_value(t, app.view, before)

	// A deleted file cannot be opened: the view stays and says why.
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect(t, select_row(app, "F unstaged Deleted gone.txt"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect_value(t, app.message, "gone.txt: deleted, nothing to open")
	testing.expect_value(t, app.doc.path, "notes.md")

	// File rows: a renamed file opens at its top, an untracked file too.
	testing.expect(t, select_row(app, "F staged Renamed new_name.txt"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "new_name.txt")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 0)
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	handle_event(app, 'G')
	testing.expect_value(t, app.changes.sel, len(app.changes.rows) - 1)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "fresh.txt")

	// j/k skip the section titles; gg goes to the first row below the first title.
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	handle_event(app, 'g')
	handle_event(app, 'g')
	testing.expect_value(t, app.changes.sel, 1)
	handle_event(app, 'k')
	testing.expect_value(t, app.changes.sel, 1)
	testing.expect(t, select_row(app, "h staged src/a.txt ~21"))
	handle_event(app, 'j')
	testing.expect_value(t, app.changes.sel, 6) // over "H unstaged"

	// Esc returns to where the view was opened from; other panels keep their keys.
	app.mode = .Tree
	handle_event(app, Key.Changes)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
	app.mode = .Normal
	handle_event(app, Key.Ctrl_P)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	handle_event(app, Key.Grep)
	testing.expect_value(t, app.mode, Mode.Grep)
	handle_event(app, Key.Escape)
	handle_event(app, '/')
	testing.expect_value(t, app.mode, Mode.Search)
	handle_event(app, Key.Escape)

	// Read-only: the index and the status are the same as before.
	testing.expect_value(t, sh_out(e.dir, "ls -lT .git/index; shasum .git/index"), index_before)
	testing.expect(t, !os.exists(fmt.tprintf("%s/.git/index.lock", e.dir)))
}

// While the view is open it follows `git add` (the index changes) and new edits.
@(test)
test_changes_refresh :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
printf 'a\nb\nc\n' > f.txt
git add -A && git commit -q -m base
printf 'a\nB\nc\n' > f.txt
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, row_lines(app), "H unstaged\nF unstaged Modified f.txt\nh unstaged f.txt 2\n")
	sh(t, e.dir, "git add f.txt")
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && row_lines(app) != "H staged\nF staged Modified f.txt\nh staged f.txt 2\n" {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, row_lines(app), "H staged\nF staged Modified f.txt\nh staged f.txt 2\n")
	// Jump, then come back to the view: the jumped-to hunk is marked in the gutter.
	handle_event(app, Key.Enter)
	_, _, _, marked := change_mark_for(app, app.doc)
	testing.expect(t, marked)
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	sh(t, e.dir, "printf 'a\\nB\\nc\\nd\\n' > f.txt")
	want := "H staged\nF staged Modified f.txt\nh staged f.txt 2\nH unstaged\nF unstaged Modified f.txt\nh unstaged f.txt 4\n"
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && (row_lines(app) != want || string(app.doc.text) != "a\nB\nc\nd\n") {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, row_lines(app), want)
	// The selection stayed on the staged hunk through both refreshes.
	testing.expect_value(t, app.changes.sel, 2)
	// The open file was re-read: the mark of its old version is gone.
	testing.expect_value(t, string(app.doc.text), "a\nB\nc\nd\n")
	_, _, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, !marked)
	testing.expect(t, app.changes.mark.doc == nil)
}

// A new repository (no commit yet), a subfolder root, a clean tree, and no Git.
@(test)
test_changes_edge_cases :: proc(t: ^testing.T) {
	{
		e: Env
		if make_env(t, &e, strings.concatenate({GIT_INIT, "printf 'one\\ntwo\\n' > first.txt\ngit add first.txt\n"}, context.temp_allocator)) {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, row_lines(&e.app), "H staged\nF staged Added first.txt\nh staged first.txt 1\n")
		}
		free_env(&e)
	}
	{
		e: Env
		script := strings.concatenate({GIT_INIT, `
mkdir -p sub other
printf 'x\n' > sub/in.txt; printf 'x\n' > other/out.txt
git add -A && git commit -q -m base
printf 'y\n' > sub/in.txt; printf 'y\n' > other/out.txt; printf 'n\n' > sub/new.txt; printf 'n\n' > other/new.txt
`}, context.temp_allocator)
		if make_env(t, &e, script, "sub") {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			// Paths are relative to the opened folder; changes outside it are not listed.
			testing.expect_value(t, row_lines(&e.app), "H unstaged\nF unstaged Modified in.txt\nh unstaged in.txt 1\nH untracked\nF untracked Untracked new.txt\n")
			handle_event(&e.app, Key.Enter)
			testing.expect_value(t, e.app.doc.path, "in.txt")
		}
		free_env(&e)
	}
	{
		e: Env
		if make_env(t, &e, strings.concatenate({GIT_INIT, "printf 'x\\n' > a.txt\ngit add -A && git commit -q -m base\n"}, context.temp_allocator)) {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, len(e.app.changes.rows), 0)
			testing.expect_value(t, e.app.changes.result.error, "")
			handle_event(&e.app, Key.Enter) // nothing to open
			testing.expect_value(t, e.app.mode, Mode.Changes)
		}
		free_env(&e)
	}
	{
		e: Env
		if make_env(t, &e, "printf 'x\\n' > a.txt\n") {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, e.app.changes.result.error, CHANGES_NOT_GIT)
			testing.expect_value(t, len(e.app.changes.rows), 0)
		}
		free_env(&e)
	}
	{
		// Conflicts, opened from a subfolder: a content conflict (combined diff, which
		// names paths from the top) and a modify/delete conflict (no diff at all).
		e: Env
		script := strings.concatenate({GIT_INIT, `
git checkout -q -b main
mkdir sub
printf 'a\nb\nc\n' > sub/x.txt; printf 'k\n' > sub/md.txt
git add -A && git commit -q -m init
git checkout -q -b other
printf 'a\nOTHER\nc\n' > sub/x.txt; git rm -q sub/md.txt; git commit -q -a -m o
git checkout -q main
printf 'a\nMAIN\nc\n' > sub/x.txt; printf 'k2\n' > sub/md.txt; git commit -q -a -m m
git merge other >/dev/null 2>&1 || true
`}, context.temp_allocator)
		if make_env(t, &e, script, "sub") {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, row_lines(&e.app), "H unstaged\nF unstaged Conflict x.txt\nh unstaged x.txt 2\nF unstaged Conflict md.txt\n")
			handle_event(&e.app, Key.Enter)
			testing.expect_value(t, e.app.doc.path, "x.txt")
			testing.expect_value(t, cursor_line_text(&e.app), "<<<<<<< HEAD")
		}
		free_env(&e)
	}
	{
		// A staged 3-line change split by an unstaged removal: only the first line is
		// marked. A removal at the end of a file: the cursor is on the line before it.
		e: Env
		script := strings.concatenate({GIT_INIT, `
printf '1\n2\n3\n4\n5\n' > r.txt; printf 'x\ny\n' > end.txt
git add -A && git commit -q -m base
printf '1\nA\nB\nC\n5\n' > r.txt; git add r.txt
printf '1\nA\nC\n5\n' > r.txt
printf 'x\n' > end.txt
`}, context.temp_allocator)
		if make_env(t, &e, script) {
			app := &e.app
			handle_event(app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, row_lines(app), "H staged\nF staged Modified r.txt\nh staged r.txt 2\nH unstaged\nF unstaged Modified end.txt\nh unstaged end.txt 1\nF unstaged Modified r.txt\nh unstaged r.txt 2\n")
			testing.expect(t, select_row(app, "h staged r.txt 2"))
			handle_event(app, Key.Enter)
			first, last, _, marked := change_mark_for(app, app.doc)
			testing.expect(t, marked && first == 1 && last == 1)
			handle_event(app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect(t, select_row(app, "h unstaged end.txt 1"))
			handle_event(app, Key.Enter)
			testing.expect_value(t, cursor_line_text(app), "x")
			testing.expect_value(t, app.message, "end.txt:1: unstaged hunk, 1 line removed below")
		}
		free_env(&e)
	}
	// Single-file viewer: no folder, no view (nothing to free: it starts no threads).
	app: App
	app_init_viewer(&app, ".")
	handle_event(&app, Key.Changes)
	testing.expect(t, app.mode != .Changes)
}

@(test)
test_index_to_worktree :: proc(t: ^testing.T) {
	// Unstaged: 2 lines inserted after index line 5; index line 10 removed; index
	// lines 20-21 replaced by 3 lines.
	u := []Change_Hunk {
		{old_start = 5, old_count = 0, new_start = 6, new_count = 2},
		{old_start = 10, old_count = 1, new_start = 11, new_count = 0},
		{old_start = 20, old_count = 2, new_start = 21, new_count = 3},
	}
	Case :: struct {
		line, want: int,
		exact:      bool,
	}
	for c in ([]Case{{1, 1, true}, {5, 5, true}, {6, 8, true}, {9, 11, true}, {10, 11, false}, {11, 12, true}, {19, 20, true}, {20, 21, false}, {21, 21, false}, {22, 24, true}}) {
		got, exact := index_to_worktree(c.line, u)
		testing.expectf(t, got == c.want && exact == c.exact, "index line %d: got %d %v, want %d %v", c.line, got, exact, c.want, c.exact)
	}
	got, exact := index_to_worktree(7, nil)
	testing.expect(t, got == 7 && exact)
}

@(test)
test_parse_diff :: proc(t: ^testing.T) {
	r := new(Changes_Result)
	_ = virtual.arena_init_growing(&r.arena)
	defer changes_result_destroy(r)
	context.allocator = virtual.arena_allocator(&r.arena)
	r.files = make([dynamic]Change_File)
	r.hunks = make([dynamic]Change_Hunk)
	parse_diff(r, .Unstaged, `diff --git a/sp ace.txt b/sp ace.txt
index 1..2 100644
--- a/sp ace.txt	
+++ b/sp ace.txt	
@@ -3 +3,2 @@ ctx
--- a removed line that looks like a header
+++ an added line that looks like a header
+second
diff --git "a/q\"uote\303\251.txt" "b/q\"uote\303\251.txt"
old mode 100644
new mode 100755
diff --git a/img.png b/img.png
Binary files a/img.png and b/img.png differ
diff --git a/x.rs b/y.rs
similarity index 90%
rename from x.rs
rename to y.rs
--- a/x.rs
+++ b/y.rs
@@ -0,0 +1 @@
+fn top() {}
diff --git a/dead.txt b/dead.txt
deleted file mode 100644
--- a/dead.txt
+++ /dev/null
@@ -1,2 +0,0 @@
-one
-two
diff --cc conflict.txt
index a,b..0
--- a/conflict.txt
+++ b/conflict.txt
@@@ -2,1 -2,1 +2,3 @@@
++<<<<<<< HEAD
 +ours
+ theirs
\ No newline at end of file
`)
	testing.expect_value(t, len(r.files), 6)
	if len(r.files) < 6 {
		return
	}
	f := r.files[0]
	testing.expect_value(t, f.path, "sp ace.txt")
	testing.expect(t, f.added == 2 && f.removed == 1 && f.hunks == 1)
	testing.expect_value(t, r.hunks[0].text, "++ an added line that looks like a header")
	testing.expect_value(t, r.files[1].path, `q"uoteé.txt`)
	testing.expect(t, r.files[1].mode && r.files[1].hunks == 0)
	testing.expect(t, r.files[2].path == "img.png" && r.files[2].binary)
	testing.expect(t, r.files[3].path == "y.rs" && r.files[3].old_path == "x.rs" && r.files[3].status == .Renamed)
	dead := r.files[4]
	testing.expect(t, dead.status == .Deleted && dead.path == "dead.txt" && dead.removed == 2)
	testing.expect(t, r.hunks[dead.first_hunk].removed_only && r.hunks[dead.first_hunk].text == "one")
	c := r.files[5]
	testing.expect(t, c.status == .Conflict && c.path == "conflict.txt" && c.hunks == 1 && c.added == 3)
	h := r.hunks[c.first_hunk]
	testing.expect(t, h.new_start == 2 && h.new_count == 3 && h.text == "<<<<<<< HEAD" && !h.removed_only)
}

@(test)
test_diff_header_helpers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	os_, oc, ns, nc, n_at, ok := parse_hunk_header("@@ -12 +14,0 @@ fn x() {")
	testing.expect(t, ok && os_ == 12 && oc == 1 && ns == 14 && nc == 0 && n_at == 2)
	_, _, ns, nc, n_at, ok = parse_hunk_header("@@@ -2,1 -3,4 +5,6 @@@")
	testing.expect(t, ok && ns == 5 && nc == 6 && n_at == 3)
	_, _, _, _, _, ok = parse_hunk_header("@@ broken")
	testing.expect(t, !ok)

	a, b := parse_git_header_paths("a/dir/a b.txt b/dir/a b.txt")
	testing.expect(t, a == "a/dir/a b.txt" && b == "b/dir/a b.txt")
	_, b = parse_git_header_paths(`"a/t\tab" "b/t\tab"`)
	testing.expect_value(t, b, "b/t\tab")
	_, b = parse_git_header_paths(`a/plain "b/new\"name"`)
	testing.expect_value(t, b, `b/new"name`)
	text, used := unquote_c(`"\303\251\\x" rest`)
	testing.expect(t, text == `é\x` && used == 13)
}
