package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The checkout (Git_Head) follows a change of HEAD alone, through the real watchers
// and the Git changes read, with the Branches tab never shown: git switch -c on the
// same commit, no file changed. For the main worktree at its top (the folder's
// watcher sees .git/HEAD), a project at a subfolder, and a linked worktree (the HEAD
// watch: Head_Watch). The reads stop once the checkout is read: no read starts another.

@(private = "file")
HEAD_SCRIPT :: `set -e
git init -q -b main repo
cd repo
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
mkdir sub
printf 'one\n' > sub/a.txt
git add -A
git commit -q -m base
git worktree add -q ../repo-worktrees/wt -b wt
`

@(private = "file")
head_sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

@(private = "file")
head_wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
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
head_idle :: proc(app: ^App) -> bool {
	return app.watch_started && app.changes.result != nil && app.changes.job == nil && !app.changes.dirty
}

@(test)
test_git_head_follows_head_only_switch :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-head-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	real, _ := head_sh(made, "pwd -P")
	top := strings.trim_space(real)
	if out, ok := head_sh(top, HEAD_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	Case :: struct {
		root, file, git_dir, before, after: string,
		watched:                            bool, // by the HEAD watch, not the folder's watcher
	}
	cases := []Case {
		{fmt.tprintf("%s/repo", top), "sub/a.txt", "repo", "main", "top-new", false},
		{fmt.tprintf("%s/repo/sub", top), "a.txt", "repo", "top-new", "sub-new", true},
		{fmt.tprintf("%s/repo-worktrees/wt", top), "sub/a.txt", "repo-worktrees/wt", "wt", "wt-new", true},
	}
	for c in cases {
		app: App
		app_init(&app, c.root)
		defer app_destroy(&app)
		set_viewport(&app, 40, 100, 40)
		testing.expect(t, head_wait(&app, proc(app: ^App) -> bool {return app.files_done && app.watch_started}))
		testing.expect(t, open_path(&app, c.file))
		app.mode = .Normal
		if !testing.expectf(t, head_wait(&app, head_idle), "%s: no first read", c.root) {
			continue
		}
		testing.expect_value(t, git_head(&app).branch, c.before)
		testing.expectf(t, (len(app.head_watch.dir) > 0) == c.watched, "%s: HEAD watch %q", c.root, app.head_watch.dir)

		// Same commit, same files: only HEAD changes.
		where_ := fmt.tprintf("%s/%s", top, c.git_dir)
		status, _ := head_sh(where_, "git --no-optional-locks status --porcelain")
		_, ok := head_sh(where_, fmt.tprintf("git switch -q -c %s", c.after))
		testing.expect(t, ok)
		after, _ := head_sh(where_, "git --no-optional-locks status --porcelain")
		testing.expect_value(t, after, status)
		@(static) want: string
		want = c.after
		testing.expectf(t, head_wait(&app, proc(app: ^App) -> bool {return head_idle(app) && git_head(app).branch == want}), "%s: still %q", c.root, git_head(&app).branch)

		// No read starts another (zdit's reads never write HEAD). The switch itself may
		// start a read or two more: Git writes refs/heads/<new> and HEAD (each a lock
		// file renamed), and FSEvents can deliver them in separate batches after the
		// label was read. So: the reads settle (0.4 s without one) within the deadline,
		// and only a few follow the switch; a loop would never settle.
		n := app.changes.refreshes
		last, seen := time.tick_now(), n
		start := last
		settled := false
		for time.duration_seconds(time.tick_since(start)) < 10 {
			app_tick(&app)
			if app.changes.refreshes != seen || !head_idle(&app) {
				seen, last = app.changes.refreshes, time.tick_now()
			} else if time.duration_seconds(time.tick_since(last)) >= 0.4 {
				settled = true
				break
			}
			time.sleep(5 * time.Millisecond)
		}
		testing.expectf(t, settled, "%s: the reads do not stop (%d after the switch)", c.root, app.changes.refreshes - n)
		testing.expectf(t, app.changes.refreshes - n <= 3, "%s: %d reads after the switch", c.root, app.changes.refreshes - n)
		testing.expect_value(t, git_head(&app).branch, c.after)
		testing.expect_value(t, app.branches.reads, 0)
	}
}
