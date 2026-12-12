package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The reader follows the Git sidebar's selection (changes_peek.odin), through the key
// handler: a file row of Changes shows the file's whole diff for its section, every
// hunk in one view; a file row of History shows its whole diff in that commit. The
// sidebar keeps the keyboard, browsing adds no tab and no jump and keeps one diff view
// made for it at most, other rows show the code as it was (with its unsaved edit), a
// late read never shows for a newer selection, and d, Enter, and Esc end it as before.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
setup :: proc(t: ^testing.T, e: ^Env, script: string) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-auto-preview-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	state, out, errout, perr := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return false
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 30, 120, 30)
	return wait(&e.app, proc(app: ^App) -> bool {return app.files_done})
}

@(private = "file")
teardown :: proc(e: ^Env) {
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

// No diff read runs or waits, and the Git sidebar's reads are done.
@(private = "file")
idle :: proc(app: ^App) -> bool {
	return len(app.diff.jobs) == 0 && !app.changes.peek.pending && app.changes.job == nil && len(app.history.jobs) == 0
}

@(private = "file")
keys :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// The selected Changes row: "staged b.txt", "unstaged docs/" (a folder), "-" (other).
@(private = "file")
selected :: proc(app: ^App) -> string {
	c := &app.changes
	if c.result == nil || c.sel >= len(c.rows) {
		return "-"
	}
	row := c.rows[c.sel]
	sec := section_word(row.section)
	#partial switch row.kind {
	case .File:
		return fmt.tprintf("%s %s", sec, row.path)
	case .Folder:
		return fmt.tprintf("%s %s/", sec, row.path)
	case .Hunk:
		return fmt.tprintf("%s %s hunk", sec, row.path)
	}
	return "-"
}

// Moves the Changes selection with j until `want` is selected.
@(private = "file")
select_with_j :: proc(t: ^testing.T, app: ^App, want: string, loc := #caller_location) -> bool {
	keys(app, "gg")
	for _ in 0 ..< len(app.changes.rows) {
		if selected(app) == want {
			return true
		}
		keys(app, "j")
	}
	testing.expectf(t, false, "row %q not found", want, loc = loc)
	return false
}

// The diff views that are not tabs (made for a peek).
@(private = "file")
views :: proc(app: ^App) -> int {
	n := 0
	for _, v in app.diff.views {
		if tab_index(app, v.doc) < 0 {
			n += 1
		}
	}
	return n
}

@(private = "file")
CHANGES_SCRIPT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
i=1; while [ $i -le 120 ]; do echo "line $i"; i=$((i+1)); done > a.txt
printf 'b1\nb2\nb3\nb4\nb5\nb6\nb7\nb8\n' > b.txt
printf 'gone\n' > gone.txt
printf 'o1\no2\no3\n' > other.txt
mkdir -p docs && printf 'd1\n' > docs/c.txt
git add -A && git commit -q -m base
awk 'NR==5{print "FIRST CHANGE"; next} NR==100{print "SECOND CHANGE"; next} {print}' a.txt > .t && cat .t > a.txt && rm .t
printf 'STAGED B\nb2\nb3\nb4\nb5\nb6\nb7\nb8\n' > b.txt && git add b.txt
printf 'STAGED B\nb2\nb3\nb4\nb5\nb6\nb7\nUNSTAGED B\n' > b.txt
rm gone.txt
printf 'D2\n' > docs/c.txt
printf 'fresh\n' > fresh.txt
`

@(test)
test_changes_auto_preview :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e, CHANGES_SCRIPT) {
		return
	}
	app := &e.app
	// The code: other.txt with an unsaved edit, the cursor on its second line.
	testing.expect(t, open_path(app, "other.txt"))
	app.mode = .Normal
	app.view.cursor = line_start(app.doc, 1)
	keys(app, "iEDIT ")
	handle_event(app, Key.Escape)
	origin := app.doc
	origin_view := app.view
	testing.expect(t, doc_dirty(app, origin))
	edited := strings.clone(string(origin.text), context.temp_allocator)
	tabs, jumps := len(app.tabs), len(app.jumps)
	back :: proc(t: ^testing.T, app: ^App, origin: ^Document, view: View_State, text: string, loc := #caller_location) {
		testing.expect(t, app.doc == origin, "not the code", loc = loc)
		testing.expect_value(t, app.view, view, loc = loc)
		testing.expect_value(t, string(app.doc.text), text, loc = loc)
		testing.expect(t, doc_dirty(app, app.doc), "the edit is gone", loc = loc)
	}
	// The diff shown for the selected file row, read: its doc path.
	shown :: proc(t: ^testing.T, app: ^App, path: string, tabs, jumps: int, loc := #caller_location) -> ^Diff_View {
		if !testing.expect(t, wait(app, idle), "the reads did not end", loc = loc) {
			return nil
		}
		v := diff_view_shown(app)
		if !testing.expectf(t, v != nil && app.doc.path == path, "shown: %s, want %s", app.doc.path if app.doc != nil else "nothing", path, loc = loc) {
			return nil
		}
		testing.expect(t, v.loaded && len(v.data.error) == 0, "not read", loc = loc)
		testing.expect_value(t, app.mode, Mode.Changes, loc = loc)
		testing.expect(t, tab_index(app, app.doc) < 0, "a tab", loc = loc)
		testing.expect_value(t, len(app.tabs), tabs, loc = loc)
		testing.expect_value(t, len(app.jumps), jumps, loc = loc)
		testing.expect(t, views(app) <= 1, "views kept", loc = loc)
		return v
	}
	hunks_of :: proc(v: ^Diff_View) -> int {
		seen := make(map[int]bool, 8, context.temp_allocator)
		for r in v.rows {
			if r.hunk >= 0 {
				seen[r.hunk] = true
			}
		}
		return len(seen)
	}

	// Cmd-0: the first file row is selected, its whole diff shown; Esc: the code again
	// as it was (nothing was moved to), no tab, no jump, no view kept.
	handle_event(app, Key.Changes)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.changes.result != nil}))
	testing.expect_value(t, selected(app), "staged b.txt")
	if v := shown(t, app, "b.txt @staged", tabs, jumps); v != nil {
		testing.expect(t, strings.contains(string(v.data.new.text), "STAGED B") && !strings.contains(string(v.data.new.text), "UNSTAGED B"))
		testing.expect_value(t, v.added, 1)
	}
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	back(t, app, origin, origin_view, edited)
	testing.expect(t, len(app.tabs) == tabs && len(app.jumps) == jumps && views(app) == 0)

	// j and k through the rows: each file row its own section's whole diff; a folder
	// row shows the code as it was.
	handle_event(app, Key.Changes)
	if !select_with_j(t, app, "unstaged docs/") {
		return
	}
	back(t, app, origin, origin_view, edited)
	testing.expect_value(t, app.mode, Mode.Changes)
	keys(app, "j")
	testing.expect_value(t, selected(app), "unstaged docs/c.txt")
	shown(t, app, "docs/c.txt @unstaged", tabs, jumps)
	keys(app, "j")
	testing.expect_value(t, selected(app), "unstaged a.txt")
	if v := shown(t, app, "a.txt @unstaged", tabs, jumps); v != nil {
		// Both hunks, 95 lines apart, in the one view; the cursor at the first.
		testing.expect_value(t, hunks_of(v), 2)
		testing.expect(t, v.added == 2 && v.removed == 2)
		text := string(app.doc.text)
		testing.expect(t, strings.contains(text, "FIRST CHANGE") && strings.contains(text, "SECOND CHANGE"))
		testing.expect(t, strings.contains(text, "line 5") && strings.contains(text, "line 100"))
		testing.expect_value(t, diff_row_at(v, line_of(app.doc, app.view.cursor)).hunk, 0)
	}
	keys(app, "j")
	testing.expect_value(t, selected(app), "unstaged b.txt")
	if v := shown(t, app, "b.txt @unstaged", tabs, jumps); v != nil {
		// The unstaged part only: index → working tree.
		testing.expect(t, v.added == 1 && v.removed == 1)
		testing.expect(t, strings.contains(string(v.data.old.text), "STAGED B\n") && strings.contains(string(v.data.new.text), "UNSTAGED B"))
	}
	keys(app, "j")
	testing.expect_value(t, selected(app), "unstaged gone.txt")
	if v := shown(t, app, "gone.txt @unstaged", tabs, jumps); v != nil {
		testing.expect(t, v.removed == 1 && v.added == 0)
	}
	keys(app, "j")
	testing.expect_value(t, selected(app), "untracked fresh.txt")
	shown(t, app, "fresh.txt @untracked", tabs, jumps)

	// Fast moves: one read at a time, the newest selection read after it; the view
	// shown is the selected row's, never an older one.
	keys(app, "kkkk")
	testing.expect_value(t, selected(app), "unstaged docs/c.txt")
	testing.expect(t, len(app.diff.jobs) <= 1)
	testing.expect(t, views(app) <= 1)
	shown(t, app, "docs/c.txt @unstaged", tabs, jumps)
	keys(app, "jjkjj")
	testing.expect_value(t, selected(app), "unstaged gone.txt")
	shown(t, app, "gone.txt @unstaged", tabs, jumps)

	// Split, as chosen last, for the next view made.
	app.diff.mode = .Split
	keys(app, "kk")
	if v := shown(t, app, "a.txt @unstaged", tabs, jumps); v != nil {
		testing.expect_value(t, v.mode, Diff_Mode.Split)
	}
	app.diff.mode = .Inline

	// d on the file shown: that same view gets the keyboard (no second one), one tab
	// and one jump; Ctrl-O back to the code with its edit.
	shown_doc := app.doc
	handle_event(app, 'd')
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.doc == shown_doc && len(app.diff.views) == 1 && views(app) == 0)
	testing.expect(t, tab_index(app, app.doc) >= 0 && len(app.tabs) == tabs + 1 && len(app.jumps) == jumps + 1)
	handle_event(app, Key.Ctrl_O)
	back(t, app, origin, origin_view, edited)

	// Back in the sidebar: the selected file's diff (its tab now) is shown as a peek;
	// l shows its hunks, j shows the first in the file; k the whole diff again. Enter on
	// the file row opens the file itself, at its first hunk, one jump from the code.
	tabs = len(app.tabs)
	jumps = len(app.jumps)
	handle_event(app, Key.Changes)
	testing.expect(t, app.doc == shown_doc)
	keys(app, "l")
	keys(app, "j")
	testing.expect_value(t, selected(app), "unstaged a.txt hunk")
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, string(app.doc.text[line_start(app.doc, line_of(app.doc, app.view.cursor)):line_end(app.doc, line_of(app.doc, app.view.cursor))]), "FIRST CHANGE")
	keys(app, "k")
	testing.expect(t, app.doc == shown_doc && app.mode == .Changes)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "a.txt")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 4)
	handle_event(app, Key.Ctrl_O)
	back(t, app, origin, origin_view, edited)

	// Moved to a file, then Esc: that diff stays, as one visit; Ctrl-O back.
	handle_event(app, Key.Changes)
	if !select_with_j(t, app, "unstaged gone.txt") {
		return
	}
	tabs = len(app.tabs)
	shown(t, app, "gone.txt @unstaged", tabs, len(app.jumps))
	handle_event(app, Key.Escape)
	testing.expect(t, app.mode == .Normal && app.doc.path == "gone.txt @unstaged" && tab_index(app, app.doc) >= 0)
	testing.expect_value(t, len(app.tabs), tabs + 1)
	handle_event(app, Key.Ctrl_O)
	back(t, app, origin, origin_view, edited)

	// Hidden, the sidebar starts no read.
	hide_changes(app)
	testing.expect(t, wait(app, idle))
	for _ in 0 ..< 20 {
		app_tick(app)
	}
	testing.expect(t, len(app.diff.jobs) == 0 && app.changes.job == nil)
}

@(private = "file")
HISTORY_SCRIPT :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
i=1; while [ $i -le 80 ]; do echo "x $i"; i=$((i+1)); done > x.txt
printf 'y1\n' > y.txt
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m 'Base'
awk 'NR==3{print "C2 TOP"; next} NR==70{print "C2 BOTTOM"; next} {print}' x.txt > .t && cat .t > x.txt && rm .t
printf 'y2\n' > y.txt
git add -A
GIT_AUTHOR_DATE=1800000100 GIT_COMMITTER_DATE=1800000100 git commit -q -m 'Second'
awk 'NR==40{print "C3 MIDDLE"; next} {print}' x.txt > .t && cat .t > x.txt && rm .t
git add -A
GIT_AUTHOR_DATE=1800000200 GIT_COMMITTER_DATE=1800000200 git commit -q -m 'Third'
git checkout -q -b side HEAD~2
awk 'NR==10{print "SIDE TEN"; next} {print}' x.txt > .t && cat .t > x.txt && rm .t
git add -A
GIT_AUTHOR_DATE=1800000300 GIT_COMMITTER_DATE=1800000300 git commit -q -m 'Side work'
git checkout -q main
`

@(test)
test_history_auto_preview :: proc(t: ^testing.T) {
	e: Env
	defer teardown(&e)
	if !setup(t, &e, HISTORY_SCRIPT) {
		return
	}
	app := &e.app
	// The code: x.txt with an unsaved edit (not in any commit).
	testing.expect(t, open_path(app, "x.txt"))
	app.mode = .Normal
	app.view.cursor = line_start(app.doc, 2)
	keys(app, "iEDIT ")
	handle_event(app, Key.Escape)
	origin := app.doc
	origin_view := app.view
	edited := strings.clone(string(origin.text), context.temp_allocator)
	tabs, jumps := len(app.tabs), len(app.jumps)
	row_name :: proc(app: ^App) -> string {
		h := &app.history
		if h.sel >= len(h.rows) {
			return "-"
		}
		row := h.rows[h.sel]
		#partial switch row.kind {
		case .Commit:
			return h.commits[row.commit].subject
		case .File:
			return fmt.tprintf("%s %s", h.commits[row.commit].subject, history_row_file(app, row).path)
		}
		return "-"
	}
	commit_of :: proc(app: ^App, subject: string) -> string {
		for c in app.history.commits {
			if c.subject == subject {
				return c.hash
			}
		}
		return ""
	}
	// The diff shown, read: for `path` in the commit `subject`.
	shown :: proc(t: ^testing.T, app: ^App, subject, path: string, tabs, jumps: int, loc := #caller_location) -> ^Diff_View {
		if !testing.expect(t, wait(app, idle), "the reads did not end", loc = loc) {
			return nil
		}
		v := diff_view_shown(app)
		if !testing.expect(t, v != nil && v.src.commit, "no commit diff shown", loc = loc) {
			return nil
		}
		testing.expect_value(t, v.src.path, path, loc = loc)
		testing.expect_value(t, v.src.head, commit_of(app, subject), loc = loc)
		testing.expect(t, v.loaded && len(v.data.error) == 0, "not read", loc = loc)
		testing.expect_value(t, app.mode, Mode.Changes, loc = loc)
		testing.expect(t, tab_index(app, app.doc) < 0, "a tab", loc = loc)
		testing.expect(t, len(app.tabs) == tabs && len(app.jumps) == jumps, "a tab or a jump", loc = loc)
		testing.expect(t, views(app) <= 1, "views kept", loc = loc)
		return v
	}
	back :: proc(t: ^testing.T, app: ^App, origin: ^Document, view: View_State, text: string, loc := #caller_location) {
		testing.expect(t, app.doc == origin, "not the code", loc = loc)
		testing.expect_value(t, app.view, view, loc = loc)
		testing.expect_value(t, string(app.doc.text), text, loc = loc)
	}

	// Cmd-9; l opens Third, j its file: the whole diff of x.txt in Third.
	handle_event(app, Key.History)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.loaded && idle(app)}))
	testing.expect_value(t, row_name(app), "Third")
	back(t, app, origin, origin_view, edited)
	keys(app, "l")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.commits[0].hash in app.history.files}))
	keys(app, "j")
	testing.expect_value(t, row_name(app), "Third x.txt")
	if v := shown(t, app, "Third", "x.txt", tabs, jumps); v != nil {
		testing.expect(t, strings.contains(string(v.data.new.text), "C3 MIDDLE") && strings.contains(string(v.data.old.text), "C2 TOP"))
	}
	// A commit row: the code as it was.
	keys(app, "j")
	testing.expect_value(t, row_name(app), "Second")
	back(t, app, origin, origin_view, edited)
	keys(app, "l")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.commits[1].hash in app.history.files}))
	keys(app, "j")
	testing.expect_value(t, row_name(app), "Second x.txt")
	if v := shown(t, app, "Second", "x.txt", tabs, jumps); v != nil {
		// Both hunks of the commit, 67 lines apart; not the later commit's line.
		text := string(app.doc.text)
		testing.expect(t, strings.contains(text, "C2 TOP") && strings.contains(text, "C2 BOTTOM") && !strings.contains(text, "C3 MIDDLE"))
		testing.expect(t, v.added == 2 && v.removed == 2)
	}
	keys(app, "j")
	shown(t, app, "Second", "y.txt", tabs, jumps)

	// The same path in two commits, faster than the reads: the view shown, once read,
	// is the selected commit's.
	keys(app, "kkk") // Second, then Third's x.txt
	testing.expect_value(t, row_name(app), "Third x.txt")
	keys(app, "jj")
	testing.expect_value(t, row_name(app), "Second x.txt")
	testing.expect(t, len(app.diff.jobs) <= 1)
	if v := shown(t, app, "Second", "x.txt", tabs, jumps); v != nil {
		testing.expect(t, !strings.contains(string(v.data.new.text), "C3 MIDDLE"))
	}
	// Moved away before the read ends: nothing shows late.
	keys(app, "kk")
	testing.expect_value(t, row_name(app), "Third x.txt")
	keys(app, "j")
	testing.expect_value(t, row_name(app), "Second")
	testing.expect(t, wait(app, idle))
	back(t, app, origin, origin_view, edited)
	testing.expect_value(t, views(app), 0)

	// Enter on a file: its diff, shown already, gets the keyboard: one tab, one jump;
	// Ctrl-O back to the code with its edit.
	keys(app, "j")
	v := shown(t, app, "Second", "x.txt", tabs, jumps)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, v != nil && diff_view_shown(app) == v && len(app.diff.views) == 1 && views(app) == 0)
	testing.expect(t, len(app.tabs) == tabs + 1 && len(app.jumps) == jumps + 1)
	handle_event(app, Key.Ctrl_O)
	back(t, app, origin, origin_view, edited)

	// A branch's commits: the same, for its commits.
	tabs = len(app.tabs)
	history_show_branch(app, "side", "")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.loaded && idle(app)}))
	keys(app, "ggj") // the branch's row, then its newest commit
	testing.expect_value(t, row_name(app), "Side work")
	keys(app, "l")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return len(app.history.commits) > 0 && app.history.commits[0].hash in app.history.files}))
	keys(app, "j")
	testing.expect_value(t, row_name(app), "Side work x.txt")
	if sv := shown(t, app, "Side work", "x.txt", tabs, len(app.jumps)); sv != nil {
		testing.expect(t, strings.contains(string(sv.data.new.text), "SIDE TEN") && !strings.contains(string(sv.data.new.text), "C2 TOP"))
	}
	// Esc after a move: that diff stays, as one visit; Ctrl-O back to the code.
	handle_event(app, Key.Escape)
	testing.expect(t, app.mode == .Normal && strings.has_prefix(app.doc.path, "x.txt @") && tab_index(app, app.doc) >= 0)
	testing.expect_value(t, len(app.tabs), tabs + 1)
	handle_event(app, Key.Ctrl_O)
	back(t, app, origin, origin_view, edited)
}
