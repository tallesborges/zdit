package navcore

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// Find (f) and filter (/) in the Git sidebar (sidebar_query.odin) on real
// repositories: Changes with the same file in several sections and a closed folder;
// History past the first page, by author, email, and hash, with no match, a search
// stopped by more typing or Esc, pages of matches, Only mine, and a commit made from
// outside while filtering. Esc puts back the selection, scroll, and opened rows.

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

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-sidequery-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if out, ok := sh(dir, script); !testing.expectf(t, ok, "setup failed: %s", out) {
		return false
	}
	app_init(&e.app, dir)
	set_viewport(&e.app, 20, 100, 20)
	e.app.changes.view_rows = 8
	e.app.history.view_rows = 8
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
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

@(private = "file")
erase :: proc(app: ^App, n: int) {
	for _ in 0 ..< n {
		handle_event(app, Key.Backspace)
	}
}

// The Changes rows as text: "S src/util/helper.rs" (section letter, path; folders end
// with / and "+" when open).
@(private = "file")
change_rows :: proc(app: ^App) -> string {
	c := &app.changes
	b := strings.builder_make(context.temp_allocator)
	for row in c.rows {
		letters := "SUN"
		letter := letters[int(row.section)]
		switch row.kind {
		case .Header:
			fmt.sbprintf(&b, "# %c\n", letter)
		case .Folder:
			fmt.sbprintf(&b, "%c %s/%s\n", letter, row.path, "+" if row.open else "")
		case .File:
			fmt.sbprintf(&b, "%c %s\n", letter, row.path)
		case .Hunk:
			fmt.sbprintf(&b, "%c hunk %s\n", letter, row.path)
		}
	}
	return strings.to_string(b)
}

@(private = "file")
select_change :: proc(app: ^App, sec: Change_Section, kind: Change_Row_Kind, path: string) -> bool {
	c := &app.changes
	for row, i in c.rows {
		if row.section == sec && row.kind == kind && row.path == path {
			c.sel = i
			changes_move(app, 0)
			return true
		}
	}
	return false
}

@(private = "file")
CHANGES_FIXTURE :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir -p src/util lib docs
echo a > src/util/helper.rs
echo d > docs/readme.md
echo m > src/main.rs
git add -A
git commit -q -m base
echo b >> src/util/helper.rs
git add src/util/helper.rs
echo c >> src/util/helper.rs
echo y >> src/main.rs
git add src/main.rs
echo x >> docs/readme.md
echo h > lib/helper.rs
`

@(test)
test_changes_find_filter :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, CHANGES_FIXTURE) {
		return
	}
	app := &e.app
	c := &app.changes
	testing.expect(t, open_path(app, "docs/readme.md"))
	app.mode = .Normal
	open_changes(app)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.changes.result != nil && app.changes.job == nil}))
	all := "# S\nS src/+\nS src/util/+\nS src/util/helper.rs\nS src/main.rs\n# U\nU docs/+\nU docs/readme.md\nU src/util/+\nU src/util/helper.rs\n# N\nN lib/+\nN lib/helper.rs\n"
	testing.expect_value(t, change_rows(app), all)
	// Close the staged src folder; select the unstaged readme.
	testing.expect(t, select_change(app, .Staged, .Folder, "src"))
	handle_event(app, 'h')
	testing.expect(t, select_change(app, .Unstaged, .File, "docs/readme.md"))
	closed := change_rows(app)
	sel, scroll := c.sel, c.scroll

	// Find: only shown rows; the closed folder's helper.rs is not one of them.
	type(app, "fhelper")
	testing.expect_value(t, key_context(app), Key_Context.Changes_Find_Input)
	testing.expect_value(t, change_rows(app), closed) // the rows stay
	testing.expect_value(t, c.rows[c.sel].section, Change_Section.Unstaged)
	testing.expect_value(t, c.rows[c.sel].path, "src/util/helper.rs")
	handle_event(app, Key.Enter)
	testing.expect_value(t, key_context(app), Key_Context.Changes_Find)
	handle_event(app, 'n')
	testing.expect_value(t, c.rows[c.sel].section, Change_Section.Untracked)
	handle_event(app, 'n') // wraps
	testing.expect_value(t, c.rows[c.sel].section, Change_Section.Unstaged)
	handle_event(app, Key.Escape)
	testing.expect(t, c.q.kind == .None && c.sel == sel && c.scroll == scroll)

	// Filter: every helper.rs, in each of its sections, under open folders, also the
	// closed one; readme and main.rs go.
	type(app, "/HELPER")
	testing.expect_value(t, key_context(app), Key_Context.Changes_Filter_Input)
	// (a folder with one folder in it is one row: src/util)
	testing.expect_value(t, change_rows(app), "# S\nS src/util/+\nS src/util/helper.rs\n# U\nU src/util/+\nU src/util/helper.rs\n# N\nN lib/+\nN lib/helper.rs\n")
	testing.expect_value(t, c.rows[c.sel].kind, Change_Row_Kind.File)
	label, info, on := side_query_info(app)
	testing.expect(t, on && label == `filter "HELPER"` && info == "3", fmt.tprintf("%s %s", label, info))
	handle_event(app, Key.Enter)
	testing.expect_value(t, key_context(app), Key_Context.Changes_Filter)
	// Esc: all changes, the staged src closed again, the readme selected.
	handle_event(app, Key.Escape)
	testing.expect_value(t, change_rows(app), closed)
	testing.expect(t, c.sel == sel && c.scroll == scroll)

	// No match: the rows are empty, Enter keeps the typing; Backspace to empty shows all.
	type(app, "/zzz")
	testing.expect_value(t, len(c.rows), 0)
	handle_event(app, Key.Enter)
	testing.expect(t, c.q.typing && strings.contains(app.message, "no match"))
	erase(app, 3)
	testing.expect_value(t, change_rows(app), closed)
	testing.expect(t, c.q.kind == .Filter && c.sel == sel)
	erase(app, 1) // empty: stop
	testing.expect_value(t, c.q.kind, Tree_Query_Kind.None)

	// Space is a letter; the text is literal.
	type(app, "/a b")
	testing.expect_value(t, string(c.q.text[:]), "a b")
	testing.expect_value(t, len(c.rows), 0)
	handle_event(app, Key.Escape)

	// Enter on the staged helper.rs: the filter ends, all changes show it with its
	// folders open, and it opens at its hunk (one jump: Ctrl-O comes back).
	jumps := len(app.jumps)
	type(app, "/helper")
	handle_event(app, Key.Enter)
	testing.expect(t, select_change(app, .Staged, .File, "src/util/helper.rs"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, c.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, app.doc != nil && app.doc.path == "src/util/helper.rs")
	testing.expect(t, strings.contains(change_rows(app), "S src/+\nS src/util/+\nS src/util/helper.rs\n"))
	testing.expect_value(t, c.rows[c.sel].section, Change_Section.Staged)
	testing.expect(t, len(app.jumps) > jumps)
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.doc.path, "docs/readme.md")

	// Leaving the sidebar ends a filter as Esc does.
	open_changes(app)
	testing.expect(t, select_change(app, .Staged, .Folder, "src"))
	handle_event(app, 'h')
	closed = change_rows(app)
	type(app, "/helper")
	testing.expect(t, strings.contains(change_rows(app), "S src/util/+"))
	blur_changes(app)
	app_tick(app)
	testing.expect_value(t, c.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, change_rows(app), closed)
}

// 232 commits: "needle in the past" (the oldest, past the first page), 230 fillers,
// then "something" by another author. Dates are fixed, so the order is too.
@(private = "file")
HISTORY_FIXTURE :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
{
echo "commit refs/heads/main"
echo "committer Me <me@example.com> 1600000000 +0000"
echo "data <<EOT"; echo "needle in the past"; echo "EOT"
echo "M 100644 inline a.txt"; echo "data <<EOT"; echo "a"; echo "EOT"; echo
i=1
while [ $i -le 230 ]; do
	echo "commit refs/heads/main"
	echo "committer Me <me@example.com> $((1700000000 + i)) +0000"
	echo "data <<EOT"; echo "filler $i"; echo "EOT"
	echo "M 100644 inline f.txt"; echo "data <<EOT"; echo "$i"; echo "EOT"; echo
	i=$((i + 1))
done
echo "commit refs/heads/main"
echo "author Zed Other <z@other.example> 1800000000 +0000"
echo "committer Me <me@example.com> 1800000000 +0000"
echo "data <<EOT"; echo "something"; echo "EOT"; echo
} | git fast-import --quiet
git reset -q --hard
`

@(private = "file")
settled :: proc(app: ^App) -> bool {
	return app.history.loaded && len(app.history.jobs) == 0
}

@(private = "file")
subjects :: proc(app: ^App) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for c in app.history.commits {
		append(&out, c.subject)
	}
	return out[:]
}

@(private = "file")
select_subject :: proc(app: ^App, subject: string) -> bool {
	h := &app.history
	for row, i in h.rows {
		if row.kind == .Commit && h.commits[row.commit].subject == subject {
			h.sel = i
			history_move(app, 0)
			return true
		}
	}
	return false
}

@(test)
test_history_find_filter :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, HISTORY_FIXTURE) {
		return
	}
	app := &e.app
	h := &app.history
	open_history(app)
	if !testing.expect(t, wait(app, settled)) {
		return
	}
	testing.expect_value(t, len(h.commits), HISTORY_PAGE)
	testing.expect(t, h.more)
	// The place to come back to: filler 230 open, filler 229 selected, scrolled.
	testing.expect(t, select_subject(app, "filler 230"))
	handle_event(app, 'l')
	testing.expect(t, wait(app, settled))
	testing.expect(t, select_subject(app, "filler 225"))
	// Copies: a full read of the list (after Only mine, or the filter's end) frees the
	// commits' strings.
	sel_hash := strings.clone(h.commits[h.rows[h.sel].commit].hash, context.temp_allocator)
	scroll := h.scroll
	short := strings.clone(h.commits[5].short, context.temp_allocator)
	hash5 := strings.clone(h.commits[5].hash, context.temp_allocator)

	back :: proc(t: ^testing.T, app: ^App, sel_hash: string, scroll: int, loc := #caller_location) {
		h := &app.history
		testing.expect(t, wait(app, settled), loc = loc)
		testing.expect_value(t, h.q.kind, Tree_Query_Kind.None, loc = loc)
		testing.expect(t, !h.saved.on, loc = loc)
		testing.expect_value(t, len(h.commits), HISTORY_PAGE, loc = loc)
		testing.expect_value(t, h.commits[h.rows[h.sel].commit].hash, sel_hash, loc = loc)
		testing.expect_value(t, h.scroll, scroll, loc = loc)
		testing.expect_value(t, len(h.open), 1, loc = loc)
		testing.expect_value(t, h.commits[1].subject, "filler 230", loc = loc)
		testing.expect(t, h.open[h.commits[1].hash], loc = loc)
	}

	// Find: loaded commits only. The oldest commit is not loaded.
	type(app, "fneedle")
	testing.expect_value(t, key_context(app), Key_Context.History_Find_Input)
	handle_event(app, Key.Enter)
	testing.expect_value(t, h.q.kind, Tree_Query_Kind.None)
	testing.expect(t, strings.contains(app.message, "no shown row"))
	// "filler 23": only filler 230 is loaded (and selected, the rows staying).
	rows := len(h.rows)
	type(app, "fFiller 23")
	testing.expect_value(t, len(h.rows), rows)
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "filler 230")
	handle_event(app, Key.Enter)
	handle_event(app, 'n') // wraps to itself
	testing.expect_value(t, h.commits[h.rows[h.sel].commit].subject, "filler 230")
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// Filter: all history, past the first page; no diff is read.
	type(app, "/needle")
	testing.expect_value(t, key_context(app), Key_Context.History_Filter_Input)
	testing.expect(t, wait(app, settled))
	testing.expect(t, slice.equal(subjects(app), []string{"needle in the past"}), fmt.tprint(subjects(app)))
	testing.expect(t, h.saved.on && !h.more)
	testing.expect_value(t, len(app.diff.views), 0)
	handle_event(app, Key.Enter)
	testing.expect_value(t, key_context(app), Key_Context.History_Filter)
	handle_event(app, 'l') // open its files, in the filter
	testing.expect(t, wait(app, settled))
	testing.expect(t, h.open[h.commits[0].hash])
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// By author name and email, and by hash (its start), any case.
	type(app, "/zed OTHER")
	testing.expect(t, wait(app, settled))
	testing.expect(t, slice.equal(subjects(app), []string{"something"}))
	erase(app, 9)
	testing.expect(t, !h.saved.on && len(h.commits) == HISTORY_PAGE) // no text: all of them
	type(app, "other.example")
	testing.expect(t, wait(app, settled))
	testing.expect(t, slice.equal(subjects(app), []string{"something"}))
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)
	type(app, "/")
	type(app, strings.to_upper(short, context.temp_allocator))
	testing.expect(t, wait(app, settled))
	testing.expect(t, len(h.commits) >= 1 && h.commits[0].hash == hash5)
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// No match: the search ends empty; Enter keeps the typing.
	type(app, "/zzznothing")
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, len(h.commits), 0)
	label, info, _ := side_query_info(app)
	testing.expect(t, label == `filter "zzznothing"` && info == "no match", info)
	handle_event(app, Key.Enter)
	testing.expect(t, h.q.typing)
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// More typing stops the older search: only the last text's matches come.
	type(app, "/filler 2")
	type(app, "2")
	testing.expect(t, wait(app, settled))
	want := []string{"filler 229", "filler 228", "filler 227", "filler 226", "filler 225", "filler 224", "filler 223", "filler 222", "filler 221", "filler 220", "filler 22"}
	testing.expect(t, slice.equal(subjects(app), want), fmt.tprint(subjects(app)))
	// Esc while it searches: the list comes back and nothing arrives later.
	erase(app, 1)
	testing.expect(t, history_searching(app))
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// Pages: 200 matches, then the rest from where the search stopped.
	type(app, "/filler")
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, len(h.commits), HISTORY_PAGE)
	testing.expect(t, h.more && h.rows[len(h.rows) - 1].kind == .More)
	handle_event(app, Key.Enter)
	handle_event(app, 'G')
	handle_event(app, Key.Enter) // the last row: search older commits
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, len(h.commits), 230)
	testing.expect(t, !h.more)
	testing.expect_value(t, h.commits[229].subject, "filler 1")
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// Only mine: the other author's commit goes, and comes back.
	type(app, "/something")
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, len(h.commits), 1)
	handle_event(app, Key.Enter)
	handle_event(app, 'm')
	testing.expect(t, h.only_mine)
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, len(h.commits), 0)
	handle_event(app, 'm')
	testing.expect(t, wait(app, settled))
	testing.expect_value(t, len(h.commits), 1)
	handle_event(app, Key.Escape)
	back(t, app, sel_hash, scroll)

	// The filter stays while the code has the keyboard (a diff read from it).
	type(app, "/needle")
	testing.expect(t, wait(app, settled))
	handle_event(app, Key.Enter)
	blur_changes(app)
	app_tick(app)
	testing.expect(t, h.q.kind == .Filter && h.saved.on)
	focus_changes(app)
	testing.expect_value(t, key_context(app), Key_Context.History_Filter)

	// A commit made from outside: the search runs again and finds it; Esc reads the
	// whole list again.
	if out, ok := sh(e.dir, "git commit -q --allow-empty -m 'needle new'"); !testing.expectf(t, ok, "commit: %s", out) {
		return
	}
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return len(app.history.commits) == 2 && len(app.history.jobs) == 0}), "the new commit was not found")
	testing.expect(t, slice.equal(subjects(app), []string{"needle new", "needle in the past"}), fmt.tprint(subjects(app)))
	handle_event(app, Key.Escape)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return settled(app) && app.history.commits[0].subject == "needle new"}))
	testing.expect(t, !h.saved.on)

	// Switching tabs ends a filter as Esc does.
	type(app, "/filler")
	handle_event(app, Key.Tab) // the filter's browse keys come after the typing
	testing.expect(t, h.q.kind == .Filter)
	handle_event(app, Key.Enter)
	handle_event(app, Key.Tab) // in the filter: Tab does nothing
	testing.expect(t, h.q.kind == .Filter)
	sidebar_show_tab(app, .Changes)
	app_tick(app)
	testing.expect(t, h.q.kind == .None && !h.saved.on)
	testing.expect(t, wait(app, settled))
}
