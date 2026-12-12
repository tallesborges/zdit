package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The History tab (history.odin) on a real repository: pages, merges, renames, deleted
// and binary files, a root commit, an empty commit, "Only mine", a missing user.email,
// a commit made from outside, and diffs that are the commit's and not the working tree.
// The index never changes.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

// 206 commits: a root (a.txt, a binary bin.dat), 200 fillers, then a rename with an edit
// and a deletion, a side branch merged with --no-ff, and an empty commit by another
// author. Dates are fixed, so the order is too.
@(private = "file")
FIXTURE :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
printf 'one\ntwo\n' > a.txt
printf 'b\0i\0n' > bin.dat
git add -A
GIT_AUTHOR_DATE=1600000000 GIT_COMMITTER_DATE=1600000000 git commit -q -m root
i=1
{
while [ $i -le 200 ]; do
	echo "commit refs/heads/main"
	echo "committer Me <me@example.com> $((1700000000 + i)) +0000"
	echo "data <<EOT"
	echo "filler $i"
	echo "EOT"
	if [ $i = 1 ]; then echo "from refs/heads/main^0"; fi
	echo "M 100644 inline filler.txt"
	echo "data <<EOT"
	echo "$i"
	echo "EOT"
	echo
	i=$((i + 1))
done
} | git fast-import --quiet
git reset -q --hard
git mv a.txt b.txt
printf 'three\n' >> b.txt
git rm -q bin.dat
git add -A
GIT_AUTHOR_DATE=1800000001 GIT_COMMITTER_DATE=1800000001 git commit -q -m 'rename and delete'
git checkout -q -b side
printf 's\n' > s.txt
git add s.txt
GIT_AUTHOR_DATE=1800000002 GIT_COMMITTER_DATE=1800000002 git commit -q -m 'side work'
git checkout -q main
printf 'four\n' >> b.txt
git add b.txt
GIT_AUTHOR_DATE=1800000003 GIT_COMMITTER_DATE=1800000003 git commit -q -m 'main work'
GIT_AUTHOR_DATE=1800000004 GIT_COMMITTER_DATE=1800000004 git merge -q --no-ff -m 'merge side' side
GIT_AUTHOR_DATE=1800000005 GIT_COMMITTER_DATE=1800000005 git -c user.name=Other -c user.email=other@example.com commit -q --allow-empty -m 'by other'
`

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-history-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if out, ok := sh(dir, script); !testing.expectf(t, ok, "setup failed: %s", out) {
		return false
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 20, 100, 20)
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

// Ticks until `done` holds (at most 10 s, a bound for a hang).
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
idle :: proc(app: ^App) -> bool {
	return app.history.loaded && len(app.history.jobs) == 0
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// Selects the commit row of `subject`.
@(private = "file")
select_commit :: proc(t: ^testing.T, app: ^App, subject: string, loc := #caller_location) -> bool {
	h := &app.history
	for row, i in h.rows {
		if row.kind == .Commit && h.commits[row.commit].subject == subject {
			h.sel = i
			history_move(app, 0)
			return true
		}
	}
	return testing.expectf(t, false, "no commit %q", subject, loc = loc)
}

// The rows under the selected (open) commit as text: notes and files.
@(private = "file")
under :: proc(app: ^App) -> string {
	h := &app.history
	b := strings.builder_make(context.temp_allocator)
	for i := h.sel + 2; i < len(h.rows) && h.rows[i].kind != .Commit && h.rows[i].kind != .More; i += 1 {
		row := h.rows[i]
		if row.kind == .Note {
			fmt.sbprintf(&b, "note %s\n", history_note_text(app, row))
			continue
		}
		f := history_row_file(app, row)
		fmt.sbprintf(&b, "%c %s", f.status, f.path)
		if len(f.old_path) > 0 {
			fmt.sbprintf(&b, " <- %s", f.old_path)
		}
		if f.binary {
			strings.write_string(&b, " binary")
		} else {
			fmt.sbprintf(&b, " +%d -%d", f.added, f.removed)
		}
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// Opens the selected commit and waits for its files.
@(private = "file")
open_commit :: proc(t: ^testing.T, app: ^App, loc := #caller_location) {
	type(app, "l")
	testing.expect(t, wait(app, idle), "the files were not read", loc = loc)
}

// Selects file `path` under the selected commit and shows its diff view, read.
@(private = "file")
show_file :: proc(t: ^testing.T, app: ^App, path: string, loc := #caller_location) -> ^Diff_View {
	h := &app.history
	for i := h.sel; i < len(h.rows); i += 1 {
		if h.rows[i].kind == .File && history_row_file(app, h.rows[i]).path == path {
			h.sel = i
			handle_event(app, Key.Enter)
			if !testing.expect(t, wait(app, proc(app: ^App) -> bool {
					v := diff_view_shown(app)
					return app.mode == .Normal && v != nil && v.loaded && len(app.diff.jobs) == 0
				}), "the diff was not shown", loc = loc) {
				return nil
			}
			return diff_view_shown(app)
		}
	}
	testing.expectf(t, false, "no file %q", path, loc = loc)
	return nil
}

// The reader's lines of a diff view from its second row (the title's lines, then the
// rows) as "kind text" lines.
@(private = "file")
view_rows :: proc(v: ^Diff_View) -> string {
	b := strings.builder_make(context.temp_allocator)
	for row, i in v.rows {
		if i == 0 {
			continue
		}
		fmt.sbprintf(&b, "%v %s\n", row.kind, string(v.doc.text[line_start(v.doc, i):line_end(v.doc, i)]))
	}
	return strings.to_string(b)
}

@(test)
test_history :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, FIXTURE) {
		return
	}
	app := &e.app
	h := &app.history
	index, _ := sh(e.dir, "shasum .git/index")
	testing.expect(t, open_path(app, "b.txt"))
	app.mode = .Normal

	// Cmd-9: the History tab with the keyboard; the first page, newest first.
	handle_event(app, Key.History)
	testing.expect(t, app.changes.shown && app.mode == .Changes && app.changes.tab == .History)
	testing.expect_value(t, key_context(app), Key_Context.History)
	testing.expect(t, wait(app, idle))
	testing.expect_value(t, len(h.commits), HISTORY_PAGE)
	testing.expect(t, h.more)
	testing.expect_value(t, h.commits[0].subject, "by other")
	testing.expect_value(t, h.commits[1].subject, "merge side")
	testing.expect_value(t, h.commits[1].parents, 2)
	testing.expect_value(t, h.commits[0].author, "Other")
	testing.expect_value(t, len(h.commits[0].short) >= 7, true)
	testing.expect_value(t, h.rows[len(h.rows) - 1].kind, History_Row_Kind.More)
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.Commit)
	// j skips the info row: the next commit.
	type(app, "j")
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "merge side")

	// An empty commit; a merge: compared with its first parent (the side's file only).
	select_commit(t, app, "by other")
	open_commit(t, app)
	testing.expect_value(t, under(app), "note no file changes\n")
	select_commit(t, app, "merge side")
	open_commit(t, app)
	merge := h.commits[h.rows[h.sel].commit]
	testing.expect_value(t, under(app), fmt.tprintf("note merge: vs its first parent %s\nA s.txt +1 -0\n", merge.parent[:len(merge.short)]))
	// The rename with an edit, and the deleted binary file.
	select_commit(t, app, "rename and delete")
	open_commit(t, app)
	testing.expect_value(t, under(app), "R b.txt <- a.txt +1 -0\nD bin.dat binary\n")
	// h on a file goes to its commit; h on the commit closes it.
	type(app, "j")
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.File)
	type(app, "h")
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.Commit)
	type(app, "h")
	testing.expect(t, !h.open[h.commits[h.rows[h.sel].commit].hash])
	type(app, "l")

	// The rename's diff, in the diff view: the commit's sides from Git objects, with both
	// paths, the commit's lines under the title; Ctrl-O comes back.
	before := app.view
	rename := h.commits[h.rows[h.sel].commit]
	v := show_file(t, app, "b.txt")
	if v == nil {
		return
	}
	testing.expect(t, v.src.commit && v.src.head == rename.hash && v.src.base == rename.parent)
	testing.expect_value(t, v.src.old_path, "a.txt")
	testing.expect_value(t, v.doc.path, fmt.tprintf("b.txt @%s", rename.short))
	testing.expect_value(t, string(v.data.old.text), "one\ntwo\n")
	testing.expect_value(t, string(v.data.new.text), "one\ntwo\nthree\n") // not the later "four"
	testing.expect_value(t, v.data.pr.status, Pr_Diff_Status.Renamed)
	testing.expect_value(t, view_rows(v), fmt.tprintf("Header %s rename and delete\nHeader Me <me@example.com>, 2027-01-15 03:00:01 -05:00 · compared with its parent %s\nHeader file 1 of 2, renamed from a.txt · ] f / [ f: next / previous file · Enter on a line: the file here, which may differ\nContext one\nContext two\nAdded three\n", rename.short, rename.parent[:len(rename.short)]))
	title := string(v.doc.text[:line_end(v.doc, 0)])
	testing.expect(t, strings.has_prefix(title, fmt.tprintf("[Inline]  Split   d s: switch   commit %s  +1 −0  a.txt → b.txt", rename.short)), title)
	testing.expect(t, len(doc_spans(v.doc)) > 0)
	// d s: Split, and back; the rows keep the commit's sides.
	type(app, "ds")
	testing.expect_value(t, v.mode, Diff_Mode.Split)
	testing.expect(t, strings.contains(string(v.doc.text), "Inline  [Split]"))
	type(app, "ds")
	testing.expect_value(t, v.mode, Diff_Mode.Inline)
	// Enter on the added line: b.txt here, whose text is not the commit's: near.
	type(app, "G")
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 2)
	testing.expect(t, strings.contains(app.message, "near: the file here differs from commit"), app.message)
	handle_event(app, Key.Ctrl_O)
	testing.expect(t, diff_view_shown(app) == v)
	for k := 0; k < 4 && diff_view_shown(app) == v; k += 1 {
		handle_event(app, Key.Ctrl_O) // the diff's own jumps (G), then the file
	}
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, app.view, before)

	// An edit on disk does not reach the commit's diff; shown again without Git.
	_ = os.write_entire_file(fmt.tprintf("%s/b.txt", e.dir), "changed on disk\n")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return strings.has_prefix(string(app.doc.text), "changed")}))
	handle_event(app, Key.History)
	testing.expect_value(t, app.mode, Mode.Changes)
	text := string(v.doc.text)
	v2 := show_file(t, app, "b.txt")
	testing.expect(t, v2 == v && string(v2.doc.text) == text, "the diff changed")
	// ] f: the commit's next file, the deleted binary one; History's selection follows.
	type(app, "]f")
	v3 := diff_view_shown(app)
	if testing.expect(t, wait(app, proc(app: ^App) -> bool {v := diff_view_shown(app); return v != nil && v.loaded}) && v3 != nil && v3.src.path == "bin.dat") {
		testing.expect(t, v3.data.binary && v3.data.pr.status == .Deleted)
		testing.expect(t, strings.contains(string(v3.doc.text), "file 2 of 2, deleted") && strings.contains(string(v3.doc.text), "A binary file"), string(v3.doc.text))
		testing.expect_value(t, history_row_file(app, h.rows[h.sel]).path, "bin.dat")
		// Enter on it: the commit deleted it, nothing opens.
		type(app, "G")
		handle_event(app, Key.Enter)
		testing.expect(t, diff_view_shown(app) == v3)
	}
	type(app, "[f")
	testing.expect(t, diff_view_shown(app) == v)

	// The merge: compared with its first parent, from History's own list.
	handle_event(app, Key.History)
	select_commit(t, app, "merge side")
	merge = h.commits[h.rows[h.sel].commit]
	vm := show_file(t, app, "s.txt")
	if vm != nil {
		testing.expect(t, vm.src.base == merge.parent && len(vm.data.old.text) == 0 && string(vm.data.new.text) == "s\n")
		testing.expect(t, strings.contains(string(vm.doc.text), "a merge: compared with its first parent"), string(vm.doc.text))
	}

	// Load more: the rest, down to the root commit (compared with nothing).
	handle_event(app, Key.History)
	type(app, "G")
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.More)
	handle_event(app, Key.Enter)
	testing.expect(t, wait(app, idle))
	testing.expect_value(t, len(h.commits), 206)
	testing.expect(t, !h.more)
	testing.expect_value(t, h.rows[h.sel].kind, History_Row_Kind.Commit) // the first new one
	select_commit(t, app, "root")
	open_commit(t, app)
	testing.expect_value(t, under(app), "note root commit: compared with nothing\nA a.txt +2 -0\nA bin.dat binary\n")
	v4 := show_file(t, app, "a.txt")
	if v4 != nil {
		testing.expect(t, v4.src.base == "" && len(v4.data.old.text) == 0 && string(v4.data.new.text) == "one\ntwo\n" && v4.data.pr.status == .Added)
		testing.expect(t, strings.contains(string(v4.doc.text), "a root commit: compared with nothing"), string(v4.doc.text))
		// a.txt is not in the working tree now (renamed later): nothing opens.
		type(app, "G")
		handle_event(app, Key.Enter)
		testing.expect(t, diff_view_shown(app) == v4)
		testing.expect(t, strings.contains(app.message, "not in the working tree now"), app.message)
	}

	// Only mine: the other author's commit goes; m again: all authors.
	handle_event(app, Key.History)
	type(app, "m")
	testing.expect(t, wait(app, idle))
	testing.expect(t, h.only_mine)
	testing.expect_value(t, h.commits[0].subject, "merge side")
	testing.expect_value(t, len(h.commits), 205) // the pages read stay read
	type(app, "m")
	testing.expect(t, wait(app, idle))
	testing.expect_value(t, h.commits[0].subject, "by other")

	// A commit made from outside: read again by itself, the selection stays.
	select_commit(t, app, "main work")
	if out, ok := sh(e.dir, "GIT_AUTHOR_DATE=1800000006 GIT_COMMITTER_DATE=1800000006 git commit -q --allow-empty -m 'from outside'"); !testing.expectf(t, ok, "commit: %s", out) {
		return
	}
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return idle(app) && app.history.commits[0].subject == "from outside"}), "the new commit was not read")
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "main work")

	// No user.email: m stays off and says so.
	if out, ok := sh(e.dir, "git config user.email ''"); !testing.expectf(t, ok, "config: %s", out) {
		return
	}
	type(app, "r")
	testing.expect(t, wait(app, idle))
	type(app, "m")
	testing.expect(t, !h.only_mine)
	testing.expect(t, strings.has_prefix(app.message, "only mine: no user.email"), app.message)

	// Tab goes round the tabs (History, PRs, Branches, Changes) and the two shortcuts:
	// Cmd-0 from History shows Changes; again hides.
	handle_event(app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.PRs)
	testing.expect_value(t, key_context(app), Key_Context.PRs)
	handle_event(app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Branches)
	testing.expect_value(t, key_context(app), Key_Context.Branches)
	handle_event(app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.Changes)
	testing.expect_value(t, key_context(app), Key_Context.Changes)
	handle_event(app, Key.Tab)
	testing.expect_value(t, app.changes.tab, Sidebar_Tab.History)
	handle_event(app, Key.Changes)
	testing.expect(t, app.changes.shown && app.changes.tab == .Changes && app.mode == .Changes)
	handle_event(app, Key.Changes)
	testing.expect(t, !app.changes.shown)
	handle_event(app, Key.History)
	testing.expect(t, app.changes.shown && app.changes.tab == .History && app.mode == .Changes)
	handle_event(app, Key.History)
	testing.expect(t, !app.changes.shown && app.mode == .Normal)

	// Read-only: the index is the same.
	after, _ := sh(e.dir, "shasum .git/index")
	testing.expect_value(t, after, index)
}

// No commits yet; and a folder that is not in Git.
@(test)
test_history_empty :: proc(t: ^testing.T) {
	for script, k in ([]string{"git init -q .", "true"}) {
		e: Env
		defer free_env(&e)
		if !make_env(t, &e, script) {
			return
		}
		app := &e.app
		handle_event(app, Key.History)
		testing.expect(t, wait(app, idle))
		if k == 0 {
			testing.expect(t, app.history.no_commits && len(app.history.error) == 0)
		} else {
			testing.expect_value(t, app.history.error, CHANGES_NOT_GIT)
		}
		testing.expect_value(t, len(app.history.rows), 0)
		type(app, "jlmG")
		testing.expect_value(t, len(app.history.rows), 0)
		handle_event(app, Key.Enter)
	}
}
