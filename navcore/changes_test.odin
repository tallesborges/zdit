package navcore

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

// Makes a folder, runs `script` in it with /bin/sh, then opens `sub` of it in an App.
@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string, sub := "") -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-changes-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if !sh(t, dir, script) {
		return false
	}
	root := dir if len(sub) == 0 else fmt.tprintf("%s/%s", dir, sub)
	app_init(&e.app, root)
	e.app.tree_rows = 20
	set_viewport(&e.app, 20, 100, 30)
	start := time.tick_now()
	for !e.app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&e.app)
		time.sleep(time.Millisecond)
	}
	return true
}

@(private = "file")
free_env :: proc(e: ^Env) {
	if len(e.app.root) > 0 {
		app_destroy(&e.app)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
sh :: proc(t: ^testing.T, dir, script: string) -> bool {
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	ok := err == nil && state.exit_code == 0
	testing.expectf(t, ok, "shell failed: %s\n%s%s", script, string(out), string(errout))
	return ok
}

@(private = "file")
sh_out :: proc(dir, script: string) -> string {
	_, out, _, _ := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return string(out)
}

// Ticks until the changes view has a result and no refresh runs.
@(private = "file")
wait_changes :: proc(e: ^Env, seconds := 5.0) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < seconds {
		app_tick(&e.app)
		if e.app.changes.result != nil && e.app.changes.job == nil {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
GIT_INIT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
`

// One line per row, indented two spaces per level: "H staged", "D staged src" (a
// folder, its label), "F staged Modified a.rs" (a file, its name),
// "h staged src/a.rs 13" (a hunk: its file and working-tree line).
@(private = "file")
row_lines :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	r := app.changes.result
	names := [Change_Section]string{.Staged = "staged", .Unstaged = "unstaged", .Untracked = "untracked"}
	for row in app.changes.rows {
		sec := names[row.section]
		for _ in 0 ..< row.depth {
			strings.write_string(&b, "  ")
		}
		switch row.kind {
		case .Header:
			fmt.sbprintf(&b, "H %s\n", sec)
		case .Folder:
			fmt.sbprintf(&b, "D %s %s\n", sec, row.label)
		case .File:
			f := r.files[row.index]
			fmt.sbprintf(&b, "F %s %v %s\n", sec, f.status, row.label)
		case .Hunk:
			h := r.hunks[row.index]
			fmt.sbprintf(&b, "h %s %s %s%d\n", sec, r.files[h.file].path, "" if h.exact else "~", h.line)
		}
	}
	return strings.to_string(b)
}

// Index of the row printed as `want` by row_lines, or -1.
@(private = "file")
find_row :: proc(app: ^App, want: string) -> int {
	for l, i in strings.split_lines(row_lines(app), context.temp_allocator) {
		if l == want {
			return i
		}
	}
	return -1
}

// Opens every file that has hunks, with the keys (select it, then l).
@(private = "file")
open_all_files :: proc(app: ^App) {
	mode := app.mode
	for again := true; again; {
		again = false
		for row, i in app.changes.rows {
			if row.kind == .File && !row.open && change_row_has_hunks(app, row) {
				app.mode = .Changes
				app.changes.sel = i
				handle_event(app, 'l')
				again = true
				break
			}
		}
	}
	app.mode = mode
}

@(private = "file")
select_row :: proc(app: ^App, want: string) -> bool {
	if i := find_row(app, want); i >= 0 {
		app.changes.sel = i
		return true
	}
	return false
}

@(private = "file")
cursor_line_text :: proc(app: ^App) -> string {
	d := app.doc
	l := line_of(d, app.view.cursor)
	return string(d.text[line_start(d, l):line_end(d, l)])
}

// Staged and unstaged edits in one file, plus added, deleted, renamed, binary, and
// untracked files. Checks the rows, the jumps, Ctrl-O, and that nothing is written.
@(test)
test_changes_view :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
mkdir -p src
i=1; while [ $i -le 30 ]; do echo "line $i"; i=$((i+1)); done > src/a.txt
printf 'keep\n' > notes.md
printf 'same\n' > same.txt
printf 'bye\n' > gone.txt
printf 'move me\nplease\n' > old_name.txt
printf 'x\000y' > blob.bin
git add -A && git commit -q -m base
# Staged: change line 20, rename, binary change.
sed 's/^line 20$/STAGED 20/' src/a.txt > .t && cat .t > src/a.txt && rm .t
git mv old_name.txt new_name.txt
printf 'x\000z' > blob.bin
git add src/a.txt blob.bin
# Unstaged: 2 lines added after line 5, line 10 removed, line 20 changed again.
awk 'NR==5{print; print "NEW A"; print "NEW B"; next} NR==10{next} NR==20{print "UNSTAGED 20"; next} {print}' src/a.txt > .t && cat .t > src/a.txt && rm .t
rm gone.txt
printf 'untracked\n' > fresh.txt
# A stat-only change: a plain "git diff" would rewrite the index to refresh it.
sleep 1.1
touch same.txt
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	// No git command that refreshes the index (git status, git diff) may run here.
	index_before := sh_out(e.dir, "ls -lT .git/index; shasum .git/index")

	testing.expect(t, open_path(app, "notes.md"))
	app.mode = .Normal
	before := app.view

	// Ctrl-Shift-G shows the sidebar and gives it the keyboard. Folders start open,
	// files closed; a folder lists its folders, then its files.
	handle_event(app, Key.Changes)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect(t, app.changes.shown)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, app.changes.result.error, "")
	testing.expect_value(t, row_lines(app), `H staged
D staged src
  F staged Modified a.txt
F staged Modified blob.bin
F staged Renamed new_name.txt
H unstaged
D unstaged src
  F unstaged Modified a.txt
F unstaged Deleted gone.txt
H untracked
F untracked Untracked fresh.txt
`)
	r := app.changes.result
	testing.expect(t, r.files[0].binary)
	testing.expect_value(t, r.files[1].old_path, "old_name.txt")
	testing.expect(t, r.files[2].also)
	// The first file is selected first.
	testing.expect_value(t, app.changes.sel, 2)

	// Enter on a file: it opens to show its hunks, and the code jumps to the first one.
	// Staged line 20 sits inside the unstaged change of the same line: near, not exact.
	// The sidebar stays; the code has the keyboard.
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.changes.shown)
	testing.expect_value(t, app.doc.path, "src/a.txt")
	testing.expect_value(t, cursor_line_text(app), "UNSTAGED 20")
	testing.expect(t, strings.contains(app.message, "near"))
	testing.expect_value(t, find_row(app, "    h staged src/a.txt ~21"), 3)
	testing.expect_value(t, app.changes.sel, 2) // still on the file

	// Unstaged hunks: l opens the file; an insertion, a removal (cursor on the line
	// after it), a change.
	handle_event(app, Key.Changes)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect(t, select_row(app, "  F unstaged Modified a.txt"))
	handle_event(app, 'l')
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect_value(t, row_lines(app), `H staged
D staged src
  F staged Modified a.txt
    h staged src/a.txt ~21
F staged Modified blob.bin
F staged Renamed new_name.txt
H unstaged
D unstaged src
  F unstaged Modified a.txt
    h unstaged src/a.txt 6
    h unstaged src/a.txt 11
    h unstaged src/a.txt 21
F unstaged Deleted gone.txt
H untracked
F untracked Untracked fresh.txt
`)
	handle_event(app, 'l') // on an open file: its first hunk
	testing.expect_value(t, app.changes.sel, find_row(app, "    h unstaged src/a.txt 6"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, cursor_line_text(app), "NEW A")
	first, last, removed, marked := change_mark_for(app, app.doc)
	testing.expect(t, marked && first == 5 && last == 6 && !removed)

	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect(t, select_row(app, "    h unstaged src/a.txt 11"))
	handle_event(app, Key.Enter)
	// A removal: the cursor goes to the line before it.
	testing.expect_value(t, cursor_line_text(app), "line 9")
	first, last, removed, marked = change_mark_for(app, app.doc)
	testing.expect(t, marked && removed && first == last && first == 10)
	testing.expect_value(t, app.message, "src/a.txt:11: unstaged hunk, 1 line removed below")

	// Ctrl-O walks back through the jumps, then to notes.md as it was.
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, cursor_line_text(app), "NEW A")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, cursor_line_text(app), "UNSTAGED 20")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "notes.md")
	testing.expect_value(t, app.view, before)

	// A deleted file cannot be opened: the sidebar keeps the keyboard and says why. Its
	// whole diff is shown, as a peek.
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect(t, select_row(app, "F unstaged Deleted gone.txt"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect_value(t, app.message, "gone.txt: deleted, nothing to open")
	testing.expect_value(t, app.doc.path, "gone.txt @unstaged")
	testing.expect(t, tab_index(app, app.doc) < 0)

	// File rows with no hunks: a renamed file opens at its top, an untracked file too.
	testing.expect(t, select_row(app, "F staged Renamed new_name.txt"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "new_name.txt")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 0)
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	handle_event(app, 'G')
	testing.expect_value(t, app.changes.sel, len(app.changes.rows) - 1)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "fresh.txt")

	// j/k skip the section titles; gg goes to the first row below the first title.
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	handle_event(app, 'g')
	handle_event(app, 'g')
	testing.expect_value(t, app.changes.sel, 1)
	handle_event(app, 'k')
	testing.expect_value(t, app.changes.sel, 1)
	testing.expect(t, select_row(app, "F staged Renamed new_name.txt"))
	handle_event(app, 'j')
	testing.expect_value(t, app.changes.sel, find_row(app, "D unstaged src")) // over "H unstaged"

	// h: from a hunk to its file, then closes the file, then goes to the folder, then
	// closes the folder; l opens it again.
	testing.expect(t, select_row(app, "    h staged src/a.txt ~21"))
	handle_event(app, 'h')
	testing.expect_value(t, app.changes.sel, find_row(app, "  F staged Modified a.txt"))
	handle_event(app, 'h')
	testing.expect_value(t, find_row(app, "    h staged src/a.txt ~21"), -1)
	handle_event(app, 'h')
	testing.expect_value(t, app.changes.sel, find_row(app, "D staged src"))
	handle_event(app, 'h')
	testing.expect_value(t, find_row(app, "  F staged Modified a.txt"), -1)
	testing.expect_value(t, app.changes.sel, find_row(app, "D staged src"))
	handle_event(app, 'l')
	testing.expect(t, find_row(app, "  F staged Modified a.txt") >= 0)

	// Esc gives the keyboard back to where it was; the sidebar stays.
	app.mode = .Tree
	handle_event(app, Key.Changes)
	testing.expect_value(t, app.mode, Mode.Changes)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect(t, app.changes.shown)
	// Ctrl-Shift-G from the sidebar hides it; q does too.
	handle_event(app, Key.Changes)
	handle_event(app, Key.Changes)
	testing.expect(t, !app.changes.shown)
	testing.expect_value(t, app.mode, Mode.Tree)
	handle_event(app, Key.Changes)
	handle_event(app, 'q')
	testing.expect(t, !app.changes.shown)
	// The button shows and hides it, and leaves the keyboard where it is.
	app.mode = .Normal
	toggle_changes_pane(app)
	testing.expect(t, app.changes.shown)
	testing.expect_value(t, app.mode, Mode.Normal)
	toggle_changes_pane(app)
	testing.expect(t, !app.changes.shown)

	// Other panels keep their keys.
	handle_event(app, Key.Files)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	handle_event(app, Key.Grep)
	testing.expect_value(t, app.mode, Mode.Grep)
	handle_event(app, Key.Escape)
	handle_event(app, '/')
	testing.expect_value(t, app.mode, Mode.Search)
	handle_event(app, Key.Escape)

	// Read-only: the index and the status are the same as before.
	testing.expect_value(t, sh_out(e.dir, "ls -lT .git/index; shasum .git/index"), index_before)
	testing.expect(t, !os.exists(fmt.tprintf("%s/.git/index.lock", e.dir)))
}

// While the sidebar is shown it follows `git add` (the index changes) and new edits,
// also while the code has the keyboard. Hidden, it does not run git.
@(test)
test_changes_refresh :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
printf 'a\nb\nc\n' > f.txt
git add -A && git commit -q -m base
printf 'a\nB\nc\n' > f.txt
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, row_lines(app), "H unstaged\nF unstaged Modified f.txt\n")
	handle_event(app, 'l')
	testing.expect_value(t, row_lines(app), "H unstaged\nF unstaged Modified f.txt\n  h unstaged f.txt 2\n")
	sh(t, e.dir, "git add f.txt")
	want := "H staged\nF staged Modified f.txt\n"
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && row_lines(app) != want {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, row_lines(app), want)
	// Enter: the file opens, the code jumps and gets the keyboard; the hunk is marked.
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	_, _, _, marked := change_mark_for(app, app.doc)
	testing.expect(t, marked)
	// An edit while the code has the keyboard: the shown sidebar follows it.
	refreshes := app.changes.refreshes
	sh(t, e.dir, "printf 'a\\nB\\nc\\nd\\n' > f.txt")
	// The unstaged f.txt was opened before (with l): it stays open.
	want = "H staged\nF staged Modified f.txt\n  h staged f.txt 2\nH unstaged\nF unstaged Modified f.txt\n  h unstaged f.txt 4\n"
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && (row_lines(app) != want || string(app.doc.text) != "a\nB\nc\nd\n") {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, row_lines(app), want)
	testing.expect(t, app.changes.refreshes > refreshes)
	testing.expect_value(t, app.mode, Mode.Normal)
	// The selection stayed on the staged file through both refreshes.
	testing.expect_value(t, app.changes.sel, 1)
	// The open file was re-read: the mark of its old version is gone.
	testing.expect_value(t, string(app.doc.text), "a\nB\nc\nd\n")
	_, _, _, marked = change_mark_for(app, app.doc)
	testing.expect(t, !marked)
	testing.expect(t, app.changes.mark.doc == nil)

	// Hidden with a file shown: an edit reads the changes again (its gutter marks).
	testing.expect(t, wait_changes(&e))
	toggle_changes_pane(app)
	testing.expect(t, !app.changes.shown)
	refreshes = app.changes.refreshes
	sh(t, e.dir, "printf 'y\\n' > h.txt")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && !("h.txt" in app.changes.by_path && app.changes.job == nil) {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, "h.txt" in app.changes.by_path)
	testing.expect(t, app.changes.refreshes > refreshes)
	// Hidden with no file shown: an edit starts no git run; showing it again reads the
	// changes. (Nor the tree: it wants them too, for its status colors.)
	for len(app.tabs) > 0 {
		tab_close(app)
	}
	toggle_tree(app)
	testing.expect(t, app.doc == nil && !app.tree_shown)
	refreshes = app.changes.refreshes
	sh(t, e.dir, "printf 'z\\n' > g.txt")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 0.5 {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, app.changes.refreshes, refreshes)
	toggle_changes_pane(app)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, app.changes.refreshes, refreshes + 1)
	testing.expect(t, find_row(app, "F untracked Untracked g.txt") >= 0)
}

// Folders: a chain of folders that hold only one folder is one row; folders come before
// files; a file in a folder opens from there.
@(test)
test_changes_folders :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
mkdir -p crates/engine/src/core/persist crates/types/src
for f in crates/engine/src/core/persist/event.rs crates/engine/src/core/agent.rs crates/types/src/lib.rs top.rs; do printf 'one\n' > $f; done
git add -A && git commit -q -m base
for f in crates/engine/src/core/persist/event.rs crates/engine/src/core/agent.rs crates/types/src/lib.rs top.rs; do printf 'one\ntwo\n' > $f; done
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	testing.expect_value(t, row_lines(app), `H unstaged
D unstaged crates
  D unstaged engine/src/core
    D unstaged persist
      F unstaged Modified event.rs
    F unstaged Modified agent.rs
  D unstaged types/src
    F unstaged Modified lib.rs
F unstaged Modified top.rs
`)
	c := &app.changes
	testing.expect_value(t, c.rows[2].path, "crates/engine/src/core")
	r := c.result
	for row in c.rows {
		if row.kind == .File {
			f := r.files[row.index]
			testing.expect(t, f.added == 1 && f.removed == 0, f.path)
		}
	}
	// Selected first: the first file. Enter jumps to its first hunk.
	testing.expect_value(t, c.sel, 4)
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.doc.path, "crates/engine/src/core/persist/event.rs")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 1)
	// A click on a folder's mark closes it; on a file's mark opens it, without a jump.
	changes_click(app, 2, true)
	testing.expect_value(t, app.mode, Mode.Changes)
	testing.expect_value(t, find_row(app, "    F unstaged Modified agent.rs"), -1)
	changes_click(app, find_row(app, "    F unstaged Modified lib.rs"), true)
	testing.expect(t, find_row(app, "      h unstaged crates/types/src/lib.rs 2") >= 0)
	testing.expect_value(t, app.doc.path, "crates/engine/src/core/persist/event.rs")
	// A click on a hunk jumps; the code gets the keyboard; the sidebar stays.
	changes_click(app, find_row(app, "      h unstaged crates/types/src/lib.rs 2"), false)
	testing.expect_value(t, app.doc.path, "crates/types/src/lib.rs")
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, c.shown)
	// A click on a section title does nothing.
	changes_click(app, 0, false)
	testing.expect_value(t, app.mode, Mode.Normal)

	// Scrolling: the wheel moves the rows, the selection stays; keys bring it back.
	changes_set_rows(app, 3)
	sel := c.sel
	changes_scroll(app, 100)
	testing.expect_value(t, c.scroll, len(c.rows) - 3)
	testing.expect_value(t, c.sel, sel)
	changes_scroll(app, -100)
	testing.expect_value(t, c.scroll, 0)
	handle_event(app, Key.Changes)
	handle_event(app, 'G')
	testing.expect_value(t, c.sel, len(c.rows) - 1)
	testing.expect(t, c.sel >= c.scroll && c.sel < c.scroll + 3)
}

// What stays put across refreshes and panels: the selected file when its hunk moves,
// the place the wheel scrolled to, the focus after the picker, a selection in the code,
// and no git run for writes under ignored folders or after hiding.
@(test)
test_changes_pane_state :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
printf 'build/\n' > .gitignore
mkdir -p src build
i=1; while [ $i -le 9 ]; do printf 'a\nb\nc\nd\ne\n' > src/f$i.txt; i=$((i+1)); done
git add -A && git commit -q -m base
i=1; while [ $i -le 9 ]; do printf 'a\nB\nc\nd\ne\n' > src/f$i.txt; i=$((i+1)); done
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	c := &app.changes
	testing.expect(t, open_path(app, "src/f1.txt"))
	app.mode = .Normal
	// Ticks until the shown result has `n` refreshes started and no run is going.
	settle :: proc(e: ^Env, seconds := 5.0) {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < seconds {
			app_tick(&e.app)
			if e.app.changes.job == nil && !e.app.changes.dirty {
				return
			}
			time.sleep(5 * time.Millisecond)
		}
	}

	// A visual selection in the code ends when the sidebar takes the keyboard.
	handle_event(app, 'V')
	testing.expect(t, app.visual.kind != .None)
	handle_event(app, Key.Changes)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	testing.expect(t, wait_changes(&e))

	// The selected hunk moves (a line inserted above it): the selection stays on its
	// file, not on the folder.
	testing.expect(t, select_row(app, "  F unstaged Modified f3.txt"))
	handle_event(app, 'l')
	handle_event(app, 'l')
	testing.expect_value(t, c.sel, find_row(app, "    h unstaged src/f3.txt 2"))
	sh(t, e.dir, "printf 'top\\na\\nB\\nc\\nd\\ne\\n' > src/f3.txt")
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && find_row(app, "    h unstaged src/f3.txt 3") < 0 {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect(t, find_row(app, "    h unstaged src/f3.txt 3") >= 0)
	testing.expect_value(t, c.sel, find_row(app, "  F unstaged Modified f3.txt"))

	// Scrolled away from the selection with the wheel: a refresh keeps the list there.
	changes_set_rows(app, 3)
	handle_event(app, 'g')
	handle_event(app, 'g')
	changes_scroll(app, 6)
	testing.expect_value(t, c.scroll, 6)
	sh(t, e.dir, "printf 'x\\n' > src/f9.txt")
	start = time.tick_now()
	rev := c.rows_rev
	for time.duration_seconds(time.tick_since(start)) < 5 && c.rows_rev == rev {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	settle(&e)
	testing.expect(t, c.rows_rev != rev)
	testing.expect_value(t, c.scroll, 6)
	testing.expect_value(t, c.sel, 1)

	// Writes under an ignored folder run no git.
	refreshes := c.refreshes
	sh(t, e.dir, "printf 'o\\n' > build/out.o; printf 'o\\n' > build/more.o")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 0.6 {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, c.refreshes, refreshes)

	// The picker opened from the sidebar: Esc gives the keyboard back to the sidebar.
	testing.expect_value(t, app.mode, Mode.Changes)
	handle_event(app, Key.Files)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Changes)

	// Hidden while git runs: the queued run does not start.
	sh(t, e.dir, "printf 'y\\n' > src/f8.txt")
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 5 && c.job == nil {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, c.job != nil)
	changes_refresh(app) // queued behind the running one
	testing.expect(t, c.again)
	for len(app.tabs) > 0 {
		tab_close(app) // no file shown: the gutter does not want the changes either
	}
	toggle_tree(app) // nor the tree
	hide_changes(app)
	refreshes = c.refreshes
	settle(&e, 2)
	start = time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 0.3 {
		app_tick(app)
		time.sleep(5 * time.Millisecond)
	}
	testing.expect_value(t, c.refreshes, refreshes)
	testing.expect(t, c.job == nil)
}

@(test)
test_changes_pane_cols :: proc(t: ^testing.T) {
	Case :: struct {
		window, tree, cols: int,
		overlay:            bool,
	}
	for c in ([]Case {
		{200, 40, 48, false}, // wide: up to 48 cells
		{120, 30, 30, false}, // a quarter of the window
		{100, 30, 25, false},
		{80, 30, 20, false}, // not a quarter: what is left after 30 cells of code
		{70, 30, 70 - 4 if 70 - 4 < 24 else 24, true}, // too narrow: it covers the code
		{40, 0, 24, true},
		{20, 0, 16, true},
		{90, 0, 24, false},
	}) {
		cols, overlay := changes_pane_cols(c.window, c.tree)
		testing.expectf(t, cols == c.cols && overlay == c.overlay, "window %d tree %d: got %d %v, want %d %v", c.window, c.tree, cols, overlay, c.cols, c.overlay)
	}
}

// A new repository (no commit yet), a subfolder root, a clean tree, and no Git.
@(test)
test_changes_edge_cases :: proc(t: ^testing.T) {
	{
		e: Env
		if make_env(t, &e, strings.concatenate({GIT_INIT, "printf 'one\\ntwo\\n' > first.txt\ngit add first.txt\n"}, context.temp_allocator)) {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, row_lines(&e.app), "H staged\nF staged Added first.txt\n")
			open_all_files(&e.app)
			testing.expect_value(t, row_lines(&e.app), "H staged\nF staged Added first.txt\n  h staged first.txt 1\n")
		}
		free_env(&e)
	}
	{
		e: Env
		script := strings.concatenate({GIT_INIT, `
mkdir -p sub other
printf 'x\n' > sub/in.txt; printf 'x\n' > other/out.txt
git add -A && git commit -q -m base
printf 'y\n' > sub/in.txt; printf 'y\n' > other/out.txt; printf 'n\n' > sub/new.txt; printf 'n\n' > other/new.txt
`}, context.temp_allocator)
		if make_env(t, &e, script, "sub") {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			// Paths are relative to the opened folder; changes outside it are not listed.
			testing.expect_value(t, row_lines(&e.app), "H unstaged\nF unstaged Modified in.txt\nH untracked\nF untracked Untracked new.txt\n")
			handle_event(&e.app, Key.Enter)
			testing.expect_value(t, e.app.doc.path, "in.txt")
		}
		free_env(&e)
	}
	{
		e: Env
		if make_env(t, &e, strings.concatenate({GIT_INIT, "printf 'x\\n' > a.txt\ngit add -A && git commit -q -m base\n"}, context.temp_allocator)) {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, len(e.app.changes.rows), 0)
			testing.expect_value(t, e.app.changes.result.error, "")
			handle_event(&e.app, Key.Enter) // nothing to open
			testing.expect_value(t, e.app.mode, Mode.Changes)
			for k in ([]Key{.Down, .Up, .Left, .Right, .Page_Down}) {
				handle_event(&e.app, k)
			}
			handle_event(&e.app, 'G')
			changes_click(&e.app, 0, false)
			testing.expect_value(t, e.app.changes.sel, 0)
		}
		free_env(&e)
	}
	{
		e: Env
		if make_env(t, &e, "printf 'x\\n' > a.txt\n") {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, e.app.changes.result.error, CHANGES_NOT_GIT)
			testing.expect_value(t, len(e.app.changes.rows), 0)
		}
		free_env(&e)
	}
	{
		// Conflicts, opened from a subfolder: a content conflict (combined diff, which
		// names paths from the top) and a modify/delete conflict (no diff at all).
		e: Env
		script := strings.concatenate({GIT_INIT, `
git checkout -q -b main
mkdir sub
printf 'a\nb\nc\n' > sub/x.txt; printf 'k\n' > sub/md.txt
git add -A && git commit -q -m init
git checkout -q -b other
printf 'a\nOTHER\nc\n' > sub/x.txt; git rm -q sub/md.txt; git commit -q -a -m o
git checkout -q main
printf 'a\nMAIN\nc\n' > sub/x.txt; printf 'k2\n' > sub/md.txt; git commit -q -a -m m
git merge other >/dev/null 2>&1 || true
`}, context.temp_allocator)
		if make_env(t, &e, script, "sub") {
			handle_event(&e.app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect_value(t, row_lines(&e.app), "H unstaged\nF unstaged Conflict md.txt\nF unstaged Conflict x.txt\n")
			testing.expect(t, select_row(&e.app, "F unstaged Conflict x.txt"))
			handle_event(&e.app, Key.Enter)
			testing.expect_value(t, e.app.doc.path, "x.txt")
			testing.expect_value(t, cursor_line_text(&e.app), "<<<<<<< HEAD")
		}
		free_env(&e)
	}
	{
		// A staged 3-line change split by an unstaged removal: only the first line is
		// marked. A removal at the end of a file: the cursor is on the line before it.
		e: Env
		script := strings.concatenate({GIT_INIT, `
printf '1\n2\n3\n4\n5\n' > r.txt; printf 'x\ny\n' > end.txt
git add -A && git commit -q -m base
printf '1\nA\nB\nC\n5\n' > r.txt; git add r.txt
printf '1\nA\nC\n5\n' > r.txt
printf 'x\n' > end.txt
`}, context.temp_allocator)
		if make_env(t, &e, script) {
			app := &e.app
			handle_event(app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			open_all_files(app)
			testing.expect_value(t, row_lines(app), "H staged\nF staged Modified r.txt\n  h staged r.txt 2\nH unstaged\nF unstaged Modified end.txt\n  h unstaged end.txt 1\nF unstaged Modified r.txt\n  h unstaged r.txt 2\n")
			testing.expect(t, select_row(app, "  h staged r.txt 2"))
			handle_event(app, Key.Enter)
			first, last, _, marked := change_mark_for(app, app.doc)
			testing.expect(t, marked && first == 1 && last == 1)
			handle_event(app, Key.Changes)
			testing.expect(t, wait_changes(&e))
			testing.expect(t, select_row(app, "  h unstaged end.txt 1"))
			handle_event(app, Key.Enter)
			testing.expect_value(t, cursor_line_text(app), "x")
			testing.expect_value(t, app.message, "end.txt:1: unstaged hunk, 1 line removed below")
		}
		free_env(&e)
	}
	// Single-file viewer: no folder, no view (nothing to free: it starts no threads).
	app: App
	app_init_viewer(&app, ".")
	handle_event(&app, Key.Changes)
	testing.expect(t, app.mode != .Changes)
}

@(test)
test_index_to_worktree :: proc(t: ^testing.T) {
	// Unstaged: 2 lines inserted after index line 5; index line 10 removed; index
	// lines 20-21 replaced by 3 lines.
	u := []Change_Hunk {
		{old_start = 5, old_count = 0, new_start = 6, new_count = 2},
		{old_start = 10, old_count = 1, new_start = 11, new_count = 0},
		{old_start = 20, old_count = 2, new_start = 21, new_count = 3},
	}
	Case :: struct {
		line, want: int,
		exact:      bool,
	}
	for c in ([]Case{{1, 1, true}, {5, 5, true}, {6, 8, true}, {9, 11, true}, {10, 11, false}, {11, 12, true}, {19, 20, true}, {20, 21, false}, {21, 21, false}, {22, 24, true}}) {
		got, exact := index_to_worktree(c.line, u)
		testing.expectf(t, got == c.want && exact == c.exact, "index line %d: got %d %v, want %d %v", c.line, got, exact, c.want, c.exact)
	}
	got, exact := index_to_worktree(7, nil)
	testing.expect(t, got == 7 && exact)
}

@(test)
test_parse_diff :: proc(t: ^testing.T) {
	r := new(Changes_Result)
	_ = virtual.arena_init_growing(&r.arena)
	defer changes_result_destroy(r)
	context.allocator = virtual.arena_allocator(&r.arena)
	r.files = make([dynamic]Change_File)
	r.hunks = make([dynamic]Change_Hunk)
	parse_diff(r, .Unstaged, `diff --git a/sp ace.txt b/sp ace.txt
index 1..2 100644
--- a/sp ace.txt	
+++ b/sp ace.txt	
@@ -3 +3,2 @@ ctx
--- a removed line that looks like a header
+++ an added line that looks like a header
+second
diff --git "a/q\"uote\303\251.txt" "b/q\"uote\303\251.txt"
old mode 100644
new mode 100755
diff --git a/img.png b/img.png
Binary files a/img.png and b/img.png differ
diff --git a/x.rs b/y.rs
similarity index 90%
rename from x.rs
rename to y.rs
--- a/x.rs
+++ b/y.rs
@@ -0,0 +1 @@
+fn top() {}
diff --git a/dead.txt b/dead.txt
deleted file mode 100644
--- a/dead.txt
+++ /dev/null
@@ -1,2 +0,0 @@
-one
-two
diff --cc conflict.txt
index a,b..0
--- a/conflict.txt
+++ b/conflict.txt
@@@ -2,1 -2,1 +2,3 @@@
++<<<<<<< HEAD
 +ours
+ theirs
\ No newline at end of file
`)
	testing.expect_value(t, len(r.files), 6)
	if len(r.files) < 6 {
		return
	}
	f := r.files[0]
	testing.expect_value(t, f.path, "sp ace.txt")
	testing.expect(t, f.added == 2 && f.removed == 1 && f.hunks == 1)
	testing.expect_value(t, r.hunks[0].text, "++ an added line that looks like a header")
	testing.expect_value(t, r.files[1].path, `q"uoteé.txt`)
	testing.expect(t, r.files[1].mode && r.files[1].hunks == 0)
	testing.expect(t, r.files[2].path == "img.png" && r.files[2].binary)
	testing.expect(t, r.files[3].path == "y.rs" && r.files[3].old_path == "x.rs" && r.files[3].status == .Renamed)
	dead := r.files[4]
	testing.expect(t, dead.status == .Deleted && dead.path == "dead.txt" && dead.removed == 2)
	testing.expect(t, r.hunks[dead.first_hunk].removed_only && r.hunks[dead.first_hunk].text == "one")
	c := r.files[5]
	testing.expect(t, c.status == .Conflict && c.path == "conflict.txt" && c.hunks == 1 && c.added == 3)
	h := r.hunks[c.first_hunk]
	testing.expect(t, h.new_start == 2 && h.new_count == 3 && h.text == "<<<<<<< HEAD" && !h.removed_only)
}

@(test)
test_diff_header_helpers :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	os_, oc, ns, nc, n_at, ok := parse_hunk_header("@@ -12 +14,0 @@ fn x() {")
	testing.expect(t, ok && os_ == 12 && oc == 1 && ns == 14 && nc == 0 && n_at == 2)
	_, _, ns, nc, n_at, ok = parse_hunk_header("@@@ -2,1 -3,4 +5,6 @@@")
	testing.expect(t, ok && ns == 5 && nc == 6 && n_at == 3)
	_, _, _, _, _, ok = parse_hunk_header("@@ broken")
	testing.expect(t, !ok)

	a, b := parse_git_header_paths("a/dir/a b.txt b/dir/a b.txt")
	testing.expect(t, a == "a/dir/a b.txt" && b == "b/dir/a b.txt")
	_, b = parse_git_header_paths(`"a/t\tab" "b/t\tab"`)
	testing.expect_value(t, b, "b/t\tab")
	_, b = parse_git_header_paths(`a/plain "b/new\"name"`)
	testing.expect_value(t, b, `b/new"name`)
	text, used := unquote_c(`"\303\251\\x" rest`)
	testing.expect(t, text == `é\x` && used == 13)
}

// Hunk review with the keyboard in the sidebar: ]c and [c go from hunk to hunk across
// sections and files (opening the folders and files on the way, wrapping at the ends),
// k and j show a hunk row they reach, and the code shows each hunk while the sidebar
// keeps the keyboard. A peek adds no tab and no jump, and a file read only for it is
// dropped when the peek moves on. Esc keeps the last hunk shown, as one visit (Ctrl-O:
// back to where the review started); Enter opens a hunk as before. A clean tree says so.
@(test)
test_changes_hunk_review :: proc(t: ^testing.T) {
	e: Env
	script := strings.concatenate({GIT_INIT, `
mkdir -p src
i=1; while [ $i -le 30 ]; do echo "line $i"; i=$((i+1)); done > src/a.txt
printf 'b1\nb2\nb3\nb4\n' > src/b.txt
printf 'keep\n' > notes.md
printf 'o1\no2\no3\n' > other.txt
git add -A && git commit -q -m base
printf 'keep\nSTAGED\n' > notes.md && git add notes.md
awk 'NR==5{print; print "NEW A"; next} NR==20{print "CHANGED 20"; next} {print}' src/a.txt > .t && cat .t > src/a.txt && rm .t
printf 'b1\nb2\nB3\nb4\n' > src/b.txt
`}, context.temp_allocator)
	defer free_env(&e)
	if !make_env(t, &e, script) {
		return
	}
	app := &e.app
	testing.expect(t, open_path(app, "other.txt"))
	app.mode = .Normal
	app.view.cursor = line_start(app.doc, 1)
	origin := app.doc
	tabs, jumps := len(app.tabs), len(app.jumps)
	handle_event(app, Key.Changes)
	testing.expect(t, wait_changes(&e))
	key :: proc(app: ^App, s: string) {
		for r in s {
			handle_event(app, r)
		}
	}
	shown :: proc(app: ^App) -> string {
		return fmt.tprintf("%s:%s", app.doc.path, cursor_line_text(app))
	}
	peeking :: proc(t: ^testing.T, app: ^App, want: string, tabs, jumps: int, loc := #caller_location) {
		testing.expect_value(t, shown(app), want, loc = loc)
		testing.expect_value(t, app.mode, Mode.Changes, loc = loc)
		testing.expect_value(t, app.changes.rows[app.changes.sel].kind, Change_Row_Kind.Hunk, loc = loc)
		testing.expect_value(t, len(app.tabs), tabs, loc = loc)
		testing.expect_value(t, len(app.jumps), jumps, loc = loc)
		testing.expect(t, app.changes.mark.doc == app.doc && app.changes.mark.first == line_of(app.doc, app.view.cursor), loc = loc)
	}

	// ]c through every hunk in the sidebar's order: staged, then the unstaged files.
	key(app, "]c")
	peeking(t, app, "notes.md:STAGED", tabs, jumps)
	key(app, "]c")
	peeking(t, app, "src/a.txt:NEW A", tabs, jumps)
	testing.expect(t, tab_index(app, app.doc) < 0)
	key(app, "]c")
	peeking(t, app, "src/a.txt:CHANGED 20", tabs, jumps)
	key(app, "]c")
	peeking(t, app, "src/b.txt:B3", tabs, jumps)
	testing.expect(t, "src/a.txt" not_in app.docs) // read for the peek only: dropped
	testing.expect_value(t, row_lines(app), "H staged\nF staged Modified notes.md\n  h staged notes.md 2\nH unstaged\nD unstaged src\n  F unstaged Modified a.txt\n    h unstaged src/a.txt 6\n    h unstaged src/a.txt 21\n  F unstaged Modified b.txt\n    h unstaged src/b.txt 3\n")
	// At the end: wraps to the first one. [c back across the wrap and the files.
	key(app, "]c")
	peeking(t, app, "notes.md:STAGED", tabs, jumps)
	testing.expect(t, strings.has_suffix(app.message, ", wrapped"), app.message)
	key(app, "[c")
	peeking(t, app, "src/b.txt:B3", tabs, jumps)
	key(app, "[c")
	peeking(t, app, "src/a.txt:CHANGED 20", tabs, jumps)
	// k and j: a hunk row they reach is shown; a file row shows the file's whole diff.
	key(app, "k")
	peeking(t, app, "src/a.txt:NEW A", tabs, jumps)
	key(app, "k")
	testing.expect_value(t, app.changes.rows[app.changes.sel].kind, Change_Row_Kind.File)
	testing.expect_value(t, app.doc.path, "src/a.txt @unstaged")
	testing.expect(t, tab_index(app, app.doc) < 0 && len(app.tabs) == tabs && len(app.jumps) == jumps)
	key(app, "jj")
	peeking(t, app, "src/a.txt:CHANGED 20", tabs, jumps)
	// h and l still close and open rows: closing the file selects it (its diff shown).
	key(app, "h")
	testing.expect_value(t, app.changes.rows[app.changes.sel].kind, Change_Row_Kind.File)
	key(app, "h")
	testing.expect(t, !app.changes.rows[app.changes.sel].open)
	key(app, "l")
	testing.expect(t, app.changes.rows[app.changes.sel].open)
	testing.expect_value(t, app.doc.path, "src/a.txt @unstaged")
	key(app, "jj")
	peeking(t, app, "src/a.txt:CHANGED 20", tabs, jumps)

	// Esc: the code gets the keyboard on the hunk shown, now a tab; Ctrl-O goes back to
	// where the review started, Ctrl-I returns.
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, shown(app), "src/a.txt:CHANGED 20")
	testing.expect(t, tab_index(app, app.doc) >= 0)
	testing.expect_value(t, len(app.tabs), tabs + 1)
	testing.expect_value(t, len(app.jumps), jumps + 1)
	handle_event(app, Key.Ctrl_O)
	testing.expect(t, app.doc == origin && line_of(app.doc, app.view.cursor) == 1)
	handle_event(app, Key.Ctrl_I)
	testing.expect_value(t, shown(app), "src/a.txt:CHANGED 20")

	// Enter on a peeked hunk opens it as before: one jump from where the review started.
	// The selection stayed on a.txt's last hunk: ]c goes on from there.
	handle_event(app, Key.Changes)
	key(app, "]c")
	peeking(t, app, "src/b.txt:B3", len(app.tabs), len(app.jumps))
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, shown(app), "src/b.txt:B3")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, shown(app), "src/a.txt:CHANGED 20")

	// Another panel from the sidebar: the peek stays, as a visit, and the list starts there.
	handle_event(app, Key.Changes)
	key(app, "[c[c[c")
	peeking(t, app, "notes.md:STAGED", len(app.tabs), len(app.jumps))
	handle_event(app, Key.Files)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	testing.expect_value(t, shown(app), "notes.md:STAGED")
	testing.expect(t, tab_index(app, app.doc) >= 0)

	// A clean tree: nothing to show, nothing moves.
	{
		c: Env
		if make_env(t, &c, strings.concatenate({GIT_INIT, "printf 'x\\n' > a.txt\ngit add -A && git commit -q -m base\n"}, context.temp_allocator)) {
			handle_event(&c.app, Key.Changes)
			testing.expect(t, wait_changes(&c))
			key(&c.app, "]c")
			testing.expect_value(t, c.app.message, "]c: no hunks to show")
			testing.expect(t, c.app.mode == .Changes && c.app.doc == nil && !c.app.changes.peek.active)
		}
		free_env(&c)
	}
}
