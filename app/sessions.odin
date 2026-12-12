package main

import "core:fmt"
import "core:strings"
import "core:sync"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// Projects in one window, as Zed's: each is a session (its navigator: files, tabs,
// places, tree, Git sidebar; and its terminal with its shell and jobs), and one is
// shown. The project list (Cmd-Shift-O or Cmd-Option-N, the title bar switcher) switches between them,
// adds a recent or chosen folder (or shows it when it is already open here), and closes
// one. Keys, clicks, and drawing go to the shown session only.
//
// A hidden session is cheap: its App is not ticked, so it starts no Git read, search,
// or index work (work already running finishes and waits); its file changes are kept by
// the watcher (bounded: MAX_PENDING_CHANGES) and applied when it is shown again. Its
// terminal keeps running: libghostty is ticked when it asks, so a job in the shell
// (lazygit, zdx, a build) goes on and its output is kept; a shell that exits there is
// freed. Closing a session asks first while its shell runs (that ends the shell and its
// jobs; no file is touched), and the last one cannot be closed: Cmd-Q quits.

state_new :: proc() -> ^State {
	st := new(State)
	st.sess = new(Session)
	append(&st.sessions, st.sess)
	return st
}

// Frees the State and its sessions' memory. Callers stop the apps and terminals first
// (tests: nav.app_destroy on the sessions they started).
state_free :: proc(st: ^State) {
	for s in st.sessions {
		free(s)
	}
	delete(st.sessions)
	free(st)
}

// Sets up a new session for `root` as a normal launch does: the user's preferences and
// recent list (the same files as the shown session), the file list, the folder's README
// in the code (when it has one, and `readme`), and its terminal's folder. It is not
// shown yet.
@(private = "file")
session_new :: proc(st: ^State, root: string, readme := true) -> ^Session {
	s := new(Session)
	app := &s.app
	nav.app_init(app, strings.clone(root))
	nav.prefs_load(app, st.app.prefs_path)
	nav.projects_init(app, st.app.projects.path)
	app.copy = clipboard_copy
	app.open_url = web_url_open
	app.paste = paste_text
	app.prs.source = st.app.prs.source
	app.hl.notify = proc() {
		perf.post_app_event()
	}
	if readme {
		nav.open_default_file(app)
	}
	s.term.dir = app.root
	s.term.notify = st.term.notify
	s.term.no_user_config = st.term.no_user_config
	append(&st.sessions, s)
	return s
}

session_index :: proc(st: ^State, s: ^Session) -> int {
	for x, i in st.sessions {
		if x == s {
			return i
		}
	}
	return -1
}

// The session of folder `root`, or nil.
session_of :: proc(st: ^State, root: string) -> ^Session {
	for s in st.sessions {
		if s.app.root == root {
			return s
		}
	}
	return nil
}

// Tells every session's project list which projects the window has and which is shown.
sessions_sync_list :: proc(st: ^State) {
	roots := make([]string, len(st.sessions), context.temp_allocator)
	for s, i in st.sessions {
		roots[i] = s.app.root
	}
	nav.projects_set_window(&st.app, roots, session_index(st, st.sess))
}

// Shows session `s`: the shown one's terminal is hidden (its shell keeps running), and
// `s` comes back as it was left: its file, place, panels, and its terminal panel.
session_activate :: proc(st: ^State, s: ^Session) {
	if s == nil || s == st.sess {
		return
	}
	nav.changes_auto_show_disarm(&st.app) // left before its first Git read: it shows nothing later
	old := &st.term
	old.drag = false
	old.hover, old.hover_pane = .None, nil
	terminal_release_all(old)
	terminal_park(old)
	st.sess = s
	t := &st.term
	terminal_reap(t) // shells that ended while it was hidden
	if t.shown && t.ngroups == 0 {
		t.shown, t.keys = false, false
	}
	panes_layout(st)
	terminal_keys(st, t.keys)
	// The pointer state belongs to what was drawn before.
	mouse.drag, mouse.drag_bar, mouse.on_bar = .None, .None, .None
	mouse.tree_row, mouse.on_button, mouse.on_divider, mouse.on_pane_divider = 0, false, false, false
	mouse.middle_tab = nil
	pane_mouse.row, pane_mouse.title, pane_mouse.laid_rev = 0, 0, -1
	sessions_sync_list(st)
	switcher_update(st)
	st.dirty = true
}

// Opens `dir` in this window: shows it when it is open here, else adds it. Records it
// in the recent list. With `file` (relative to `dir`), that file is shown there (a new
// project then opens it instead of its README). A new project opened without a file
// shows its Git changes once when it has some (`changes`; nav.changes_auto_show_arm).
project_open_here :: proc(st: ^State, dir: string, file := "", changes := true) {
	if !project_launchable(st, dir) {
		return
	}
	root := strings.trim_right(dir, "/") if len(dir) > 1 else dir
	nav.recent_add(st.app.projects.path, root)
	if s := session_of(st, root); s != nil {
		session_activate(st, s)
	} else {
		added := session_new(st, root, readme = len(file) == 0)
		if changes && len(file) == 0 {
			nav.changes_auto_show_arm(&added.app)
		}
		session_activate(st, added)
		nav.set_message(&st.app, "%s added to this window (%d projects): Cmd-Shift-O switches", nav.project_name(root), len(st.sessions))
	}
	if len(file) > 0 {
		project_show_file(st, file)
	}
}

// Opens `dir` in this window without recording it in the recent list (a PR review
// worktree is not one of the user's projects), or finds it when it is open here. Not
// shown yet: the caller sets it up, then session_activate.
project_open_unrecorded :: proc(st: ^State, dir: string) -> ^Session {
	if !project_launchable(st, dir) {
		return nil
	}
	root := strings.trim_right(dir, "/") if len(dir) > 1 else dir
	if s := session_of(st, root); s != nil {
		return s
	}
	return session_new(st, root, readme = false)
}

// Shows `rel` (a file of the shown project) in the code, with the keyboard there.
project_show_file :: proc(st: ^State, rel: string) {
	app := &st.app
	for _ in 0 ..< 4 {
		if !nav.close_panel(app) {
			break
		}
	}
	if !nav.open_path(app, rel) {
		return // the reason is in the message
	}
	app.mode = .Normal
	app.chat.keys = false
	if st.term.keys {
		terminal_keys(st, false)
	}
	nav.set_message(app, "%s", rel)
}

// Closes the session of folder `root`. Asks first while its shell runs; keeps the last
// one. Returns true when it was closed.
project_close :: proc(st: ^State, root: string) -> bool {
	s := session_of(st, root)
	if s == nil {
		return false
	}
	name := nav.project_name(root)
	if len(st.sessions) == 1 {
		nav.set_message(&st.app, "%s is the only project in this window: Cmd-Q quits zdit", name)
		return false
	}
	t := &s.term
	if terminal_running(t) {
		ask := st.ask if st.ask != nil else ask_alert
		title := fmt.tprintf("Close %s and stop its terminal?", name)
		info := "Its shell is still running. Closing the project ends the shell and every job in it (for example lazygit or zdx). Files are not changed."
		if !ask(title, info, "Close Project") {
			nav.set_message(&st.app, "%s stays open", name)
			return false
		}
	}
	if !confirm_drop_all(st, fmt.tprintf("Close %s", name), {s}) {
		return false
	}
	i := session_index(st, s)
	if s == st.sess {
		session_activate(st, st.sessions[i - 1 if i > 0 else 1])
	}
	ordered_remove(&st.sessions, i)
	terminal_destroy(t)
	if t.divider != nil {
		msgSend(nil, t.divider, "removeFromSuperview")
		t.divider->release()
	}
	nav.app_destroy(&s.app)
	free(s)
	sessions_sync_list(st)
	nav.set_message(&st.app, "%s closed (%d %s in this window)", name, len(st.sessions), "project" if len(st.sessions) == 1 else "projects")
	st.dirty = true
	return true
}

// Ticks the terminals of the hidden sessions that asked (their shells and jobs go on),
// and frees one whose shell exited (checked each pass: libghostty may not report it
// for a hidden surface). A clipboard request waits until it is shown.
sessions_background :: proc(st: ^State) {
	for s in st.sessions {
		if s == st.sess {
			continue
		}
		t := &s.term
		if t.app == nil {
			continue
		}
		if sync.atomic_load(&t.wake_pending) {
			terminal_tick(t)
		}
		// libghostty may not ask to close a hidden surface whose shell ended: each
		// hidden shell is asked (terminal_reap).
		if terminal_reap(t) > 0 && t.ngroups == 0 {
			t.shown, t.keys = false, false
		}
	}
}

// A modal alert with `yes` and Cancel; true for `yes`.
ask_alert :: proc(title, info, yes: string) -> bool {
	NS.scoped_autoreleasepool()
	alert := msgSend(^NS.Object, msgSend(^NS.Object, NSAlert, "alloc"), "init")
	defer msgSend(nil, alert, "release")
	ns_title := NS.String.alloc()->initWithOdinString(title)
	defer ns_title->release()
	msgSend(nil, alert, "setMessageText:", ns_title)
	ns_info := NS.String.alloc()->initWithOdinString(info)
	defer ns_info->release()
	msgSend(nil, alert, "setInformativeText:", ns_info)
	for b in ([]string{yes, "Cancel"}) {
		ns := NS.String.alloc()->initWithOdinString(b)
		defer ns->release()
		msgSend(^NS.Object, alert, "addButtonWithTitle:", ns)
	}
	FIRST_BUTTON :: 1000 // NSAlertFirstButtonReturn
	return msgSend(NS.Integer, alert, "runModal") == FIRST_BUTTON
}
