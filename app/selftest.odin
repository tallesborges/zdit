package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// --selftest: drives the folder UI with key events posted to the app's own event
// queue, so they go through handle_key like typed keys (but skip the HID and
// WindowServer path). After each step a check event runs on the main thread.

SELFTEST_EVENT :: 7

Key_Post :: struct {
	chars, ign: string,
	code:       u16,
	flags:      NS.EventModifierFlags,
}

Check :: enum {
	Launch,
	Opened,
	Remember,
	Picker,
	Other,
	Back,
	Reveal,
	Code,
	Hidden,
	Shown,
	// --selftest-refresh
	Refresh_Remember,
	Edited,
	Replaced,
	Deleted,
	Recreated,
	Added,
	Picker_New,
	Open_New,
	Back_Edited,
	// --selftest-grep
	Grep_Remember,
	Grep_Open,
	Grep_Pick,
	Grep_Back,
	Grep_Reopen,
	Grep_Narrow,
	Grep_Widen,
	Grep_Close,
	Grep_Missing,
	// --selftest-changes
	Changes_Remember,
	Changes_Open,
	Changes_Staged,
	Changes_Back,
	Changes_Reopen,
	Changes_Unstaged,
	Changes_Back_Again,
	Changes_Deleted,
	Changes_Untracked,
	Changes_Back_Last,
	Changes_Ready,
	Changes_Stage,
	Changes_Edit,
	Changes_Close,
}

Step :: struct {
	keys:     [dynamic]Key_Post,
	check:    Check,
	shot:     string,
	shell:    string, // run with /bin/sh in the folder after the keys (an external change)
	retry:    bool, // the check may pass later: retry it for up to 5 s
	deadline: f64,
}

Self_Test :: struct {
	target:  string,
	other:   string,
	shots:   string,
	steps:   [dynamic]Step,
	started: bool,
	failed:  bool, // atomic
	before:  nav.View_State,
	ack:     sync.Sema,
	window:  int,
	worker:  ^thread.Thread,
	t0:      f64,
	refresh: bool, // --selftest-refresh: change files from a shell while zdit shows them
	root:    string,
	retry:   bool, // atomic: the worker should post the same check again
	shell_t: i64, // atomic: time.Tick nanoseconds when the last shell step finished
	line:    int, // cursor line and text recorded before the external edits
	text:    string,
	grep:    string, // --selftest-grep query
	changes: bool, // --selftest-changes
	c_refreshes: int, // refreshes started when the view was ready, before a shell step
	g_count: int, // matches found by the first search
	g_pick:  nav.Grep_Hit, // the match Enter should open (strings cloned)
}

selftest_make :: proc(target, shots: string) -> ^Self_Test {
	t := new(Self_Test)
	t.target = target
	t.shots = shots
	t.t0 = perf.now()
	return t
}

@(private = "file")
key :: proc(chars: string, code: u16 = 0, flags := NS.EventModifierFlags{}, ign := "") -> Key_Post {
	return {chars, ign if len(ign) > 0 else chars, code, flags}
}

@(private = "file")
ENTER :: Key_Post{"\r", "\r", 36, {}}
@(private = "file")
ESC :: Key_Post{"\x1b", "\x1b", 53, {}}
@(private = "file")
SPACE :: Key_Post{" ", " ", 49, {}}
@(private = "file")
F_KEY :: Key_Post{"f", "f", 3, {}}
@(private = "file")
CTRL_O :: Key_Post{"\x0f", "o", 31, {.Control}}
@(private = "file")
CMD_B :: Key_Post{"b", "b", 11, {.Command}}
@(private = "file")
CTRL_SHIFT_F :: Key_Post{"\x06", "F", 3, {.Control, .Shift}}
@(private = "file")
CTRL_SHIFT_G :: Key_Post{"\x07", "G", 5, {.Control, .Shift}}
@(private = "file")
BACKSPACE :: Key_Post{"\x7f", "\x7f", 51, {}}
@(private = "file")
DOWN :: Key_Post{"\uF701", "\uF701", 125, {.Function}}
@(private = "file")
PAGE_DOWN :: Key_Post{"\uF72D", "\uF72D", 121, {.Function}}

@(private = "file")
add_step :: proc(t: ^Self_Test, check: Check, shot: string, keys: ..Key_Post) -> ^Step {
	append(&t.steps, Step{check = check, shot = shot})
	s := &t.steps[len(t.steps) - 1]
	append(&s.keys, ..keys)
	return s
}

@(private = "file")
add_text :: proc(s: ^Step, text: string) {
	for r in text {
		append(&s.keys, key(fmt.aprint(r)))
	}
}

@(private = "file")
add_repeat :: proc(s: ^Step, k: Key_Post, n: int) {
	for _ in 0 ..< n {
		append(&s.keys, k)
	}
}

// Plans the steps once the file list is complete, then starts the key worker.
selftest_start :: proc(st: ^State) {
	t := st.test
	t.started = true
	t.window = perf.window_number(st.window)
	app := &st.app
	add_step(t, .Launch, "01-tree.png")

	if len(t.target) > 0 {
		if app.snap == nil || t.target not_in app.snap.index_of {
			fmt.eprintfln("selftest FAIL: %s is not in the file list", t.target)
			sync.atomic_store(&t.failed, true)
			st.quit = true
			return
		}
		// Walk the tree with j and Enter, as a user would.
		tmp: nav.Tree
		defer nav.tree_destroy(&tmp)
		nav.tree_build(&tmp, app.snap)
		nav_step := add_step(t, .Opened, "02-file.png")
		cur := app.tree.sel
		start := 0
		for {
			i := strings.index_byte(t.target[start:], '/')
			end := len(t.target) if i < 0 else start + i
			idx := row_of(&tmp, t.target[:end])
			add_repeat(nav_step, key("j", 38), idx - cur)
			append(&nav_step.keys, ENTER)
			cur = idx
			if i < 0 {
				break
			}
			nav.tree_set_expanded(&tmp, &tmp.nodes[tmp.rows[idx]], true)
			nav.tree_refresh(&tmp)
			start = end + 1
		}
		if t.changes {
			plan_changes(t)
			t.worker = thread.create_and_start_with_poly_data(t, selftest_worker)
			return
		}
		if len(t.grep) > 0 {
			plan_grep(t)
			t.worker = thread.create_and_start_with_poly_data(t, selftest_worker)
			return
		}
		if t.refresh {
			plan_refresh(t)
			t.worker = thread.create_and_start_with_poly_data(t, selftest_worker)
			return
		}
		add_step(t, .Remember, "", key("j", 38), key("j", 38), key("j", 38), key("j", 38), key("j", 38))

		for p in app.snap.paths {
			if p != t.target && !strings.contains_rune(p, ' ') && !is_binary_name(p) {
				t.other = strings.clone(p) // the file list may be replaced while the test runs
				break
			}
		}
		if len(t.other) > 0 {
			ps := add_step(t, .Picker, "03-picker.png", SPACE, F_KEY)
			add_text(ps, t.other)
			add_step(t, .Other, "", ENTER)
			add_step(t, .Back, "", CTRL_O)
		}
		add_step(t, .Reveal, "04-reveal.png", key(" ", 49), key("e", 14))
		add_step(t, .Code, "", ESC)
		add_step(t, .Hidden, "05-hidden.png", CMD_B)
		add_step(t, .Shown, "", CMD_B)
	}
	t.worker = thread.create_and_start_with_poly_data(t, selftest_worker)
}

// Files for --selftest-refresh, written into an empty folder before zdit opens it.
REFRESH_TARGET :: "src/main.rs"

refresh_setup :: proc(dir: string) -> bool {
	if os.exists(dir) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		// An empty Git repository (only .git) is allowed too.
		if err != nil || len(entries) > 1 || (len(entries) == 1 && entries[0].name != ".git") {
			fmt.eprintfln("zdit: --selftest-refresh needs an empty or new folder: %s", dir)
			return false
		}
	}
	if os.make_directory_all(fmt.tprintf("%s/src", dir)) != nil {
		fmt.eprintfln("zdit: cannot create %s/src", dir)
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "// zdit refresh selftest\nfn helper(x: i32) -> i32 {\n    x + 1\n}\n\nfn main() {\n")
	for i in 0 ..< 40 {
		fmt.sbprintf(&b, "    let v_%d = %d;\n", i, i)
	}
	strings.write_string(&b, "}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, REFRESH_TARGET), strings.to_string(b))
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", dir), "# Refresh test\n")
	return true
}

@(private = "file")
plan_refresh :: proc(t: ^Self_Test) {
	// Scroll down a page, so the edits above change what a jumpy view would show.
	s := add_step(t, .Refresh_Remember, "", PAGE_DOWN, key("j", 38), key("w", 13))
	s.retry = true // until the file has its colors
	// In-place write (same file, truncated and rewritten) that adds 3 lines at the top.
	s = add_step(t, .Edited, "06-edited.png")
	s.shell = "{ printf '// added 1\\n// added 2\\n// added 3\\n'; cat src/main.rs; } > .zdit-t && cat .zdit-t > src/main.rs && rm .zdit-t"
	s.retry = true
	// Atomic replacement: write a new file, rename it over the old one.
	s = add_step(t, .Replaced, "07-replaced.png")
	s.shell = "sed 's/helper/renamed_fn/' src/main.rs > .zdit-n && mv .zdit-n src/main.rs"
	s.retry = true
	s = add_step(t, .Deleted, "08-deleted.png")
	s.shell = "rm src/main.rs"
	s.retry = true
	s = add_step(t, .Recreated, "")
	s.shell = "printf 'fn recreated() {}\\n' > src/main.rs"
	s.retry = true
	s = add_step(t, .Added, "")
	s.shell = "printf 'package main\\n\\nfunc Extra() {}\\n' > src/extra.go"
	s.retry = true
	s = add_step(t, .Picker_New, "09-picker-new.png", SPACE, F_KEY)
	add_text(s, "extra")
	add_step(t, .Open_New, "", ENTER)
	add_step(t, .Back_Edited, "", CTRL_O)
}

// --selftest-changes: a Git repository with staged and unstaged edits in the same file,
// an added, two deleted, and one untracked file. src/main.rs at HEAD has `let v_<k>` on
// line 7+k. Staged: line 10 (v_3) changes. Unstaged: 3 lines inserted after line 1, and
// index line 40 (v_33) changes, so the staged hunk is on working-tree line 13.
CHANGES_TARGET :: "src/main.rs"

CHANGES_SETUP :: `set -e
git init -q .
git config user.email selftest@example.com
git config user.name selftest
git config commit.gpgsign false
mkdir -p src notes
{ printf '// changes selftest\nfn helper(x: i32) -> i32 {\n    x + 1\n}\n\nfn main() {\n'
  i=0; while [ $i -lt 40 ]; do printf '    let v_%d = %d;\n' $i $i; i=$((i+1)); done
  printf '}\n'; } > src/main.rs
printf 'old\n' > old.txt
printf 'gone\n' > gone.rs
git add -A
git commit -q -m base
sed 's/let v_3 = 3;/let staged_change = 3;/' src/main.rs > .t && cat .t > src/main.rs
printf 'fn added() {}\nfn added_two() {}\n' > src/added.rs
git add src/main.rs src/added.rs
git rm -q old.txt
{ head -n 1 src/main.rs; printf '// unstaged 1\n// unstaged 2\n// unstaged 3\n'; tail -n +2 src/main.rs; } > .t && cat .t > src/main.rs
sed 's/let v_33 = 33;/let unstaged_change = 33;/' src/main.rs > .t && cat .t > src/main.rs
rm .t gone.rs
printf 'untracked\n' > notes/new.txt
`

changes_setup :: proc(dir: string) -> bool {
	if os.exists(dir) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil || len(entries) > 0 {
			fmt.eprintfln("zdit: --selftest-changes needs an empty or new folder: %s", dir)
			return false
		}
	} else if os.make_directory_all(dir) != nil {
		fmt.eprintfln("zdit: cannot create %s", dir)
		return false
	}
	state, out, errout, err := nav.process_exec({working_dir = dir, command = {"/bin/sh", "-c", CHANGES_SETUP}}, context.temp_allocator)
	if err != nil || state.exit_code != 0 {
		fmt.eprintfln("zdit: cannot make the test repository in %s:\n%s%s", dir, string(out), string(errout))
		return false
	}
	return true
}

@(private = "file")
Want_Row :: struct {
	kind:    nav.Change_Row_Kind,
	section: nav.Change_Section,
	path:    string,
	line:    int, // hunk rows: working-tree line
}

// The sidebar rows when it opens: folders open, files closed (no hunk rows yet).
@(private = "file")
CHANGES_WANT := []Want_Row {
	{.Header, .Staged, "", 0},
	{.Folder, .Staged, "src", 0},
	{.File, .Staged, "src/added.rs", 0},
	{.File, .Staged, "src/main.rs", 0},
	{.File, .Staged, "old.txt", 0},
	{.Header, .Unstaged, "", 0},
	{.Folder, .Unstaged, "src", 0},
	{.File, .Unstaged, "src/main.rs", 0},
	{.File, .Unstaged, "gone.rs", 0},
	{.Header, .Untracked, "", 0},
	{.Folder, .Untracked, "notes", 0},
	{.File, .Untracked, "notes/new.txt", 0},
}

@(private = "file")
plan_changes :: proc(t: ^Self_Test) {
	add_step(t, .Changes_Remember, "", key("j", 38), key("j", 38), key("j", 38))
	s := add_step(t, .Changes_Open, "13-changes.png", CTRL_SHIFT_G)
	s.retry = true
	// The first file (row 2, src/added.rs) is selected first. j: staged src/main.rs;
	// Enter opens it (its hunk row appears) and jumps to its hunk. The sidebar stays.
	add_step(t, .Changes_Staged, "14-staged-jump.png", key("j", 38), ENTER)
	add_step(t, .Changes_Back, "", CTRL_O)
	s = add_step(t, .Changes_Reopen, "", CTRL_SHIFT_G)
	s.retry = true
	// From staged src/main.rs: j j j (over the "Unstaged" title) j: unstaged
	// src/main.rs; l opens it, l goes to its first hunk, j to the second; Enter jumps.
	add_step(t, .Changes_Unstaged, "15-unstaged-jump.png", key("j", 38), key("j", 38), key("j", 38), key("j", 38), key("l", 37), key("l", 37), key("j", 38), ENTER)
	add_step(t, .Changes_Back_Again, "", CTRL_O)
	s = add_step(t, .Changes_Deleted, "16-deleted.png", CTRL_SHIFT_G, key("j", 38), ENTER)
	s.retry = true
	add_step(t, .Changes_Untracked, "", key("G", 5, {.Shift}), ENTER)
	add_step(t, .Changes_Back_Last, "", CTRL_O)
	s = add_step(t, .Changes_Ready, "", CTRL_SHIFT_G)
	s.retry = true
	// No keys from here: the open view must refresh by itself.
	s = add_step(t, .Changes_Stage, "17-staged-all.png")
	s.shell = "git add src/main.rs"
	s.retry = true
	s = add_step(t, .Changes_Edit, "")
	s.shell = "printf 'fn added_three() {}\\n' >> src/added.rs"
	s.retry = true
	add_step(t, .Changes_Close, "", ESC)
}

@(private = "file")
row_path :: proc(res: ^nav.Changes_Result, row: nav.Change_Row) -> string {
	return row.path
}

// Each hunk with an exact line: that working-tree line holds the hunk's first added line.
@(private = "file")
change_lines_valid :: proc(app: ^nav.App) -> (ok: bool, why: string) {
	res := app.changes.result
	for h in res.hunks {
		f := res.files[h.file]
		if !h.exact || h.removed_only || f.status == .Deleted {
			continue
		}
		data, err := os.read_entire_file(fmt.tprintf("%s/%s", app.root, f.path), context.temp_allocator)
		if err != nil {
			return false, fmt.tprintf("cannot read %s", f.path)
		}
		lines := strings.split_lines(string(data), context.temp_allocator)
		if h.line < 1 || h.line > len(lines) || lines[h.line - 1] != h.text {
			return false, fmt.tprintf("%s:%d does not hold %q", f.path, h.line, h.text)
		}
	}
	return true, ""
}

@(private = "file")
changes_ready :: proc(app: ^nav.App) -> bool {
	return app.mode == .Changes && app.changes.result != nil && !nav.changes_loading(app)
}

@(private = "file")
changes_check :: proc(st: ^State, s: ^Step) -> (ok: bool, what: string) {
	t := st.test
	app := &st.app
	c := &app.changes
	d := app.doc
	line := nav.line_of(d, app.view.cursor) if d != nil else -1
	cur := strings.trim_space(string(d.text[nav.line_start(d, line):nav.line_end(d, line)])) if d != nil else ""
	switch s.check {
	case .Changes_Remember:
		t.before = app.view
		return app.mode == .Normal && d != nil && d.path == CHANGES_TARGET, "cursor placed in src/main.rs"
	case .Changes_Open:
		if !changes_ready(app) {
			return false, "Ctrl-Shift-G: the view reads git"
		}
		res := c.result
		if len(c.rows) != len(CHANGES_WANT) {
			return false, fmt.tprintf("%d rows, want %d", len(c.rows), len(CHANGES_WANT))
		}
		for w, i in CHANGES_WANT {
			row := c.rows[i]
			got_line := res.hunks[row.index].line if row.kind == .Hunk else 0
			if row.kind != w.kind || row.section != w.section || row_path(res, row) != w.path || got_line != w.line {
				return false, fmt.tprintf("row %d: %v %v %q line %d, want %v %v %q line %d", i, row.kind, row.section, row_path(res, row), got_line, w.kind, w.section, w.path, w.line)
			}
		}
		if c.sel != 2 {
			return false, fmt.tprintf("selection %d, want 2 (the first file)", c.sel)
		}
		valid, why := change_lines_valid(app)
		if !valid {
			return false, why
		}
		l := st.layout
		if !c.shown || l.pane[2] == 0 || l.code_r != l.pane[0] || l.vbar[2] > 0 && l.vbar[0] + l.vbar[2] > l.code_r {
			return false, fmt.tprintf("sidebar geometry: pane %v, code right edge %d, bar %v", l.pane, l.code_r, l.vbar)
		}
		return true, fmt.tprintf("Ctrl-Shift-G: the sidebar on the right (%d px wide); %d staged, %d unstaged, %d untracked files in %.0f ms; rows, folders, and working-tree lines as expected", l.pane[2], res.files_in[.Staged], res.files_in[.Unstaged], res.files_in[.Untracked], res.took_ms)
	case .Changes_Staged:
		ok = app.mode == .Normal && d != nil && d.path == CHANGES_TARGET && line == 12 && strings.has_prefix(cur, "let staged_change")
		f, l, _, marked := nav.change_mark_for(app, d)
		ok = ok && marked && f == 12 && l == 12 && c.shown && c.rows[4].kind == .Hunk
		return ok, "j + Enter: the file opens in the sidebar, which stays; its staged hunk opens on working-tree line 13 (index line 10, moved by 3 unstaged lines), marked in the gutter"
	case .Changes_Back, .Changes_Back_Again, .Changes_Back_Last:
		ok = d != nil && d.path == CHANGES_TARGET && app.view == t.before && app.mode == .Normal
		return ok, "Ctrl-O returns to the file, cursor, and scroll from before the jump"
	case .Changes_Reopen:
		if !changes_ready(app) {
			return false, ""
		}
		return c.sel == 3 && len(c.rows) == len(CHANGES_WANT) + 1, "Ctrl-Shift-G gives the sidebar the keyboard, on the same row"
	case .Changes_Unstaged:
		ok = app.mode == .Normal && d != nil && d.path == CHANGES_TARGET && line == 42 && strings.has_prefix(cur, "let unstaged_change")
		return ok, "j x4, l l j + Enter: unstaged hunk opens on working-tree line 43"
	case .Changes_Deleted:
		if !changes_ready(app) {
			return false, ""
		}
		ok = c.sel == 11 && app.mode == .Changes && strings.has_prefix(app.message, "gone.rs: deleted")
		return ok, fmt.tprintf("deleted file: Enter stays in the sidebar and says %q", app.message)
	case .Changes_Untracked:
		return d != nil && d.path == "notes/new.txt" && line == 0 && app.mode == .Normal, "G + Enter: untracked file opens at line 1"
	case .Changes_Ready:
		t.c_refreshes = c.refreshes
		return changes_ready(app), "Ctrl-Shift-G opens the view again"
	case .Changes_Stage:
		if !changes_ready(app) {
			return false, ""
		}
		res := c.result
		staged := -1
		also := true
		for f in res.files {
			if f.section == .Staged && f.path == CHANGES_TARGET {
				staged, also = f.hunks, f.also
			}
		}
		ok = c.refreshes > t.c_refreshes && res.files_in[.Unstaged] == 1 && staged == 3 && !also
		return ok, fmt.tprintf("git add from a shell, no key: the sidebar refreshes (%d more): all 3 hunks of src/main.rs are staged, only gone.rs is unstaged", c.refreshes - t.c_refreshes)
	case .Changes_Edit:
		if !changes_ready(app) {
			return false, ""
		}
		found := false
		for f in c.result.files {
			if f.section == .Unstaged && f.path == "src/added.rs" && f.hunks == 1 {
				found = true
			}
		}
		return found, "a file written from a shell shows up as unstaged without a key press"
	case .Changes_Close:
		return app.mode == .Normal && c.shown, "Esc gives the keyboard back; the sidebar stays"
	case .Launch, .Opened, .Remember, .Picker, .Other, .Back, .Reveal, .Code, .Hidden, .Shown,
	     .Refresh_Remember, .Edited, .Replaced, .Deleted, .Recreated, .Added, .Picker_New, .Open_New, .Back_Edited,
	     .Grep_Remember, .Grep_Open, .Grep_Pick, .Grep_Back, .Grep_Reopen, .Grep_Narrow, .Grep_Widen, .Grep_Close, .Grep_Missing:
	}
	return false, "unknown step"
}

@(private = "file")
plan_grep :: proc(t: ^Self_Test) {
	add_step(t, .Grep_Remember, "", key("j", 38), key("j", 38), key("j", 38))
	if len(nav.find_rg(context.temp_allocator)) == 0 {
		s := add_step(t, .Grep_Missing, "12-missing.png", CTRL_SHIFT_F)
		add_text(s, t.grep)
		add_step(t, .Grep_Close, "", ESC)
		return
	}
	s := add_step(t, .Grep_Open, "10-grep.png", CTRL_SHIFT_F)
	add_text(s, t.grep)
	s.retry = true
	add_step(t, .Grep_Pick, "11-jump.png", DOWN, ENTER)
	add_step(t, .Grep_Back, "", CTRL_O)
	add_step(t, .Grep_Reopen, "", CTRL_SHIFT_F)
	s = add_step(t, .Grep_Narrow, "", key("z", 6), key("q", 12), key("9", 25))
	s.retry = true
	s = add_step(t, .Grep_Widen, "", BACKSPACE, BACKSPACE, BACKSPACE)
	s.retry = true
	add_step(t, .Grep_Close, "", ESC)
}

// Checks every match against the file on disk, and that rg and zdit's file list agree
// on what is ignored (every matching file is listed).
@(private = "file")
grep_hits_valid :: proc(app: ^nav.App, query: string) -> (ok: bool, why: string) {
	for h in app.grep.hits {
		if app.snap == nil || h.path not_in app.snap.index_of {
			return false, fmt.tprintf("%s is not in the file list", h.path)
		}
		data, err := os.read_entire_file(fmt.tprintf("%s/%s", app.root, h.path), context.temp_allocator)
		if err != nil {
			return false, fmt.tprintf("cannot read %s", h.path)
		}
		line := 1
		start := 0
		for i := 0; i < len(data) && line < h.line; i += 1 {
			if data[i] == '\n' {
				line += 1
				start = i + 1
			}
		}
		at := start + h.col - 1
		if line != h.line || at + len(query) > len(data) || string(data[at:at + len(query)]) != query {
			return false, fmt.tprintf("%s:%d:%d does not hold the query", h.path, h.line, h.col)
		}
	}
	return true, ""
}

@(private = "file")
grep_check :: proc(st: ^State, s: ^Step) -> (ok: bool, what: string) {
	t := st.test
	app := &st.app
	g := &app.grep
	q := string(g.query[:])
	switch s.check {
	case .Grep_Remember:
		t.before = app.view
		return app.mode == .Normal && app.doc != nil, "cursor placed in the open file"
	case .Grep_Open:
		if !(app.mode == .Grep && g.done && len(g.hits) > 0 && q == t.grep) {
			return false, ""
		}
		valid, why := grep_hits_valid(app, t.grep)
		if !valid {
			return false, why
		}
		t.g_count = len(g.hits)
		h := g.hits[min(1, len(g.hits) - 1)]
		t.g_pick = {strings.clone(h.path), h.line, h.col, ""}
		cut := " (first matches only)" if g.truncated else ""
		return true, fmt.tprintf("Ctrl-Shift-F + %q: %d matches in %d files%s in %.0f ms after the last key, each checked against the file", t.grep, len(g.hits), g.files, cut, g.took_ms)
	case .Grep_Pick:
		d := app.doc
		ok = app.mode == .Normal && d != nil && d.path == t.g_pick.path && nav.line_of(d, app.view.cursor) == t.g_pick.line - 1 && strings.has_prefix(string(d.text[app.view.cursor:]), t.grep)
		return ok, fmt.tprintf("Down + Enter opens %s:%d with the cursor on the match", t.g_pick.path, t.g_pick.line)
	case .Grep_Back:
		ok = app.doc != nil && app.doc.path == t.target && app.view == t.before
		return ok, "Ctrl-O returns to the file, cursor, and scroll from before the jump"
	case .Grep_Reopen:
		ok = app.mode == .Grep && q == t.grep && len(g.hits) == t.g_count && g.sel == min(1, t.g_count - 1)
		return ok, "Ctrl-Shift-F reopens with the same query, results, and selection"
	case .Grep_Narrow:
		ok = g.done && q == strings.concatenate({t.grep, "zq9"}, context.temp_allocator) && len(g.hits) == 0 && g.error == ""
		return ok, fmt.tprintf("typing more: the newer query's result (no matches) replaces the older one (%.0f ms)", g.took_ms)
	case .Grep_Widen:
		ok = g.done && q == t.grep && len(g.hits) == t.g_count
		return ok, fmt.tprintf("Backspace: back to %d matches (%.0f ms)", len(g.hits), g.took_ms)
	case .Grep_Close:
		return app.mode == .Normal, "Esc closes the search"
	case .Grep_Missing:
		ok = app.mode == .Grep && g.error == nav.GREP_RG_MISSING
		return ok, "without rg: the panel says how to install it"
	case .Launch, .Opened, .Remember, .Picker, .Other, .Back, .Reveal, .Code, .Hidden, .Shown,
	     .Refresh_Remember, .Edited, .Replaced, .Deleted, .Recreated, .Added, .Picker_New, .Open_New, .Back_Edited,
	     .Changes_Remember, .Changes_Open, .Changes_Staged, .Changes_Back, .Changes_Reopen, .Changes_Unstaged,
	     .Changes_Back_Again, .Changes_Deleted, .Changes_Untracked, .Changes_Back_Last, .Changes_Ready, .Changes_Stage, .Changes_Edit, .Changes_Close:
	}
	return false, "unknown step"
}

@(private = "file")
row_of :: proc(tr: ^nav.Tree, path: string) -> int {
	for r, i in tr.rows {
		if tr.nodes[r].path == path {
			return i
		}
	}
	return 0
}

@(private = "file")
is_binary_name :: proc(p: string) -> bool {
	for ext in ([]string{".png", ".jpg", ".jpeg", ".gif", ".ico", ".pdf", ".zip", ".gz", ".a", ".dylib", ".ttf", ".otf", ".woff", ".woff2"}) {
		if strings.has_suffix(p, ext) {
			return true
		}
	}
	return false
}

@(private = "file")
selftest_worker :: proc(t: ^Self_Test) {
	for s, i in t.steps {
		for k in s.keys {
			perf.post_key_event(k.chars, k.ign, k.code, k.flags, true, perf.now(), t.window)
			perf.post_key_event(k.chars, k.ign, k.code, k.flags, false, perf.now(), t.window)
		}
		if len(s.shell) > 0 {
			state, out, errout, err := nav.process_exec({working_dir = t.root, command = {"/bin/sh", "-c", s.shell}}, context.allocator)
			if err != nil || state.exit_code != 0 {
				fmt.eprintfln("selftest: shell step failed: %s\n%s", s.shell, string(errout))
			}
			delete(out)
			delete(errout)
			sync.atomic_store(&t.shell_t, time.tick_now()._nsec)
		}
		for {
			perf.post_app_event(SELFTEST_EVENT, i)
			sync.sema_wait(&t.ack)
			if !sync.atomic_load(&t.retry) {
				break
			}
			sync.atomic_store(&t.retry, false)
			time.sleep(20 * time.Millisecond)
		}
		if sync.atomic_load(&t.failed) {
			break
		}
	}
}

// Runs on the main thread when the check event for step `i` arrives.
selftest_check :: proc(st: ^State, i: int) {
	t := st.test
	defer sync.sema_post(&t.ack)
	if i < 0 || i >= len(t.steps) {
		return
	}
	s := &t.steps[i]
	app := &st.app

	// Apply pending file changes first, as the event loop does before it draws.
	nav.app_tick(app)
	// Draw the state this step produced, and keep it if a shot was asked for.
	l := layout(app, &st.r.gc, st.px_w, st.px_h)
	st.layout = l
	capture: Capture
	want_shot := len(s.shot) > 0 && len(t.shots) > 0
	need_capture := want_shot || s.check == .Replaced
	render(&st.r, st.layer, app, l, 0, 0, &capture if need_capture else nil)
	st.dirty = false
	defer if need_capture {
		capture.buffer->release()
	}

	doc_path := app.doc.path if app.doc != nil else ""
	sel := nav.tree_selected(&app.tree)
	sel_path := sel.path if sel != nil else ""
	ok := true
	what: string
	switch s.check {
	case .Launch:
		ok = app.mode == .Tree && app.doc == nil && l.side_w > 0 && app.snap != nil
		what = fmt.tprintf("folder opens with the tree focused (%d files, %d top-level rows)", len(app.snap.paths) if app.snap != nil else 0, len(app.tree.rows))
	case .Opened:
		ok = app.mode == .Normal && doc_path == t.target
		what = fmt.tprintf("j/Enter in the tree opens %s (%d keys)", t.target, len(s.keys))
	case .Remember:
		t.before = app.view
		ok = app.doc != nil && nav.line_of(app.doc, app.view.cursor) == min(5, nav.line_count(app.doc) - 1)
		what = "j moves the cursor in the code"
	case .Picker:
		ok = app.mode == .Picker && len(app.picker.matches) > 0 && app.snap.paths[app.picker.matches[0].index] == t.other
		what = fmt.tprintf("Space f ranks %s first", t.other)
	case .Other:
		ok = app.mode == .Normal && doc_path == t.other
		what = "Enter in the picker opens it"
	case .Back:
		ok = doc_path == t.target && app.view == t.before
		what = "Ctrl-O restores the file, cursor, and scroll"
	case .Reveal:
		visible := app.tree.sel >= app.tree.scroll && app.tree.sel < app.tree.scroll + app.tree_rows
		ok = app.mode == .Tree && sel_path == t.target && visible
		what = "Space e selects the current file in the tree"
	case .Code:
		ok = app.mode == .Normal
		what = "Esc focuses the code"
	case .Hidden:
		ok = !app.tree_shown && l.side_w == 0 && l.code_x == 0 && app.mode == .Normal
		what = "Cmd-B hides the tree"
	case .Shown:
		ok = app.tree_shown && l.side_w > 0
		what = "Cmd-B shows the tree again"
	case .Grep_Remember, .Grep_Open, .Grep_Pick, .Grep_Back, .Grep_Reopen, .Grep_Narrow, .Grep_Widen, .Grep_Close, .Grep_Missing:
		ok, what = grep_check(st, s)
	case .Changes_Remember, .Changes_Open, .Changes_Staged, .Changes_Back, .Changes_Reopen, .Changes_Unstaged,
	     .Changes_Back_Again, .Changes_Deleted, .Changes_Untracked, .Changes_Back_Last, .Changes_Ready, .Changes_Stage, .Changes_Edit, .Changes_Close:
		ok, what = changes_check(st, s)
	case .Refresh_Remember, .Edited, .Replaced, .Deleted, .Recreated, .Added, .Picker_New, .Open_New, .Back_Edited:
		ok, what = refresh_check(st, s, &capture, l)
		if ok && len(s.shell) > 0 {
			// When zdit applied the change (it draws on the next loop pass).
			at := app.reload_tick
			#partial switch s.check {
			case .Deleted, .Recreated:
				if app.rescan_tick._nsec > at._nsec {
					at = app.rescan_tick
				}
			case .Added:
				at = app.rescan_tick
			}
			ms := f64(at._nsec - sync.atomic_load(&t.shell_t)) / 1e6
			what = fmt.tprintf("%s (applied %.0f ms after the shell command)", what, ms)
		}
	}
	if !ok && s.retry {
		if s.deadline == 0 {
			s.deadline = perf.now() + 5
		}
		if perf.now() < s.deadline {
			sync.atomic_store(&t.retry, true)
			return
		}
	}
	if want_shot && ok {
		save_capture(&capture, fmt.tprintf("%s/%s", t.shots, s.shot))
	}
	fmt.printfln("  %s step %d: %s", "ok  " if ok else "FAIL", i, what)
	if !ok {
		fmt.printfln("       mode %v, file %q, tree selection %q, message %q", app.mode, doc_path, sel_path, app.message)
		sync.atomic_store(&t.failed, true)
	}
	if !ok || i == len(t.steps) - 1 {
		st.quit = true
	}
}

@(private = "file")
cursor_text :: proc(app: ^nav.App) -> string {
	d := app.doc
	return string(d.text[app.view.cursor:nav.line_end(d, nav.line_of(d, app.view.cursor))])
}

@(private = "file")
listed :: proc(app: ^nav.App, rel: string) -> bool {
	if app.snap == nil {
		return false
	}
	_, ok := app.snap.index_of[rel]
	return ok
}

@(private = "file")
refresh_check :: proc(st: ^State, s: ^Step, capture: ^Capture, l: Layout) -> (ok: bool, what: string) {
	t := st.test
	app := &st.app
	d := app.doc
	if d == nil {
		return false, "a file is open"
	}
	text := string(d.text)
	line := nav.line_of(d, app.view.cursor)
	switch s.check {
	case .Refresh_Remember:
		t.line = line
		t.before = app.view
		delete(t.text)
		t.text = strings.clone(cursor_text(app))
		ok = app.view.top > 0 && app.mode == .Normal && sync.atomic_load(&d.hl_state) == .Ready
		return ok, fmt.tprintf("scrolled to line %d, cursor on line %d: %q, colors ready", app.view.top + 1, line + 1, t.text)
	case .Edited:
		// Colors: the previous version's spans for unchanged text until the new ones are ready.
		ok = strings.has_prefix(text, "// added 1") && line == t.line + 3 && cursor_text(app) == t.text && app.view.top == t.before.top + 3 && app.mode == .Normal && len(nav.doc_spans(d)) > 0
		if !ok && strings.has_prefix(text, "// added 1") && perf.now() > s.deadline - 0.1 && s.deadline > 0 {
			fmt.printfln("       line %d (want %d), top %d (want %d), cursor text %q", line, t.line + 3, app.view.top, t.before.top + 3, cursor_text(app))
		}
		return ok, "in-place write above the cursor: new text shown, cursor and scroll stay on the same text, colors kept"
	case .Replaced:
		ok = strings.contains(text, "renamed_fn") && !strings.contains(text, "helper") && line == t.line + 3 && cursor_text(app) == t.text
		if ok && sync.atomic_load(&d.hl_state) != .Ready {
			return false, ""
		}
		if ok {
			ok = check_colors(st, capture, l) == 0
		}
		return ok, "atomic replace (write + rename): new text, same reading place, colors for the new text"
	case .Deleted:
		ok = d.missing && !listed(app, REFRESH_TARGET) && strings.contains(text, "renamed_fn")
		return ok, "delete: last version stays on screen, marked deleted, removed from the tree"
	case .Recreated:
		ok = text == "fn recreated() {}\n" && !d.missing && listed(app, REFRESH_TARGET)
		return ok, "recreate: read again and listed again"
	case .Added:
		return listed(app, "src/extra.go"), "new file appears in the file list"
	case .Picker_New:
		ok = app.mode == .Picker && len(app.picker.matches) > 0 && app.snap.paths[app.picker.matches[0].index] == "src/extra.go"
		return ok, "Space f finds the new file"
	case .Open_New:
		return d.path == "src/extra.go", "Enter opens it"
	case .Back_Edited:
		return d.path == REFRESH_TARGET && !d.missing && text == "fn recreated() {}\n", "Ctrl-O returns to the edited file"
	case .Launch, .Opened, .Remember, .Picker, .Other, .Back, .Reveal, .Code, .Hidden, .Shown,
	     .Grep_Remember, .Grep_Open, .Grep_Pick, .Grep_Back, .Grep_Reopen, .Grep_Narrow, .Grep_Widen, .Grep_Close, .Grep_Missing,
	     .Changes_Remember, .Changes_Open, .Changes_Staged, .Changes_Back, .Changes_Reopen, .Changes_Unstaged,
	     .Changes_Back_Again, .Changes_Deleted, .Changes_Untracked, .Changes_Back_Last, .Changes_Ready, .Changes_Stage, .Changes_Edit, .Changes_Close:
	}
	return false, "unknown step"
}

selftest_finish :: proc(st: ^State) -> int {
	t := st.test
	if t.worker != nil {
		// Release the worker if the loop ended early (for example, the window closed).
		if !st.quit {
			sync.atomic_store(&t.failed, true)
		}
		sync.sema_post(&t.ack, len(t.steps))
		thread.join(t.worker)
	}
	failed := sync.atomic_load(&t.failed)
	fmt.printfln("selftest: %s (%.0f ms)", "FAIL" if failed else "PASS", (perf.now() - t.t0) * 1000)
	return 1 if failed else 0
}
