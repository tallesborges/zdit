package main

import "base:runtime"
import "core:fmt"
import "core:strings"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The app's part of editing (navcore/edit.odin): Cmd-S with its question when the file
// changed on disk, Cmd-V from the clipboard, and a question before unsaved edits are
// dropped: closing their tab, closing their project, quitting, closing the window.

paste_text :: proc(allocator: runtime.Allocator) -> (string, bool) {
	return clipboard_read(allocator)
}

// Cmd-S.
edit_save_key :: proc(st: ^State) {
	app := &st.app
	if nav.edit_save(app) != .Conflict {
		return
	}
	ask := st.ask if st.ask != nil else ask_alert
	path := app.doc.path
	title := fmt.tprintf("%s changed on disk. Overwrite it with your edits?", path)
	info := "Another program changed the file after your edits started. Overwrite replaces that change with your version. Cancel saves nothing: your edits stay here, unsaved."
	if ask(title, info, "Overwrite") {
		nav.edit_save(app, force = true)
	} else {
		nav.set_message(app, "%s: not saved; your edits stay", path)
	}
}

// Before document `d` of `app` closes: true when it has no unsaved edits, or the user
// chose to drop them (then they are dropped).
confirm_drop_doc :: proc(st: ^State, app: ^nav.App, d: ^nav.Document) -> bool {
	if !nav.doc_dirty(app, d) {
		return true
	}
	ask := st.ask if st.ask != nil else ask_alert
	title := fmt.tprintf("Close %s without saving?", d.path)
	info := "It has edits that are not saved. Closing drops them. Cancel keeps it open (Cmd-S saves)."
	if !ask(title, info, "Close Without Saving") {
		nav.set_message(app, "%s stays open with its edits", d.path)
		return false
	}
	nav.edit_discard(app, d)
	return true
}

// Space b o (navcore sets app.close_others): the other tabs of the shown project close.
// When some have unsaved edits, one question first: Cancel keeps every tab and every
// edit; the answer drops those edits, then the tabs close. Nothing is saved.
tabs_after :: proc(st: ^State) {
	app := &st.app
	if !app.close_others {
		return
	}
	app.close_others = false
	st.dirty = true
	dirty := make([dynamic]^nav.Document, context.temp_allocator)
	for d in nav.tab_others(app) {
		if nav.doc_dirty(app, d) {
			append(&dirty, d)
		}
	}
	if len(dirty) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		for d in dirty[:min(len(dirty), 5)] {
			append(&names, d.path)
		}
		list := strings.join(names[:], ", ", context.temp_allocator)
		if len(dirty) > 5 {
			list = fmt.tprintf("%s, and %d more", list, len(dirty) - 5)
		}
		n := len(nav.tab_others(app))
		ask := st.ask if st.ask != nil else ask_alert
		title := fmt.tprintf("Close %d other %s without saving %d %s?", n, "tab" if n == 1 else "tabs", len(dirty), "file" if len(dirty) == 1 else "files")
		info := fmt.tprintf("Unsaved edits: %s. They are dropped. Cancel keeps every tab open (Cmd-S saves).", list)
		if !ask(title, info, "Close Without Saving") {
			nav.set_message(app, "no tab closed: %d with unsaved edits", len(dirty))
			return
		}
		for d in dirty {
			nav.edit_discard(app, d)
		}
	}
	nav.tab_close_others(app)
}

// Before the projects in `sessions` end (`what`: "Quit zdit", "Close the window", ...):
// true when none has unsaved edits, or the user chose to drop them.
confirm_drop_all :: proc(st: ^State, what: string, sessions: []^Session) -> bool {
	files := make([dynamic]string, context.temp_allocator)
	for s in sessions {
		for p in nav.edit_dirty_paths(&s.app) {
			append(&files, p)
		}
	}
	boxes := 0
	for s in sessions {
		boxes += nav.prr_unsent(&s.app)
	}
	if len(files) == 0 && boxes == 0 {
		return true
	}
	ask := st.ask if st.ask != nil else ask_alert
	if len(files) == 0 {
		// Only a PR review's unsent comment, reply, or summary text (never sent to GitHub).
		title := fmt.tprintf("%s and drop %d unsent review %s?", what, boxes, "box" if boxes == 1 else "boxes")
		info := "A PR review has comment, reply, or summary text that was not saved to GitHub. It is dropped. Cancel keeps it (Ctrl-Enter in its box saves it as a draft)."
		if !ask(title, info, "Drop Text") {
			nav.set_message(&st.app, "not closed: a PR review has unsent text")
			return false
		}
		return true
	}
	list := strings.join(files[:min(len(files), 5)], ", ", context.temp_allocator)
	if len(files) > 5 {
		list = fmt.tprintf("%s, and %d more", list, len(files) - 5)
	}
	title := fmt.tprintf("%s without saving %d %s?", what, len(files), "file" if len(files) == 1 else "files")
	info := fmt.tprintf("Unsaved edits: %s. They are dropped. Cancel keeps them (Cmd-S saves).%s", list, " Unsent PR review text is dropped too." if boxes > 0 else "")
	verb := what[:max(strings.index_byte(what, ' '), 0)] if strings.index_byte(what, ' ') > 0 else what
	if !ask(title, info, fmt.tprintf("%s Without Saving", verb)) {
		nav.set_message(&st.app, "not closed: %d %s with unsaved edits", len(files), "file" if len(files) == 1 else "files")
		return false
	}
	return true
}

// The window's close button asks too (Cmd-Q and Cmd-W ask in run_global).
window_guard_install :: proc(st: ^State) {
	cls := NS.objc_lookUpClass("ZditWindowGuard")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSObject"), "ZditWindowGuard", 0)
		should_close :: proc "c" (self: NS.id, cmd: NS.SEL, sender: NS.id) -> NS.BOOL {
			context = runtime.default_context()
			st := the_state
			if st == nil {
				return true
			}
			return NS.BOOL(confirm_drop_all(st, "Close the window", st.sessions[:]))
		}
		NS.class_addMethod(cls, NS.sel_registerName("windowShouldClose:"), cast(NS.IMP)should_close, "B@:@")
		NS.objc_registerClassPair(cls)
	}
	guard := msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(cls, 0)), "init")
	msgSend(nil, st.window, "setDelegate:", guard)
}
