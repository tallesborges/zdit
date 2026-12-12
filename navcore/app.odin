package navcore

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

Mode :: enum {
	Normal, // the code view has focus
	Picker,
	Search,
	Tree, // the folder sidebar has focus
	Grep, // project-wide search panel
	Changes, // Git changes panel
	Symbols, // symbols in the current file (symbols.odin)
	Locations, // gd / gr results with several places (navigation.odin)
	Project_Symbols, // symbols in all files (project_symbols.odin)
	Project_Uses, // gR: candidate uses in all files (project_uses.odin)
}

Key :: enum {
	Escape,
	Enter,
	Backspace,
	Up,
	Down,
	Left,
	Right,
	Page_Up,
	Page_Down,
	Ctrl_P,
	Ctrl_N,
	Ctrl_O,
	Ctrl_D,
	Ctrl_U,
	Ctrl_R, // redo (edit.odin)
	Ctrl_L, // the inline assistant's model list (assist.odin)
	Delete, // forward delete (Insert mode)
	Toggle_Tree,
	Grep, // open project-wide search
	Changes, // open the Git changes view
	History, // Cmd-9: the History tab of the Git sidebar
	PRs, // Cmd-8: the PRs tab of the Git sidebar (prs.odin)
	Branches, // Cmd-7: the Branches tab of the Git sidebar (branches.odin)
	Ctrl_I, // jump forward
	Tab, // jump forward in the reader
	Files, // toggle the file picker (the palette's Space f command)
	Reveal, // Cmd-Shift-E: show the current file in the tree, or go back to the code
	Symbols, // symbols in the current file (gs; the Cmd-P palette)
	Next_Tab, // Cmd-Shift-]: next file tab (tabs.odin)
	Prev_Tab, // Cmd-Shift-[: previous file tab
	Project_Symbols, // g S: symbols in all files
	Project_Types, // the palette's "types in all files" (Go to type)
	Preview_Toggle, // Cmd-Option-P: the open list's Preview switch (preview.odin)
	Keys, // Cmd-/: the list of keys (keys.odin)
	Palette, // Cmd-P: the command palette (keys.odin)
	Projects, // Cmd-Shift-O, Cmd-Option-N: the recent projects (projects.odin)
	Assist, // Ctrl-Enter: the inline assistant (assist.odin)
	Expand_Selection, // Option-Up in the code: a larger syntax node (expand.odin)
	Shrink_Selection, // Option-Down: back a step
}

Event :: union {
	rune,
	Key,
}

Jump :: struct {
	doc:  ^Document,
	view: View_State,
}

Picker :: struct {
	query:      [dynamic]u8,
	last_query: [dynamic]u8,
	matches:    [dynamic]Match,
	scratch:    [dynamic]Match,
	sel:        int,
	scroll:     int,
	filtered:   bool, // matches reflect `snap`
	snap:       ^Snapshot,
}

MAX_JUMPS :: 100
SCROLL_OFF :: 3

App :: struct {
	root:         string,
	files:        File_List,
	docs:         map[string]^Document,
	mru:          [dynamic]string,
	doc:          ^Document,
	view:         View_State,
	jumps:        [dynamic]Jump,
	jump_pos:     int, // position in jumps; len(jumps) = at the newest place (shortcuts.odin)
	mode:         Mode,
	pending_g:    bool,
	picker:       Picker,
	search_input: [dynamic]u8,
	last_search:  string,
	search_word:  bool, // last_search came from * or #: match whole words only
	search_hidden: bool, // Esc hid the match highlights; n, N, and a new search show them
	msg_buf:      [256]u8,
	message:      string,
	rows:         int, // visible text rows, set by the UI
	cols:         int, // visible text columns, set by the UI
	picker_rows:  int, // visible picker rows, set by the UI
	snap:         ^Snapshot, // file list shown in the picker and the tree
	files_done:   bool, // the file list worker finished and its last snapshot is applied
	has_files:    bool, // a file list was started (folder mode)
	lone:         bool, // file-first: one file shown, its project not read yet (project_activate)
	project_opened: bool, // project_activate ran; the app sets up its folder chrome and clears it
	tree:         Tree,
	tree_shown:   bool, // the folder sidebar is visible
	tree_rows:    int, // visible sidebar rows, set by the UI
	tree_cols:    int, // sidebar width in cells set by dragging its edge; 0: automatic
	pending_space: bool,
	pending_space_h: bool, // Space h typed: a Git hunk key follows (Space h p)
	pending_space_b: bool, // Space b typed: a tab key follows (Space b o)
	close_others: bool, // Space b o asked to close the other tabs (the app: tabs_after)
	picker_return: Mode,
	hl:           Highlighter,
	hl_seen:      int, // highlight jobs already reflected on screen
	watcher:      Watcher,
	head_watch:   Head_Watch, // the worktree's HEAD when the folder's watcher does not see it (changes_poll)
	file_watch:   File_Watch,
	watch_started: bool,
	rescan:       ^File_List, // a new file list being collected after files were added or removed
	rescan_again: bool, // more changes arrived while `rescan` ran
	rescans:      int, // file list refreshes started (for tests and diagnostics)
	reload_tick:  time.Tick, // when the open file was last replaced or found deleted (diagnostics)
	rescan_tick:  time.Tick, // when the last file list refresh was applied (diagnostics)
	ignored_dirs: map[string]bool, // `git check-ignore` results for unlisted folders (owned keys)
	grep:         Grep,
	changes:      Changes,
	history:      History, // the History tab of the Git sidebar (history.odin)
	prs:          Prs, // the PRs tab, and this session's PR review (prs.odin)
	branches:     Branches, // the Branches tab: worktrees and local branches (branches.odin)
	dates:        Dates, // today, for the lists' relative dates (dates.odin)
	symbols:      Symbols, // symbols in the current file (symbols.odin)
	review:       Review, // [ and ] motions (review.odin)
	pending_bracket: u8, // '[' or ']' typed: the next key is a review motion; 0 when none
	count:        int, // Vim count typed in the reader (12 of 12j); 0 when none
	pending_z:    bool, // z typed in the reader: zz, zt, or zb follows
	pending_find: u8, // f, F, t, T, or S (surround) typed in the reader: the character follows
	last_find:    Char_Find, // the last f F t T, for ; and ,
	pending_d:    bool, // d typed in the reader: d o follows
	inline:       Inline_Diff, // d o: the Git change shown in place (inline_diff.odin)
	diff:         Diff_Views, // diff views: d in the Git sidebar, d s (diff_view.odin)
	md:           Md_Reader, // Markdown tables drawn as cells in the reader (md_reader.odin)
	search_line:  bool, // the .Search input is the : line jump, not a / search
	search_labels: Search_Labels, // labels on the matches while / is typed (search_labels.odin)
	psym:         Project_Symbols, // symbols in all files (project_symbols.odin)
	puses:        Project_Uses, // gR: candidate uses in all files (project_uses.odin)
	preview:      Preview, // the result lists' live preview (preview.odin)
	preview_on:   [Preview_List]bool, // each list's Preview switch
	prefs_path:   string, // user preferences file (prefs.odin); "" saves nothing
	nav:          Navigation, // gd / gr (navigation.odin)
	pdecl:        Project_Decl, // gD (project_decl.odin)
	tabs:         [dynamic]^Document, // open file tabs, left to right (tabs.odin)
	visual:       Visual, // reader selection (visual.odin)
	select:       Syntax_Select, // vif, vaf, and the S picker (syntax_select.odin)
	expand:       Expand, // Option-Up and Option-Down (expand.odin)
	pending_obj:  u8, // i or a typed with a selection: vif / vaf follows; 0 when none
	keys:         Keys_Screen, // the Cmd-/ list (keys.odin)
	projects:     Projects, // the recent projects list (projects.odin)
	gutter:       Change_Gutter, // the open file's Git marks (gutter.odin)
	hint:         Key_Hint, // the which-key hint after a prefix (keymap.odin)
	chat:         Chat, // the ZDX chat pane (chat.odin)
	// Puts text on the clipboard; set by the UI. Returns false on failure.
	copy:         proc(text: string) -> bool,
	// Opens an http or https address with the system (the app: NSWorkspace); nil in
	// tests that do not stub it. Only md_link_open_web calls it, after checking the scheme.
	open_url:     proc(url: string) -> bool,
	paste:        proc(allocator: runtime.Allocator) -> (string, bool), // the clipboard's text (the app); nil: none
	edit:         Edits, // edits of the open files (edit.odin)
	assist:       Assist, // the inline assistant, Ctrl-Enter (assist.odin)
}

// Folder mode: lists the files in the background and focuses the folder tree.
app_init :: proc(app: ^App, root: string) {
	app_init_viewer(app, root)
	file_list_start(&app.files, root)
	app.has_files = true
	app.tree_shown = true
	app.mode = .Tree
}

// File-first (a file from Finder, or `zdit file`): the file at once, its project
// (`root`) read only when a command needs it (project_activate). Until then nothing
// lists, watches, or runs Git in the folder: only the open file is watched.
app_init_lone :: proc(app: ^App, root: string) {
	app_init_viewer(app, root)
	app.lone = true
	app.mode = .Normal
}

// The project of a file-first window, read now: its file list, folder tree (hidden
// until asked for), Git, and the folder's watcher start, in this window, with the open
// file, its cursor, unsaved edits, and undo kept. Called by the commands that need the
// project (Cmd-B, Space f, Cmd-Shift-F, Cmd-0, gD, ...), never by a tick or a frame.
// Returns whether the window has a project (always, unless it is a plain viewer).
project_activate :: proc(app: ^App) -> bool {
	if !app.lone {
		return app.has_files
	}
	app.lone = false
	file_list_start(&app.files, app.root)
	app.has_files = true
	app.files_done = false
	if app.watch_started && !watcher_start(&app.watcher, app.root, app.hl.notify) {
		set_message(app, "cannot watch %s: files will not refresh", app.root)
	}
	recent_add(app.projects.path, app.root) // a project now, as a folder opened is
	if app.doc != nil {
		tab_add(app, app.doc)
	}
	app.project_opened = true
	return true
}

// State for a single-file viewer: no file list, no tree, no picker.
app_init_viewer :: proc(app: ^App, root: string) {
	app.root = root
	app.rows = 40
	app.cols = 120
	app.picker_rows = 15
	app.preview_on = PREVIEW_DEFAULTS
}

set_message :: proc(app: ^App, format: string, args: ..any) {
	app.message = fmt.bprintf(app.msg_buf[:], format, ..args)
}

// Called once per frame. Returns true when the state changed.
app_tick :: proc(app: ^App) -> bool {
	hl_changed := false
	if n := highlight_done_count(&app.hl); n != app.hl_seen {
		app.hl_seen = n
		hl_changed = true
	}
	highlight_reap(&app.hl)
	hl_changed |= grep_poll(app)
	hl_changed |= watch_tick(app)
	hl_changed |= apply_fs_changes(app)
	hl_changed |= finish_rescan(app)
	gutter_tick(app)
	hl_changed |= changes_poll(app)
	hl_changed |= history_poll(app)
	hl_changed |= prs_poll(app)
	hl_changed |= branches_poll(app)
	hl_changed |= diff_views_poll(app)
	hl_changed |= changes_peek_follow(app, passive = true) // a Git read moved the sidebar's selection
	hl_changed |= review_poll(app)
	hl_changed |= symbols_poll(app)
	hl_changed |= psym_poll(app)
	hl_changed |= puses_poll(app)
	hl_changed |= nav_poll(app)
	hl_changed |= select_poll(app)
	hl_changed |= pdecl_poll(app)
	hl_changed |= ignored_poll(app)
	hl_changed |= key_hint_tick(app)
	hl_changed |= chat_poll(app)
	hl_changed |= assist_check(app) // the target file is no longer shown: closed
	hl_changed |= assist_poll(app)
	hl_changed |= refs_tick(app) // an @ list waiting for the threads
	if app.tree.q.kind != .None && app.mode != .Tree {
		tree_query_check(app)
		hl_changed = true
	}
	if app.changes.q.kind != .None || app.history.q.kind != .None || app.branches.q.typing {
		side_query_check(app)
	}
	if app.files_done {
		return hl_changed
	}
	// Read `done` before the snapshot, so a snapshot published just before `done` is not missed.
	done := file_list_done(&app.files)
	changed := false
	if latest := file_list_latest(&app.files); latest != app.snap {
		app.snap = latest
		changed = true
		tree_build(&app.tree, latest)
		if app.mode == .Picker {
			refilter(app, keep_selection = true)
		}
		psym_sync_snapshot(app)
		puses_sync_snapshot(app)
	}
	if done {
		app.files_done = true
		changed = true
		if app.snap == nil {
			set_message(app, "file list: %s", app.files.error)
		} else if app.files.truncated {
			set_message(app, "not a Git folder: listed the first %d files only", MAX_WALK_FILES)
		}
	}
	return changed || hl_changed
}

set_viewport :: proc(app: ^App, rows, cols, picker_rows: int) {
	changed := rows != app.rows || cols != app.cols
	panel_changed := max(picker_rows, 1) != app.picker_rows
	app.rows = max(rows, 1)
	app.cols = max(cols, 1)
	app.picker_rows = max(picker_rows, 1)
	if changed && app.doc != nil {
		ensure_visible(app, false)
	}
	if panel_changed && app.mode == .Changes {
		changes_move(app, 0) // keep the selection in the resized panel
	}
	if panel_changed && app.mode == .Locations {
		locations_move(app, 0)
	}
	if panel_changed && app.mode == .Symbols {
		symbols_move(app, 0)
	}
	if panel_changed && app.mode == .Project_Symbols {
		psym_move(app, 0)
	}
	if panel_changed && app.mode == .Project_Uses {
		puses_move(app, 0)
	}
}

handle_event :: proc(app: ^App, ev: Event) {
	defer key_hint_after_event(app)
	defer tree_query_check(app)
	defer side_query_check(app)
	defer visual_check(app)
	defer pick_check(app)
	defer preview_check(app)
	defer changes_peek_check(app)
	defer edit_check(app)
	before := app.view
	defer md_reader_settle(app, before)
	ev := ev
	GLOBAL :: bit_set[Key]{.Toggle_Tree, .Grep, .Changes, .History, .PRs, .Branches, .Symbols, .Project_Symbols, .Project_Types, .Files, .Reveal, .Next_Tab, .Prev_Tab, .Preview_Toggle, .Keys, .Palette, .Projects}
	if app.projects.open {
		// The project list has the keyboard. A global shortcut closes it, then runs (its
		// own key only closes it).
		if k, is_key := ev.(Key); is_key && k in GLOBAL {
			projects_close(app)
			if k == .Projects {
				return
			}
		} else {
			projects_event(app, ev)
			return
		}
	}
	if app.keys.open {
		// The Cmd-/ list or the palette has the keyboard. A global shortcut closes it,
		// then runs (its own key only closes it: Cmd-/ the list, Cmd-P the palette).
		if k, is_key := ev.(Key); is_key && k in GLOBAL {
			run := app.keys.run
			keys_close(app)
			if k == (.Palette if run else .Keys) {
				app.keys.cancelled = run
				return
			}
		} else if app.keys.run {
			act, picked := palette_event(app, ev)
			if !picked {
				return
			}
			// The view has the keyboard again: run the command there, as its keys would.
			gk, is_event := global_event(act)
			if !is_event {
				if action_has_chord(act) {
					key_run(app, act, 0)
				} else {
					app.keys.app_only = true // the app runs it (palette_take)
				}
				return
			}
			ev = gk
		} else {
			keys_event(app, ev)
			return
		}
	}
	if k, ok := ev.(Key); ok && k == .Keys {
		keys_toggle(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Palette {
		prefix_clear(app)
		palette_open(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Projects {
		projects_open(app)
		return
	}
	if k, ok := ev.(Key); ok {
		#partial switch k {
		case .Grep, .Changes, .History, .PRs, .Branches, .Files, .Reveal:
			// From a symbol list: back to its origin before the other panel uses app.doc.
			preview_end(app, true)
		}
		#partial switch k {
		case .Toggle_Tree, .Grep, .Changes, .History, .PRs, .Branches, .Symbols, .Project_Symbols, .Project_Types, .Files, .Reveal, .Next_Tab, .Prev_Tab, .Keys:
			prefix_clear(app)
		}
	}
	if k, ok := ev.(Key); ok && k == .Preview_Toggle {
		preview_toggle(app) // only in a result list; elsewhere nothing
		return
	}
	if k, ok := ev.(Key); ok && k == .Toggle_Tree {
		toggle_tree(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Grep {
		open_grep(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Changes {
		open_changes(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .History {
		open_history(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .PRs {
		open_prs(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Branches {
		open_branches(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Symbols {
		open_symbols(app)
		return
	}
	if k, ok := ev.(Key); ok && (k == .Project_Symbols || k == .Project_Types) {
		open_project_symbols(app, k == .Project_Types)
		return
	}
	if k, ok := ev.(Key); ok && k == .Files {
		toggle_picker(app)
		return
	}
	if k, ok := ev.(Key); ok && k == .Reveal {
		reveal_toggle(app)
		return
	}
	if k, ok := ev.(Key); ok && (k == .Next_Tab || k == .Prev_Tab) {
		// From a panel, switching tabs closes it first, as in Zed.
		if close_panel(app) && app.mode != .Tree {
			app.mode = .Normal
		}
		tab_cycle(app, 1 if k == .Next_Tab else -1)
		return
	}
	switch app.mode {
	case .Normal:
		normal_event(app, ev)
	case .Picker:
		picker_event(app, ev)
	case .Search:
		search_event(app, ev)
	case .Tree:
		tree_event(app, ev)
	case .Grep:
		grep_event(app, ev)
	case .Changes:
		changes_event(app, ev)
	case .Symbols:
		symbols_event(app, ev)
	case .Locations:
		locations_event(app, ev)
	case .Project_Symbols:
		psym_event(app, ev)
	case .Project_Uses:
		puses_event(app, ev)
	}
}

// A g, Space, [, ], z, d, or count typed before a global shortcut, a click, or a focus
// change must not prefix the next key.
prefix_clear :: proc(app: ^App) {
	app.pending_g = false
	app.pending_space = false
	app.pending_space_h = false
	app.pending_space_b = false
	app.pending_bracket = 0
	app.pending_z = false
	app.pending_d = false
	app.pending_find = 0
	app.pending_obj = 0
	app.count = 0
	pick_close(app) // the S picker waits for a key too
}

// ---------------------------------------------------------------- normal mode

MAX_COUNT :: 999_999

@(private)
normal_event :: proc(app: ^App, ev: Event) {
	if app.select.open {
		pick_event(app, ev) // the S picker has the keys (syntax_select.odin)
		return
	}
	if prr_compose_event(app, ev) {
		return // a PR review's comment, reply, or submit box has the keys (pr_review.odin)
	}
	assist_check(app)
	if assist_event(app, ev) {
		return // the inline assistant's prompt or answer has the keys (assist.odin)
	}
	if k, ok := ev.(Key); ok && k == .Assist {
		if !prr_compose_from_diff(app) {
			assist_open(app)
		}
		return
	}
	edit_check(app) // a click may have left the code or started a selection
	if app.edit.insert && app.doc != nil {
		insert_event(app, ev) // edit.odin: keys type, Esc ends it
		return
	}
	app.message = ""
	// A count (12 of 12j) is used by the key after it, or dropped.
	count := app.count
	app.count = 0
	if app.pending_find != 0 {
		// f, F, t, T, and S with a selection: this key is the character (another key,
		// Esc too, cancels).
		kind := app.pending_find
		app.pending_find = 0
		if r, ok := ev.(rune); ok && kind == 'S' {
			edit_surround(app, r) // edit.odin
		} else if ok && app.doc != nil {
			reader_motion_done(app, shared_find({doc = app.doc}, &app.last_find, kind, r, app.view.cursor, max(count, 1)), r)
		}
		return
	}
	// After g, z, d, [, ], or Space: a chord of BINDINGS (keymap.odin), or Esc to cancel.
	if key_prefix_event(app, ev, count) {
		return
	}
	if k, ok := ev.(Key); ok && k == .Escape && count > 0 {
		return // Esc cancels the count only
	}
	if visual_event(app, ev) {
		return
	}
	n := max(count, 1)
	switch e in ev {
	case Key:
		#partial switch e {
		case .Ctrl_O:
			jump_back(app)
		case .Ctrl_I, .Tab:
			jump_forward(app)
		case .Expand_Selection:
			expand_grow(app)
		case .Shrink_Selection:
			expand_shrink(app)
		case .Ctrl_R:
			if app.visual.kind == .None {
				edit_undo(app, true)
			}
		case .Delete:
		case .Ctrl_D:
			scroll_cursor(app, max(app.rows / 2, 1))
		case .Ctrl_U:
			scroll_cursor(app, -max(app.rows / 2, 1))
		case .Page_Down:
			scroll_cursor(app, max(app.rows - 2, 1))
		case .Page_Up:
			scroll_cursor(app, -max(app.rows - 2, 1))
		case .Left, .Right, .Up, .Down:
			app.count = count // the arrows take a count as h, l, k, j
			normal_event(app, 'h' if e == .Left else 'l' if e == .Right else 'k' if e == .Up else 'j')
		case .Escape:
			// Visual mode and panels handled Esc before this; here it hides the inline
			// diff, else the highlights. The search, its whole-word mode, and the cursor stay.
			if inline_on_here(app) {
				inline_close(app)
				set_message(app, "inline diff hidden")
			} else {
				app.search_hidden = len(app.last_search) > 0
			}
		case .Enter:
			if app.visual.kind == .None && !diff_view_enter(app) {
				reader_open_link(app)
			}
		case .Ctrl_N, .Backspace, .Toggle_Tree, .Grep, .Changes, .History, .PRs, .Branches, .Files, .Reveal, .Symbols, .Project_Symbols, .Project_Types, .Preview_Toggle, .Next_Tab, .Prev_Tab, .Keys, .Palette, .Projects:
		}
	case rune:
		if (e >= '1' && e <= '9') || (e == '0' && count > 0) {
			app.count = min(count * 10 + int(e - '0'), MAX_COUNT) // a bare 0 is a motion
			return
		}
		if e == '/' || (e == ':' && app.doc != nil) {
			app.mode = .Search
			app.search_line = e == ':'
			clear(&app.search_input)
			return
		}
		if e == '[' || e == ']' {
			app.pending_bracket = u8(e)
			return
		}
		if e == ' ' {
			app.pending_space = true
			return
		}
		if app.doc == nil {
			return
		}
		d := app.doc
		v := &app.view
		switch e {
		case 'h':
			v.cursor = chars_left(d, v.cursor, n)
			v.want_col = visual_col(d, v.cursor)
		case 'l':
			v.cursor = chars_right(d, v.cursor, n)
			v.want_col = visual_col(d, v.cursor)
		case 'j':
			move_lines(app, n)
		case 'k':
			move_lines(app, -n)
		case 'w', 'b', 'e', ';', ',':
			reader_motion_done(app, shared_motion({doc = d}, app.last_find, e, v.cursor, n), e) // motion.odin
		case '0':
			v.cursor = line_start(d, line_of(d, v.cursor))
			v.want_col = 0
		case '$':
			if n > 1 {
				move_lines(app, n - 1) // 3$: the end of the line 2 lines down, as in Vim
			}
			v.cursor = last_char(d, line_of(d, v.cursor))
			v.want_col = max(int)
			ensure_visible(app, false)
			return
		case 'g':
			app.pending_g = true
			app.count = count // 12gg
			return
		case 'f', 'F', 't', 'T':
			app.pending_find = u8(e) // the character follows: shared_find
			app.count = count // 3fx
			return
		case 'S':
			if app.visual.kind != .None {
				app.pending_find = 'S' // the surround's character follows
			} else {
				select_request(app, SELECT_PICK) // the syntax nodes around the cursor
			}
			return
		case 'z':
			app.pending_z = true
			app.count = count // 10zl; zz, zt, zb and the folds do not use it
			return
		case 'd':
			if app.visual.kind != .None {
				edit_delete_chars(app, 1) // d with a selection: deletes it, as x (edit.odin)
				return
			}
			app.pending_d = true
			app.count = count // 3dd; d o does not use it
			return
		case 'i', 'a', 'I', 'A', 'o', 'O':
			if app.visual.kind != .None && (e == 'i' || e == 'a') {
				app.pending_obj = u8(e) // vif, vaf: the object follows (keymap.odin)
				return
			}
			insert_start(app, e) // edit.odin; nothing with a selection
			return
		case 'x':
			edit_delete_chars(app, n)
			return
		case 'p', 'P':
			if app.visual.kind == .None {
				edit_put(app, e == 'p', n)
			}
			return
		case 'u':
			if app.visual.kind == .None {
				edit_undo(app, false)
			}
			return
		case 'G':
			line_jump(app, count if count > 0 else line_count(d))
			return
		case 'n':
			search_next(app, true)
			return
		case 'N':
			search_next(app, false)
			return
		case '*':
			search_word_under_cursor(app, true)
			return
		case '#':
			search_word_under_cursor(app, false)
			return
		case:
			return
		}
		ensure_visible(app, false)
	}
}

// 12G, 12gg, :12: one jump to the first non-blank of line `line` (from 1, clamped to the
// file). Without a count, G and gg keep the edge of the screen; a line number is
// centered when it is off screen.
@(private)
line_jump :: proc(app: ^App, line: int) {
	d := app.doc
	l := clamp(line - 1, 0, line_count(d) - 1)
	jump_to(app, first_non_blank(d, l), l != 0 && l != line_count(d) - 1)
}

// zl, zh: the code scrolls `n` columns right (n < 0: left), as in Vim; the line
// numbers stay. The cursor stays where it is while it is on screen; one the scroll
// would hide moves to the nearest column shown (kept off the edge by the same margin as
// ensure_visible). The scroll stops at the widest line, and at the end of the cursor's
// line: the cursor stays on screen.
@(private)
scroll_columns_keys :: proc(app: ^App, n: int) {
	d := app.doc
	if d == nil || d.binary || n == 0 {
		return
	}
	v := &app.view
	cols := max(app.cols, 1)
	margin := min(4, cols / 4)
	v.left = clamp(v.left + n, 0, max(doc_max_cols(d) - cols, v.left, 0))
	line := line_of(d, v.cursor)
	lo := v.left + margin if v.left > 0 else 0
	hi := v.left + cols - 1 - margin
	last := last_char(d, line)
	col := visual_col(d, v.cursor)
	if col < lo {
		for v.cursor < last && visual_col(d, v.cursor) < lo {
			v.cursor = next_cp(d.text, v.cursor)
		}
	} else if col > hi {
		for v.cursor > line_start(d, line) && visual_col(d, v.cursor) > hi {
			v.cursor = prev_cp(d.text, v.cursor)
		}
	}
	col = visual_col(d, v.cursor)
	if col < lo {
		v.left = max(0, col - margin) // a short line: the scroll ends with its end on screen
	}
	v.want_col = col
}

// zz, zt, zb: the cursor line to the middle, top, or bottom of the screen; the cursor
// stays. zt and zb keep the scroll margin (SCROLL_OFF), as ensure_visible does.
@(private)
scroll_cursor_line :: proc(app: ^App, where_: u8) {
	d := app.doc
	rows := max(app.rows, 1)
	line := line_of(d, app.view.cursor)
	so := min(SCROLL_OFF, (rows - 1) / 2)
	if blocks := inline_blocks(app); len(blocks) > 0 {
		want := rows / 2 if where_ == 'z' else so if where_ == 't' else rows - 1 - so
		app.view.top = inline_top_for(blocks, line, want)
		return
	}
	if fold_active(app) {
		// Shown lines: a closed fold counts as one.
		want := rows / 2 if where_ == 'z' else so if where_ == 't' else rows - 1 - so
		app.view.top = min(fold_step(d, line, -want), reader_max_top(app))
		return
	}
	top := line - rows / 2
	switch where_ {
	case 't':
		top = line - so
	case 'b':
		top = line - rows + 1 + so
	}
	app.view.top = clamp(top, 0, max(0, line_count(d) - rows))
}

// Moves the cursor `delta` lines; a closed fold counts as one line.
@(private)
move_lines :: proc(app: ^App, delta: int) {
	d := app.doc
	line := clamp(line_of(d, app.view.cursor) + delta, 0, line_count(d) - 1)
	if fold_active(app) {
		line = fold_step(d, line_of(d, app.view.cursor), delta)
	}
	app.view.cursor = reader_offset_at_col(app, line, app.view.want_col)
}

// The first line shown `delta` lines below (above) the shown top line.
@(private)
top_step :: proc(app: ^App, delta: int) -> int {
	if fold_active(app) {
		return min(fold_step(app.doc, app.view.top, delta), reader_max_top(app))
	}
	return clamp(app.view.top + delta, 0, reader_max_top(app))
}

@(private)
scroll_cursor :: proc(app: ^App, delta: int) {
	if app.doc == nil {
		return
	}
	app.view.top = top_step(app, delta)
	move_lines(app, delta)
	ensure_visible(app, false)
}

// Scroll the view by `delta` lines and keep the cursor inside it (mouse wheel).
scroll_view :: proc(app: ^App, delta: int) {
	if app.doc == nil || (app.mode != .Normal && app.mode != .Tree) || delta == 0 {
		return
	}
	d := app.doc
	last := line_count(d) - 1
	app.view.top = top_step(app, delta)
	line := line_of(d, app.view.cursor)
	so := min(SCROLL_OFF, (app.rows - 1) / 2)
	lo := reader_line_at(app, so) if app.view.top > 0 else 0
	hi := reader_line_at(app, app.rows - 1 - so, above = true)
	if line < lo {
		app.view.cursor = reader_offset_at_col(app, min(lo, last), app.view.want_col)
	} else if line > hi {
		app.view.cursor = reader_offset_at_col(app, clamp(hi, 0, last), app.view.want_col)
	}
}

ensure_visible :: proc(app: ^App, center: bool) {
	d := app.doc
	v := &app.view
	rows := max(app.rows, 1)
	line := line_of(d, v.cursor)
	so := min(SCROLL_OFF, (rows - 1) / 2)
	if !inline_on_here(app) {
		fold_reveal(d, line) // a jump, a search, or a click on a hidden line opens its folds
	}
	if blocks := inline_blocks(app); len(blocks) > 0 {
		inline_scroll(app, blocks, center)
	} else if fold_active(app) {
		// Shown lines: a closed fold counts as one.
		v.top = fold_shown_line(d, clamp(v.top, 0, line_count(d) - 1))
		row := fold_rows_between(d, v.top, line) if line >= v.top else -1
		switch {
		case center && (row < 0 || row >= rows):
			v.top = fold_step(d, line, -(rows / 2))
		case row < so:
			v.top = fold_step(d, line, -so)
		case row > rows - 1 - so:
			v.top = min(fold_step(d, line, -(rows - 1 - so)), reader_max_top(app))
		}
	} else if center && (line < v.top || line >= v.top + rows) {
		v.top = max(0, line - rows / 2)
	} else {
		if line < v.top + so {
			v.top = max(0, line - so)
		}
		if line > v.top + rows - 1 - so {
			v.top = min(line - rows + 1 + so, max(0, line_count(d) - rows))
		}
	}
	col := reader_col(app, v.cursor) // in a Markdown table drawn as cells: its cell's
	cols := max(app.cols, 1)
	margin := min(4, cols / 4)
	if col < v.left + margin {
		v.left = max(0, col - margin)
	} else if col >= v.left + cols - margin {
		v.left = col - cols + 1 + margin
	}
}

// ---------------------------------------------------------------- jumps

// Records the current place before a jump. Places after the current history position
// (reached with Ctrl-O) are dropped: the new jump starts a new branch.
@(private)
push_jump :: proc(app: ^App) {
	if app.doc == nil {
		return
	}
	resize(&app.jumps, min(app.jump_pos, len(app.jumps)))
	if len(app.jumps) >= MAX_JUMPS {
		ordered_remove(&app.jumps, 0)
	}
	append(&app.jumps, Jump{app.doc, app.view})
	app.jump_pos = len(app.jumps)
}

@(private)
jump_to :: proc(app: ^App, pos: int, center: bool) {
	push_jump(app)
	app.view.cursor = pos
	app.view.want_col = visual_col(app.doc, pos)
	ensure_visible(app, center)
}

// Ctrl-O: back to the previous place. The place it leaves is kept, so Ctrl-I returns.
jump_back :: proc(app: ^App) {
	app.jump_pos = min(app.jump_pos, len(app.jumps))
	if app.doc != nil {
		here := Jump{app.doc, app.view}
		if app.jump_pos == len(app.jumps) {
			if len(app.jumps) == 0 {
				set_message(app, "at the oldest jump")
				return
			}
			append(&app.jumps, here)
		} else if app.jumps[app.jump_pos].doc == app.doc {
			// Same file: Ctrl-I returns to this exact place. After a tab switch (not a
			// jump), the history entry stays as it was.
			app.jumps[app.jump_pos] = here
		}
	}
	i := app.jump_pos - 1
	for i > 0 && same_place(app, app.jumps[i]) {
		i -= 1
	}
	if i < 0 || same_place(app, app.jumps[i]) {
		set_message(app, "at the oldest jump")
		return
	}
	jump_go(app, i)
}

@(private)
switch_doc :: proc(app: ^App, d: ^Document, view: View_State) {
	tab_add(app, d)
	if app.doc != nil {
		app.doc.last = app.view
		app.doc.has_last = true
	}
	app.doc = d
	app.view = view
	touch_mru(app, d.path)
}

@(private)
touch_mru :: proc(app: ^App, path: string) {
	for p, i in app.mru {
		if p == path {
			ordered_remove(&app.mru, i)
			break
		}
	}
	inject_at(&app.mru, 0, path)
}

open_path :: proc(app: ^App, rel: string) -> bool {
	d, cached := app.docs[rel]
	if !cached {
		ok: bool
		d, ok = doc_load(app.root, rel)
		if !ok {
			set_message(app, "cannot read %s", rel)
			return false
		}
		app.docs[d.path] = d
		highlight_request(&app.hl, d)
	} else if d.stale {
		d = reload_doc(app, d)
	}
	highlight_prioritize(&app.hl, d)
	if d == app.doc {
		return true
	}
	push_jump(app)
	view := d.last if d.has_last else View_State{}
	switch_doc(app, d, view)
	ensure_visible(app, false)
	if d.binary {
		set_message(app, "binary file")
	}
	return true
}

// Puts the cursor of the open file on `line` at screen column `col` (both from 0) and
// makes `top` the first line shown (--line and --top, used by Cmd-Shift-N). With `top`
// < 0 the line is centered. Out-of-range values are clamped; the cursor stays visible.
// Call it after the viewport is set, so `top` holds for the real window size.
view_restore :: proc(app: ^App, line, col, top: int) {
	d := app.doc
	if d == nil {
		return
	}
	last := line_count(d) - 1
	app.view.cursor = offset_at_col(d, clamp(line, 0, last), max(col, 0))
	app.view.want_col = visual_col(d, app.view.cursor)
	if top >= 0 {
		app.view.top = clamp(top, 0, last)
	}
	ensure_visible(app, top < 0)
}

// ---------------------------------------------------------------- search

@(private)
search_event :: proc(app: ^App, ev: Event) {
	switch e in ev {
	case rune:
		if search_label_take(app, e) {
			return // a label: its match (search_labels.odin)
		}
		if e >= 32 {
			buf, n := utf8.encode_rune(e)
			append(&app.search_input, ..buf[:n])
		}
	case Key:
		#partial switch e {
		case .Escape:
			app.mode = .Normal
		case .Backspace:
			if len(app.search_input) == 0 {
				app.mode = .Normal
			} else {
				pop_rune(&app.search_input)
			}
		case .Enter:
			app.mode = .Normal
			if app.search_line {
				line_input(app, string(app.search_input[:]))
				return
			}
			if len(app.search_input) > 0 {
				delete(app.last_search)
				app.last_search = strings.clone(string(app.search_input[:]))
				app.search_word = false
			}
			search_next(app, true)
		}
	}
}

// :N then Enter: a line jump. Only line numbers are understood.
@(private)
line_input :: proc(app: ^App, input: string) {
	s := strings.trim_space(input)
	if len(s) == 0 || app.doc == nil {
		return
	}
	n := 0
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {
			set_message(app, ":%s: not a line number", s)
			return
		}
		n = min(n * 10 + int(c - '0'), MAX_COUNT)
	}
	line_jump(app, n)
}

search_next :: proc(app: ^App, forward: bool) {
	if len(app.last_search) == 0 {
		set_message(app, "no previous search")
		return
	}
	app.search_hidden = false
	if app.doc == nil || app.doc.binary {
		return
	}
	find := find_word if app.search_word else find_literal
	from := search_from(app.md.search, app.view.cursor) // a match a table hides: from it
	pos, wrapped, found := find(app.doc.text, app.last_search, from, forward)
	if !found {
		set_message(app, "pattern not found: %s", app.last_search)
		return
	}
	jump_to(app, pos, true)
	app.md.search = {pos, -1}
	if wrapped {
		set_message(app, "search wrapped" if forward else "search wrapped to bottom")
	} else {
		set_message(app, "/%s%s", app.last_search, " (whole word)" if app.search_word else "")
	}
}

// The text whose matches the reader marks, and whether only whole words count: the
// query while / is typed, else the last search; "" when there is none or Esc hid it.
search_highlight :: proc(app: ^App) -> (pat: string, whole_word: bool) {
	if app.mode == .Search && !app.search_line && len(app.search_input) > 0 {
		return string(app.search_input[:]), false // the query being typed, with its labels
	}
	if app.search_hidden {
		return "", false
	}
	return app.last_search, app.search_word
}

// Finds `pat` after (or before) `from`, wrapping around the end of the text.
find_literal :: proc(text: []u8, pat: string, from: int, forward: bool) -> (pos: int, wrapped: bool, found: bool) {
	s := string(text)
	if len(pat) == 0 || len(pat) > len(s) {
		return 0, false, false
	}
	if forward {
		start := min(from + 1, len(s))
		if i := strings.index(s[start:], pat); i >= 0 {
			return start + i, false, true
		}
		limit := min(from + len(pat), len(s))
		if i := strings.index(s[:limit], pat); i >= 0 {
			return i, true, true
		}
	} else {
		if i := strings.last_index(s[:min(from + len(pat) - 1, len(s))], pat); i >= 0 && i < from {
			return i, false, true
		}
		if i := strings.last_index(s, pat); i >= 0 {
			return i, true, true
		}
	}
	return 0, false, false
}

// ---------------------------------------------------------------- picker

open_picker :: proc(app: ^App) {
	if !project_activate(app) {
		set_message(app, "no file list: open a folder to use Ctrl-P")
		return
	}
	if app.mode != .Picker {
		app.picker_return = app.mode
		preview_begin(app)
	}
	app.mode = .Picker
	clear(&app.picker.query)
	refilter(app)
}

@(private)
picker_event :: proc(app: ^App, ev: Event) {
	p := &app.picker
	sel0, query0 := p.sel, len(p.query)
	defer if app.mode == .Picker && user_key(ev) && (app.preview.shown || p.sel != sel0 || len(p.query) != query0) {
		picker_preview(app)
	}
	switch e in ev {
	case rune:
		if e >= 32 && e != ' ' {
			buf, n := utf8.encode_rune(e)
			append(&p.query, ..buf[:n])
			refilter(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			preview_end(app, true)
			if app.picker_return == .Tree && app.tree_shown {
				app.mode = .Tree
			} else if app.picker_return == .Changes && app.changes.shown {
				app.mode = .Changes
			} else if app.doc != nil {
				app.mode = .Normal
			} else if app.tree_shown {
				app.mode = .Tree
			}
		case .Backspace:
			if len(p.query) > 0 {
				pop_rune(&p.query)
				refilter(app)
			}
		case .Up, .Ctrl_P:
			picker_move(app, -1)
		case .Down, .Ctrl_N:
			picker_move(app, 1)
		case .Page_Up:
			picker_move(app, -app.picker_rows)
		case .Page_Down:
			picker_move(app, app.picker_rows)
		case .Enter:
			if p.sel < len(p.matches) {
				path := app.snap.paths[p.matches[p.sel].index]
				preview_commit(app, path) // back to the origin first: the jump records it
				if open_path(app, path) {
					app.mode = .Normal
				}
			}
		}
	}
}

@(private)
picker_move :: proc(app: ^App, delta: int) {
	p := &app.picker
	if len(p.matches) == 0 {
		return
	}
	p.sel = clamp(p.sel + delta, 0, len(p.matches) - 1)
	if p.sel < p.scroll {
		p.scroll = p.sel
	} else if p.sel >= p.scroll + app.picker_rows {
		p.scroll = p.sel - app.picker_rows + 1
	}
}

refilter :: proc(app: ^App, keep_selection := false) {
	p := &app.picker
	selected := -1
	if keep_selection && p.filtered && p.snap != nil && p.sel < len(p.matches) {
		// By path: the file list may have been replaced since the matches were made.
		if app.snap != nil {
			if i, ok := app.snap.index_of[p.snap.paths[p.matches[p.sel].index]]; ok {
				selected = i
			}
		}
	}
	p.sel = 0
	p.scroll = 0
	if app.snap == nil {
		clear(&p.matches)
		p.filtered = false
		return
	}
	defer if selected >= 0 {
		for m, i in p.matches {
			if int(m.index) == selected {
				picker_move(app, i)
				break
			}
		}
	}
	paths := app.snap.paths
	query := string(p.query[:])
	if len(query) == 0 {
		clear(&p.matches)
		// Recent files first, the current file last among them.
		for path in app.mru {
			if app.doc != nil && path == app.doc.path {
				continue
			}
			if i, ok := app.snap.index_of[path]; ok {
				append(&p.matches, Match{i32(i), 0})
			}
		}
		if app.doc != nil {
			if i, ok := app.snap.index_of[app.doc.path]; ok {
				append(&p.matches, Match{i32(i), 0})
			}
		}
		for _, i in paths {
			if !is_recent(app, paths[i]) {
				append(&p.matches, Match{i32(i), 0})
			}
		}
	} else {
		last := string(p.last_query[:])
		narrow := p.filtered && p.snap == app.snap && len(last) > 0 && strings.has_prefix(query, last)
		candidates: []Match = p.matches[:] if narrow else nil
		fuzzy_filter(app.snap, candidates, query, &p.scratch)
		p.matches, p.scratch = p.scratch, p.matches
	}
	clear(&p.last_query)
	append(&p.last_query, ..p.query[:])
	p.filtered = true
	p.snap = app.snap
}

@(private)
is_recent :: proc(app: ^App, path: string) -> bool {
	if len(app.mru) == 0 {
		return false
	}
	for p in app.mru {
		if p == path {
			return true
		}
	}
	return false
}

@(private)
pop_rune :: proc(buf: ^[dynamic]u8) {
	_, w := utf8.decode_last_rune(buf[:])
	resize(buf, len(buf) - max(w, 1))
}

app_destroy :: proc(app: ^App) {
	assist_destroy(app)
	edits_destroy(app)
	delete(app.tabs)
	keys_destroy(&app.keys)
	projects_destroy(&app.projects)
	gutter_destroy(&app.gutter)
	watcher_stop(&app.watcher)
	head_watch_stop(&app.head_watch)
	grep_stop(&app.grep)
	changes_stop(&app.changes)
	history_stop(&app.history)
	diff_views_stop(app)
	symbols_stop(&app.symbols)
	review_stop(&app.review)
	psym_stop(&app.psym)
	puses_stop(app)
	nav_stop(&app.nav)
	select_stop(&app.select)
	expand_destroy(&app.expand)
	file_watch_stop(&app.file_watch)
	for k in app.ignored_dirs {
		delete(k)
	}
	delete(app.ignored_dirs)
	if app.rescan != nil {
		file_list_destroy(app.rescan)
		free(app.rescan)
	}
	chat_stop(app) // before the highlighter: it may still hold the transcript
	prs_stop(app) // its overviews too
	branches_stop(app)
	highlight_stop(&app.hl)
	for _, d in app.docs {
		doc_destroy(d)
	}
	delete(app.docs)
	delete(app.mru)
	delete(app.jumps)
	delete(app.picker.query)
	delete(app.picker.last_query)
	delete(app.picker.matches)
	delete(app.picker.scratch)
	delete(app.search_input)
	search_labels_destroy(&app.search_labels)
	md_reader_destroy(&app.md)
	delete(app.last_search)
	delete(app.prefs_path)
	tree_destroy(&app.tree)
	file_list_destroy(&app.files)
}

// ---------------------------------------------------------------- tree

toggle_tree :: proc(app: ^App) {
	if !project_activate(app) {
		return
	}
	app.tree_shown = !app.tree_shown
	if !app.tree_shown && app.mode == .Tree {
		app.mode = .Normal
	} else if app.tree_shown && app.doc == nil && app.mode == .Normal {
		app.mode = .Tree
	}
}

// Shows the current file in the tree and focuses the tree.
reveal_in_tree :: proc(app: ^App) {
	if !project_activate(app) {
		return
	}
	if app.doc == nil {
		app.tree_shown = true
		app.mode = .Tree
		return
	}
	if !tree_reveal(&app.tree, app.doc.path, app.tree_rows) {
		set_message(app, "not in the file list: %s", app.doc.path)
		return
	}
	app.tree_shown = true
	app.mode = .Tree
}

@(private)
tree_event :: proc(app: ^App, ev: Event) {
	t := &app.tree
	app.message = ""
	if t.q.typing {
		tree_query_input(app, ev) // every letter is text
		return
	}
	if key_prefix_event(app, ev, 0) {
		return
	}
	if t.q.kind == .Filter {
		tree_filter_key(app, ev)
		return
	}
	if t.q.kind == .Find && tree_find_key(app, ev) {
		return
	}
	page := max(app.tree_rows - 2, 1)
	switch e in ev {
	case Key:
		#partial switch e {
		case .Escape:
			if app.doc != nil {
				app.mode = .Normal
			}
		case .Enter:
			tree_activate(app, true)
		case .Up:
			tree_move(t, -1, app.tree_rows)
		case .Down:
			tree_move(t, 1, app.tree_rows)
		case .Left:
			tree_collapse_or_parent(app)
		case .Right:
			tree_activate(app, false)
		case .Page_Up, .Ctrl_U:
			tree_move(t, -page, app.tree_rows)
		case .Page_Down, .Ctrl_D:
			tree_move(t, page, app.tree_rows)
		case .Ctrl_O:
			jump_back(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		case .Ctrl_I:
			jump_forward(app)
			if app.doc != nil {
				app.mode = .Normal
			}
		}
	case rune:
		switch e {
		case 'j':
			tree_move(t, 1, app.tree_rows)
		case 'k':
			tree_move(t, -1, app.tree_rows)
		case 'l':
			tree_activate(app, false)
		case 'h':
			tree_collapse_or_parent(app)
		case 'I':
			toggle_ignored(app)
		case '/':
			tree_query_start(app, .Filter)
		case 'f':
			tree_query_start(app, .Find)
		case 'G':
			tree_move(t, len(t.rows), app.tree_rows)
		case 'g':
			app.pending_g = true
		case ' ':
			app.pending_space = true
		case '[', ']':
			app.pending_bracket = u8(e)
		}
	}
}

// Enter toggles a folder; `l` and Right only expand it. Both open a file.
@(private)
tree_activate :: proc(app: ^App, toggle: bool) {
	t := &app.tree
	n := tree_selected(t)
	if n == nil {
		return
	}
	if n.is_dir {
		expanded := t.expanded[n.path]
		if toggle || !expanded {
			tree_set_expanded(t, n, !expanded)
		}
		tree_scroll_to_sel(t, app.tree_rows)
		return
	}
	if open_path(app, n.path) {
		app.mode = .Normal
	}
}

@(private)
tree_collapse_or_parent :: proc(app: ^App) {
	t := &app.tree
	n := tree_selected(t)
	if n == nil {
		return
	}
	if n.is_dir && t.expanded[n.path] {
		tree_set_expanded(t, n, false)
	} else if n.parent > 0 {
		parent := t.nodes[n.parent].path
		for r, i in t.rows {
			if t.nodes[r].path == parent && t.nodes[r].is_dir {
				t.sel = i
				break
			}
		}
	}
	tree_scroll_to_sel(t, app.tree_rows)
}

// The reader's part of a shared motion (motion.odin): the cursor and the column j and k
// keep, or the message when it did not move.
@(private)
reader_motion_done :: proc(app: ^App, s: Motion_Step, r: rune) {
	if s.res != .Moved {
		if msg := shared_motion_message(s, r); len(msg) > 0 {
			set_message(app, "%s", msg)
		}
		return
	}
	app.view.cursor = s.to
	app.view.want_col = visual_col(app.doc, s.to)
	ensure_visible(app, false)
}
