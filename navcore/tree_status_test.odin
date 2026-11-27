package navcore

import "core:os"
import "core:testing"
import "core:time"

// The folder tree's Git status (review.odin: change_status_of, change_kind_below): with
// only the tree shown (no file, sidebar hidden, no ]c), one Git read runs; each changed
// file has its kind, and each folder above it the strongest kind below it (conflict >
// modified > added), also deep under a closed folder; clean files and folders have
// none; a commit clears them all.

@(private = "file")
sh :: proc(dir, script: string) -> bool {
	state, _, _, err := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return err == nil && state.exit_code == 0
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

@(test)
test_tree_change_kinds :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tree-status-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	script := `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p mixed/deep/er clean added conf
echo a > mixed/one.txt
echo a > mixed/deep/er/two.txt
echo a > clean/c.txt
echo a > conf/x.txt
echo a > top.txt
git add -A
git commit -q -m base
git checkout -q -b side
echo side > conf/x.txt
git commit -q -am side
git checkout -q main
echo main > conf/x.txt
git commit -q -am main
git merge -q side || true
echo b >> mixed/deep/er/two.txt
echo n > mixed/new.txt
echo n > added/n.txt
`
	if !testing.expect(t, sh(dir, script)) {
		return
	}
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	testing.expect(t, app.tree_shown && app.doc == nil && !app.changes.shown)
	testing.expect(t, wait(&app, proc(app: ^App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	testing.expect_value(t, app.changes.refreshes, 1)
	kind :: proc(app: ^App, path: string) -> Change_Kind {
		if s, _, ok := change_status_of(app, path); ok {
			return change_kind(s)
		}
		return .None
	}
	testing.expect_value(t, kind(&app, "mixed/deep/er/two.txt"), Change_Kind.Modified)
	testing.expect_value(t, kind(&app, "mixed/new.txt"), Change_Kind.Added)
	testing.expect_value(t, kind(&app, "added/n.txt"), Change_Kind.Added)
	testing.expect_value(t, kind(&app, "conf/x.txt"), Change_Kind.Conflict)
	testing.expect_value(t, kind(&app, "mixed/one.txt"), Change_Kind.None)
	testing.expect_value(t, kind(&app, "top.txt"), Change_Kind.None)
	// Folders: the strongest below, at every level; the tree's closed folders too.
	testing.expect_value(t, change_kind_below(&app, "mixed"), Change_Kind.Modified) // modified + added
	testing.expect_value(t, change_kind_below(&app, "mixed/deep"), Change_Kind.Modified)
	testing.expect_value(t, change_kind_below(&app, "mixed/deep/er"), Change_Kind.Modified)
	testing.expect_value(t, change_kind_below(&app, "added"), Change_Kind.Added)
	testing.expect_value(t, change_kind_below(&app, "conf"), Change_Kind.Conflict)
	testing.expect_value(t, change_kind_below(&app, "clean"), Change_Kind.None)
	testing.expect_value(t, change_kind_below(&app, "mix"), Change_Kind.None) // a prefix is not a folder
	for &n in app.tree.nodes {
		if n.path == "mixed" {
			testing.expect(t, !app.tree.expanded[n.path]) // closed: its color comes from the read
		}
	}
	// Drawing asks only maps: no Git runs.
	for _ in 0 ..< 20 {
		change_kind_below(&app, "mixed")
		app_tick(&app)
	}
	testing.expect_value(t, app.changes.refreshes, 1)

	// Resolve and commit everything: all clean.
	if !testing.expect(t, sh(dir, "echo merged > conf/x.txt && git add -A && git commit -q -m done")) {
		return
	}
	testing.expect(t, wait(&app, proc(app: ^App) -> bool {return app.changes.job == nil && !app.changes.dirty && len(app.changes.by_path) == 0}))
	for p in ([]string{"mixed", "mixed/deep/er", "added", "conf"}) {
		testing.expectf(t, change_kind_below(&app, p) == .None, "%s still marked", p)
	}
	testing.expect_value(t, kind(&app, "conf/x.txt"), Change_Kind.None)
}
