package main

import nav "../navcore"

// The Branches tab (navcore/branches.odin) asks for a worktree to be shown: its own top
// folder, or the project of this window already in that worktree (a subfolder project
// too). It is shown as the project list shows one (made when it is not here yet), and
// the project shown before keeps its tabs, edits, places, and shell. A PR review
// worktree goes through prs_after (app/review.odin) instead.
branches_after :: proc(st: ^State) {
	o := nav.branches_open_take(&st.app)
	if len(o.dir) == 0 {
		return
	}
	defer nav.branches_open_free(&o)
	st.dirty = true
	before := st.sess
	project_open_here(st, o.dir)
	if st.sess != before && st.app.root == o.dir {
		nav.set_message(&st.app, "%s", o.note)
	}
}
