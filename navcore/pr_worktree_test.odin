package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

// Review worktrees (pr_worktree.odin) on scratch repositories: a bare "remote" with a
// PR head at refs/pull/7/head and a clone as the user's checkout. The checkout's refs,
// HEAD, index, files, and FETCH_HEAD stay as they were through create, move, and
// remove; a hooks folder the PR brings does not run; only zdit's own clean worktree is
// moved or removed.

@(private = "file")
wt_sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

@(private = "file")
WT_REPO :: Gh_Repo{host = "github.example", owner = "example", name = "widgets"}

@(private = "file")
WT_FIXTURE :: `set -e
git init -q --bare -b main remote.git
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
printf 'base\n' > a.txt
printf 'build/\n' > .gitignore
git add -A
git commit -q -m base
git remote add origin https://github.example/example/widgets.git
git config url."$(cd .. && pwd)/remote.git".insteadOf https://github.example/example/widgets.git
git push -q origin main
git checkout -q -b feature
printf 'pr one\n' >> a.txt
mkdir hooks
printf '#!/bin/sh\ntouch "%s/HOOK_RAN"\n' "$(cd .. && pwd)" > hooks/post-checkout
chmod +x hooks/post-checkout
git add -A
git commit -q -m 'pr one'
git push -q origin feature:refs/pull/7/head
git checkout -q main
git branch -q -D feature
git config core.hooksPath hooks
mkdir hooks
printf '#!/bin/sh\ntouch "%s/HOOK_RAN"\n' "$(cd .. && pwd)" > hooks/post-checkout
chmod +x hooks/post-checkout
printf 'local edit\n' >> a.txt
`

// What a review must not change in the user's checkout.
@(private = "file")
wt_state :: proc(work: string) -> string {
	out, _ := wt_sh(work, "git for-each-ref --format='%(refname) %(objectname)'; git rev-parse HEAD; git symbolic-ref HEAD; git status --porcelain=v1 --untracked-files=all; git diff; test -e \"$(git rev-parse --git-path FETCH_HEAD)\" && echo FETCH_HEAD; true")
	return out
}

@(test)
test_review_worktree :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zdit-review-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	if out, ok := wt_sh(dir, WT_FIXTURE); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	// The path git reports (the temp folder may be behind a symlink).
	top, _ := wt_sh(fmt.tprintf("%s/work", dir), "git rev-parse --show-toplevel")
	work := strings.trim_space(top)
	head1, _ := wt_sh(dir, "git -C remote.git rev-parse refs/pull/7/head")
	head1 = strings.trim_space(head1)
	before := wt_state(work)

	// The remote is the one whose URL names the PR's repository, host included; another
	// repository or host has none (no fallback to origin).
	other := review_plan(work, 7, {host = "github.example", owner = "other", name = "widgets"})
	testing.expect_value(t, other.remote, "")
	testing.expectf(t, strings.contains(other.why, "github.example/other/widgets"), "why: %s", other.why)
	testing.expect_value(t, review_plan(work, 7, {host = "github.com", owner = "example", name = "widgets"}).remote, "")

	// Nothing there yet: it can be made, from origin.
	p := review_plan(work, 7, WT_REPO)
	testing.expect_value(t, p.at, Review_Where.Absent)
	testing.expect_value(t, p.main, work)
	testing.expect_value(t, p.path, fmt.tprintf("%s-worktrees/pr-7", work))
	testing.expect_value(t, p.remote, "origin")

	base1, _ := wt_sh(dir, "git -C remote.git rev-parse refs/heads/main")
	base1 = strings.trim_space(base1)
	why := review_create(p, head1, base1)
	testing.expectf(t, why == "", "create: %s", why)
	if m, ok := review_marker_read(p.path); testing.expect(t, ok) {
		testing.expect_value(t, m.base, base1)
	}
	data, _ := os.read_entire_file(fmt.tprintf("%s/a.txt", p.path), context.temp_allocator)
	testing.expect_value(t, string(data), "base\npr one\n")
	testing.expect(t, !os.exists(fmt.tprintf("%s/HOOK_RAN", dir)), "a hook ran")
	testing.expect_value(t, wt_state(work), before)
	data, _ = os.read_entire_file(fmt.tprintf("%s/a.txt", work), context.temp_allocator)
	testing.expect_value(t, string(data), "base\nlocal edit\n")

	// Made by zdit for #7 of example/widgets: another repository's #7 is not it.
	fork := review_plan(work, 7, {host = "github.example", owner = "fork", name = "widgets"})
	testing.expectf(t, fork.at == .Foreign && strings.contains(fork.why, "github.example/example/widgets"), "fork: %v %s", fork.at, fork.why)
	testing.expect_value(t, review_plan(work, 7, WT_REPO).at, Review_Where.Ours)

	// Made by zdit for #7: reused, not made again.
	p = review_plan(work, 7, {})
	testing.expect_value(t, p.at, Review_Where.Ours)
	testing.expect_value(t, p.pinned, head1)
	testing.expect_value(t, p.head, head1)
	testing.expect(t, p.detached)
	testing.expect(t, review_create(p, head1) != "", "created twice")

	// The PR moves on: ls-remote sees it; zdit's worktree stays where it was.
	if out, ok := wt_sh(dir, `set -e
git clone -q remote.git other
cd other
git config user.email t@example.com
git config user.name T
git fetch -q origin refs/pull/7/head
git checkout -q FETCH_HEAD
printf 'pr two\n' >> a.txt
git commit -q -am 'pr two'
git push -q origin HEAD:refs/pull/7/head`); !testing.expectf(t, ok, "push: %s", out) {
		return
	}
	head2, _ := wt_sh(dir, "git -C remote.git rev-parse refs/pull/7/head")
	head2 = strings.trim_space(head2)
	remote_head, rwhy := review_remote_head(p.main, p.remote, 7)
	testing.expectf(t, rwhy == "", "ls-remote: %s", rwhy)
	testing.expect_value(t, remote_head, head2)
	testing.expect_value(t, review_plan(work, 7, {}).head, head1)

	// The base moves on too: its commit is fetched by id, with no ref written.
	if out, ok := wt_sh(dir, `set -e
cd other
git checkout -q -b base2 origin/main
printf 'main two\n' > b.txt
git add b.txt
git commit -q -m 'main two'
git push -q origin HEAD:main`); !testing.expectf(t, ok, "push main: %s", out) {
		return
	}
	base2, _ := wt_sh(dir, "git -C remote.git rev-parse refs/heads/main")
	base2 = strings.trim_space(base2)
	_, has_before := wt_sh(work, strings.concatenate({"git cat-file -e ", base2, "^{commit}"}, context.temp_allocator))
	testing.expect(t, !has_before, "the new base is here before the fetch")
	why = review_fetch_commit(work, "origin", base2)
	testing.expectf(t, why == "", "fetch base: %s", why)
	_, has_after := wt_sh(work, strings.concatenate({"git cat-file -e ", base2, "^{commit}"}, context.temp_allocator))
	testing.expect(t, has_after, "the new base was not fetched")
	testing.expect_value(t, wt_state(work), before)

	// Moving needs a clean worktree: an untracked file stops it.
	_ = os.write_entire_file(fmt.tprintf("%s/notes.txt", p.path), "mine\n")
	why = review_move(p, head2)
	testing.expectf(t, strings.contains(why, "1 untracked file"), "move with an untracked file: %q", why)
	testing.expect_value(t, review_plan(work, 7, {}).head, head1)
	_ = os.remove(fmt.tprintf("%s/notes.txt", p.path))
	// Ignored files do not stop a move.
	_ = os.make_directory_all(fmt.tprintf("%s/build", p.path))
	_ = os.write_entire_file(fmt.tprintf("%s/build/out.o", p.path), "x")
	why = review_move(p, head2)
	testing.expectf(t, why == "", "move: %s", why)
	p = review_plan(work, 7, {})
	testing.expect_value(t, p.head, head2)
	testing.expect_value(t, p.pinned, head2)
	testing.expect(t, !os.exists(fmt.tprintf("%s/HOOK_RAN", dir)), "a hook ran")
	testing.expect_value(t, wt_state(work), before)

	// Removing would delete the ignored file: kept. Without it: removed.
	why = review_remove(p)
	testing.expectf(t, strings.contains(why, "1 ignored file"), "remove with an ignored file: %q", why)
	testing.expect(t, os.exists(p.path))
	_ = os.remove_all(fmt.tprintf("%s/build", p.path))
	_ = os.write_entire_file(fmt.tprintf("%s/a.txt", p.path), "edited\n")
	why = review_remove(p)
	testing.expectf(t, strings.contains(why, "1 changed file"), "remove with an edit: %q", why)
	_, _ = wt_sh(p.path, "git checkout -q -- a.txt")
	why = review_remove(p)
	testing.expectf(t, why == "", "remove: %s", why)
	testing.expect(t, !os.exists(p.path))
	after := review_plan(work, 7, {})
	testing.expectf(t, after.at == .Absent, "after remove: %v %s", after.at, after.why)
	testing.expect_value(t, wt_state(work), before)

	// What zdit did not make is left alone: a folder, and a worktree the user made.
	_ = os.make_directory_all(fmt.tprintf("%s-worktrees/pr-8", work))
	p8 := review_plan(work, 8, {})
	testing.expect_value(t, p8.at, Review_Where.Foreign)
	testing.expect(t, review_create(p8, head1) != "")
	testing.expect(t, review_remove(p8) != "")
	if out, ok := wt_sh(work, fmt.tprintf("git worktree add -q --detach ../work-worktrees/pr-9 %s", head1)); !testing.expectf(t, ok, "user worktree: %s", out) {
		return
	}
	p9 := review_plan(work, 9, {})
	testing.expect_value(t, p9.at, Review_Where.Foreign)
	testing.expect(t, review_remove(p9) != "")
	testing.expect(t, os.exists(p9.path))
	// A marker for another PR does not make it #9's.
	testing.expect(t, review_marker_write(p9.path, {number = 3, head = head1, remote = "origin"}) == "")
	testing.expect_value(t, review_plan(work, 9, {}).at, Review_Where.Foreign)
}

@(test)
test_review_pick_remote :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zdit-review-remote-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	_, ok := wt_sh(dir, `set -e
git init -q -b main .
git remote add origin git@github.com:me/widgets.git
git remote add upstream https://github.com/Example/Widgets.git`)
	if !testing.expect(t, ok) {
		return
	}
	r, why := review_pick_remote(dir, {owner = "example", name = "widgets"})
	testing.expect_value(t, r, "upstream")
	testing.expect_value(t, why, "")
	r, _ = review_pick_remote(dir, {host = "github.com", owner = "me", name = "widgets"})
	testing.expect_value(t, r, "origin")
	// Another repository, another host, or none known: no remote, never origin.
	r, why = review_pick_remote(dir, {owner = "other", name = "widgets"})
	testing.expect_value(t, r, "")
	testing.expect(t, len(why) > 0)
	r, _ = review_pick_remote(dir, {host = "github.example", owner = "me", name = "widgets"})
	testing.expect_value(t, r, "")
	r, _ = review_pick_remote(dir, {})
	testing.expect_value(t, r, "")
	testing.expect(t, review_oid_ok("0123456789abcdef0123456789abcdef01234567"))
	testing.expect(t, !review_oid_ok("0123456789ABCDEF0123456789abcdef01234567"))
	testing.expect(t, !review_oid_ok("--upload-pack=x"))
}
