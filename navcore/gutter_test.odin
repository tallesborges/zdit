package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The Git gutter (gutter.odin): every changed place of the open file is marked from the
// first open, with the sidebar hidden and no ]c used; staged changes too; a change on
// disk hides the marks until the next read; a commit clears them; showing another file
// runs no git; a History diff, a folder outside Git, and the viewer show none.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-gutter-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if out, ok := sh(dir, script); !testing.expectf(t, ok, "setup failed: %s", out) {
		return false
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 40, 100, 20)
	return wait(&e.app, proc(app: ^App) -> bool {return app.files_done && app.watch_started})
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
wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if done(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
settled :: proc(app: ^App) -> bool {
	return app.changes.result != nil && app.changes.job == nil && !app.changes.dirty
}

// The marks as text: "A 3-4", "M 10-10", "R -1", "A 7-7 staged ~" (lines from 1).
@(private = "file")
marks_text :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for m, i in gutter_marks(app, app.doc) {
		if i > 0 {
			strings.write_string(&b, ", ")
		}
		kind := "A" if m.kind == .Added else "M" if m.kind == .Modified else "R"
		if m.kind == .Removed {
			fmt.sbprintf(&b, "R %d", m.first + 1) // removed below this line (0: above line 1)
		} else {
			fmt.sbprintf(&b, "%s %d-%d", kind, m.first + 1, m.last + 1)
		}
		if m.staged {
			strings.write_string(&b, " staged")
		}
		if m.approx {
			strings.write_string(&b, " ~")
		}
	}
	return strings.to_string(b)
}

// main.txt: 30 lines "line N". Staged: a line added after line 25. Unstaged: line 1
// removed, line 3 changed, two lines added after line 10, lines 20-21 removed.
@(private = "file")
SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
i=1; while [ $i -le 30 ]; do echo "line $i"; i=$((i + 1)); done > main.txt
printf 'other\n' > other.txt
git add -A
git commit -q -m base
awk 'NR == 25 { print; print "staged new"; next } { print }' main.txt > t && mv t main.txt
git add main.txt
awk 'NR == 1 { next } NR == 3 { print "line 3 changed"; next } NR == 10 { print; print "new a"; print "new b"; next } NR == 20 || NR == 21 { next } { print }' main.txt > t && mv t main.txt
printf 'one\ntwo\n' > fresh.txt
`

@(test)
test_git_gutter :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, SCRIPT) {
		return
	}
	app := &e.app
	c := &app.changes
	toggle_tree(app) // the gutter alone (the tree wants the changes too)
	testing.expect(t, !c.shown && !app.tree_shown)
	for _ in 0 ..< 5 {
		app_tick(app)
	}
	testing.expect_value(t, c.refreshes, 0) // no git before a file is shown

	// Opened with the sidebar hidden and no ]c: every change is marked.
	testing.expect(t, open_path(app, "main.txt"))
	app.mode = .Normal
	testing.expect(t, wait(app, settled))
	testing.expect(t, !c.shown && app.review.pending == .None)
	_, _, tree_status := change_status_of(app, "main.txt")
	testing.expect(t, tree_status) // the tree's status letters and colors use the same read
	// The working tree: line 1 removed (above line 1), line 2 is "line 3 changed", "new
	// a" / "new b" are lines 10-11, lines 20-21 went after line 20 ("line 19"), and the
	// staged "staged new" is line 25: exact (no unstaged edit moves it).
	testing.expect_value(t, marks_text(app), "A 25-25 staged, R 0, M 2-2, A 10-11, R 20")
	testing.expect_value(t, c.mark.doc, (^Document)(nil)) // not one jumped to
	refreshes := c.refreshes
	builds := app.gutter.builds

	// Drawing again reuses them; another file runs no git and has its own (none).
	marks_text(app)
	testing.expect_value(t, app.gutter.builds, builds)
	testing.expect(t, open_path(app, "other.txt"))
	testing.expect_value(t, marks_text(app), "")
	testing.expect(t, open_path(app, "fresh.txt")) // untracked: all of it
	testing.expect_value(t, marks_text(app), "A 1-2")
	testing.expect(t, open_path(app, "main.txt"))
	for _ in 0 ..< 10 {
		app_tick(app)
	}
	testing.expect_value(t, c.refreshes, refreshes)

	// ]c still marks the jump; the gutter keeps every mark.
	handle_event(app, ']')
	handle_event(app, 'c')
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.changes.mark.doc != nil}))
	testing.expect(t, strings.contains(marks_text(app), "A 10-11"))

	// Changed on disk: no marks until the next read, then the new ones.
	if out, ok := sh(e.dir, "printf 'line 0\\n' | cat - main.txt > t && mv t main.txt"); !testing.expectf(t, ok, "%s", out) {
		return
	}
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.doc.reloaded}))
	testing.expect(t, time.tick_diff(c.result_started, app.doc.born) > 0) // the read is older
	testing.expect_value(t, marks_text(app), "")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return settled(app) && len(gutter_marks(app, app.doc)) > 0}))
	testing.expect_value(t, marks_text(app), "A 26-26 staged, M 1-1, M 3-3, A 11-12, R 21")

	// Staging the rest: the marks dim (staged); a commit clears them.
	if out, ok := sh(e.dir, "git add main.txt"); !testing.expectf(t, ok, "%s", out) {
		return
	}
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return settled(app) && strings.has_suffix(marks_text(app), "staged")}))
	for m in gutter_marks(app, app.doc) {
		testing.expect(t, m.staged && !m.approx)
	}
	if out, ok := sh(e.dir, "git commit -q -m more"); !testing.expectf(t, ok, "%s", out) {
		return
	}
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return settled(app) && len(gutter_marks(app, app.doc)) == 0}))
	testing.expect(t, !c.shown)
}

// Staged and unstaged edits in one place: the staged change (index line 5) is under the
// unstaged hunk (lines 4-5), so its working-tree place is only near: that hunk's first
// line, marked as near; the unstaged one is exact.
@(test)
test_git_gutter_overlap :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	script := `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
i=1; while [ $i -le 10 ]; do echo "line $i"; i=$((i + 1)); done > a.txt
git add -A
git commit -q -m base
sed 's/^line 5$/line five/' a.txt > t && mv t a.txt
git add a.txt
sed 's/^line five$/line FIVE/; s/^line 4$/line four/' a.txt > t && mv t a.txt
`
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	testing.expect(t, open_path(app, "a.txt"))
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, marks_text(app), "M 4-4 staged ~, M 4-5")
}

// No marks: a History diff, a folder outside Git (no git runs), and the viewer.
@(test)
test_git_gutter_none :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, "printf 'a\\nb\\n' > plain.txt") {
		return
	}
	app := &e.app
	testing.expect(t, app.files.walked)
	testing.expect(t, open_path(app, "plain.txt"))
	for _ in 0 ..< 20 {
		app_tick(app)
	}
	testing.expect_value(t, app.changes.refreshes, 0)
	testing.expect_value(t, marks_text(app), "")

	g: Env
	defer free_env(&g)
	if !make_env(t, &g, SCRIPT) {
		return
	}
	ga := &g.app
	testing.expect(t, open_path(ga, "main.txt"))
	testing.expect(t, wait(ga, settled))
	testing.expect(t, len(gutter_marks(ga, ga.doc)) > 0)
	// A commit's diff of main.txt: none.
	d := doc_from_bytes(strings.clone("main.txt @abc"), transmute([]u8)strings.clone("+x\n"))
	d.git_view = true
	ga.docs[d.path] = d
	switch_doc(ga, d, {})
	testing.expect_value(t, marks_text(ga), "")
	// The viewer (one file, no folder): none.
	v: App
	app_init_viewer(&v, g.dir)
	defer app_destroy(&v)
	testing.expect(t, open_path(&v, "main.txt"))
	testing.expect_value(t, len(gutter_marks(&v, v.doc)), 0)
}
