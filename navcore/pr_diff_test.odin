package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Pull request diffs (pr_diff.odin): the file list and one file's sides, hunks, and patch
// from Git objects (merge base → head) while the working tree and the index have other
// edits; added, deleted, renamed, binary, and submodule files; missing commits and blobs
// (no fetch); unsafe inputs; the patch parser; and the view: rows, side lines, Enter.

@(private = "file")
Env :: struct {
	dir:        string,
	base, head: string, // the pinned commits
	app:        App,
}

// main: a base commit, then a later commit on main (so the merge base is not the base
// tip). pr: from the first commit; the working tree and the index then get edits of
// their own, which no read may see.
@(private = "file")
FIXTURE :: `set -e
git init -q -b main .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
mkdir src
i=1; while [ $i -le 30 ]; do echo "fn line_$i() {}"; i=$((i+1)); done > src/main.rs
seq 1 5 > gone.txt
seq 1 40 > old.txt
printf 'a\000b' > bin.dat
git add -A && git commit -q -m base
git checkout -q -b pr
awk 'NR==5{print "fn five() {}"; next} NR==20{next} {print}' src/main.rs > .t && cat .t > src/main.rs && rm .t
git mv old.txt new.txt && echo extra >> new.txt
git rm -q gone.txt
printf 'a\000c' > bin.dat
printf 'one\ntwo\n' > added.txt
git add -A && git commit -q -m pr
git checkout -q main
echo main >> src/main.rs && git commit -q -am main
git checkout -q pr
echo 'fn dirty() {}' >> src/main.rs
echo staged > added.txt && git add added.txt
`

@(private = "file")
sh :: proc(t: ^testing.T, dir, script: string, loc := #caller_location) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	ok := err == nil && state.exited && state.exit_code == 0
	testing.expectf(t, ok, "%s: %s%s", script, string(out), string(errout), loc = loc)
	return strings.trim_space(string(out)), ok
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, with_app := false, then := "") -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-prdiff-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if _, ok := sh(t, dir, FIXTURE); !ok {
		return false
	}
	ids, ok := sh(t, dir, "git rev-parse main pr")
	if !ok {
		return false
	}
	lines := strings.split_lines(ids, context.temp_allocator)
	e.base, e.head = strings.clone(lines[0]), strings.clone(lines[1])
	// Before the app starts: its watcher does not see the churn.
	if len(then) > 0 {
		if _, sok := sh(t, dir, then); !sok {
			return false
		}
	}
	if with_app {
		app_init(&e.app, dir)
		set_viewport(&e.app, 20, 100, 20)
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
	delete(e.base)
	delete(e.head)
}

// Git state no read may change: the index file, HEAD, refs, and the status.
@(private = "file")
git_state :: proc(t: ^testing.T, dir: string) -> string {
	out, _ := sh(t, dir, "git status --porcelain=v2 --branch; git for-each-ref; ls -l .git/index | awk '{print $5, $6, $7, $8}'; git count-objects")
	return strings.clone(out, context.temp_allocator)
}

@(test)
test_pr_diff_load :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	before := git_state(t, e.dir)
	mb, _ := sh(t, e.dir, "git merge-base main pr")

	// The file list: merge base → head (main's own commit is not in it).
	files, got_mb, err := pr_diff_files(e.dir, e.base, e.head, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, got_mb, mb)
	b := strings.builder_make(context.temp_allocator)
	for f in files {
		fmt.sbprintf(&b, "%v %s %s\n", f.status, f.path, f.old_path)
	}
	testing.expect_value(t, strings.to_string(b), "Added added.txt \nModified bin.dat \nDeleted gone.txt \nRenamed new.txt old.txt\nModified src/main.rs \n")

	// A modified file: the head's text, not the working tree's or main's.
	{
		data := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "src/main.rs"})
		defer diff_data_destroy(&data)
		testing.expect_value(t, data.error, "")
		testing.expect_value(t, data.pr.merge_base, mb)
		testing.expect_value(t, data.pr.status, Pr_Diff_Status.Modified)
		testing.expect_value(t, text_lines(data.old.text), 30)
		testing.expect_value(t, text_lines(data.new.text), 29)
		testing.expect(t, !strings.contains(string(data.new.text), "dirty"))
		testing.expect(t, !strings.contains(string(data.old.text), "main"))
		testing.expect_value(t, len(data.hunks), 2)
		if len(data.hunks) == 2 {
			testing.expect_value(t, data.hunks[0], Diff_Hunk{5, 1, 5, 1})
			testing.expect_value(t, data.hunks[1], Diff_Hunk{20, 1, 19, 0})
		}
		// The patch is git diff -U3 of the same commits and path.
		want, _ := sh(t, e.dir, fmt.tprintf("git diff -U3 --no-color %s %s -- src/main.rs | grep -v '^index '", mb, e.head))
		got := make([dynamic]string, context.temp_allocator)
		for l in strings.split_lines(strings.trim_space(data.pr.patch), context.temp_allocator) {
			if !strings.has_prefix(l, "index ") {
				append(&got, l)
			}
		}
		testing.expect_value(t, strings.join(got[:], "\n", context.temp_allocator), want)
		// The head is checked out here, but the file has an edit on disk.
		testing.expect_value(t, data.pr.local_path, "src/main.rs")
		testing.expect(t, !data.pr.local_same)
	}
	// Added (the index has other content), deleted, renamed, binary.
	{
		data := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "added.txt"})
		defer diff_data_destroy(&data)
		testing.expect_value(t, data.pr.status, Pr_Diff_Status.Added)
		testing.expect_value(t, string(data.new.text), "one\ntwo\n")
		testing.expect_value(t, len(data.old.text), 0)
		testing.expect(t, len(data.hunks) == 1 && data.hunks[0] == Diff_Hunk{0, 0, 1, 2})
		testing.expect_value(t, data.pr.local_path, "added.txt")
		testing.expect(t, !data.pr.local_same) // the file on disk has the staged edit
	}
	{
		data := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "gone.txt"})
		defer diff_data_destroy(&data)
		testing.expect_value(t, data.pr.status, Pr_Diff_Status.Deleted)
		testing.expect(t, len(data.hunks) == 1 && data.hunks[0] == Diff_Hunk{1, 5, 0, 0})
		testing.expect_value(t, data.pr.local_path, "")
	}
	{
		data := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "new.txt", old_path = "old.txt"})
		defer diff_data_destroy(&data)
		testing.expect_value(t, data.error, "")
		testing.expect_value(t, data.pr.status, Pr_Diff_Status.Renamed)
		testing.expect_value(t, data.old.path, "old.txt")
		testing.expect(t, len(data.hunks) == 1 && data.hunks[0] == Diff_Hunk{40, 0, 41, 1})
		testing.expect(t, strings.contains(data.pr.patch, "rename from old.txt\nrename to new.txt\n"))
		// Without its old path the same file is all added; a wrong old path is an error.
		plain := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "new.txt"})
		defer diff_data_destroy(&plain)
		testing.expect_value(t, plain.pr.status, Pr_Diff_Status.Added)
		wrong := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "new.txt", old_path = "gone.txt"})
		defer diff_data_destroy(&wrong)
		testing.expect_value(t, wrong.error, "Git does not find this rename between the merge base and the head.")
	}
	{
		data := pr_diff_load(e.dir, {base = e.base, head = e.head, path = "bin.dat"})
		defer diff_data_destroy(&data)
		testing.expect_value(t, data.error, "")
		testing.expect(t, data.binary)
	}
	// Not changed, unsafe inputs, missing commits.
	cases := []struct {
		req:  Pr_Diff_Request,
		want: string,
	}{
		{{base = e.base, head = e.head, path = "nothing.txt"}, "The file is not changed between the merge base and the head."},
		{{base = e.base, head = e.head, path = "../outside"}, "The file path is not a plain path inside the repository."},
		{{base = e.base, head = e.head, path = "/etc/passwd"}, "The file path is not a plain path inside the repository."},
		{{base = e.base, head = e.head, path = ".git/config"}, "The file path is not a plain path inside the repository."},
		{{base = e.base, head = e.head, path = "src//main.rs"}, "The file path is not a plain path inside the repository."},
		{{base = e.base, head = e.head, path = "*.rs"}, "The file is not changed between the merge base and the head."},
		{{base = "main", head = e.head, path = "src/main.rs"}, "The pull request's commits are not full commit ids."},
		{{base = e.base, head = "--output=x", path = "src/main.rs"}, "The pull request's commits are not full commit ids."},
		{{base = e.base, head = e.head[:12], path = "src/main.rs"}, "The pull request's commits are not full commit ids."},
		{{base = e.base, head = strings.repeat("a", 40, context.temp_allocator), path = "src/main.rs"}, "The pull request's head commit is not in this repository: fetch it first."},
		{{base = strings.repeat("b", 40, context.temp_allocator), head = e.head, path = "src/main.rs"}, "The pull request's base commit is not in this repository: fetch it first."},
	}
	for c in cases {
		data := pr_diff_load(e.dir, c.req)
		testing.expectf(t, data.error == c.want, "%v: %q", c.req, data.error)
		diff_data_destroy(&data)
	}
	// A blob id that is not a commit.
	blob, _ := sh(t, e.dir, "git rev-parse main:gone.txt")
	data := pr_diff_load(e.dir, {base = e.base, head = blob, path = "src/main.rs"})
	testing.expect_value(t, data.error, "The pull request's head commit is not in this repository: fetch it first.")
	diff_data_destroy(&data)

	testing.expect_value(t, git_state(t, e.dir), before)
	testing.expect(t, !os.exists(fmt.tprintf("%s/x", e.dir)))
}

// A partial clone without the blobs: the read says to fetch, and nothing is fetched.
@(test)
test_pr_diff_no_fetch :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	_, _ = sh(t, e.dir, "git config uploadpack.allowFilter true && git config uploadpack.allowAnySHA1InWant true")
	clone := fmt.tprintf("%s/clone", e.dir)
	if _, ok := sh(t, e.dir, fmt.tprintf("git clone -q --no-checkout --filter=blob:none file://%s %s && git -C %s fetch -q origin pr", e.dir, clone, clone)); !ok {
		return
	}
	count := "git rev-list --objects --all --missing=print | grep -c '^?'"
	missing, _ := sh(t, clone, count)
	data := pr_diff_load(clone, {base = e.base, head = e.head, path = "src/main.rs"})
	testing.expect_value(t, data.error, "Git does not have this file's content here (a partial clone?): fetch it first.")
	diff_data_destroy(&data)
	after, _ := sh(t, clone, count)
	testing.expect_value(t, after, missing)
	// A commit that is not in the clone.
	other, _ := sh(t, e.dir, "git commit-tree -m x HEAD^{tree}")
	data = pr_diff_load(clone, {base = e.base, head = other, path = "src/main.rs"})
	testing.expect_value(t, data.error, "The pull request's head commit is not in this repository: fetch it first.")
	diff_data_destroy(&data)
}

@(test)
test_pr_patch_changes :: proc(t: ^testing.T) {
	patch := `diff --git a/x b/x
--- a/x
+++ b/x
@@ -1,4 +1,5 @@ fn
 one
-two
+TWO
+two and a half
 three
 four
@@ -20,3 +21,2 @@
 twenty
--- minus minus
 twenty two
@@ -30,0 +31,2 @@
+a
+b
\ No newline at end of file
`
	hunks, binary, ok := pr_patch_changes(patch, context.temp_allocator)
	testing.expect(t, ok && !binary)
	testing.expect_value(t, len(hunks), 3)
	if len(hunks) == 3 {
		testing.expect_value(t, hunks[0], Diff_Hunk{2, 1, 2, 2})
		testing.expect_value(t, hunks[1], Diff_Hunk{21, 1, 21, 0})
		testing.expect_value(t, hunks[2], Diff_Hunk{30, 0, 31, 2})
	}
	// The same as diff_parse_hunks of the -U0 diff of the same change.
	u0, _, _ := diff_parse_hunks("@@ -2 +2,2 @@\n-two\n+TWO\n+two and a half\n@@ -21 +21,0 @@\n---- minus minus\n@@ -30,0 +31,2 @@\n+a\n+b\n", context.temp_allocator)
	testing.expect_value(t, len(u0), 3)
	if len(u0) == 3 && len(hunks) == 3 {
		for h, i in hunks {
			testing.expect_value(t, h, u0[i])
		}
	}
	_, _, ok = pr_patch_changes("@@ -1,2 +1,2 @@\n a\n", context.temp_allocator)
	testing.expect(t, !ok) // fewer lines than the header says
	_, _, ok = pr_patch_changes("@@@ -1 -1 +1 @@@\n", context.temp_allocator)
	testing.expect(t, !ok)
	_, binary, ok = pr_patch_changes("Binary files a/x and b/x differ\n", context.temp_allocator)
	testing.expect(t, ok && binary)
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

@(private = "file")
find_row :: proc(v: ^Diff_View, kind: Diff_Row_Kind, old_line, new_line: int) -> int {
	for r, i in v.rows {
		if r.kind == kind && r.old_line == old_line && r.new_line == new_line {
			return i
		}
	}
	return -1
}

@(private = "file")
cursor_to :: proc(app: ^App, line: int) {
	app.view.cursor = line_start(app.doc, line)
}

@(test)
test_pr_diff_view :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, true) {
		return
	}
	app := &e.app
	before := git_state(t, e.dir)
	testing.expect(t, pr_diff_open(app, {base = e.base, head = "HEAD", path = "src/main.rs"}) == nil)
	testing.expect_value(t, app.message, "The pull request's commits are not full commit ids.")

	v := pr_diff_open(app, {base = e.base, head = e.head, path = "src/main.rs"})
	if !testing.expect(t, v != nil) || !wait(t, app, loaded) {
		return
	}
	testing.expect_value(t, app.doc.path, fmt.tprintf("src/main.rs @%s", e.head[:7]))
	testing.expect_value(t, v.added, 1)
	testing.expect_value(t, v.removed, 2)
	testing.expect(t, v.data.pr != nil && len(v.data.pr.patch) > 0)

	// Rows to real lines: a replaced line has both sides in Split, one in Inline.
	r := find_row(v, .Removed, 4, -1)
	testing.expect(t, r > 0)
	n, ok := diff_view_side_line(v, r, .Old)
	testing.expect(t, ok && n == 5)
	_, ok = diff_view_side_line(v, r, .New)
	testing.expect(t, !ok)
	testing.expect_value(t, diff_row_side(v.rows[r]), Diff_Side.Old)
	a := find_row(v, .Added, -1, 4)
	n, ok = diff_view_side_line(v, a, .New)
	testing.expect(t, ok && n == 5)
	c := find_row(v, .Context, 20, 19) // old line 21 after the removed line 20
	n, ok = diff_view_side_line(v, c, .Old)
	testing.expect(t, ok && n == 21)
	n, ok = diff_view_side_line(v, c, .New)
	testing.expect(t, ok && n == 20)
	for row, i in v.rows {
		if row.kind == .Gap || row.kind == .Title {
			_, ok = diff_view_side_line(v, i, .New)
			testing.expect(t, !ok)
		}
	}
	diff_view_toggle(app)
	ch := find_row(v, .Changed, 4, 4)
	testing.expect(t, ch > 0)
	n, ok = diff_view_side_line(v, ch, .Old)
	testing.expect(t, ok && n == 5)
	n, ok = diff_view_side_line(v, ch, .New)
	testing.expect(t, ok && n == 5)

	// Enter: the head's file here at the row's head line, said to be near (it has an edit).
	cursor_to(app, ch)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "src/main.rs")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 4)
	testing.expect(t, strings.contains(app.message, "near"))
	handle_event(app, Key.Ctrl_O)

	// A deleted file: Enter on its lines opens nothing.
	v = pr_diff_open(app, {base = e.base, head = e.head, path = "gone.txt"})
	if !wait(t, app, loaded) {
		return
	}
	cursor_to(app, 1)
	handle_event(app, Key.Enter)
	testing.expect(t, app.doc == v.doc)
	testing.expect(t, strings.contains(app.message, "deleted by the pull request"))
	testing.expect_value(t, git_state(t, e.dir), before)
}

// The head not checked out here: Enter says so and stays.
@(test)
test_pr_diff_view_elsewhere :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, true, "git stash -q && git checkout -q main") {
		return
	}
	app := &e.app
	before := git_state(t, e.dir)
	v := pr_diff_open(app, {base = e.base, head = e.head, path = "new.txt", old_path = "old.txt"})
	if !wait(t, app, loaded) {
		return
	}
	testing.expect_value(t, v.data.error, "")
	testing.expect_value(t, v.data.pr.local_path, "")
	cursor_to(app, find_row(v, .Added, -1, 40))
	handle_event(app, Key.Enter)
	testing.expect(t, app.doc == v.doc)
	testing.expect(t, strings.contains(app.message, "is not checked out here"))
	testing.expect_value(t, git_state(t, e.dir), before)
}
