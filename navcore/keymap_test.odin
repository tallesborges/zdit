package navcore

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

// The key table (keymap.odin) against the code that handles keys. Chords and global
// shortcuts run through the table, so the table is right by construction for them;
// single keys are handled by each view's event procedure, so test_keymap_parity sends
// every key to every view and checks that a key changes something exactly when the
// table lists it there.

// ---------------------------------------------------------------- the table itself

@(private = "file")
SINGLE_KEYS := [?]string{"Esc", "Enter", "Backspace", "Tab", "Space", "Up", "Down", "Left", "Right", "PgUp", "PgDn", "Ctrl-P", "Ctrl-N", "Ctrl-O", "Ctrl-D", "Ctrl-U", "Ctrl-I", "Ctrl-R", "Delete", "Ctrl-S", "Ctrl-Enter", "Option-Up", "Option-Down"}

@(private = "file")
is_single_key :: proc(k: string) -> bool {
	if len(k) == 1 {
		return k[0] > ' ' && k[0] < 0x7f
	}
	return slice.contains(SINGLE_KEYS[:], k)
}

@(private = "file")
is_chord :: proc(k: string) -> bool {
	// A prefix (g, Space, Space h, ...), a space, then one key.
	sp := strings.last_index_byte(k, ' ')
	if sp < 0 {
		return false
	}
	p, rest := k[:sp], k[sp + 1:]
	prefix_ok := false
	for name, pf in KEY_PREFIX_NAMES {
		prefix_ok |= pf != .None && name == p
	}
	return prefix_ok && (len(rest) == 1 || rest == "Space")
}

// Each key is a single key, a chord, or a global shortcut; chords and shortcuts are
// routed by the table (an action), single keys by the views (none). A key means one
// thing per view, and a global shortcut one thing everywhere.
@(test)
test_keymap_table_rules :: proc(t: ^testing.T) {
	Seen :: struct {
		key: string,
		ctx: Key_Contexts,
		on:  Key_Targets,
	}
	seen := make([dynamic]Seen, context.temp_allocator)
	globals := make(map[string]bool, 32, context.temp_allocator)
	for &b, i in BINDINGS {
		testing.expectf(t, len(b.does) > 0 && b.ctx != {}, "binding %d: no text or no view", i)
		if b.text != .None {
			testing.expectf(t, len(b.keys) == 0 && b.act == .None, "binding %d: text entry with keys or an action", i)
			continue
		}
		if b.palette {
			// A command of the Cmd-P palette only: an action, no key.
			testing.expectf(t, len(b.keys) == 0 && b.act != .None && len(b.label) > 0, "%s: a palette command with keys or no action", b.does)
			continue
		}
		testing.expectf(t, len(b.keys) > 0, "binding %d (%s): no keys", i, b.does)
		if b.chat {
			// The chat pane's keys: the app's pane handles them; nothing runs them here.
			testing.expectf(t, b.act == .None && b.group == .Chat, "%s: a chat pane key with an action", b.does)
			continue
		}
		if b.terminal {
			// The terminal's leader keys: "Ctrl-B" and one more key; nothing runs them here.
			for k in b.keys {
				testing.expectf(t, strings.has_prefix(k, "Ctrl-B ") && b.act == .None, "%s: not a terminal leader key", k)
			}
			continue
		}
		for k in b.keys {
			switch {
			case is_global_spec(k):
				testing.expectf(t, b.act != .None, "%s: a shortcut needs an action", k)
				testing.expectf(t, !globals[k], "%s: listed twice", k)
				globals[k] = true
			case is_chord(k):
				testing.expectf(t, b.act != .None, "%s: a chord needs an action", k)
			case is_single_key(k):
				testing.expectf(t, b.act == .None, "%s: single keys are handled by the views", k)
			case:
				testing.expectf(t, false, "%q: not a key the table knows", k)
			}
			// Lines for different selected rows (Binding.on) may share a key.
			for prev in seen {
				if prev.key == k {
					testing.expectf(t, prev.ctx & b.ctx == {} || (prev.on != {} && b.on != {} && prev.on & b.on == {}), "%s: two meanings in one view", k)
				}
			}
			append(&seen, Seen{k, b.ctx, b.on})
		}
	}
	// Space is a prefix only where there is no text entry.
	for c in SPACE_CONTEXTS {
		for &b in BINDINGS {
			testing.expectf(t, b.text == .None || c not_in b.ctx, "%v: text entry in a Space view", c)
		}
	}
	// A key with lines for selected rows has one line for every row the view can have.
	for target in Key_Target.Nothing_Selected ..= Key_Target.Branch_Review_Elsewhere {
		for c in ([]Key_Context{.Branches, .Branches_Filter}) {
			for k in ([]string{"o", "l", "Enter", "Right", "w"}) {
				n := 0
				for &b in BINDINGS {
					if c in b.ctx && !b.chat && binding_for(&b, target) && slice.contains(b.keys, k) {
						n += 1
					}
				}
				testing.expectf(t, n == 1, "%v, %v: %s has %d lines", c, target, k, n)
			}
		}
	}
	for &b in BINDINGS {
		testing.expectf(t, b.on == {} || (.None not_in b.on && b.ctx <= BRANCHES_TAB), "%s: lines for selected rows outside the Branches tab", b.does)
	}
}

// ---------------------------------------------------------------- fixture

@(private = "file")
Fixture :: struct {
	dir: string,
	app: App,
}

@(private = "file")
main_rs :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "fn x_one(alpha: i32) -> i32 {\n    alpha + 1\n}\n\nfn x_two() {}\n\nfn x_three() {}\n\nfn main() {\n")
	for i in 0 ..< 70 {
		fmt.sbprintf(&b, "    let value_%d = x_one(%d); // alpha line %d\n", i, i, i)
	}
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

@(private = "file")
fixture :: proc(t: ^testing.T, f: ^Fixture) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-keys-*", context.allocator)
	if !testing.expect(t, err == nil) {
		return false
	}
	f.dir = dir
	_ = os.make_directory_all(fmt.tprintf("%s/src", dir))
	_ = os.make_directory_all(fmt.tprintf("%s/docs", dir))
	_ = os.write_entire_file(fmt.tprintf("%s/src/main.rs", dir), main_rs())
	_ = os.write_entire_file(fmt.tprintf("%s/src/lib.rs", dir), "fn x_four() { x_one(1); x_one(2); }\nfn x_five() {}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/docs/notes.md", dir), "# Notes\n\nalpha\n")
	_ = os.write_entire_file(fmt.tprintf("%s/.gitignore", dir), "*.log\n")
	_ = os.write_entire_file(fmt.tprintf("%s/debug.log", dir), "x\n")
	script := `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
git commit -q --allow-empty -m 'alpha one'
git commit -q --allow-empty -m 'alpha two'
git commit -q --allow-empty -m 'alpha three'
git add -A && git commit -q -m base
git branch side-a && git branch side-b && git branch side-c
printf '// changed\n' >> src/main.rs
printf 'new\n' > docs/new.md
`
	state, out, errout, perr := process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup: %s%s", string(out), string(errout)) {
		return false
	}
	app := &f.app
	app_init(app, dir)
	set_viewport(app, 20, 80, 10)
	app.tree_rows = 20
	app.preview_on = {} // the previews are not what this test is about
	app.copy = proc(text: string) -> bool {return true}
	if !tick_until(app, proc(app: ^App) -> bool {return app.files_done}) {
		return false
	}
	testing.expect(t, open_path(app, "src/lib.rs"))
	testing.expect(t, open_path(app, "src/main.rs")) // two tabs
	app.mode = .Normal
	return true
}

@(private = "file")
fixture_destroy :: proc(f: ^Fixture) {
	app_destroy(&f.app)
	_ = os.remove_all(f.dir)
	delete(f.dir)
}

// Ticks until `pred` holds, at most 10 s (a bound for a hang, not a delay).
@(private = "file")
tick_until :: proc(app: ^App, pred: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if pred(app) {
			return true
		}
		time.sleep(time.Millisecond)
	}
	return false
}

// ---------------------------------------------------------------- the parity probe

// What a key can change, as values.
@(private = "file")
Probe_State :: struct {
	mode:          Mode,
	doc:           ^Document,
	view:          View_State,
	prefix:        Key_Prefix,
	find:          u8, // f F t T waits for its character
	insert:        bool, // Insert mode
	assist:        Assist_Phase, // the inline assistant (Ctrl-Enter)
	count:         int,
	message:       string,
	visual:        Visual_Kind,
	anchor:        int,
	pick:          bool, // the S labels are shown
	search_hidden: bool,
	search_input:  string,
	tree_sel:      int,
	tree_rows:     int,
	ign:           bool,
	tree_shown:    bool,
	ch_sel:        int,
	ch_rows:       int,
	ch_shown:      bool,
	ch_refreshes:  int,
	ch_tab:        Sidebar_Tab,
	hist_sel:      int,
	hist_rows:     int,
	hist_mine:     bool,
	hist_reads:    int,
	nav_sel:       int,
	nav_pending:   bool,
	pu_sel:        int,
	picker_q:      string,
	picker_sel:    int,
	sym_q:         string,
	sym_sel:       int,
	psym_q:        string,
	psym_sel:      int,
	grep_q:        string,
	grep_sel:      int,
	keys_open:     bool,
	keys_q:        string,
	keys_sel:      int,
	proj_open:     bool,
	proj_q:        string,
	proj_sel:      int,
	jump_pos:      int,
	jumps:         int,
	review:        Review_Motion,
	tq_kind:       Tree_Query_Kind,
	tq_typing:     bool,
	tq_text:       string,
	cq_kind:       Tree_Query_Kind,
	cq_typing:     bool,
	cq_text:       string,
	hq_kind:       Tree_Query_Kind,
	hq_typing:     bool,
	hq_text:       string,
	hist_filtered: bool,
	prs_sel:       int,
	prs_reads:     int,
	prs_want:      int,
	prs_jobs:      int,
	rv_on:         bool,
	rs_sel:        int,
	rs_rows:       int,
	rs_reads:      int,
	rs_closed:     int,
	box_kind:      Prr_Box,
	box_open:      bool,
	box_cur:       int,
	box_text:      string,
	box_event:     Pr_Event,
	box_error:     string,
	br_sel:        int,
	br_reads:      int,
	bq_kind:       Tree_Query_Kind,
	bq_typing:     bool,
	bq_text:       string,
	br_open:       string,
	hist_ref:      string,
}

@(private = "file")
probe_state :: proc(app: ^App) -> Probe_State {
	a := context.temp_allocator
	return Probe_State {
		mode = app.mode,
		doc = app.doc,
		view = app.view,
		prefix = key_pending(app),
		find = app.pending_find,
		insert = app.edit.insert,
		assist = app.assist.phase,
		count = app.count,
		message = strings.clone(app.message, a),
		visual = app.visual.kind,
		anchor = app.visual.anchor,
		pick = app.select.open,
		search_hidden = app.search_hidden,
		search_input = strings.clone(string(app.search_input[:]), a),
		tree_sel = app.tree.sel,
		tree_rows = len(app.tree.rows),
		ign = app.tree.ign.shown,
		tree_shown = app.tree_shown,
		ch_sel = app.changes.sel,
		ch_rows = len(app.changes.rows),
		ch_shown = app.changes.shown,
		ch_refreshes = app.changes.refreshes,
		ch_tab = app.changes.tab,
		hist_sel = app.history.sel,
		hist_rows = len(app.history.rows),
		hist_mine = app.history.only_mine,
		hist_reads = app.history.refreshes,
		nav_sel = app.nav.sel,
		nav_pending = app.nav.pending,
		pu_sel = app.puses.sel,
		picker_q = strings.clone(string(app.picker.query[:]), a),
		picker_sel = app.picker.sel,
		sym_q = strings.clone(string(app.symbols.query[:]), a),
		sym_sel = app.symbols.sel,
		psym_q = strings.clone(string(app.psym.query[:]), a),
		psym_sel = app.psym.sel,
		grep_q = strings.clone(string(app.grep.query[:]), a),
		grep_sel = app.grep.sel,
		keys_open = app.keys.open,
		keys_q = strings.clone(string(app.keys.query[:]), a),
		keys_sel = app.keys.sel,
		proj_open = app.projects.open,
		proj_q = strings.clone(string(app.projects.query[:]), a),
		proj_sel = app.projects.sel,
		jump_pos = app.jump_pos,
		jumps = len(app.jumps),
		review = app.review.pending,
		tq_kind = app.tree.q.kind,
		tq_typing = app.tree.q.typing,
		tq_text = strings.clone(string(app.tree.q.text[:]), a),
		cq_kind = app.changes.q.kind,
		cq_typing = app.changes.q.typing,
		cq_text = strings.clone(string(app.changes.q.text[:]), a),
		hq_kind = app.history.q.kind,
		hq_typing = app.history.q.typing,
		hq_text = strings.clone(string(app.history.q.text[:]), a),
		hist_filtered = app.history.saved.on,
		prs_sel = app.prs.sel,
		prs_reads = app.prs.reads,
		prs_want = app.prs.want,
		prs_jobs = len(app.prs.jobs),
		rv_on = app.prs.review.on,
		rs_sel = app.prs.rs.sel,
		rs_rows = len(app.prs.rs.rows),
		rs_reads = app.prs.rs.reads,
		rs_closed = len(app.prs.rs.closed),
		box_kind = app.prs.rs.compose.kind,
		box_open = app.prs.rs.compose.open,
		box_cur = app.prs.rs.compose.cur,
		box_text = strings.clone(string(app.prs.rs.compose.text[:]), a),
		box_event = app.prs.rs.compose.event,
		box_error = strings.clone(app.prs.rs.compose.error, a),
		br_sel = app.branches.sel,
		br_reads = app.branches.reads,
		bq_kind = app.branches.q.kind,
		bq_typing = app.branches.q.typing,
		bq_text = strings.clone(string(app.branches.q.text[:]), a),
		br_open = strings.clone(app.branches.open.dir, a),
		hist_ref = strings.clone(app.history.ref, a),
	}
}

// Closes whatever list or input is open, back to the code or the tree.
@(private = "file")
close_all :: proc(app: ^App) {
	assist_close(app) // Ctrl-Enter opened the inline assistant
	prr_compose_clear(&app.prs.rs.compose) // S opened a review's box
	keys_close(app)
	projects_close(app)
	side_query_cancel(app, .Changes, true)
	side_query_cancel(app, .History, true)
	tree_query_end(&app.tree)
	for _ in 0 ..< 4 {
		if app.mode == .Normal || app.mode == .Tree {
			break
		}
		handle_event(app, Key.Escape)
	}
	prefix_clear(app)
	visual_cancel(app)
	select_cancel(app)
}

@(private = "file")
set_text :: proc(buf: ^[dynamic]u8, s: string) {
	clear(buf)
	append(buf, ..transmute([]u8)s)
}

// The cursor on line 40 (of 80), column 4, with the screen from line 20: every motion
// has room. "alpha" was searched for.
@(private = "file")
prep_reader :: proc(app: ^App) {
	close_all(app)
	app.edit.insert = false
	if app.doc != nil {
		edit_discard(app, app.doc) // the edits a key made go
	}
	app.mode = .Normal
	if app.doc == nil || app.doc.path != "src/main.rs" {
		open_path(app, "src/main.rs")
	}
	app.mode = .Normal
	pos := line_start(app.doc, 40) + 4
	app.view = View_State{cursor = pos, want_col = 4, top = 20}
	delete(app.last_search)
	app.last_search = strings.clone("alpha")
	app.search_word = false
	app.search_hidden = false
}

@(private = "file")
prep :: proc(t: ^testing.T, app: ^App, ctx: Key_Context) -> bool {
	switch ctx {
	case .Reader:
		prep_reader(app)
	case .Insert:
		prep_reader(app)
		insert_start(app, 'i')
	case .Pick:
		// S on `let` of line 40: labels on the let, the block, and the function.
		prep_reader(app)
		select_request(app, SELECT_PICK)
		if !tick_until(app, proc(app: ^App) -> bool {return app.select.open}) {
			return false
		}
	case .Visual:
		prep_reader(app)
		visual_toggle(app, .Char)
		app.view.cursor += 3
	case .Search, .Line_Jump:
		prep_reader(app)
		app.mode = .Search
		app.search_line = ctx == .Line_Jump
		set_text(&app.search_input, "1" if ctx == .Line_Jump else "al")
	case .Tree, .Tree_Find, .Tree_Find_Input, .Tree_Filter, .Tree_Filter_Input:
		close_all(app)
		app.mode = .Tree
		app.tree_shown = true
		if app.tree.ign.shown {
			toggle_ignored(app)
		}
		tr := &app.tree
		for &n in tr.nodes {
			if n.path == "src" {
				tree_set_expanded(tr, &n, true)
			}
		}
		select_main :: proc(tr: ^Tree) {
			for r, i in tr.rows {
				if tr.nodes[r].path == "src/main.rs" {
					tr.sel = i
				}
			}
		}
		select_main(tr)
		tr.scroll = 0
		// Find "rs": lib.rs and main.rs are shown. Filter "s": docs, notes.md, src, ...
		#partial switch ctx {
		case .Tree_Find, .Tree_Find_Input:
			tree_query_start(app, .Find)
			set_text(&tr.q.text, "rs")
			tree_query_changed(app)
			if ctx == .Tree_Find {
				tree_query_enter(app)
			}
		case .Tree_Filter, .Tree_Filter_Input:
			tree_query_start(app, .Filter)
			set_text(&tr.q.text, "s")
			tree_query_changed(app)
			if ctx == .Tree_Filter {
				tree_query_enter(app)
				for r, i in tr.rows {
					if tr.nodes[r].path == "src/lib.rs" {
						tr.sel = i // nested, not the last row
					}
				}
			} else {
				tr.sel = 1
			}
		}
	case .Changes:
		keys_close(app)
		side_query_cancel(app, .Changes, true)
		side_query_cancel(app, .History, true)
		if app.mode != .Changes || app.changes.tab != .Changes {
			close_all(app)
			if app.doc == nil {
				open_path(app, "src/main.rs")
			}
			app.mode = .Normal
			open_changes(app)
			if !tick_until(app, proc(app: ^App) -> bool {return app.changes.result != nil && app.changes.job == nil}) {
				return false
			}
		}
		prefix_clear(app)
		c := &app.changes
		for row, i in c.rows {
			if row.kind == .File && c.result.files[row.index].path == "src/main.rs" {
				c.sel = i
			}
		}
		changes_set_selected_open(app, false)
	case .History:
		keys_close(app)
		side_query_cancel(app, .Changes, true)
		side_query_cancel(app, .History, true)
		h := &app.history
		if len(h.ref) > 0 {
			history_back_to_branches(app) // a key showed a branch: HEAD's commits again
		}
		if app.mode != .Changes || app.changes.tab != .History {
			close_all(app)
			if app.doc == nil {
				open_path(app, "src/main.rs")
			}
			app.mode = .Normal
			open_history(app)
		}
		if !tick_until(app, proc(app: ^App) -> bool {return app.history.loaded && !history_reading(app) && len(app.history.commits) > 0}) {
			return false
		}
		hash := h.commits[0].hash
		if !h.open[hash] {
			h.open[strings.clone(hash)] = true
			history_build_rows(app, {})
		}
		if !tick_until(app, proc(app: ^App) -> bool {return app.history.commits[0].hash in app.history.files}) {
			return false
		}
		history_build_rows(app, {})
		prefix_clear(app)
		for row, i in h.rows {
			if row.kind == .File && row.file == 1 {
				h.sel = i // a file in the middle: docs/notes.md
			}
		}
		history_move(app, 0)
		h.scroll = 0
	case .PR_Review, .PR_Compose:
		// A review session's files (made here, no Git or GitHub): docs/notes.md,
		// src/lib.rs (selected: every move has room), src/main.rs. The box: a summary of
		// three lines, the cursor in the middle one.
		keys_close(app)
		side_query_cancel(app, .Changes, true)
		side_query_cancel(app, .History, true)
		prr_compose_clear(&app.prs.rs.compose)
		keys_review_files(app)
		if app.mode != .Changes || app.changes.tab != .PRs {
			close_all(app)
			if app.doc == nil {
				open_path(app, "src/main.rs")
			}
			app.mode = .Normal
			open_prs(app)
		}
		prefix_clear(app)
		rs := &app.prs.rs
		for row, i in rs.rows {
			if row.kind == .File && row.path == "src/lib.rs" {
				rs.sel = i
			}
		}
		prr_move(app, 0)
		rs.scroll = 0
		if ctx == .PR_Compose {
			prr_submit_open(app)
			set_text(&rs.compose.text, "ab\ncd\nef")
			rs.compose.cur = 4
		}
	case .PRs:
		// Four PRs, the second selected (#5): every move has room. Jobs a key started
		// (an overview, a review's read) end first; their results are dropped.
		keys_close(app)
		keys_review_off(app)
		side_query_cancel(app, .Changes, true)
		side_query_cancel(app, .History, true)
		if app.prs.source.data != &keys_prs_fixture {
			app.prs.source = prs_fixture_source(&keys_prs_fixture)
			prs_refresh(app) // Tab from History read it without a source
		}
		app.prs.want = 0 // an overview a key asked for opens no more
		if !tick_until(app, proc(app: ^App) -> bool {return app.prs.loaded && len(app.prs.jobs) == 0 && len(app.prs.busy) == 0}) {
			return false
		}
		prs_request_free(&app.prs.request)
		if app.mode != .Changes || app.changes.tab != .PRs {
			close_all(app)
			if app.doc == nil {
				open_path(app, "src/main.rs")
			}
			app.mode = .Normal
			open_prs(app)
		}
		prefix_clear(app)
		for row, i in app.prs.rows {
			if row.kind == .PR && app.prs.list.prs[row.index].number == 5 {
				app.prs.sel = i
			}
		}
		prs_move(app, 0)
		app.prs.scroll = 0
	case .Branches, .Branches_Filter, .Branches_Filter_Input:
		// This worktree, then the branches main (or master), side-a, side-b, side-c; side-b
		// selected: every move has room. The filter "side" keeps the three side branches.
		keys_close(app)
		side_query_cancel(app, .Changes, true)
		side_query_cancel(app, .History, true)
		if len(app.history.ref) > 0 {
			history_back_to_branches(app)
		}
		b := &app.branches
		branches_open_free(&b.open)
		prs_request_free(&app.prs.request)
		if app.mode != .Changes || app.changes.tab != .Branches {
			close_all(app)
			if app.doc == nil {
				open_path(app, "src/main.rs")
			}
			app.mode = .Normal
			open_branches(app)
		}
		if !tick_until(app, proc(app: ^App) -> bool {return app.branches.loaded && len(app.branches.jobs) == 0}) {
			return false
		}
		prefix_clear(app)
		if ctx == .Branches {
			if b.q.kind != .None {
				branches_filter_cancel(app)
			}
		} else {
			b.q.kind = .Filter
			set_text(&b.q.text, "side")
			branches_filter_changed(app)
			b.q.typing = ctx == .Branches_Filter_Input
		}
		branches_select_branch(app, "side-b")
		b.scroll = 0
	case .Changes_Find, .Changes_Find_Input, .Changes_Filter, .Changes_Filter_Input:
		// Find "d": docs and new.md, away from main.rs where it starts. Filter "s":
		// every file (both sections), main.rs selected inside src.
		if !prep(t, app, .Changes) {
			return false
		}
		c := &app.changes
		find := ctx == .Changes_Find || ctx == .Changes_Find_Input
		side_query_start(app, .Find if find else .Filter)
		set_text(&c.q.text, "d" if find else "s")
		side_query_changed(app)
		if !find {
			for row, i in c.rows {
				if row.kind == .File && row.path == "src/main.rs" {
					c.sel = i
				}
			}
		}
		if ctx == .Changes_Find || ctx == .Changes_Filter {
			side_query_enter(app)
		}
	case .History_Find, .History_Find_Input:
		// Find "alpha": the three alpha commits, below the file row where it starts.
		if !prep(t, app, .History) {
			return false
		}
		// alpha three, the first match, is open: h closes it.
		h := &app.history
		if !h.open[h.commits[1].hash] {
			h.open[strings.clone(h.commits[1].hash)] = true
			history_rebuild(app)
		}
		if !tick_until(app, proc(app: ^App) -> bool {return app.history.commits[1].hash in app.history.files}) {
			return false
		}
		history_rebuild(app)
		side_query_start(app, .Find)
		set_text(&app.history.q.text, "alpha")
		side_query_changed(app)
		if ctx == .History_Find {
			side_query_enter(app)
		}
	case .History_Filter, .History_Filter_Input:
		// Filter "alpha": three commits from git log; the middle one selected and open.
		h := &app.history
		if len(saved_alpha) == 3 && h.saved.on && h.q.kind == .Filter && app.mode == .Changes && app.changes.tab == .History && string(h.q.text[:]) != "alpha" {
			// A key edited the text (and started a search): the text and its matches from
			// the first search come back, without git (95 searches took 18 s). The key's
			// search is dropped, as the next edit of the text would drop it.
			history_filter_stop(app)
			set_text(&h.q.text, "alpha")
			set_text(&h.q.lower, "alpha")
			history_clear_list(h)
			a := virtual.arena_allocator(&h.arena)
			for c in saved_alpha {
				append(&h.commits, History_Commit{hash = strings.clone(c.hash, a), short = strings.clone(c.short, a), parent = strings.clone(c.parent, a), parents = c.parents, author = strings.clone(c.author, a), email = strings.clone(c.email, a), date = strings.clone(c.date, a), day = c.day, subject = strings.clone(c.subject, a)})
			}
		}
		reuse := h.saved.on && string(h.q.text[:]) == "alpha" && len(h.commits) == 3 && !history_searching(app) && app.mode == .Changes && h.q.kind == .Filter
		if !reuse {
			if !prep(t, app, .History) {
				return false
			}
			side_query_start(app, .Filter)
			set_text(&h.q.text, "alpha")
			side_query_changed(app)
			if !tick_until(app, proc(app: ^App) -> bool {return !history_searching(app) && len(app.history.commits) == 3}) {
				return false
			}
			if len(saved_alpha) == 0 {
				for c in h.commits {
					append(&saved_alpha, History_Commit{hash = strings.clone(c.hash), short = strings.clone(c.short), parent = strings.clone(c.parent), parents = c.parents, author = strings.clone(c.author), email = strings.clone(c.email), date = strings.clone(c.date), day = c.day, subject = strings.clone(c.subject)})
				}
			}
		}
		prefix_clear(app)
		h.q.typing = ctx == .History_Filter_Input
		mid := h.commits[1].hash
		others := make([dynamic]string, context.temp_allocator)
		for k in h.open {
			if k != mid {
				append(&others, k)
			}
		}
		for k in others {
			delete_key(&h.open, k)
			delete(k)
		}
		if !h.open[mid] {
			h.open[strings.clone(mid)] = true
		}
		history_build_rows(app, {})
		if !tick_until(app, proc(app: ^App) -> bool {return app.history.commits[1].hash in app.history.files}) {
			return false
		}
		history_build_rows(app, {})
		for row, i in h.rows {
			if row.kind == .Commit && row.commit == 1 {
				h.sel = i
			}
		}
		history_move(app, 0)
		h.scroll = 0
	case .Files:
		if app.mode != .Picker {
			close_all(app)
			open_picker(app)
		}
		set_text(&app.picker.query, "s")
		refilter(app)
		app.picker.sel = 1
	case .Symbols:
		if app.mode != .Symbols {
			prep_reader(app)
			open_symbols(app)
			if !tick_until(app, symbols_ready) {
				return false
			}
		}
		set_text(&app.symbols.query, "x")
		symbols_refilter(app)
		app.symbols.sel = 1
	case .Project_Symbols:
		if app.mode != .Project_Symbols {
			close_all(app)
			open_project_symbols(app)
			if !tick_until(app, psym_idle) {
				return false
			}
		}
		set_text(&app.psym.query, "x")
		psym_refilter(app)
		app.psym.sel = 1
	case .Grep:
		if app.mode != .Grep {
			close_all(app)
			open_grep(app)
		}
		g := &app.grep
		if len(saved_hits) == 0 {
			// One real search; later keys get its hits back without searching again.
			set_text(&g.query, "alpha")
			grep_query_changed(app)
			if !tick_until(app, proc(app: ^App) -> bool {return app.grep.done && len(app.grep.hits) >= 3}) {
				return false
			}
			for h in g.hits {
				append(&saved_hits, Grep_Hit{strings.clone(h.path), h.line, h.col, strings.clone(h.text)})
			}
		}
		if string(g.query[:]) != "alpha" || len(g.hits) != len(saved_hits) {
			set_text(&g.query, "alpha")
			grep_free_hits(&g.hits)
			for h in saved_hits {
				append(&g.hits, Grep_Hit{strings.clone(h.path, runtime.heap_allocator()), h.line, h.col, strings.clone(h.text, runtime.heap_allocator())})
			}
			g.done = true
			g.gen += 1 // a search a key started is stale
		}
		g.sel = 1
	case .Locations, .Project_Uses:
		mode := Mode.Locations if ctx == .Locations else Mode.Project_Uses
		if app.mode != mode {
			prep_reader(app)
			app.view.cursor = strings.index(string(app.doc.text), "x_one(0)")
			nav_request(app, .Uses if ctx == .Locations else .Project_Uses)
			if ctx == .Locations {
				if !tick_until(app, proc(app: ^App) -> bool {return app.mode == .Locations}) {
					return false
				}
			} else if !tick_until(app, proc(app: ^App) -> bool {return app.mode == .Project_Uses && puses_idle(app) && puses_match_count(app) >= 3}) {
				return false
			}
		}
		prefix_clear(app)
		if ctx == .Locations {
			app.nav.sel = 1
		} else {
			app.puses.sel = 1
		}
	case .Keys:
		if !app.keys.open || app.keys.run {
			prep_reader(app)
			keys_open(app)
		}
		set_text(&app.keys.query, "e")
		keys_refilter(app)
		keys_move(app, 2) // a key in the middle: Up and Down both move
	case .Projects:
		// Four folders that match "o" (the list keeps them as listed), the second
		// selected: Up and Down both move.
		prep_reader(app)
		projects_open(app)
		for p in ([]string{"/x/one", "/x/two", "/x/four", "/x/oak", "/x/sun"}) {
			append(&app.projects.all, strings.clone(p))
		}
		set_text(&app.projects.query, "o")
		projects_refilter(app)
		projects_move(app, 1)
	case .Palette:
		// From the reader; Enter runs "next tab" (the only tab: a message).
		prep_reader(app)
		palette_open(app)
		set_text(&app.keys.query, "tab")
		keys_refilter(app)
		keys_move(app, 2)
	}
	app.message = ""
	got := key_context(app)
	return testing.expectf(t, got == ctx, "prep %v: the keyboard is in %v", ctx, got)
}

// A review session's state without Git or GitHub (no source: a write is refused).
@(private = "file")
keys_review_files :: proc(app: ^App) {
	p := &app.prs
	rs := &p.rs
	if !p.review.on {
		p.review.on = true
		p.review.number = 7
		p.review.pinned = strings.clone("1111111111111111111111111111111111111111")
		p.source = {}
	}
	for k in rs.closed {
		delete(k)
	}
	clear(&rs.closed)
	delete(rs.error)
	rs.error = ""
	if len(rs.files) != 3 {
		virtual.arena_destroy(&rs.files_arena)
		rs.files_arena = {}
		_ = virtual.arena_init_growing(&rs.files_arena)
		rs.files = make([dynamic]Prr_File, virtual.arena_allocator(&rs.files_arena))
		for path in ([]string{"docs/notes.md", "src/lib.rs", "src/main.rs"}) {
			append(&rs.files, Prr_File{path = path, on_github = true})
		}
	}
	rs.files_loaded = true
	rs.files_error = ""
	prr_build_rows(app)
}

@(private = "file")
keys_review_off :: proc(app: ^App) {
	if app.prs.review.on {
		prr_stop(app)
		prs_review_clear(&app.prs.review)
	}
}

// The hits of the first project search, given back to the list before each key.
@(private = "file")
saved_hits: [dynamic]Grep_Hit

// The commits of the first history filter "alpha" (heap copies), given back the same
// way.
@(private = "file")
saved_alpha: [dynamic]History_Commit

// The PRs the PRs tab lists in these tests.
@(private = "file")
keys_prs_fixture := Prs_Fixture{repo = "example/widgets", prs = PRS_FIXTURE_ITEMS[:]}

// The table's name for an event.
@(private = "file")
event_spec :: proc(ev: Event) -> string {
	switch e in ev {
	case rune:
		buf := make([]u8, 8, context.temp_allocator)
		return key_rune_name(e, buf)
	case Key:
		#partial switch e {
		case .Escape:
			return "Esc"
		case .Enter:
			return "Enter"
		case .Backspace:
			return "Backspace"
		case .Tab:
			return "Tab"
		case .Up:
			return "Up"
		case .Down:
			return "Down"
		case .Left:
			return "Left"
		case .Right:
			return "Right"
		case .Page_Up:
			return "PgUp"
		case .Page_Down:
			return "PgDn"
		case .Ctrl_P:
			return "Ctrl-P"
		case .Ctrl_N:
			return "Ctrl-N"
		case .Ctrl_O:
			return "Ctrl-O"
		case .Ctrl_D:
			return "Ctrl-D"
		case .Ctrl_U:
			return "Ctrl-U"
		case .Ctrl_I:
			return "Ctrl-I"
		case .Ctrl_R:
			return "Ctrl-R"
		case .Delete:
			return "Delete"
		case .Assist:
			return "Ctrl-Enter"
		case .Expand_Selection:
			return "Option-Up"
		case .Shrink_Selection:
			return "Option-Down"
		}
	}
	return ""
}

// Whether the table says `ev` does something in `ctx`.
@(private = "file")
table_expects :: proc(ctx: Key_Context, ev: Event, after: Key_Prefix) -> bool {
	spec := event_spec(ev)
	r, is_rune := ev.(rune)
	for &b in BINDINGS {
		if ctx not_in b.ctx || b.chat {
			continue // the chat pane's keys work only there (the app handles them)
		}
		if is_rune && (b.text == .Letters_And_Space || (b.text == .Letters && r != ' ')) {
			return true
		}
		if b.act != .None {
			// A prefix key: it waits for a chord of the table.
			if after != .None && is_rune {
				for k in b.keys {
					if strings.has_prefix(k, KEY_PREFIX_NAMES[after]) && len(k) > len(KEY_PREFIX_NAMES[after]) && k[len(KEY_PREFIX_NAMES[after])] == ' ' {
						return true
					}
				}
			}
			continue
		}
		if slice.contains(b.keys, spec) {
			return true
		}
	}
	return false
}

// Every key in every view: it changes something exactly when the table lists it there.
// Global shortcuts are left out (they are routed by the table: test_global_spec in the
// app checks them). Then every chord of every view runs and changes something.
@(test)
test_keymap_parity :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f) {
		return
	}
	defer {
		for h in saved_hits {
			delete(h.path)
			delete(h.text)
		}
		delete(saved_hits)
		saved_hits = nil
		for c in saved_alpha {
			for s in ([]string{c.hash, c.short, c.parent, c.author, c.email, c.date, c.subject}) {
				delete(s)
			}
		}
		delete(saved_alpha)
		saved_alpha = nil
	}
	app := &f.app
	events := make([dynamic]Event, context.temp_allocator)
	GLOBAL :: bit_set[Key]{.Toggle_Tree, .Grep, .Changes, .History, .PRs, .Branches, .Symbols, .Project_Symbols, .Project_Types, .Files, .Reveal, .Next_Tab, .Prev_Tab, .Preview_Toggle, .Keys, .Palette, .Projects}
	for k in Key {
		if k not_in GLOBAL {
			append(&events, k)
		}
	}
	for r in rune(32) ..= 126 {
		append(&events, r)
	}
	// The lists that need a search come last: their preparation ticks the app, which
	// would apply what the keys before them started.
	order := []Key_Context{.Reader, .Visual, .Pick, .Search, .Line_Jump, .Tree, .Tree_Find, .Tree_Find_Input, .Tree_Filter, .Tree_Filter_Input, .Changes, .Changes_Find, .Changes_Find_Input, .Changes_Filter, .Changes_Filter_Input, .History, .History_Find, .History_Find_Input, .History_Filter, .History_Filter_Input, .PRs, .PR_Review, .PR_Compose, .Branches, .Branches_Filter, .Branches_Filter_Input, .Files, .Keys, .Symbols, .Project_Symbols, .Locations, .Project_Uses, .Grep, .Palette, .Projects, .Insert}
	testing.expect_value(t, len(order), len(Key_Context))
	wrong := 0
	for ctx in order {
		for ev in events {
			if !prep(t, app, ctx) {
				return
			}
			changes_peek_follow(app) // as the next frame would: the reader shows the selected row
			before := probe_state(app)
			handle_event(app, ev)
			after := probe_state(app)
			changed := before != after
			want := table_expects(ctx, ev, after.prefix)
			if changed != want {
				wrong += 1
				if wrong <= 30 {
					testing.expectf(t, false, "%v: %q %s, but the table says it %s", ctx, event_spec(ev), "changes something" if changed else "does nothing", "does something" if want else "does nothing")
				}
			}
		}
	}
	testing.expectf(t, wrong == 0, "%d keys disagree with the table", wrong)

	// Every chord of every view runs: the state after it is not the state before.
	for ctx in order {
		for &b in BINDINGS {
			if ctx not_in b.ctx || b.act == .None {
				continue
			}
			for k in b.keys {
				if !is_chord(k) {
					continue
				}
				// What earlier chords started (a parse, a search) ends first.
				tick_until(app, proc(app: ^App) -> bool {return !app.nav.pending && !app.pdecl.pending && app.review.pending == .None && app.changes.job == nil})
				if !prep(t, app, ctx) {
					return
				}
				// Every key but the last is a prefix (Space h p: Space, then h).
				parts := strings.split(k, " ", context.temp_allocator)
				pre := strings.join(parts[:len(parts) - 1], " ", context.temp_allocator)
				for part in parts[:len(parts) - 1] {
					handle_event(app, ' ' if part == "Space" else rune(part[0]))
				}
				key := parts[len(parts) - 1]
				key_ev: Event = ' ' if key == "Space" else rune(key[0])
				before := probe_state(app)
				testing.expectf(t, before.prefix != .None, "%v: %s did not wait for a chord", ctx, pre)
				before.prefix = .None
				handle_event(app, key_ev)
				after := probe_state(app)
				testing.expectf(t, before != after || app.nav.parses > 0, "%v: %s did nothing", ctx, k)
				testing.expectf(t, after.prefix == .None || k == "Space Space", "%v: %s left a prefix", ctx, k)
			}
		}
	}
}

// Space f (and Space Space), the only keys of their own for the file list, open it from the code, the tree,
// and the Git sidebar (Changes and History); Esc goes back to where it was. Ctrl-P and
// Cmd-Shift-O no longer open it (Ctrl-P still moves up in the lists; Cmd-Shift-O is the
// project list). Bare f in the tree
// and the sidebar still finds a shown name, g / still opens project search, and in text
// entry Space does not prefix f.
@(test)
test_space_f_files :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f) {
		return
	}
	app := &f.app
	for ctx in ([]Key_Context{.Reader, .Visual, .Tree, .Tree_Find, .Changes, .Changes_Find, .History, .History_Find}) {
		testing.expectf(t, chord_action(ctx, .Space, 'f') == .Files_Open, "%v: Space f", ctx)
		testing.expectf(t, chord_action(ctx, .Space, ' ') == .Files_Open, "%v: Space Space", ctx)
	}
	testing.expect_value(t, global_action("Cmd-Shift-O"), Key_Action.Projects_Open) // the project list, not the files
	// Ctrl-P in the code, the tree, and the sidebar: no file list.
	for ctx in ([]Key_Context{.Reader, .Tree, .Changes, .History}) {
		if !prep(t, app, ctx) {
			return
		}
		mode := app.mode
		handle_event(app, Key.Ctrl_P)
		testing.expectf(t, app.mode == mode, "%v: Ctrl-P opened %v", ctx, app.mode)
	}
	for ctx in ([]Key_Context{.Files, .Grep, .Search, .Tree_Find_Input, .Tree_Filter_Input, .Keys}) {
		testing.expectf(t, chord_action(ctx, .Space, 'f') == .None, "%v: Space f is text there", ctx)
		testing.expectf(t, chord_action(ctx, .Space, ' ') == .None, "%v: Space Space is text there", ctx)
	}
	for ctx in ([]Key_Context{.Reader, .Tree, .Changes, .History}) {
		if !prep(t, app, ctx) {
			return
		}
		mode := app.mode
		handle_event(app, ' ')
		handle_event(app, 'f')
		testing.expectf(t, app.mode == .Picker && len(app.picker.query) == 0, "%v: Space f opened %v", ctx, app.mode)
		testing.expect_value(t, key_pending(app), Key_Prefix.None)
		handle_event(app, Key.Escape)
		testing.expectf(t, app.mode == mode, "%v: Esc went to %v", ctx, app.mode)
		handle_event(app, ' ')
		handle_event(app, ' ')
		testing.expectf(t, app.mode == .Picker && len(app.picker.query) == 0, "%v: Space Space opened %v", ctx, app.mode)
		testing.expect_value(t, key_pending(app), Key_Prefix.None)
		handle_event(app, Key.Escape)
		testing.expectf(t, app.mode == mode, "%v: Esc went to %v", ctx, app.mode)
	}
	// Typing in the list: f is a letter of the query (the file list takes no Space), and
	// Ctrl-P moves up.
	if !prep(t, app, .Reader) {
		return
	}
	handle_event(app, ' ')
	handle_event(app, 'f')
	handle_event(app, ' ')
	handle_event(app, 'f')
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, string(app.picker.query[:]), "f")
	sel := app.picker.sel
	handle_event(app, Key.Down)
	handle_event(app, Key.Ctrl_P)
	testing.expect(t, app.mode == .Picker && app.picker.sel == sel)
	handle_event(app, Key.Escape)
	if !prep(t, app, .Tree) {
		return
	}
	handle_event(app, 'f')
	testing.expect_value(t, app.tree.q.kind, Tree_Query_Kind.Find)
	if !prep(t, app, .Reader) {
		return
	}
	handle_event(app, 'g')
	handle_event(app, '/')
	testing.expect_value(t, app.mode, Mode.Grep)
}

// ---------------------------------------------------------------- chords and Esc

@(private = "file")
viewer :: proc(t: ^testing.T, app: ^App, dir: string) {
	_ = os.write_entire_file(fmt.tprintf("%s/a.rs", dir), main_rs())
	app_init_viewer(app, dir)
	set_viewport(app, 20, 80, 10)
	testing.expect(t, open_path(app, "a.rs"))
	app.mode = .Normal
}

@(private = "file")
keys :: proc(app: ^App, evs: ..Event) {
	for e in evs {
		handle_event(app, e)
	}
}

// g and Space do not take a key that is not their chord (g j moves down); z, [, and ]
// do, with a message. Esc after a prefix only cancels it: the match highlights and a
// selection stay. A count before g carries to g g.
@(test)
test_key_prefixes :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-keys-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	app: App
	viewer(t, &app, dir)
	defer app_destroy(&app)
	d := app.doc

	keys(&app, 'g', 'j')
	testing.expect_value(t, line_of(d, app.view.cursor), 1)
	keys(&app, ' ', 'j')
	testing.expect_value(t, line_of(d, app.view.cursor), 2)
	keys(&app, '1', '2', 'g', 'g')
	testing.expect_value(t, line_of(d, app.view.cursor), 11)
	keys(&app, 'z', 'x')
	testing.expect_value(t, app.message, "zx: not a command")
	testing.expect_value(t, line_of(d, app.view.cursor), 11)
	keys(&app, ']', 'j')
	testing.expect_value(t, app.message, "]j: not a motion")
	testing.expect_value(t, line_of(d, app.view.cursor), 11)

	// Esc cancels the prefix only.
	app.last_search = strings.clone("alpha")
	keys(&app, 'g', Key.Escape)
	testing.expect_value(t, key_pending(&app), Key_Prefix.None)
	testing.expect(t, !app.search_hidden)
	keys(&app, Key.Escape)
	testing.expect(t, app.search_hidden) // a lone Esc still hides them
	keys(&app, 'v', 'l', ' ', Key.Escape)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	keys(&app, 'g', Key.Escape, 'y')
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char) // no copy: app.copy is nil
	keys(&app, Key.Escape)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)

	// The table routes the chords.
	testing.expect_value(t, chord_action(.Reader, .G, 'd'), Key_Action.Declaration)
	testing.expect_value(t, chord_action(.Visual, .Space, 's'), Key_Action.None) // symbols live under g only
	testing.expect_value(t, chord_action(.Visual, .G, 's'), Key_Action.Symbols)
	testing.expect_value(t, chord_action(.Reader, .G, 'S'), Key_Action.Project_Symbols)
	testing.expect_value(t, chord_action(.Reader, .Space, 'S'), Key_Action.None)
	testing.expect_value(t, chord_action(.Tree, .Close_Bracket, 'c'), Key_Action.Changed_File_Next)
	testing.expect_value(t, chord_action(.Reader, .Close_Bracket, 'c'), Key_Action.Hunk_Next)
	testing.expect_value(t, chord_action(.Tree, .Close_Bracket, 'm'), Key_Action.None)
	testing.expect_value(t, chord_action(.Changes, .Space, '?'), Key_Action.Keys_Open)
	testing.expect_value(t, chord_action(.Files, .Space, '?'), Key_Action.None) // text entry: no Space prefix
	testing.expect_value(t, global_action("Cmd-/"), Key_Action.Keys_Toggle)
	for k in ([]string{"Cmd-T", "Cmd-Shift-R", "Cmd-Option-O"}) {
		testing.expectf(t, global_action(k) == .None, "%s: still a key", k) // gS, or the palette
	}
	testing.expect_value(t, global_action("Ctrl-O"), Key_Action.None) // not global
}

// ---------------------------------------------------------------- the hint

// A prefix shows its hint only after KEY_HINT_DELAY; a chord typed faster shows none.
// The event loop needs one timed wait, then none. The hint lists the chords of the
// prefix, or after Space every key of the view; it never takes the next key.
@(test)
test_key_hint :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-keys-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	app: App
	viewer(t, &app, dir)
	defer app_destroy(&app)

	_, waits := key_hint_wait(&app)
	testing.expect(t, !waits)
	keys(&app, 'g')
	wait, ok := key_hint_wait(&app)
	testing.expect(t, ok && wait > 0 && wait <= KEY_HINT_DELAY)
	testing.expect(t, !key_hint_tick(&app) && !key_hint_visible(&app))
	keys(&app, 'd') // fast: the chord runs, no hint
	_, ok = key_hint_wait(&app)
	testing.expect(t, !ok && !app.hint.shown)

	// A pause: the hint shows once, then no timer.
	keys(&app, 'g')
	app.hint.since = time.tick_add(time.tick_now(), -KEY_HINT_DELAY)
	testing.expect(t, key_hint_tick(&app))
	testing.expect(t, key_hint_visible(&app))
	testing.expect(t, !key_hint_tick(&app)) // no more redraws
	_, ok = key_hint_wait(&app)
	testing.expect(t, !ok)
	rows := make([dynamic]int, context.temp_allocator)
	key_hint_rows(&app, &rows)
	got := make([dynamic]string, context.temp_allocator)
	for i in rows {
		append(&got, binding_after(&BINDINGS[i], .G))
	}
	// By group: Move (g g), Search (g /), Symbols & references.
	testing.expect_value(t, strings.join(got[:], " ", context.temp_allocator), "g / d r R D s, O S")
	// The next key is used as usual: g then j moves down, and the hint goes.
	line := line_of(app.doc, app.view.cursor)
	keys(&app, 'j')
	testing.expect_value(t, line_of(app.doc, app.view.cursor), line + 1)
	testing.expect(t, !key_hint_visible(&app))

	// Space: every key of the view, with its own keys.
	keys(&app, ' ')
	app.hint.since = time.tick_add(time.tick_now(), -KEY_HINT_DELAY)
	key_hint_tick(&app)
	key_hint_rows(&app, &rows)
	all := make([dynamic]string, context.temp_allocator)
	for i in rows {
		append(&all, binding_keys(&BINDINGS[i]))
	}
	joined := strings.join(all[:], "|", context.temp_allocator)
	for want in ([]string{"j, Down", "g d", "Space e", "Ctrl-O", "Cmd-P", "Cmd-/", "Space ?", "v", "z z"}) {
		testing.expectf(t, slice.contains(all[:], want), "Space hint: no %q in %s", want, joined)
	}
	for not in ([]string{"I", "y", "q", "type"}) {
		testing.expectf(t, !slice.contains(all[:], not), "Space hint in the reader: %q is not a reader key", not)
	}
	// Esc cancels; a Cmd shortcut (prefix_clear) also hides it.
	keys(&app, Key.Escape)
	testing.expect(t, !key_hint_visible(&app) && key_pending(&app) == .None)
	keys(&app, ' ')
	app.hint.since = time.tick_add(time.tick_now(), -KEY_HINT_DELAY)
	key_hint_tick(&app)
	prefix_clear(&app)
	testing.expect(t, !key_hint_visible(&app))
	_, ok = key_hint_wait(&app)
	testing.expect(t, !ok)
}

// ---------------------------------------------------------------- the Cmd-P palette

// Types `query` into the open palette (after clearing it) and runs its first command.
@(private = "file")
palette_run_first :: proc(app: ^App, query: string) -> Key_Action {
	set_text(&app.keys.query, query)
	keys_refilter(app)
	if app.keys.sel >= len(app.keys.rows) || app.keys.rows[app.keys.sel].binding < 0 {
		return .None
	}
	act := BINDINGS[app.keys.rows[app.keys.sel].binding].act
	handle_event(app, Key.Enter)
	return act
}

// Cmd-P (Key.Palette) lists the view's commands, one row per command with all its keys,
// and runs the chosen one there: a shortcut's event, a chord, or (for the app) Cmd-Q.
// Esc, and Cmd-P again, leave the view as it was. Ctrl-P and Space are list keys there.
// The palette never lists itself or Space ?.
@(test)
test_palette :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f) {
		return
	}
	app := &f.app
	prep_reader(app)
	view := app.view
	handle_event(app, Key.Palette)
	testing.expect(t, app.keys.open && app.keys.run)
	testing.expect_value(t, app.keys.ctx, Key_Context.Reader)
	testing.expect_value(t, key_context(app), Key_Context.Palette)
	testing.expect(t, app.keys.here > 10 && app.keys.others == 0)
	acts: bit_set[Key_Action]
	for row in app.keys.rows {
		if row.binding < 0 {
			continue
		}
		b := &BINDINGS[row.binding]
		testing.expectf(t, b.act != .None && .Reader in b.ctx, "%s: not a reader command", b.does)
		testing.expectf(t, b.act not_in acts, "%v listed twice", b.act)
		acts += {b.act}
	}
	testing.expect(t, .Palette_Toggle not_in acts && .Keys_Open not_in acts && .Keys_Toggle in acts)
	testing.expect(t, .Symbols in acts && .Scroll_Middle in acts && .Quit in acts && .Files_Open in acts)
	// One row for g s, g O: no shortcut (Cmd-R is not a zdit key), a chord runs it.
	set_text(&app.keys.query, "symbols in this file")
	keys_refilter(app)
	row := app.keys.rows[app.keys.sel]
	testing.expect_value(t, BINDINGS[row.binding].act, Key_Action.Symbols)
	testing.expect_value(t, palette_keys(app, row), "g s, g O")
	testing.expect(t, !has_cmd_key(&BINDINGS[row.binding]))
	// All files: g S, no Cmd key.
	set_text(&app.keys.query, "symbols in all files")
	keys_refilter(app)
	row = app.keys.rows[app.keys.sel]
	testing.expect_value(t, palette_keys(app, row), "g S")
	testing.expect(t, !has_cmd_key(&BINDINGS[row.binding]))
	// A key name finds it too; Space and Ctrl-P are list keys, not a prefix or files.
	set_text(&app.keys.query, "")
	keys(app, 'c', 'm', 'd', '-', 'r', ' ')
	testing.expect_value(t, string(app.keys.query[:]), "cmd-r ")
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
	handle_event(app, Key.Ctrl_P)
	testing.expect(t, app.keys.open && app.mode == .Normal)
	// Esc: nothing ran, the view is as it was.
	handle_event(app, Key.Escape)
	testing.expect(t, !app.keys.open && app.mode == .Normal && app.view == view)
	act, app_only, cancelled := palette_take(app)
	testing.expect(t, act == .None && !app_only && cancelled)
	// Cmd-P again closes it the same way; Cmd-/ in it opens the list of keys instead.
	handle_event(app, Key.Palette)
	handle_event(app, Key.Palette)
	testing.expect(t, !app.keys.open)
	_, _, cancelled = palette_take(app)
	testing.expect(t, cancelled)
	handle_event(app, Key.Palette)
	handle_event(app, Key.Keys)
	testing.expect(t, app.keys.open && !app.keys.run && app.keys.ctx == .Reader)
	handle_event(app, Key.Escape)

	// A shortcut's command: its event.
	handle_event(app, Key.Palette)
	testing.expect_value(t, palette_run_first(app, "symbols in this file"), Key_Action.Symbols)
	testing.expect_value(t, app.mode, Mode.Symbols)
	act, app_only, cancelled = palette_take(app)
	testing.expect(t, act == .Symbols && !app_only && !cancelled)
	// A chord's command: zz, in the reader as it was.
	prep_reader(app)
	app.view.top = 0
	handle_event(app, Key.Palette)
	testing.expect_value(t, palette_run_first(app, "middle"), Key_Action.Scroll_Middle)
	testing.expect(t, app.view.top > 0 && app.view.cursor == view.cursor)
	// The app's commands: left for the app, nothing run here.
	handle_event(app, Key.Palette)
	testing.expect_value(t, palette_run_first(app, "quit"), Key_Action.Quit)
	act, app_only, _ = palette_take(app)
	testing.expect(t, act == .Quit && app_only)
	testing.expect(t, !app.keys.open && app.mode == .Normal)

	// From the tree: its commands; Space f's opens the file list, and Esc goes back.
	prep(t, app, .Tree)
	handle_event(app, Key.Palette)
	testing.expect_value(t, app.keys.ctx, Key_Context.Tree)
	testing.expect_value(t, palette_run_first(app, "find files"), Key_Action.Files_Open)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)

	// From the file list: its commands (Preview), and Esc goes back to the list as it was.
	handle_event(app, Key.Files)
	keys(app, 'l', 'i', 'b')
	handle_event(app, Key.Palette)
	testing.expect_value(t, app.keys.ctx, Key_Context.Files)
	set_text(&app.keys.query, "preview")
	keys_refilter(app)
	testing.expect_value(t, BINDINGS[app.keys.rows[app.keys.sel].binding].act, Key_Action.Preview_Toggle)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, string(app.picker.query[:]), "lib")
}

@(private = "file")
has_cmd_key :: proc(b: ^Binding) -> bool {
	for k in b.keys {
		if is_global_spec(k) {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------- the Cmd-/ list

// Cmd-/ (Key.Keys) from a list keeps the list as it was: Esc returns to it with its
// query. The view's keys come first. Space is a letter in the filter; a global shortcut
// closes the list and runs. In text entry Space is never a prefix.
@(test)
test_keys_screen :: proc(t: ^testing.T) {
	f: Fixture
	defer fixture_destroy(&f)
	if !fixture(t, &f) {
		return
	}
	app := &f.app
	handle_event(app, Key.Files)
	keys(app, 'l', 'i', 'b', ' ')
	testing.expect_value(t, string(app.picker.query[:]), "lib") // Space is not a letter of a file name
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
	handle_event(app, Key.Keys)
	testing.expect(t, app.keys.open)
	testing.expect_value(t, app.keys.ctx, Key_Context.Files)
	testing.expect_value(t, key_context(app), Key_Context.Keys)
	testing.expect(t, app.keys.here > 0 && app.keys.others > 0)
	testing.expect_value(t, app.keys.rows[0].binding, -1) // a group heading
	first := &BINDINGS[app.keys.rows[app.keys.sel].binding]
	testing.expect(t, .Files in first.ctx)
	keys(app, 's', 'p', 'a', 'c', 'e', ' ', 'e')
	testing.expect_value(t, string(app.keys.query[:]), "space e")
	found := false
	for row in app.keys.rows {
		found |= row.binding >= 0 && slice.contains(BINDINGS[row.binding].keys, "Space e")
	}
	testing.expect(t, found)
	handle_event(app, Key.Backspace)
	testing.expect_value(t, string(app.keys.query[:]), "space ")
	handle_event(app, Key.Escape)
	testing.expect(t, !app.keys.open)
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, string(app.picker.query[:]), "lib")

	// From a selection: it stays.
	handle_event(app, Key.Escape)
	app.mode = .Normal
	keys(app, 'v', 'l')
	handle_event(app, Key.Keys)
	testing.expect_value(t, app.keys.ctx, Key_Context.Visual)
	handle_event(app, Key.Enter)
	testing.expect(t, !app.keys.open)
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	handle_event(app, Key.Escape)

	// Space ? where Space is a prefix; Cmd-/ again closes; a global shortcut closes it
	// and runs.
	keys(app, ' ', '?')
	testing.expect(t, app.keys.open)
	testing.expect_value(t, app.keys.ctx, Key_Context.Reader)
	handle_event(app, Key.Keys)
	testing.expect(t, !app.keys.open)
	keys(app, ' ', '?')
	handle_event(app, Key.Files)
	testing.expect(t, !app.keys.open)
	testing.expect_value(t, app.mode, Mode.Picker)
	handle_event(app, Key.Escape)
	// Cmd-W closes the list first.
	handle_event(app, Key.Keys)
	testing.expect(t, close_panel(app) && !app.keys.open)
	testing.expect_value(t, app.mode, Mode.Normal)

	// Project search takes Space as a letter.
	handle_event(app, Key.Grep)
	keys(app, 'a', ' ', 'b')
	testing.expect_value(t, string(app.grep.query[:]), "a b")
	testing.expect_value(t, key_pending(app), Key_Prefix.None)
}

// ---------------------------------------------------------------- groups

// The bindings of `ctx`, as the Space overview and the Cmd-/ list order them.
@(private = "file")
sheet_of :: proc(ctx: Key_Context, target := Key_Target.None) -> []int {
	rows := make([dynamic]int, context.temp_allocator)
	for &b, i in BINDINGS {
		if ctx in b.ctx && (b.on == {} || target in b.on) {
			append(&rows, i)
		}
	}
	key_sheet_sort(rows[:])
	return rows[:]
}

// Every key has a group, every group has keys; in each view's sheet the groups come in
// Key_Group order, each in one run, and keys that do the same thing are side by side.
@(test)
test_keymap_groups :: proc(t: ^testing.T) {
	used: bit_set[Key_Group]
	for &b, i in BINDINGS {
		testing.expectf(t, b.group != .Unset, "binding %d (%s): no group", i, b.does)
		used += {b.group}
	}
	for g in Key_Group {
		if g == .Unset {
			continue
		}
		testing.expectf(t, g in used, "group %v has no keys", g)
		testing.expectf(t, len(KEY_GROUP_NAMES[g]) > 0 && len(KEY_GROUP_ALSO[g]) > 0, "group %v: no name or words", g)
	}
	for ctx in Key_Context {
		for target in Key_Target {
			rows := sheet_of(ctx, target)
			for k in 1 ..< len(rows) {
				testing.expectf(t, BINDINGS[rows[k - 1]].group <= BINDINGS[rows[k]].group, "%v: groups out of order", ctx)
			}
			for a in 0 ..< len(rows) {
				for b in a + 1 ..< len(rows) {
					x, y := &BINDINGS[rows[a]], &BINDINGS[rows[b]]
					if x.group != y.group || x.does != y.does {
						continue
					}
					for m in a + 1 ..< b {
						testing.expectf(t, BINDINGS[rows[m]].does == x.does, "%v: %q and its alias are apart", ctx, x.does)
					}
				}
			}
		}
	}
	// The reader: what the Space overview shows.
	b := strings.builder_make(context.temp_allocator)
	g, n := Key_Group.Unset, 0
	for i in sheet_of(.Reader) {
		if BINDINGS[i].group != g {
			if n > 0 {
				fmt.sbprintf(&b, "%s %d, ", KEY_GROUP_NAMES[g], n)
			}
			g, n = BINDINGS[i].group, 0
		}
		n += 1
	}
	fmt.sbprintf(&b, "%s %d", KEY_GROUP_NAMES[g], n)
	testing.expect_value(t, strings.to_string(b), "Move 24, Folds 6, Jump 12, Search 8, Select & copy 5, Symbols & references 7, Edit & save 9, Git review 16, Files & tree 5, Tabs & windows 14, Terminal 5, Chat 22, Help 4")
	// Aliases: ] b next to Cmd-Shift-].
	order := make([dynamic]string, context.temp_allocator)
	for i in sheet_of(.Reader) {
		append(&order, binding_keys(&BINDINGS[i]))
	}
	at :: proc(order: []string, k: string) -> int {
		i, _ := slice.linear_search(order, k)
		return i
	}
	testing.expect_value(t, global_action("Cmd-R"), Key_Action.None)
	testing.expect_value(t, at(order[:], "Cmd-Shift-]"), at(order[:], "] b") + 1)
	// The tree: its rows first, as in its event code.
	tree := make([dynamic]string, context.temp_allocator)
	for i in sheet_of(.Tree)[:6] {
		append(&tree, BINDINGS[i].does)
	}
	testing.expect_value(t, strings.join(tree[:], ", ", context.temp_allocator), "next row, previous row, last row, first row, page down, page up")
}

// The Cmd-/ list from each view: that view's keys first and then the others, each part
// in the order of the Space overview, a heading before each group; every key once.
// From the reader it is the very list Space shows. A group's name finds its keys;
// headings are never selected.
@(test)
test_keys_screen_groups :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-keys-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	app: App
	viewer(t, &app, dir)
	defer app_destroy(&app)
	ks := &app.keys
	for ctx in Key_Context {
		// The Branches tab's part lists the lines for its selected row: a worktree here.
		ks.ctx = ctx
		ks.target = key_target(&app, ctx)
		if ctx in BRANCHES_TAB {
			ks.target = .Worktree
		}
		clear(&ks.query)
		keys_refilter(&app)
		other_rows := 0
		for &b in BINDINGS {
			other_rows += 1 if ctx in b.ctx && !binding_for(&b, ks.target) else 0
		}
		testing.expectf(t, ks.here + ks.others + other_rows == len(BINDINGS), "%v: %d + %d keys", ctx, ks.here, ks.others)
		here := make([dynamic]int, context.temp_allocator)
		others := make([dynamic]int, context.temp_allocator)
		heads := make(map[Key_Group]int, 16, context.temp_allocator)
		group := Key_Group.Unset
		for row, i in ks.rows {
			testing.expectf(t, row.here == (i < ks.split), "%v row %d: in the wrong part", ctx, i)
			if row.binding < 0 {
				group = row.group
				heads[row.group] += 1
				testing.expectf(t, i + 1 < len(ks.rows) && ks.rows[i + 1].binding >= 0, "%v: heading %v without keys", ctx, row.group)
				continue
			}
			testing.expectf(t, BINDINGS[row.binding].group == group, "%v: %s under %v", ctx, BINDINGS[row.binding].does, group)
			append(&here if row.here else &others, int(row.binding))
		}
		for g, n in heads {
			testing.expectf(t, n <= 2, "%v: %v heading %d times", ctx, g, n) // once per part
		}
		testing.expectf(t, slice.equal(here[:], sheet_of(ctx, ks.target)), "%v: the view's keys differ from its sheet", ctx)
		rest := make([dynamic]int, context.temp_allocator)
		for &b, i in BINDINGS {
			if ctx not_in b.ctx {
				append(&rest, i)
			}
		}
		key_sheet_sort(rest[:])
		testing.expectf(t, slice.equal(others[:], rest[:]), "%v: the other views' keys", ctx)
		testing.expectf(t, ks.rows[ks.sel].binding >= 0, "%v: a heading is selected", ctx)
	}

	// The Space overview of the reader is the reader part of Cmd-/, in the same order.
	keys(&app, ' ')
	hint := make([dynamic]int, context.temp_allocator)
	key_hint_rows(&app, &hint)
	testing.expect(t, slice.equal(hint[:], sheet_of(.Reader)))
	keys(&app, Key.Escape)

	// A group's name and words find its keys, in both parts.
	keys_open(&app)
	testing.expect_value(t, ks.ctx, Key_Context.Reader)
	Group_Query :: struct {
		q: string,
		g: Key_Group,
	}
	for gq in ([]Group_Query{{"git review", .Git}, {"tabs windows", .Tabs}, {"select & copy", .Select}, {"which-key", .Help}}) {
		q, g := gq.q, gq.g
		set_text(&ks.query, q)
		keys_refilter(&app)
		n := 0
		for row in ks.rows {
			if row.binding >= 0 {
				testing.expectf(t, row.group == g, "%q found %s (%v)", q, BINDINGS[row.binding].does, row.group)
				n += 1
			}
		}
		want := 0
		for &b in BINDINGS {
			want += 1 if b.group == g else 0
		}
		testing.expectf(t, n == want, "%q: %d keys, the group has %d", q, n, want)
	}

	// Moving steps over headings; Up on the first key stays.
	clear(&ks.query)
	keys_refilter(&app)
	testing.expect_value(t, ks.sel, 1)
	handle_event(&app, Key.Up)
	testing.expect_value(t, ks.sel, 1)
	move_end := 0
	for row, i in ks.rows {
		if i > 0 && row.binding < 0 {
			move_end = i // the second heading
			break
		}
	}
	for ks.sel < move_end - 1 {
		handle_event(&app, Key.Down)
	}
	handle_event(&app, Key.Down)
	testing.expect_value(t, ks.sel, move_end + 1) // over the "Jump" heading
	handle_event(&app, Key.Up)
	testing.expect_value(t, ks.sel, move_end - 1)
	testing.expect(t, ks.scroll <= ks.sel)
	keys_close(&app)
}

// The Space overview's lines (key_overview) come from the table: in the reader, the
// reader's own keys (no Cmd shortcut, no chat or terminal key, no typing, not the pause
// itself), one line per thing they do: aliases together, "next" and "previous" in one
// line. Every key of the reader that is left out is a Cmd shortcut or the chat's or the
// terminal's own (Cmd-/ lists them).
// The basic moves come last. After g the lines are its chords, as before.
@(test)
test_key_overview :: proc(t: ^testing.T) {
	app: App
	app_init_viewer(&app, "/tmp")
	defer app_destroy(&app)
	d := doc_from_bytes(strings.clone("a.rs"), transmute([]u8)strings.clone("fn a() {}\n"))
	app.docs[d.path] = d
	app.doc = d
	app.mode = .Normal
	handle_event(&app, ' ')
	items := make([dynamic]Key_Overview_Item, context.temp_allocator)
	key_overview(&app, &items)
	lines := make(map[string]string, 64, context.temp_allocator)
	shown := make(map[string]bool, 64, context.temp_allocator)
	moves_started := false
	for it in items {
		lines[it.keys] = it.does
		for k in strings.split(it.keys, ", ", context.temp_allocator) {
			shown[k] = true
		}
		testing.expectf(t, !strings.has_prefix(it.keys, "Cmd-"), "%s: a Cmd shortcut in the overview", it.keys)
		testing.expectf(t, !strings.contains(it.does, "chat"), "%s: a chat key in the reader's overview", it.keys)
		testing.expectf(t, !strings.contains(it.does, " ("), "%s: %q is not short", it.keys, it.does)
		testing.expectf(t, utf8.rune_count(it.does) <= OVERVIEW_DOES_MAX + 10, "%s: %q is long", it.keys, it.does)
		if it.group == .Move {
			moves_started = true
		}
		testing.expectf(t, !moves_started || it.group == .Move, "%s: after the basic moves", it.keys)
	}
	testing.expect_value(t, lines["] c, [ c"], "next / previous change")
	testing.expect_value(t, lines["n, N"], "next / previous match")
	testing.expect_value(t, lines["Ctrl-D, Ctrl-U"], "half a page down / up")
	testing.expect_value(t, lines["g s, g O"], "symbols in this file")
	testing.expect_value(t, lines["i a I A o O"], "Insert mode")
	testing.expect_value(t, lines["Space ?"], "search all keys")
	testing.expect(t, "Space (pause)" not_in lines)
	// Every key of the reader's sheet is in it, but the Cmd shortcuts and the pause.
	for i in sheet_of(.Reader) {
		b := &BINDINGS[i]
		for k in b.keys {
			if is_global_spec(k) || k == "Space" || len(b.label) > 0 || b.chat || b.terminal {
				continue
			}
			testing.expectf(t, shown[k], "%s (%s): not in the overview", k, b.does)
		}
	}
	handle_event(&app, Key.Escape)
	// After g: its chords.
	handle_event(&app, 'g')
	key_overview(&app, &items)
	got := make([dynamic]string, context.temp_allocator)
	for it in items {
		append(&got, it.keys)
	}
	testing.expect_value(t, strings.join(got[:], " ", context.temp_allocator), "g / d r R D s, O S")
	handle_event(&app, Key.Escape)
}
