package main

import nav "../navcore"

// The Branches tab (navcore/branches.odin) asks for a worktree to be shown: it becomes a
// project of this window. The project already here wins: the one at the folder asked
// for (the shown project's subfolder in that worktree), else the one at the worktree's
// own folder; else a new one at the folder asked for, as the project list adds one. The
// project shown before keeps its tabs, edits, places, and shell. A PR review worktree
// goes through prs_after (app/review.odin) instead.
branches_after :: proc(st: ^State) {
	o := nav.branches_open_take(&st.app)
	if len(o.dir) == 0 {
		return
	}
	defer nav.branches_open_free(&o)
	st.dirty = true
	before := st.sess
	dir := o.dir
	if session_of(st, dir) == nil && session_of(st, o.root) != nil {
		dir = o.root
	}
	project_open_here(st, dir)
	if st.sess != before && st.app.root == dir {
		nav.set_message(&st.app, "%s", o.note)
	}
}
