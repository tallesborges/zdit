package main

import "core:fmt"
import "core:strings"

import nav "../navcore"

// PR reviews in this window (navcore/prs.odin, navcore/pr_worktree.odin). A review is
// its own project session at the review worktree (<repo>-worktrees/pr-<N>): its files,
// Cmd-P, search, go-to, terminal, and chat are the PR's real files. It is not added to
// the recent projects. The project it was opened from keeps its tabs, edits, places,
// chat, and shells as they were.
//
// Every step that writes Git state asks first: fetching and making the worktree, moving
// it to a newer PR head, and removing it. Moving needs no unsaved edits in the review;
// removing needs none, no running shell in it, and a worktree with nothing that would
// be lost (navcore checks Git, here the session). Leave only switches back: the
// worktree and its session stay.

// After the events: the review step navcore left for the app.
prs_after :: proc(st: ^State) {
	r := nav.prs_request_take(&st.app)
	if r.kind == .None {
		return
	}
	defer nav.prs_request_free(&r)
	st.dirty = true
	app := &st.app
	ask := st.ask if st.ask != nil else ask_alert
	switch r.kind {
	case .None:
	case .Create:
		title := fmt.tprintf("Fetch PR #%d and open it for review?", r.number)
		info := fmt.tprintf("zdit runs git fetch from %s for the PR head %s (no branch, tag, or FETCH_HEAD is written) and makes a new worktree at %s, detached at that commit. Your checkout, its branches, and its files are not touched. Leaving the review keeps the worktree; removing it is a separate step.", r.remote, nav.prs_short(r.head), r.path)
		if !ask(title, info, "Fetch and Open") {
			nav.set_message(app, "PR #%d: nothing fetched, no worktree made", r.number)
			return
		}
		nav.prs_review_create(app, r)
	case .Open:
		review_open(st, r)
	case .Move:
		if why := review_session_busy(st.sess, false); len(why) > 0 {
			nav.set_message(app, "PR #%d has a newer head %s; to move the review there, first %s", r.number, nav.prs_short(r.head), why)
			return
		}
		title := fmt.tprintf("Move the PR #%d review to its new head?", r.number)
		info := fmt.tprintf("The PR head on %s is now %s; this review is at %s. zdit fetches it and checks it out in the review worktree %s, which has no local changes. Your checkout is not touched.", r.remote, nav.prs_short(r.head), nav.prs_short(r.old), r.path)
		if !ask(title, info, "Move to New Head") {
			nav.set_message(app, "PR #%d: the review stays at %s", r.number, nav.prs_short(r.old))
			return
		}
		nav.prs_review_move(app, r)
	case .Remove:
		review_remove(st, r, ask)
	case .Fetch_Base:
		title := fmt.tprintf("Fetch the base commit of PR #%d?", r.number)
		info := fmt.tprintf("The review's diff starts at the merge base of the PR's base commit %s and its head; this repository does not have the base. zdit runs git fetch from %s for that commit only (no branch, tag, or FETCH_HEAD is written). Your checkout is not touched.", nav.prs_short(r.base), r.remote)
		if !ask(title, info, "Fetch Base") {
			nav.set_message(app, "PR #%d: nothing fetched", r.number)
			return
		}
		nav.prs_review_fetch_base(app, r)
	case .Submit:
		title := fmt.tprintf("Submit your review of PR #%d as %s?", r.number, r.yes)
		if !ask(title, r.info, r.yes) {
			nav.set_message(app, "PR #%d: nothing sent; the summary stays in the box", r.number)
			return
		}
		nav.prr_submit_confirmed(app)
	}
}

// Why the review session `s` cannot lose its worktree now: "" when nothing would be
// lost; with `shell`, a running shell counts too.
review_session_busy :: proc(s: ^Session, shell: bool) -> string {
	if s == nil {
		return ""
	}
	if dirty := nav.edit_dirty_paths(&s.app); len(dirty) > 0 {
		return fmt.tprintf("save or drop the unsaved edits in the review (%s)", dirty[0])
	}
	if n := nav.prr_unsent(&s.app); n > 0 {
		return fmt.tprintf("save or clear the %d unsent review %s (comments, replies, or the summary)", n, "box" if n == 1 else "boxes")
	}
	if shell && terminal_running(&s.term) {
		return "end the shell in the review's terminal"
	}
	return ""
}

// Shows the review worktree of `r` as a session (made now, or shown again). A review is
// one PR of one repository at one worktree: a session there that reviews another PR
// (another number or repository) is left as it is, and only an overview read for the
// same repository is copied, never one of another repository's PR with that number.
review_open :: proc(st: ^State, r: nav.Prs_Request) {
	origin := st.app.root
	if st.app.prs.review.on {
		origin = st.app.prs.review.origin
	}
	overview := ""
	if d := nav.prs_overview_for(&st.app, r.repo, r.number); d != nil {
		overview = string(d.text)
	}
	if s := session_of(st, r.path); s != nil && s.app.prs.review.on {
		rv := &s.app.prs.review
		if rv.number != r.number || !nav.gh_repo_same(rv.repo, r.repo) || rv.path != r.path {
			nav.set_message(&st.app, "PR #%d: %s is open here as the review of PR #%d of %s/%s; it stays as it is (close that project to open this one)", r.number, nav.project_name(r.path), rv.number, rv.repo.owner, rv.repo.name)
			return
		}
	}
	s := project_open_unrecorded(st, r.path)
	if s == nil {
		return // the reason is in the message
	}
	if !s.app.prs.review.on {
		nav.prs_review_begin(&s.app, r, origin)
		nav.prs_review_show_overview(&s.app, r.number, overview)
	}
	session_activate(st, s)
	nav.set_message(&st.app, "Reviewing PR #%d at %s. Cmd-P \"back to the project\" leaves; the worktree stays", r.number, nav.prs_short(s.app.prs.review.pinned))
}

// Leave: back to the project the review was opened from (opened again when it was
// closed). The review session and its worktree stay.
review_leave :: proc(st: ^State) {
	rv := &st.app.prs.review
	if !rv.on {
		nav.set_message(&st.app, "not a PR review: open one from the PRs tab (Cmd-8, w)")
		return
	}
	number, path := rv.number, strings.clone(rv.path, context.temp_allocator)
	origin := strings.clone(rv.origin, context.temp_allocator)
	if s := session_of(st, origin); s != nil {
		session_activate(st, s)
	} else {
		project_open_here(st, origin, changes = false)
	}
	nav.set_message(&st.app, "left the PR #%d review; its worktree stays at %s (Cmd-Shift-O shows it again)", number, path)
}

// After navcore found the worktree removable: asks, closes its session, then removes it
// from the project the review came from.
@(private = "file")
review_remove :: proc(st: ^State, r: nav.Prs_Request, ask: proc(title, info, yes: string) -> bool) {
	target := session_of(st, r.path)
	if why := review_session_busy(target, true); len(why) > 0 {
		nav.set_message(&st.app, "PR #%d review worktree kept: first %s", r.number, why)
		return
	}
	title := fmt.tprintf("Remove the PR #%d review worktree?", r.number)
	info := fmt.tprintf("zdit deletes %s with git worktree remove (never forced). It has no changed, untracked, or ignored files, so nothing is lost; the commits stay on GitHub, and opening the PR's review again fetches them.%s", r.path, " Its project closes first." if target != nil else "")
	if !ask(title, info, "Remove Worktree") {
		nav.set_message(&st.app, "PR #%d: the review worktree stays", r.number)
		return
	}
	origin := st.sess
	if target != nil {
		root := target.app.prs.review.origin
		if len(root) == 0 || root == r.path {
			root = r.main
		}
		root = strings.clone(root, context.temp_allocator)
		origin = session_of(st, root)
		if origin == nil || origin == target {
			project_open_here(st, root, changes = false)
			origin = session_of(st, root)
		}
		if origin == nil || origin == target {
			nav.set_message(&st.app, "PR #%d: cannot open %s to remove the review from", r.number, root)
			return
		}
		session_activate(st, origin)
		if !project_close(st, r.path) {
			return // the reason is in the message
		}
	}
	nav.prs_review_remove(&origin.app, r)
}
