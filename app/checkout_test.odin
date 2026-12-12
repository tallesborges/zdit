package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import MTL "vendor:darwin/Metal"

import nav "../navcore"

// The status bar's active checkout, through the real keys on scratch repositories: the
// branch checked out here stays shown while the Branches tab selects and inspects
// another one; a checkout made outside zdit, a detached HEAD, linked worktrees, a PR
// review session (its badge instead), a left text with no room, and a folder outside
// Git. ZDIT_PREVIEW_DIR: the editor with the indicator, a linked worktree's, and the
// Branches help on a worktree row and on a branch row.

@(private = "file")
CHECKOUT_SCRIPT :: `set -e
git init -q -b main repo
cd repo
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
printf 'fn one() {}\n' > a.rs
git add -A
git commit -q -m base
printf 'fn two() {}\n' >> a.rs
git commit -q -am second
git branch feat HEAD~1
git branch topic
git worktree add -q ../repo-worktrees/wt-x topic
git worktree add -q -b same ../repo-worktrees/same
mkdir ../plain
printf 'text\n' > ../plain/notes.txt
`

@(private = "file")
checkout_sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

// Ticks `app` until `pred` holds (10 s at most).
@(private = "file")
checkout_wait :: proc(app: ^nav.App, pred: proc(app: ^nav.App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		nav.app_tick(app)
		if pred(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

// A State on `dir` with `file` open in the code, once its changes are read.
@(private = "file")
checkout_state :: proc(t: ^testing.T, dir, file: string, git := true) -> ^State {
	st := state_new()
	st.r.gc.cell_w, st.r.gc.line_h, st.r.gc.scale = 16, 32, 2
	nav.app_init(&st.app, dir)
	st.term.dir = st.app.root
	testing.expect(t, checkout_wait(&st.app, proc(app: ^nav.App) -> bool {return app.files_done}))
	testing.expect(t, nav.open_path(&st.app, file))
	st.app.mode = .Normal
	if git {
		testing.expect(t, checkout_wait(&st.app, proc(app: ^nav.App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	} else {
		testing.expect(t, st.app.files.walked) // not a Git folder: no Git read starts
	}
	st.layout = layout(&st.app, &st.r.gc, 1600, 800)
	return st
}

@(private = "file")
checkout_free :: proc(st: ^State) {
	nav.app_destroy(&st.app)
	state_free(st)
}

@(test)
test_status_checkout :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-checkout-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	real, _ := checkout_sh(made, "pwd -P")
	top := strings.trim_space(real)
	if out, ok := checkout_sh(top, CHECKOUT_SCRIPT); !testing.expectf(t, ok, "fixture: %s", out) {
		return
	}
	repo := fmt.tprintf("%s/repo", top)
	preview, previews := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)

	st := checkout_state(t, repo, "a.rs")
	defer checkout_free(st)
	app := &st.app
	gc := &st.r.gc
	testing.expect_value(t, checkout_label(app), "⎇ main")
	label, at := status_checkout(app, gc, 1400, 400)
	testing.expect_value(t, label, "⎇ main")
	testing.expect(t, at < 1400 && at >= 400 + gc.cell_w)

	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	enter :: proc(st: ^State) {handle_key(st, key_event("\r", "\r", 36, {}))}
	cmd7 :: proc(st: ^State) {handle_key(st, key_event("7", "7", 26, {.Command}))}
	select :: proc(st: ^State, name: string, branch: bool) -> bool {
		b := &st.app.branches
		type(st, "gg")
		for _ in 0 ..< len(b.rows) {
			r := b.rows[b.sel]
			if branch && r.kind == .Branch && b.branches[r.index].name == name || !branch && r.kind == .Worktree && nav.project_name(b.worktrees[r.index].path) == name {
				return true
			}
			type(st, "j")
		}
		return false
	}
	// The Space help of the Branches tab, drawn at a screenshot's width.
	help_png :: proc(t: ^testing.T, st: ^State, path: string) {
		type(st, " ")
		st.app.hint.since = time.tick_add(time.tick_now(), -nav.KEY_HINT_DELAY)
		testing.expect(t, nav.key_hint_tick(&st.app) && nav.key_hint_visible(&st.app))
		checkout_png(t, st, 2560, 1400, path)
		handle_key(st, key_event("\x1b", "\x1b", 53, {})) // ends the prefix only
	}

	// Cmd-7: the Branches tab. The selection and the inspected branch are not the
	// checkout: Enter on feat shows its commits; the status bar still says main.
	cmd7(st)
	testing.expect_value(t, app.changes.tab, nav.Sidebar_Tab.Branches)
	if !testing.expect(t, checkout_wait(app, proc(app: ^nav.App) -> bool {return app.branches.loaded && len(app.branches.jobs) == 0})) {
		return
	}
	testing.expect(t, select(st, "wt-x", false))
	// The help's open line on a worktree: all five keys, whole in the keys column.
	type(st, " ")
	items := make([dynamic]nav.Key_Overview_Item, context.temp_allocator)
	nav.key_overview(app, &items)
	handle_key(st, key_event("\x1b", "\x1b", 53, {}))
	found := false
	for it in items {
		if strings.contains(it.keys, "Enter") {
			found = true
			testing.expect_value(t, it.keys, "o, l, Enter, Right, w")
			testing.expect_value(t, it.does, "open worktree")
			testing.expect(t, utf8.rune_count(it.keys) <= SHEET_KEY_MAX)
		}
	}
	testing.expect(t, found)
	if previews {
		help_png(t, st, fmt.tprintf("%s/branches-help-worktree.png", preview))
	}
	testing.expect(t, select(st, "topic", true))
	if previews {
		help_png(t, st, fmt.tprintf("%s/branches-help-branch.png", preview))
	}
	testing.expect(t, select(st, "feat", true))
	enter(st)
	testing.expect(t, checkout_wait(app, proc(app: ^nav.App) -> bool {return app.history.loaded && len(app.history.jobs) == 0}))
	testing.expect_value(t, app.history.ref_name, "feat")
	testing.expect_value(t, checkout_label(app), "⎇ main")
	if previews {
		app.message = ""
		checkout_png(t, st, 2400, 1000, fmt.tprintf("%s/checkout-inspecting-feat.png", preview))
	}

	// A checkout outside zdit: the next Git read shows it; then a detached HEAD.
	_, ok := checkout_sh(repo, "git switch -q feat")
	testing.expect(t, ok)
	testing.expect(t, checkout_wait(app, proc(app: ^nav.App) -> bool {return checkout_label(app) == "⎇ feat"}), checkout_label(app))
	main_oid, _ := checkout_sh(repo, "git rev-parse main")
	_, ok = checkout_sh(repo, "git switch -q --detach main")
	testing.expect(t, ok)
	want_detached := fmt.tprintf("⎇ detached %s", nav.prs_short(strings.trim_space(main_oid)))
	testing.expect(t, checkout_wait(app, proc(app: ^nav.App) -> bool {return strings.has_prefix(checkout_label(app), "⎇ detached ")}), checkout_label(app))
	testing.expect_value(t, checkout_label(app), want_detached)

	// No room after the left text: not shown. A PR review session: its badge instead.
	label, at = status_checkout(app, gc, 600, 520)
	testing.expect_value(t, label, "")
	testing.expect_value(t, at, 600)
	label, _ = status_checkout(app, gc, 600, -1)
	testing.expect_value(t, label, "")
	app.prs.review.on = true
	label, _ = status_checkout(app, gc, 1400, 0)
	testing.expect_value(t, label, "")
	app.prs.review.on = false
	if previews {
		nav.hide_changes(app)
		app.message = ""
		checkout_png(t, st, 2400, 1000, fmt.tprintf("%s/checkout-detached.png", preview))
		checkout_png(t, st, 900, 600, fmt.tprintf("%s/checkout-narrow.png", preview))
	}

	// Linked worktrees: the folder's name when it is not the branch's.
	wt := checkout_state(t, fmt.tprintf("%s/repo-worktrees/wt-x", top), "a.rs")
	defer checkout_free(wt)
	testing.expect_value(t, checkout_label(&wt.app), "⎇ topic · wt-x")
	if previews {
		checkout_png(t, wt, 2400, 1000, fmt.tprintf("%s/checkout-linked-worktree.png", preview))
	}
	same := checkout_state(t, fmt.tprintf("%s/repo-worktrees/same", top), "a.rs")
	defer checkout_free(same)
	testing.expect_value(t, checkout_label(&same.app), "⎇ same")

	// Outside Git: nothing.
	plain := checkout_state(t, fmt.tprintf("%s/plain", top), "notes.txt", git = false)
	defer checkout_free(plain)
	testing.expect_value(t, checkout_label(&plain.app), "")
}

// Draws one frame of `st` with a real font into `path`.
@(private = "file")
checkout_png :: proc(t: ^testing.T, st: ^State, w, h: int, path: string) {
	device := MTL.CreateSystemDefaultDevice()
	if device == nil {
		return
	}
	r: Renderer
	if !renderer_init(&r, device) {
		return
	}
	saved := st.r
	st.r = r
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	for i := 0; i < 500 && st.app.doc != nil && nav.doc_spans(st.app.doc) == nil; i += 1 {
		nav.app_tick(&st.app)
		time.sleep(5 * time.Millisecond)
	}
	offscreen_png(t, st, w, h, path)
	delete(st.r.insts)
	st.r = saved
}
