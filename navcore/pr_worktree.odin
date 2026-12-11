package navcore

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// Review worktrees: the one place where zdit writes Git state, and only after the user
// confirmed it (the app asks). A pull request is reviewed in its own linked worktree at
// <main checkout>-worktrees/pr-<N>, detached at the PR head commit GitHub reported (the
// pinned head), opened as its own project session. The user's checkout, its branches,
// its index, and its files are never touched:
//   - fetch writes no ref and no FETCH_HEAD (--no-write-fetch-head, --refmap= turns off
//     the remote-tracking updates); the objects it brings are kept by the worktree's HEAD;
//   - `git worktree add --detach` creates no branch;
//   - every git command here runs with core.hooksPath=/dev/null: a PR can bring a hooks
//     folder that a configured core.hooksPath points into, and a checkout would run it.
// A marker file in the worktree's own Git folder (<common>/worktrees/pr-<N>/zdit-review)
// says zdit made it for that PR. Only a marked worktree is reused, moved to a newer
// head, or removed. Moving needs a clean worktree (tracked and untracked files); removal
// needs it clean including ignored files (`git worktree remove` would delete those), and
// never uses --force. Everything here runs git and waits: call it from a worker thread.
// Strings are allocated with context.allocator.

REVIEW_MARKER :: "zdit-review"

Review_Where :: enum u8 {
	Absent, // no folder and no worktree at the path: it can be created
	Ours, // a worktree zdit made for this PR
	Foreign, // something else is there: zdit does not touch it
	Stale, // git lists a worktree there but its folder is gone
}

Review_Plan :: struct {
	number:   int,
	main:     string, // the main checkout (first in `git worktree list`)
	path:     string, // <main>-worktrees/pr-<number>
	remote:   string, // the remote the PR is fetched from
	at:       Review_Where,
	head:     string, // Ours: the commit its HEAD is at
	pinned:   string, // Ours: the PR head it was made for or last moved to (its marker)
	base:     string, // Ours: the PR's base commit then (its marker; "" for an older marker)
	repo_id:  string, // host/owner/name of the PR's repository (Absent: the one asked for; Ours: its marker's)
	detached: bool, // Ours: HEAD is not on a branch
	why:      string, // when it cannot go on: what is wrong
}

@(private)
Worktree_Entry :: struct {
	path:     string,
	head:     string,
	branch:   string,
	detached: bool,
	bare:     bool,
	locked:   bool,
	prunable: bool, // git says its folder is gone
}

// Runs git in `dir` with hooks off; `pid` (optional) is set while it runs so another
// thread can stop it. Returns stdout, and on failure a short reason from stderr.
@(private)
review_git :: proc(dir: string, args: []string, pid: ^i32 = nil) -> (out: string, why: string, ok: bool) {
	cmd := make([dynamic]string, 0, len(args) + 8, context.temp_allocator)
	append(&cmd, "git", "--no-optional-locks", "-c", "core.hooksPath=/dev/null", "-c", "advice.detachedHead=false", "-c", "core.quotepath=off")
	append(&cmd, ..args)
	state, sout, serr, err := process_exec({working_dir = dir, command = cmd[:]}, context.temp_allocator, pid)
	if err != nil {
		return "", fmt.aprintf("cannot run git: %v", err), false
	}
	if !state.exited || state.exit_code != 0 {
		msg := strings.trim_space(string(serr))
		if i := strings.last_index(msg, "fatal: "); i >= 0 {
			msg = msg[i + len("fatal: "):]
		} else if e := strings.last_index(msg, "error: "); e >= 0 {
			msg = msg[e + len("error: "):]
		}
		if nl := strings.index_byte(msg, '\n'); nl >= 0 {
			msg = msg[:nl]
		}
		if len(msg) > 240 {
			msg = msg[:240]
		}
		if len(msg) == 0 {
			msg = fmt.tprintf("exit %d", state.exit_code)
		}
		return "", fmt.aprintf("git %s: %s", args[0], msg), false
	}
	return strings.clone(string(sout)), "", true
}

// Whether `s` is a full commit id (SHA-1 or SHA-256).
review_oid_ok :: proc(s: string) -> bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

@(private)
review_worktrees :: proc(root: string, pid: ^i32 = nil) -> (list: [dynamic]Worktree_Entry, why: string, ok: bool) {
	out: string
	out, why, ok = review_git(root, {"worktree", "list", "--porcelain", "-z"}, pid)
	if !ok {
		return
	}
	cur: Worktree_Entry
	have := false
	for line in strings.split(out, "\x00", context.temp_allocator) {
		if len(line) == 0 {
			if have {
				append(&list, cur)
			}
			cur, have = {}, false
			continue
		}
		key, _, val := strings.partition(line, " ")
		switch key {
		case "worktree":
			cur.path, have = strings.clone(val), true
		case "HEAD":
			cur.head = strings.clone(val)
		case "branch":
			cur.branch = strings.clone(val)
		case "detached":
			cur.detached = true
		case "bare":
			cur.bare = true
		case "locked":
			cur.locked = true
		case "prunable":
			cur.prunable = true
		}
	}
	if have {
		append(&list, cur)
	}
	if len(list) == 0 {
		return list, strings.clone("git worktree list: no worktrees"), false
	}
	return list, "", true
}

// The review worktree's path for PR `number` of the repository with main checkout `main`.
review_path :: proc(main: string, number: int) -> string {
	return fmt.aprintf("%s-worktrees/pr-%d", strings.trim_right(main, "/"), number)
}

// The remote to fetch PR heads from: the one whose configured URL names `repo` (the
// PR's base repository, host included). Never another remote: an origin that points
// elsewhere (a fork, another host) would fetch other commits under the same number.
// The URLs are read as configured (`git config`), before any url.<x>.insteadOf rewrite.
@(private)
review_pick_remote :: proc(root: string, repo: Gh_Repo) -> (remote, why: string) {
	if len(repo.owner) == 0 || len(repo.name) == 0 {
		return "", strings.clone("the PR's repository is not known; read the PRs again (r)")
	}
	r := repo
	if len(r.host) == 0 {
		r.host = "github.com"
	}
	out, w, ok := review_git(root, {"config", "--get-regexp", `^remote\..*\.url$`})
	if !ok && len(out) == 0 && !strings.has_suffix(w, "exit 1") {
		return "", w
	}
	lines := strings.builder_make(context.temp_allocator)
	for line in strings.split_lines(out, context.temp_allocator) {
		key, _, url := strings.partition(line, " ")
		if !strings.has_prefix(key, "remote.") || !strings.has_suffix(key, ".url") || len(key) <= len("remote..url") {
			continue
		}
		fmt.sbprintf(&lines, "%s\t%s (fetch)\n", key[len("remote."):len(key) - len(".url")], strings.trim_space(url))
	}
	if name := gh_remote_for(strings.to_string(lines), r); len(name) > 0 {
		return strings.clone(name), ""
	}
	return "", fmt.aprintf("no Git remote here points at %s/%s/%s, the PR's repository; add one (git remote add upstream https://%s/%s/%s.git), then try again", r.host, r.owner, r.name, r.host, r.owner, r.name)
}

Review_Marker :: struct {
	number: int,
	head:   string,
	remote: string,
	base:   string, // the PR's base commit when the review was made or moved ("" unknown)
	repo:   string, // host/owner/name of the PR's base repository ("" an older marker)
}

@(private)
review_git_dir :: proc(path: string, pid: ^i32 = nil) -> (dir: string, why: string, ok: bool) {
	out: string
	out, why, ok = review_git(path, {"rev-parse", "--absolute-git-dir"}, pid)
	if ok {
		dir = strings.trim_space(out)
	}
	return
}

review_marker_read :: proc(path: string, pid: ^i32 = nil) -> (m: Review_Marker, ok: bool) {
	gd, _, gok := review_git_dir(path, pid)
	if !gok {
		return
	}
	data, err := os.read_entire_file(fmt.tprintf("%s/%s", gd, REVIEW_MARKER), context.temp_allocator)
	if err != nil {
		return
	}
	for line in strings.split_lines(string(data), context.temp_allocator) {
		key, _, val := strings.partition(line, " ")
		switch key {
		case "pr":
			m.number, _ = strconv.parse_int(val, 10)
		case "head":
			m.head = strings.clone(val)
		case "remote":
			m.remote = strings.clone(val)
		case "base":
			if review_oid_ok(val) {
				m.base = strings.clone(val)
			}
		case "repo":
			m.repo = strings.clone(val)
		}
	}
	return m, m.number > 0 && review_oid_ok(m.head)
}

@(private)
review_marker_write :: proc(path: string, m: Review_Marker) -> (why: string) {
	gd, w, ok := review_git_dir(path)
	if !ok {
		return w
	}
	text := fmt.tprintf("zdit review worktree\npr %d\nhead %s\nremote %s\nbase %s\nrepo %s\n", m.number, m.head, m.remote, m.base, m.repo)
	file := fmt.tprintf("%s/%s", gd, REVIEW_MARKER)
	tmp := fmt.tprintf("%s.tmp", file)
	if err := os.write_entire_file(tmp, transmute([]u8)text); err != nil {
		return fmt.aprintf("cannot write %s: %v", file, err)
	}
	if err := os.rename(tmp, file); err != nil {
		_ = os.remove(tmp)
		return fmt.aprintf("cannot write %s: %v", file, err)
	}
	return ""
}

// What is at PR `number`'s review path, and what may happen there. Reads only.
review_plan :: proc(root: string, number: int, repo: Gh_Repo) -> (p: Review_Plan) {
	p.number = number
	if number <= 0 {
		p.at, p.why = .Foreign, strings.clone("no PR number")
		return
	}
	list, why, ok := review_worktrees(root)
	if !ok {
		p.at, p.why = .Foreign, why
		return
	}
	p.main = list[0].path
	p.path = review_path(p.main, number)
	p.remote, p.why = review_pick_remote(p.main, repo)
	if len(repo.owner) > 0 && len(repo.name) > 0 {
		p.repo_id = strings.to_lower(fmt.tprintf("%s/%s/%s", repo.host if len(repo.host) > 0 else "github.com", repo.owner, repo.name))
	}
	entry: ^Worktree_Entry
	for &e in list {
		if e.path == p.path {
			entry = &e
		}
	}
	exists := os.exists(p.path)
	switch {
	case entry != nil && !exists:
		p.at = .Stale
		p.why = fmt.aprintf("git still lists a worktree at %s, but the folder is gone (git worktree prune clears it)", p.path)
	case entry != nil:
		m, mok := review_marker_read(p.path)
		if !mok || m.number != number {
			p.at = .Foreign
			p.why = fmt.aprintf("%s is a worktree that zdit did not make for PR #%d; zdit leaves it alone", p.path, number)
			return
		}
		// The same number on another repository (a fork's PR #7 and upstream's) is not
		// this PR: its marker says which repository it is of.
		if len(p.repo_id) > 0 && len(m.repo) > 0 && !strings.equal_fold(m.repo, p.repo_id) {
			p.at = .Foreign
			p.why = fmt.aprintf("%s is the review of PR #%d of %s, not of %s; zdit leaves it alone", p.path, number, m.repo, p.repo_id)
			return
		}
		if len(p.repo_id) > 0 && len(m.repo) == 0 && p.remote != m.remote {
			p.at = .Foreign
			p.why = fmt.aprintf("%s was made from the remote %s, which does not point at %s; zdit leaves it alone", p.path, m.remote, p.repo_id)
			return
		}
		if len(m.repo) > 0 {
			p.repo_id = m.repo
		}
		p.at = .Ours
		p.head = entry.head
		p.detached = entry.detached
		p.pinned = m.head
		p.base = m.base
		if len(m.remote) > 0 {
			p.remote = m.remote
			p.why = ""
		}
	case exists:
		p.at = .Foreign
		p.why = fmt.aprintf("%s exists and is not a review worktree; zdit leaves it alone", p.path)
	case:
		p.at = .Absent
	}
	return
}

// Fetches PR `number`'s head from `remote` into `main`'s object store, without writing
// a ref, and checks that `oid` is there. When the PR moved on since `oid` was read, the
// commit is fetched by its id (GitHub serves commits of a PR's past heads).
@(private)
review_fetch :: proc(main, remote: string, number: int, oid: string, pid: ^i32) -> (why: string) {
	FETCH :: []string{"fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--refmap=", "--no-recurse-submodules", "--no-auto-maintenance"}
	has :: proc(main, oid: string) -> bool {
		_, _, ok := review_git(main, {"cat-file", "-e", strings.concatenate({oid, "^{commit}"}, context.temp_allocator)})
		return ok
	}
	if has(main, oid) {
		return ""
	}
	args := make([dynamic]string, context.temp_allocator)
	append(&args, ..FETCH)
	append(&args, remote, fmt.tprintf("refs/pull/%d/head", number))
	_, w, ok := review_git(main, args[:], pid)
	if ok && has(main, oid) {
		return ""
	}
	resize(&args, len(FETCH))
	append(&args, remote, oid)
	_, w2, ok2 := review_git(main, args[:], pid)
	if ok2 && has(main, oid) {
		return ""
	}
	switch {
	case !ok && !ok2:
		return w
	case !ok2:
		return fmt.aprintf("the PR head %s is not on %s any more (%s); read the PR again", oid[:min(len(oid), 7)], remote, w2)
	}
	return fmt.aprintf("the PR head %s is not on %s any more; read the PR again", oid[:min(len(oid), 7)], remote)
}

// Fetches commit `oid` (the PR's base) from `remote` into `main`'s object store, without
// writing a ref, when it is not there. The review's diff starts at the merge base of the
// base and the head, so both must be here.
review_fetch_commit :: proc(main, remote, oid: string, pid: ^i32 = nil) -> (why: string) {
	if !review_oid_ok(oid) {
		return strings.clone("the PR has no base commit id")
	}
	if _, _, ok := review_git(main, {"cat-file", "-e", strings.concatenate({oid, "^{commit}"}, context.temp_allocator)}); ok {
		return ""
	}
	_, w, ok := review_git(main, {"fetch", "--quiet", "--no-tags", "--no-write-fetch-head", "--refmap=", "--no-recurse-submodules", "--no-auto-maintenance", remote, oid}, pid)
	if !ok {
		return w
	}
	if _, _, has := review_git(main, {"cat-file", "-e", strings.concatenate({oid, "^{commit}"}, context.temp_allocator)}); !has {
		return fmt.aprintf("%s did not send the base commit %s", remote, oid[:7])
	}
	return ""
}

// Creates the review worktree of `p` (from review_plan: Absent), detached at `oid`, and
// fetches the PR's base commit `base` too ("" none known).
review_create :: proc(p: Review_Plan, oid: string, base := "", pid: ^i32 = nil) -> (why: string) {
	switch {
	case p.at != .Absent:
		return strings.clone(p.why if len(p.why) > 0 else "the review worktree exists")
	case !review_oid_ok(oid):
		return strings.clone("the PR has no head commit id")
	case len(p.remote) == 0:
		return strings.clone(p.why if len(p.why) > 0 else "no remote to fetch from")
	}
	// Again right before writing: the plan was read a while ago (the question).
	if again := review_plan(p.main, p.number, {}); again.at != .Absent || again.path != p.path {
		return strings.clone(again.why if len(again.why) > 0 else "the review path is in use now")
	}
	if w := review_fetch(p.main, p.remote, p.number, oid, pid); len(w) > 0 {
		return w
	}
	if len(base) > 0 {
		if w := review_fetch_commit(p.main, p.remote, base, pid); len(w) > 0 {
			return w
		}
	}
	parent := p.path[:strings.last_index_byte(p.path, '/')]
	if err := os.make_directory_all(parent); err != nil && !os.is_dir(parent) {
		return fmt.aprintf("cannot make %s: %v", parent, err)
	}
	if _, w, ok := review_git(p.main, {"worktree", "add", "--quiet", "--detach", p.path, oid}, pid); !ok {
		return w
	}
	return review_marker_write(p.path, {number = p.number, head = oid, remote = p.remote, base = base, repo = p.repo_id})
}

// What makes the worktree at `path` not clean: tracked changes, untracked files, and
// (with `ignored`) ignored files, with a few names; "" when clean.
review_dirty :: proc(path: string, ignored: bool) -> (why: string) {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "status", "--porcelain=v1", "-z", "--untracked-files=all")
	if ignored {
		append(&args, "--ignored=matching")
	}
	out, w, ok := review_git(path, args[:])
	if !ok {
		return w
	}
	changed, untracked, ign := 0, 0, 0
	names := make([dynamic]string, context.temp_allocator)
	entries := strings.split(out, "\x00", context.temp_allocator)
	for i := 0; i < len(entries); i += 1 {
		e := entries[i]
		if len(e) < 4 {
			continue
		}
		switch e[:2] {
		case "??":
			untracked += 1
		case "!!":
			ign += 1
		case:
			changed += 1
			if e[0] == 'R' || e[0] == 'C' {
				i += 1 // the source path of a rename or copy
			}
		}
		if len(names) < 3 {
			append(&names, e[3:])
		}
	}
	if changed + untracked + ign == 0 {
		return ""
	}
	parts := make([dynamic]string, context.temp_allocator)
	plural :: proc(n: int, one, many: string) -> string {
		return fmt.tprintf("%d %s", n, one if n == 1 else many)
	}
	if changed > 0 {
		append(&parts, plural(changed, "changed file", "changed files"))
	}
	if untracked > 0 {
		append(&parts, plural(untracked, "untracked file", "untracked files"))
	}
	if ign > 0 {
		append(&parts, plural(ign, "ignored file", "ignored files"))
	}
	return fmt.aprintf("%s (%s)", strings.join(parts[:], ", ", context.temp_allocator), strings.join(names[:], ", ", context.temp_allocator))
}

// The PR head on the remote now (`git ls-remote`; reads only), or why it is not known.
review_remote_head :: proc(main, remote: string, number: int, pid: ^i32 = nil) -> (oid, why: string) {
	ref := fmt.tprintf("refs/pull/%d/head", number)
	out, w, ok := review_git(main, {"ls-remote", "--quiet", remote, ref}, pid)
	if !ok {
		return "", w
	}
	for line in strings.split_lines(out, context.temp_allocator) {
		id, _, name := strings.partition(line, "\t")
		if name == ref && review_oid_ok(id) {
			return strings.clone(id), ""
		}
	}
	return "", fmt.aprintf("%s has no %s", remote, ref)
}

// Moves the review worktree of `p` (Ours) to `oid`, the PR's newer head, with `base` the
// PR's base commit now ("" keeps the one it has). Only when it is detached and has no
// changed or untracked files.
review_move :: proc(p: Review_Plan, oid: string, base := "", pid: ^i32 = nil) -> (why: string) {
	switch {
	case p.at != .Ours:
		return strings.clone(p.why if len(p.why) > 0 else "not a review worktree of zdit")
	case !p.detached:
		return fmt.aprintf("%s is on a branch now; zdit moves only a detached review", p.path)
	case !review_oid_ok(oid):
		return strings.clone("no new head commit id")
	}
	if d := review_dirty(p.path, false); len(d) > 0 {
		return fmt.aprintf("the review worktree has local work: %s. Keep it, or clean it and move again", d)
	}
	if w := review_fetch(p.main, p.remote, p.number, oid, pid); len(w) > 0 {
		return w
	}
	new_base := base if len(base) > 0 else p.base
	if len(new_base) > 0 {
		if w := review_fetch_commit(p.main, p.remote, new_base, pid); len(w) > 0 {
			return w
		}
	}
	if _, w, ok := review_git(p.path, {"checkout", "--quiet", "--detach", oid}, pid); !ok {
		return w
	}
	return review_marker_write(p.path, {number = p.number, head = oid, remote = p.remote, base = new_base, repo = p.repo_id})
}

// Removes the review worktree of `p` (Ours), only when nothing would be lost: no
// changed, untracked, or ignored files. Never forced.
review_remove :: proc(p: Review_Plan, pid: ^i32 = nil) -> (why: string) {
	if p.at != .Ours {
		return strings.clone(p.why if len(p.why) > 0 else "not a review worktree of zdit")
	}
	again := review_plan(p.main, p.number, {})
	if again.at != .Ours || again.path != p.path {
		return strings.clone(again.why if len(again.why) > 0 else "the review worktree changed")
	}
	if d := review_dirty(p.path, true); len(d) > 0 {
		return fmt.aprintf("kept: the review worktree has files that removing would lose: %s", d)
	}
	if _, w, ok := review_git(p.main, {"worktree", "remove", p.path}, pid); !ok {
		return w
	}
	return ""
}
