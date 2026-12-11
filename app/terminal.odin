package main

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"

// The terminal panel: libghostty shells under the navigator, as wide as the window.
// Cmd-J shows or hides it; Ctrl-` moves the keyboard between it and the navigator. The
// first shell starts in the project root the first time the panel opens. With the
// terminal shown, Cmd-N adds a shell in a new tab of the focused group, and Cmd-D splits
// it right: a second group of tabs beside the first (two at most, no other directions).
// A click on a tab shows it; a click on a shell gives it the keyboard. While there is
// more than one shell, each group has a tab bar. Shells stay, with their jobs, while the
// panel is hidden (Cmd-J). Cmd-W closes the shown tab (terminal_close_tab; it asks
// first while something runs there). A shell that exits closes its tab too; a group
// without tabs goes, and the panel closes with the last shell (the next Cmd-J starts a
// new one).
// libghostty owns the PTYs, the emulation, and the drawing (in its own layer in each
// shell's view); zdit's loop gives it keys, mouse events, focus, and sizes. All shells of
// a panel share one libghostty app. Nothing of libghostty runs before the first Cmd-J.
// Ported from zmux (GhosttyHost.swift, TerminalView.swift) through the zdterm spike.

TERMINAL_WAKE_EVENT :: 14 // ApplicationDefined subtype: libghostty asked for a tick

TERM_DIVIDER :: 2.0 // points: the line between the navigator and the terminal
TERM_DIVIDER_SLOP :: 4.0 // points on each side of it that start a drag
TERM_MIN :: 80.0 // points
NAV_MIN :: 200.0 // points kept for the navigator: a docked result list needs rows
TERM_SPLIT :: 0.4 // the terminal's share of the window height at first
TERM_GROUPS_MAX :: 2 // Cmd-D: one split, right
TERM_GROUP_MIN :: 200.0 // points: a split needs this much width for each group
TERM_TABBAR_H :: 24.0 // points: a group's tab bar (shown with more than one shell)
TERM_SPLIT_LINE :: 1.0 // points: the line between two groups
TERM_TAB_MIN :: 64.0 // points: a tab's width
TERM_TAB_MAX :: 180.0

KEY_GRAVE :: 50 // the ` key (US position)

// One shell: its libghostty surface and view, and what was told to libghostty about it.
Term_Pane :: struct {
	term:        ^Terminal, // the panel it belongs to
	surface:     G_Surface, // nil: not started, or freed
	view:        ^NS.View, // libghostty's view (it makes it layer-hosting)
	number:      int, // the tab's name when the shell set no title: "Terminal 2"
	opened_ns:   i64, // when its shell was asked for (terminal_close.odin finds the shell by it)
	shell_pid:   i32, // its shell's process, once found; 0 before
	title:       string, // the shell's title (owned, heap allocator), "" until it sets one
	visible:     bool,
	focused:     bool,
	last_px:     [2]int,
	last_scale:  f64,
	forwarded:   [256]bool, // key codes whose press (or modifier) went to this surface
	buttons:     bit_set[G_Mouse_Button], // pressed here, not released yet
	mouse_shape: c.int,
	closed:      bool, // atomic: close_surface_cb (the shell exited, or a key binding)
	confirm:     Terminal_Confirm, // a clipboard request waiting for the user
}

// Tabs side by side with others: one shell shown, the others kept running.
Term_Group :: struct {
	tabs:   [dynamic]^Term_Pane,
	active: int,
	bar:    ^NS.View, // its tab bar (ZditTermTabBar)
}

Terminal :: struct {
	app:            G_App, // nil until the first Cmd-J
	config:         G_Config,
	groups:         [TERM_GROUPS_MAX]Term_Group,
	ngroups:        int,
	focus:          int, // the focused group: its active tab gets the keys
	opened:         int, // shells started (for the tab numbers)
	split_line:     ^NS.View, // between two groups
	divider:        ^NS.View,
	dir:            string, // the project root: where shells start
	shown:          bool, // the panel is on screen
	keys:           bool, // the terminal has the keyboard; else the navigator
	split:          f64, // the terminal's share of the content height
	drag:           bool, // the divider is being dragged
	app_focused:    bool, // what libghostty was told last
	key_owner:      [256]Key_Owner, // the pane that took each held key's press
	hover:          Terminal_Hover, // what the pointer is over
	hover_pane:     ^Term_Pane, // with .Terminal: which shell
	mouse_pane:     ^Term_Pane, // the shell a mouse button went down in (drags and releases go there)
	bars_dirty:     bool, // a title changed: redraw the tab bars
	wake_pending:   bool, // atomic: one wake in the queue at a time
	notify:         proc(), // wakes the main loop; nil in tests (they tick by hand)
	no_user_config: bool, // tests: zdit's settings only
	palette_from:   bool, // the Cmd-P palette was opened from the terminal (palette_after)
	leader:         Leader, // Ctrl-B, then h / l (terminal_leader.odin)
}

Key_Owner :: enum u8 {
	None,
	Navigator,
	Terminal,
}

// A paste or clipboard read that Ghostty wants the user to allow (clipboard-read = ask,
// clipboard-paste-protection). Answered from the main loop (terminal_confirm).
Terminal_Confirm :: struct {
	state: rawptr, // libghostty's request; nil: none
	text:  string, // owned (runtime.heap_allocator: made in a callback)
	req:   c.int, // G_CLIPBOARD_REQUEST_*
}

Terminal_Hover :: enum u8 {
	None, // the navigator, or outside
	Terminal, // a shell (hover_pane)
	Divider,
	Tabs, // a tab bar
}

@(objc_class = "NSWorkspace")
NSWorkspace :: struct {
	using _: NS.Object,
}

// app.open_url: an http or https address in the user's browser, through NSWorkspace.
// Any other scheme is refused here too, so a Markdown link can never run anything else.
web_url_open :: proc(url: string) -> bool {
	lower := strings.to_lower(url, context.temp_allocator)
	if !strings.has_prefix(lower, "http://") && !strings.has_prefix(lower, "https://") {
		return false
	}
	NS.scoped_autoreleasepool()
	s := NS.String.alloc()->initWithOdinString(url)
	defer s->release()
	u := NS.URL.alloc()->initWithString(s)
	if u == nil {
		return false
	}
	defer u->release()
	ws := intrinsics.objc_send(^NS.Object, NSWorkspace, "sharedWorkspace")
	return bool(intrinsics.objc_send(NS.BOOL, ws, "openURL:", u))
}

// ---------------------------------------------------------------- libghostty

// The resources libghostty needs next to the program file: the shell integration and
// themes (<dir>/ghostty) and the xterm-ghostty terminfo entry (<dir>/terminfo).
// Installed: <bin>/../share/zdit; in the build tree: build/share/zdit (tools/ghostty.sh).
// "" when neither is there.
terminal_resources_dir :: proc(exe_dir: string, allocator := context.temp_allocator) -> string {
	for sub in ([]string{"../share/zdit", "share/zdit"}) {
		d := fmt.aprintf("%s/%s", exe_dir, sub, allocator = allocator)
		if os.exists(fmt.tprintf("%s/terminfo/78/xterm-ghostty", d)) && os.is_dir(fmt.tprintf("%s/ghostty/shell-integration", d)) {
			return d
		}
	}
	return ""
}

// The folder of the program file, or "".
exe_dir :: proc() -> string {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		return ""
	}
	i := strings.last_index_byte(exe, '/')
	return exe[:i] if i > 0 else ""
}

// $ZDIT_GHOSTTY_CONFIG, else ~/Library/Application Support/zdit/ghostty: the user's own
// terminal settings, read last.
terminal_user_config :: proc() -> string {
	if p, ok := os.lookup_env("ZDIT_GHOSTTY_CONFIG", context.temp_allocator); ok {
		return p
	}
	home, ok := os.lookup_env("HOME", context.temp_allocator)
	if !ok {
		return ""
	}
	return fmt.tprintf("%s/Library/Application Support/zdit/ghostty", home)
}

@(private = "file")
ghostty_argv := [1]cstring{"zdit"}
@(private = "file")
ghostty_inited: bool // ghostty_init ran (once per process)

// ghostty_init and ghostty_app_new run one at a time: ghostty_app_new reads the keyboard
// layout (Text Input Sources), which aborts when two threads do it at once (tests start
// terminals on several threads; the app only on the main thread).
@(private = "file")
ghostty_start_mutex: sync.Mutex

// Makes the libghostty app. "" on success, else why not.
terminal_start :: proc(t: ^Terminal) -> string {
	if t.app != nil {
		return ""
	}
	sync.mutex_lock(&ghostty_start_mutex)
	defer sync.mutex_unlock(&ghostty_start_mutex)
	res := terminal_resources_dir(exe_dir())
	if !ghostty_inited {
		// Our own resources win over a GHOSTTY_RESOURCES_DIR from the launcher (another
		// Ghostty version). The shell gets it from libghostty, with TERM and TERMINFO.
		if len(res) > 0 {
			_ = os.set_env("GHOSTTY_RESOURCES_DIR", fmt.tprintf("%s/ghostty", res))
		}
		// zmux main.swift: a capability hint from the launcher must not reach the shell.
		_ = os.unset_env("NO_COLOR")
		if ghostty_init(1, &ghostty_argv[0]) != G_SUCCESS {
			return "libghostty did not start (ghostty_init)"
		}
		ghostty_inited = true
	}
	cfg := ghostty_config_new()
	if cfg == nil {
		return "libghostty did not start (config)"
	}
	// The user's Ghostty config, then zdit's settings, then the user's zdit settings.
	if !t.no_user_config {
		ghostty_config_load_default_files(cfg)
		ghostty_config_load_recursive_files(cfg)
	}
	if len(res) > 0 {
		ghostty_config_load_file(cfg, strings.clone_to_cstring(fmt.tprintf("%s/ghostty-config", res), context.temp_allocator))
	}
	if p := terminal_user_config(); !t.no_user_config && len(p) > 0 && os.exists(p) {
		ghostty_config_load_file(cfg, strings.clone_to_cstring(p, context.temp_allocator))
	}
	ghostty_config_finalize(cfg)
	for i in 0 ..< ghostty_config_diagnostics_count(cfg) {
		d := ghostty_config_get_diagnostic(cfg, i)
		if d.message != nil {
			fmt.eprintfln("zdit: terminal config: %s", d.message)
		}
	}
	rt := G_Runtime_Config {
		userdata = t,
		wakeup_cb = proc "c" (userdata: rawptr) {
			// Any thread. The loop ticks the app on the main thread.
			t := (^Terminal)(userdata)
			if !sync.atomic_exchange(&t.wake_pending, true) && t.notify != nil {
				context = runtime.default_context()
				t.notify()
			}
		},
		action_cb = proc "c" (app: G_App, target: G_Target, action: G_Action) -> bool {
			context = runtime.default_context()
			t := (^Terminal)(ghostty_app_userdata(app))
			if target.tag != G_TARGET_SURFACE || target.surface == nil || t == nil {
				return false
			}
			p := (^Term_Pane)(ghostty_surface_userdata(target.surface))
			if p == nil {
				return false
			}
			switch action.tag {
			case G_ACTION_SET_TITLE:
				// The tab's name (the shell's title: the command, the folder).
				delete(p.title, runtime.heap_allocator())
				p.title = strings.clone_from_cstring(action.u.set_title, runtime.heap_allocator()) if action.u.set_title != nil else ""
				t.bars_dirty = true
				return true
			case G_ACTION_MOUSE_SHAPE:
				p.mouse_shape = action.u.mouse_shape
				if t.hover == .Terminal && t.hover_pane == p {
					terminal_cursor(p)
				}
				return true
			case G_ACTION_OPEN_URL:
				u := action.u.open_url
				if u.url == nil {
					return false
				}
				NS.scoped_autoreleasepool()
				s := NS.String.alloc()->initWithOdinString(string(u.url[:u.len]))
				defer s->release()
				url := NS.URL.alloc()->initWithString(s)
				if url == nil {
					return false
				}
				defer url->release()
				ws := intrinsics.objc_send(^NS.Object, NSWorkspace, "sharedWorkspace")
				return bool(intrinsics.objc_send(NS.BOOL, ws, "openURL:", url))
			}
			return false
		},
		// The clipboard and close callbacks get the surface's userdata: its ^Term_Pane
		// (terminal_open).
		read_clipboard_cb = proc "c" (userdata: rawptr, loc: c.int, state: rawptr) -> bool {
			context = runtime.default_context()
			p := (^Term_Pane)(userdata)
			NS.scoped_autoreleasepool()
			pb := pasteboard()
			if pb == nil || p.surface == nil {
				return false
			}
			s := intrinsics.objc_send(^NS.String, pb, "stringForType:", NS.AT(PASTEBOARD_TEXT))
			if s == nil {
				return false
			}
			ghostty_surface_complete_clipboard_request(p.surface, s->UTF8String(), state, false)
			return true
		},
		confirm_read_clipboard_cb = proc "c" (userdata: rawptr, text: cstring, state: rawptr, req: c.int) {
			// Ghostty asks before an unsafe paste or a program's clipboard read. The main
			// loop asks the user (terminal_confirm); one request at a time per shell, as
			// Ghostty's app: another one meanwhile gets nothing.
			p := (^Term_Pane)(userdata)
			if p.surface == nil {
				return
			}
			if p.confirm.state != nil || text == nil {
				ghostty_surface_complete_clipboard_request(p.surface, "", state, true)
				return
			}
			context = runtime.default_context()
			p.confirm = {state, strings.clone_from_cstring(text, runtime.heap_allocator()), req}
			if p.term.notify != nil {
				p.term.notify()
			}
		},
		write_clipboard_cb = proc "c" (userdata: rawptr, loc: c.int, content: [^]G_Clipboard_Content, count: c.size_t, confirm: bool) {
			// confirm: a program's write with clipboard-write = ask; not written.
			if confirm {
				return
			}
			context = runtime.default_context()
			for i in 0 ..< int(count) {
				item := content[i]
				if item.mime != nil && item.data != nil && string(item.mime) == "text/plain" {
					clipboard_copy(string(item.data))
					return
				}
			}
		},
		close_surface_cb = proc "c" (userdata: rawptr, process_alive: bool) {
			// process_alive is Ghostty's "needs confirm", false at a shell prompt too:
			// terminal_loop asks ghostty_surface_process_exited instead.
			p := (^Term_Pane)(userdata)
			sync.atomic_store(&p.closed, true)
			if p.term.notify != nil {
				context = runtime.default_context()
				p.term.notify()
			}
		},
	}
	t.app = ghostty_app_new(&rt, cfg)
	if t.app == nil {
		ghostty_config_free(cfg)
		return "libghostty did not start (app)"
	}
	t.config = cfg
	t.app_focused = true // libghostty's starting value; terminal_sync_focus sends the real one
	return ""
}

terminal_tick :: proc(t: ^Terminal) {
	sync.atomic_store(&t.wake_pending, false)
	if t.app != nil {
		ghostty_app_tick(t.app)
	}
}

// A new shell's place: a pane with its own view (libghostty's layer in it), not started.
pane_new :: proc(t: ^Terminal) -> ^Term_Pane {
	p := new(Term_Pane)
	p.term = t
	t.opened += 1
	p.number = t.opened
	p.view = terminal_view_new(p)
	return p
}

// Starts a shell in t.dir in p.view. command: "" for the user's login shell. "" on
// success, else why not.
terminal_open :: proc(t: ^Terminal, p: ^Term_Pane, scale: f64, command := "") -> string {
	cfg := ghostty_surface_config_new()
	cfg.userdata = p
	cfg.platform_tag = G_PLATFORM_MACOS
	cfg.nsview = p.view
	cfg.scale_factor = scale
	if len(t.dir) > 0 {
		cfg.working_directory = strings.clone_to_cstring(t.dir, context.temp_allocator)
	}
	if len(command) > 0 {
		cfg.command = strings.clone_to_cstring(command, context.temp_allocator)
	}
	pane_register(p) // before the shell can start: its start time comes after this
	p.surface = ghostty_surface_new(t.app, &cfg)
	if p.surface == nil {
		return "the shell did not start (ghostty_surface_new)"
	}
	sync.atomic_store(&p.closed, false)
	// A new surface starts visible and focused in libghostty; say what is true.
	p.visible, p.focused = false, false
	ghostty_surface_set_occlusion(p.surface, false)
	ghostty_surface_set_focus(p.surface, false)
	p.last_px, p.last_scale = {}, 0
	p.forwarded = {}
	p.buttons = {}
	return ""
}

// Ends the shell and drops its view and the pane: libghostty's layer in the view keeps a
// pointer to the freed renderer, so a new shell gets a new view (as zmux makes a view
// per surface).
pane_free :: proc(p: ^Term_Pane) {
	if p.confirm.state != nil {
		if p.surface != nil {
			ghostty_surface_complete_clipboard_request(p.surface, "", p.confirm.state, true)
		}
		delete(p.confirm.text, runtime.heap_allocator())
		p.confirm = {}
	}
	if p.surface != nil {
		ghostty_surface_free(p.surface)
		p.surface = nil
	}
	if p.view != nil {
		msgSend(nil, p.view, "removeFromSuperview")
		p.view->release()
		p.view = nil
	}
	delete(p.title, runtime.heap_allocator())
	pane_unregister(p)
	t := p.term
	if t.hover_pane == p {
		t.hover_pane = nil
		if t.hover == .Terminal {
			t.hover = .None
		}
	}
	if t.mouse_pane == p {
		t.mouse_pane = nil
	}
	free(p)
}

// The shell that gets the keys: the focused group's active tab; nil when there is none.
terminal_active :: proc(t: ^Terminal) -> ^Term_Pane {
	if t.focus < 0 || t.focus >= t.ngroups {
		return nil
	}
	g := &t.groups[t.focus]
	if g.active < 0 || g.active >= len(g.tabs) {
		return nil
	}
	return g.tabs[g.active]
}

// How many shells the panel has.
terminal_count :: proc(t: ^Terminal) -> int {
	n := 0
	for g in t.groups[:t.ngroups] {
		n += len(g.tabs)
	}
	return n
}

// Whether one of the panel's shells still runs (closing it would end the shell).
terminal_running :: proc(t: ^Terminal) -> bool {
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			if p.surface != nil && !ghostty_surface_process_exited(p.surface) {
				return true
			}
		}
	}
	return false
}

// Adds pane `p` as the active tab of group `gi` (a new group when gi == ngroups).
terminal_add_pane :: proc(t: ^Terminal, gi: int, p: ^Term_Pane) {
	if gi >= t.ngroups {
		t.ngroups = gi + 1
	}
	g := &t.groups[gi]
	append(&g.tabs, p)
	g.active = len(g.tabs) - 1
	t.focus = gi
	t.bars_dirty = true
}

// Takes pane `p` out of its group and frees it. A group without tabs goes; the other
// group then takes its place. The next tab (else the previous) becomes active.
terminal_remove_pane :: proc(t: ^Terminal, p: ^Term_Pane) {
	for gi in 0 ..< t.ngroups {
		g := &t.groups[gi]
		for q, k in g.tabs {
			if q != p {
				continue
			}
			ordered_remove(&g.tabs, k)
			pane_free(p)
			if len(g.tabs) > 0 {
				if g.active > k || g.active >= len(g.tabs) {
					g.active = max(g.active - 1, 0)
				}
			} else {
				delete(g.tabs)
				bar := g.bar
				for j in gi ..< t.ngroups - 1 {
					t.groups[j] = t.groups[j + 1]
				}
				t.groups[t.ngroups - 1] = {}
				t.ngroups -= 1
				if bar != nil {
					msgSend(nil, bar, "removeFromSuperview")
					bar->release()
				}
				if t.focus >= gi {
					t.focus = max(t.focus - 1, 0)
				}
			}
			t.focus = clamp(t.focus, 0, max(t.ngroups - 1, 0))
			t.bars_dirty = true
			return
		}
	}
}

// Ends every shell of the panel and drops their views and tab bars.
terminal_free :: proc(t: ^Terminal) {
	// Every group has a tab (an empty one goes), so this ends.
	for t.ngroups > 0 {
		g := &t.groups[t.ngroups - 1]
		terminal_remove_pane(t, g.tabs[len(g.tabs) - 1])
	}
	t.hover, t.hover_pane, t.mouse_pane = .None, nil, nil
}

terminal_destroy :: proc(t: ^Terminal) {
	terminal_free(t)
	if t.split_line != nil {
		msgSend(nil, t.split_line, "removeFromSuperview")
		t.split_line->release()
		t.split_line = nil
	}
	if t.app != nil {
		ghostty_app_free(t.app)
		t.app = nil
	}
	if t.config != nil {
		ghostty_config_free(t.config)
		t.config = nil
	}
}

// Sends the view's size in device pixels and the scale, when they changed and the
// surface is visible (zmux: TerminalView.flushGeometry).
terminal_sync_geometry :: proc(p: ^Term_Pane) {
	if !p.visible || p.surface == nil || p.view == nil {
		return
	}
	window := intrinsics.objc_send(^NS.Window, p.view, "window")
	if window == nil {
		return
	}
	scale := f64(window->backingScaleFactor())
	size := intrinsics.objc_send(NS.Size, p.view, "convertSizeToBacking:", p.view->bounds().size)
	terminal_set_size(p, int(size.width), int(size.height), scale)
}

terminal_set_size :: proc(p: ^Term_Pane, w, h: int, scale: f64) {
	px := [2]int{w, h}
	if p.surface == nil || px.x < 1 || px.y < 1 || (px == p.last_px && scale == p.last_scale) {
		return
	}
	p.last_px, p.last_scale = px, scale
	if p.view != nil {
		if layer := p.view->layer(); layer != nil {
			intrinsics.objc_send(nil, layer, "setContentsScale:", NS.Float(scale))
		}
	}
	ghostty_surface_set_content_scale(p.surface, scale, scale)
	ghostty_surface_set_size(p.surface, u32(px.x), u32(px.y))
}

// Hidden keeps the surface, the PTY, and the shell; libghostty only stops drawing
// (ghostty_surface_set_occlusion takes "visible").
terminal_set_visible :: proc(p: ^Term_Pane, visible: bool) {
	if p.surface == nil || p.visible == visible {
		return
	}
	p.visible = visible
	ghostty_surface_set_occlusion(p.surface, visible)
	if visible {
		terminal_sync_geometry(p)
	} else {
		terminal_set_focused(p, false)
	}
}

terminal_set_focused :: proc(p: ^Term_Pane, focused: bool) {
	if p.surface == nil || p.focused == focused {
		return
	}
	p.focused = focused
	ghostty_surface_set_focus(p.surface, focused)
}

// ---------------------------------------------------------------- the views

// An NSView subclass with only: a flipped coordinate system (libghostty takes mouse
// points from the top left, as zmux), and the new size sent from setFrameSize:, so the
// grid follows a live window resize (AppKit runs its own loop then, not zdit's).
@(private = "file")
terminal_view_new :: proc(p: ^Term_Pane) -> ^NS.View {
	// Tests make views from several threads: the class is registered once.
	sync.mutex_lock(&view_class_mutex)
	defer sync.mutex_unlock(&view_class_mutex)
	cls := NS.objc_lookUpClass("ZditTerminalView")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSView"), "ZditTerminalView", 0)
		NS.class_addIvar(cls, "zdit_pane", size_of(rawptr), 3, "^v")
		set_frame_size :: proc "c" (self: NS.id, cmd: NS.SEL, size: NS.Size) {
			super := cast(proc "c" (_: NS.id, _: NS.SEL, _: NS.Size))NS.class_getMethodImplementation(NS.objc_lookUpClass("NSView"), cmd)
			super(self, cmd, size)
			context = runtime.default_context()
			if p := pane_of(self); p != nil {
				terminal_sync_geometry(p)
			}
		}
		backing_changed :: proc "c" (self: NS.id, cmd: NS.SEL) {
			super := cast(proc "c" (_: NS.id, _: NS.SEL))NS.class_getMethodImplementation(NS.objc_lookUpClass("NSView"), cmd)
			super(self, cmd)
			context = runtime.default_context()
			if p := pane_of(self); p != nil {
				terminal_sync_geometry(p)
			}
		}
		is_flipped :: proc "c" (self: NS.id, cmd: NS.SEL) -> NS.BOOL {
			return true
		}
		NS.class_addMethod(cls, NS.sel_registerName("setFrameSize:"), cast(NS.IMP)set_frame_size, "v@:{CGSize=dd}")
		NS.class_addMethod(cls, NS.sel_registerName("viewDidChangeBackingProperties"), cast(NS.IMP)backing_changed, "v@:")
		NS.class_addMethod(cls, NS.sel_registerName("isFlipped"), cast(NS.IMP)is_flipped, "B@:")
		NS.objc_registerClassPair(cls)
	}
	v := intrinsics.objc_send(^NS.View, (^NS.Object)(NS.class_createInstance(cls, 0)), "initWithFrame:", NS.Rect{{0, 0}, {100, 100}})
	NS.object_setInstanceVariable(v, "zdit_pane", p)
	return v
}

@(private = "file")
view_class_mutex: sync.Mutex

@(private = "file")
pane_of :: proc "contextless" (view: NS.id) -> ^Term_Pane {
	p: rawptr
	NS.object_getInstanceVariable(view, "zdit_pane", &p)
	return (^Term_Pane)(p)
}

// A group's tab bar: a flipped view that draws the group's tabs (term_tabs_draw) when
// AppKit asks. Clicks are zdit's (terminal_mouse_event).
@(private = "file")
tab_bar_new :: proc(t: ^Terminal) -> ^NS.View {
	sync.mutex_lock(&view_class_mutex)
	defer sync.mutex_unlock(&view_class_mutex)
	cls := NS.objc_lookUpClass("ZditTermTabBar")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSView"), "ZditTermTabBar", 0)
		NS.class_addIvar(cls, "zdit_term", size_of(rawptr), 3, "^v")
		draw :: proc "c" (self: NS.id, cmd: NS.SEL, dirty: NS.Rect) {
			context = runtime.default_context()
			p: rawptr
			NS.object_getInstanceVariable(self, "zdit_term", &p)
			if t := (^Terminal)(p); t != nil {
				for g, gi in t.groups[:t.ngroups] {
					if g.bar == (^NS.View)(self) {
						term_tabs_draw(t, gi, f64(msgSend(NS.Rect, (^NS.View)(self), "bounds").size.width))
					}
				}
			}
		}
		is_flipped :: proc "c" (self: NS.id, cmd: NS.SEL) -> NS.BOOL {
			return true
		}
		NS.class_addMethod(cls, NS.sel_registerName("drawRect:"), cast(NS.IMP)draw, "v@:{CGRect={CGPoint=dd}{CGSize=dd}}")
		NS.class_addMethod(cls, NS.sel_registerName("isFlipped"), cast(NS.IMP)is_flipped, "B@:")
		NS.objc_registerClassPair(cls)
	}
	v := intrinsics.objc_send(^NS.View, (^NS.Object)(NS.class_createInstance(cls, 0)), "initWithFrame:", NS.Rect{{0, 0}, {100, TERM_TABBAR_H}})
	NS.object_setInstanceVariable(v, "zdit_term", t)
	return v
}

// The width of each of `n` tabs in a bar `w` points wide.
term_tab_width :: proc(w: f64, n: int) -> f64 {
	if n <= 0 {
		return 0
	}
	return clamp(w / f64(n), min(TERM_TAB_MIN, w / f64(n)), TERM_TAB_MAX)
}

// The tab under x (points from the bar's left edge), or -1.
term_tab_at :: proc(w: f64, n: int, x: f64) -> int {
	tw := term_tab_width(w, n)
	if tw <= 0 || x < 0 {
		return -1
	}
	i := int(x / tw)
	return i if i < n else -1
}

// A tab's name: the shell's title, else "Terminal N".
term_tab_name :: proc(p: ^Term_Pane) -> string {
	return p.title if len(p.title) > 0 else fmt.tprintf("Terminal %d", p.number)
}

C_TERM_TAB_TEXT :: Color{150, 156, 168, 255}

@(objc_class = "NSMutableParagraphStyle")
NSMutableParagraphStyle :: struct {
	using _: NS.Object,
}

// Draws group gi's tabs into the current graphics context (its bar's drawRect:): each
// tab's name, the active one on the code background with a line under it (the accent
// while the group has the keyboard), lines between tabs.
@(private = "file")
term_tabs_draw :: proc(t: ^Terminal, gi: int, w: f64) {
	ns_color :: proc(c: Color) -> ^NS.Color {
		return NS.Color.colorWithSRGBRed(NS.Float(c.r) / 255, NS.Float(c.g) / 255, NS.Float(c.b) / 255, 1)
	}
	fill :: proc(c: Color, r: NS.Rect) {
		msgSend(nil, ns_color(c), "setFill")
		msgSend(nil, msgSend(^NS.Object, NSBezierPath, "bezierPathWithRect:", r), "fill")
	}
	g := &t.groups[gi]
	fill(C_PANEL, {{0, 0}, {NS.Float(w), TERM_TABBAR_H}})
	fill(C_BORDER, {{0, TERM_TABBAR_H - 1}, {NS.Float(w), 1}})
	n := len(g.tabs)
	tw := term_tab_width(w, n)
	font := msgSend(^NS.Object, NSFont, "systemFontOfSize:", NS.Float(11))
	for p, i in g.tabs {
		x := f64(i) * tw
		active := i == g.active
		if active {
			fill(C_BG, {{NS.Float(x), 0}, {NS.Float(tw), TERM_TABBAR_H}})
			focused := t.keys && gi == t.focus
			fill(C_ACCENT if focused else C_DIM, {{NS.Float(x), TERM_TABBAR_H - 2}, {NS.Float(tw), 2}})
		}
		if i > 0 {
			fill(C_BORDER, {{NS.Float(x), 4}, {1, TERM_TABBAR_H - 8}})
		}
		name := NS.String.alloc()->initWithOdinString(term_tab_name(p))
		defer name->release()
		para := msgSend(^NS.Object, msgSend(^NS.Object, NSMutableParagraphStyle, "alloc"), "init")
		defer msgSend(nil, para, "release")
		msgSend(nil, para, "setLineBreakMode:", NS.UInteger(4)) // NSLineBreakByTruncatingTail
		keys := [3]^NS.Object{NS.AT("NSFont"), NS.AT("NSColor"), NS.AT("NSParagraphStyle")}
		vals := [3]^NS.Object{font, ns_color(C_FG if active else C_TERM_TAB_TEXT), para}
		all := NS.Dictionary.dictionaryWithObjects(raw_data(vals[:]), raw_data(keys[:]), 3)
		msgSend(nil, name, "drawInRect:withAttributes:", NS.Rect{{NS.Float(x + 10), 5}, {NS.Float(max(tw - 20, 1)), TERM_TABBAR_H - 8}}, all)
	}
}

// Pointer moves over the terminal and the divider (the navigator's own tracking area
// covers only its view).
@(private = "file")
track_mouse :: proc(v: ^NS.View) {
	MOUSE_ENTERED_AND_EXITED :: 0x01
	MOUSE_MOVED :: 0x02
	ACTIVE_IN_KEY_WINDOW :: 0x20
	IN_VISIBLE_RECT :: 0x200
	opts := NS.UInteger(MOUSE_ENTERED_AND_EXITED | MOUSE_MOVED | ACTIVE_IN_KEY_WINDOW | IN_VISIBLE_RECT)
	area := msgSend(^Tracking_Area, Tracking_Area, "alloc")
	area = msgSend(^Tracking_Area, area, "initWithRect:options:owner:userInfo:", NS.Rect{}, opts, v, NS.id(nil))
	msgSend(nil, v, "addTrackingArea:", area)
}

// The window's content view: a plain container that frames the navigator's Metal view
// and the terminal's view side by side (libghostty owns its view's layer, so the two
// cannot share one view). AppKit calls resizeSubviewsWithOldSize: during a live resize
// too, while zdit's loop waits in AppKit's tracking loop.
container_view_new :: proc(frame: NS.Rect) -> ^NS.View {
	cls := NS.objc_lookUpClass("ZditContainerView")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSView"), "ZditContainerView", 0)
		resize :: proc "c" (self: NS.id, cmd: NS.SEL, old: NS.Size) {
			context = runtime.default_context()
			if st := the_state; st != nil {
				panes_layout(st)
			}
		}
		NS.class_addMethod(cls, NS.sel_registerName("resizeSubviewsWithOldSize:"), cast(NS.IMP)resize, "v@:{CGSize=dd}")
		NS.objc_registerClassPair(cls)
	}
	return msgSend(^NS.View, (^NS.Object)(NS.class_createInstance(cls, 0)), "initWithFrame:", frame)
}

// The State the container lays out (one window per process).
the_state: ^State

// ---------------------------------------------------------------- layout

// The terminal's height in points for a content height h, kept between TERM_MIN and
// what leaves NAV_MIN for the navigator (a short window: the navigator gets the rest).
terminal_height :: proc(split, h: f64) -> f64 {
	most := max(TERM_MIN, h - TERM_DIVIDER - NAV_MIN)
	return clamp(split * h, TERM_MIN, most)
}

// Where the panel's parts go in a content area w x h points (y up), for `ngroups`
// groups, with tab bars or not.
Term_Frames :: struct {
	nav:     NS.Rect,
	divider: NS.Rect,
	split:   NS.Rect, // the line between two groups (zero with one)
	bars:    [TERM_GROUPS_MAX]NS.Rect, // each group's tab bar (zero height without bars)
	panes:   [TERM_GROUPS_MAX]NS.Rect, // each group's shown shell
}

term_frames :: proc(w, h, split: f64, ngroups: int, bars: bool) -> (f: Term_Frames) {
	th := terminal_height(split, h)
	f.nav = rect(0, th + TERM_DIVIDER, w, max(h - th - TERM_DIVIDER, 1))
	f.divider = rect(0, th, w, TERM_DIVIDER)
	n := clamp(ngroups, 1, TERM_GROUPS_MAX)
	bar_h := TERM_TABBAR_H if bars else 0
	line := TERM_SPLIT_LINE if n > 1 else 0
	gw := max((w - line) / f64(n), 1)
	for i in 0 ..< n {
		x := f64(i) * (gw + line)
		f.bars[i] = rect(x, th - bar_h, gw, bar_h)
		f.panes[i] = rect(x, 0, gw, max(th - bar_h, 1))
	}
	if n > 1 {
		f.split = rect(gw, 0, line, th)
	}
	return
}

@(private = "file")
rect :: proc(x, y, w, h: f64) -> NS.Rect {
	return {{NS.Float(x), NS.Float(y)}, {NS.Float(w), NS.Float(h)}}
}

// Frames the navigator, the divider, the groups' tab bars and shown shells, and the line
// between the groups in the content view (points, y up). The other tabs' views are
// hidden, and so is everything of the panel while it is hidden. Called on each change
// and by the container during a live resize.
panes_layout :: proc(st: ^State) {
	t := &st.term
	shown := t.shown && t.ngroups > 0
	// Which shells libghostty draws: the shown one of each group (also without a window).
	for g in t.groups[:t.ngroups] {
		for p, k in g.tabs {
			terminal_set_visible(p, shown && k == g.active)
		}
	}
	content := st.window->contentView() if st.window != nil else nil
	if content == nil || st.view == nil {
		return
	}
	b := content->bounds()
	w, h := f64(b.size.width), f64(b.size.height)
	bars := terminal_count(t) > 1
	f := term_frames(w, h, t.split, t.ngroups, bars)
	if !shown {
		set_frame(st.view, 0, 0, w, h)
	} else {
		msgSend(nil, st.view, "setFrame:", f.nav)
		msgSend(nil, t.divider, "setFrame:", f.divider)
	}
	if t.divider != nil {
		msgSend(nil, t.divider, "setHidden:", NS.BOOL(!shown))
	}
	if t.split_line != nil {
		msgSend(nil, t.split_line, "setHidden:", NS.BOOL(!shown || t.ngroups < 2))
		if shown && t.ngroups > 1 {
			msgSend(nil, t.split_line, "setFrame:", f.split)
		}
	}
	for &g, gi in t.groups[:t.ngroups] {
		if g.bar != nil {
			msgSend(nil, g.bar, "setHidden:", NS.BOOL(!shown || !bars))
			if shown && bars {
				msgSend(nil, g.bar, "setFrame:", f.bars[gi])
				msgSend(nil, g.bar, "setNeedsDisplay:", NS.BOOL(true))
			}
		}
		for p, k in g.tabs {
			on := shown && k == g.active
			if p.view != nil {
				if on {
					msgSend(nil, p.view, "setFrame:", f.panes[gi])
				}
				msgSend(nil, p.view, "setHidden:", NS.BOOL(!on))
			}
		}
	}
	t.bars_dirty = false
}

@(private = "file")
set_frame :: proc(v: ^NS.View, x, y, w, h: f64) {
	msgSend(nil, v, "setFrame:", NS.Rect{{NS.Float(x), NS.Float(y)}, {NS.Float(w), NS.Float(h)}})
}

set_layer_color :: proc(v: ^NS.View, c: Color) {
	color := NS.Color.colorWithSRGBRed(NS.Float(c.r) / 255, NS.Float(c.g) / 255, NS.Float(c.b) / 255, 1)
	msgSend(nil, v->layer(), "setBackgroundColor:", msgSend(rawptr, color, "CGColor"))
}

// The divider shows where the keyboard is: the accent while the terminal has it. The tab
// bars mark the focused group's tab the same way.
@(private = "file")
divider_sync :: proc(st: ^State) {
	t := &st.term
	if t.divider != nil {
		set_layer_color(t.divider, C_ACCENT if t.keys else C_BORDER)
	}
	for g in t.groups[:t.ngroups] {
		if g.bar != nil {
			msgSend(nil, g.bar, "setNeedsDisplay:", NS.BOOL(true))
		}
	}
}

// ---------------------------------------------------------------- the panel

// Hides every view of the panel and stops drawing its shells, keeping them and its state
// (shown, groups, tabs): another project of the window is shown (sessions.odin).
terminal_park :: proc(t: ^Terminal) {
	t.leader.armed, t.leader.pane = false, nil
	for v in ([]^NS.View{t.divider, t.split_line}) {
		if v != nil {
			msgSend(nil, v, "setHidden:", NS.BOOL(true))
		}
	}
	for g in t.groups[:t.ngroups] {
		if g.bar != nil {
			msgSend(nil, g.bar, "setHidden:", NS.BOOL(true))
		}
		for p in g.tabs {
			terminal_set_visible(p, false)
			if p.view != nil {
				msgSend(nil, p.view, "setHidden:", NS.BOOL(true))
			}
		}
	}
}

// Makes the panel's views that do not belong to a shell: the divider and the line
// between groups. False when libghostty did not start (the message says why).
@(private = "file")
terminal_prepare :: proc(st: ^State) -> bool {
	t := &st.term
	if t.app == nil {
		if why := terminal_start(t); len(why) > 0 {
			nav.set_message(&st.app, "terminal: %s", why)
			return false
		}
	}
	content := st.window->contentView()
	if t.divider == nil {
		t.divider = NS.View.alloc()->initWithFrame({})
		t.divider->setWantsLayer(true)
		content->addSubview(t.divider)
		track_mouse(t.divider)
	}
	if t.split_line == nil {
		t.split_line = NS.View.alloc()->initWithFrame({})
		t.split_line->setWantsLayer(true)
		set_layer_color(t.split_line, C_BORDER)
		msgSend(nil, t.split_line, "setHidden:", NS.BOOL(true))
		content->addSubview(t.split_line)
	}
	if t.split <= 0 {
		t.split = TERM_SPLIT
	}
	return true
}

// Starts a shell in a new tab of group gi (a new group when gi == ngroups) and shows it.
// "" on success, else why not (nothing changed then).
@(private = "file")
terminal_add_shell :: proc(st: ^State, gi: int) -> string {
	t := &st.term
	content := st.window->contentView()
	p := pane_new(t)
	content->addSubview(p.view)
	track_mouse(p.view)
	msgSend(nil, p.view, "setHidden:", NS.BOOL(true))
	scale := f64(st.window->backingScaleFactor()) if st.window != nil else 2
	if why := terminal_open(t, p, scale); len(why) > 0 {
		t.opened -= 1
		pane_free(p)
		return why
	}
	if t.groups[gi].bar == nil {
		t.groups[gi].bar = tab_bar_new(t)
		content->addSubview(t.groups[gi].bar)
		track_mouse(t.groups[gi].bar)
	}
	terminal_add_pane(t, gi, p)
	return ""
}

// Shows or hides the panel. Showing starts libghostty and the first shell when there is
// none and gives the terminal the keyboard; hiding gives it to the navigator and keeps
// the shells.
terminal_show :: proc(st: ^State, shown: bool) {
	t := &st.term
	st.dirty = true
	if !shown {
		if !t.shown {
			return
		}
		t.shown = false
		t.drag = false
		t.hover, t.hover_pane = .None, nil
		terminal_release_all(t)
		terminal_keys(st, false)
		panes_layout(st)
		return
	}
	terminal_reap(t) // shells that ended while the panel was hidden
	if !terminal_prepare(st) {
		return
	}
	if t.ngroups == 0 {
		if why := terminal_add_shell(st, 0); len(why) > 0 {
			nav.set_message(&st.app, "terminal: %s", why)
			return
		}
	}
	t.shown = true
	panes_layout(st)
	terminal_keys(st, true)
}

// Cmd-N: a new shell in a new tab of the focused group. Cmd-D: a new shell in a group of
// its own at the right (two groups at most; the window must have room for both). Only
// with the panel shown; the new shell gets the keyboard.
terminal_new_tab :: proc(st: ^State, split: bool) {
	t := &st.term
	st.dirty = true
	if !t.shown || t.ngroups == 0 {
		nav.set_message(&st.app, "%s: Cmd-J shows the terminal first", "split" if split else "new terminal tab")
		return
	}
	gi := t.focus
	if split {
		w := max(f64) // no window (tests): room enough
		if st.window != nil {
			w = f64(st.window->contentView()->bounds().size.width)
		}
		if why := terminal_split_refused(t.ngroups, w); len(why) > 0 {
			nav.set_message(&st.app, "%s", why)
			return
		}
		gi = t.ngroups
	}
	if why := terminal_add_shell(st, gi); len(why) > 0 {
		nav.set_message(&st.app, "terminal: %s", why)
		return
	}
	panes_layout(st)
	terminal_keys(st, true)
	terminal_sync_focus(st)
}

// Why Cmd-D cannot split a panel of `ngroups` groups in a window `w` points wide; ""
// when it can.
terminal_split_refused :: proc(ngroups: int, w: f64) -> string {
	if ngroups >= TERM_GROUPS_MAX {
		return "the terminal is split in two already: Cmd-N adds a tab"
	}
	if w < 2 * TERM_GROUP_MIN + TERM_SPLIT_LINE {
		return "the window is too narrow to split the terminal"
	}
	return ""
}

// Cmd-W in the terminal: closes the shown tab of the focused group, as an `exit` there
// would. When its shell runs something (pane_busy), asks first; Cancel keeps it all.
// The group's next tab is shown; a group without tabs goes; with the last shell the
// panel closes and the keyboard goes to the code. Other tabs, groups, and projects are
// not touched. Returns true when the tab was closed.
terminal_close_tab :: proc(st: ^State) -> bool {
	t := &st.term
	p := terminal_active(t)
	st.dirty = true
	if p == nil || !t.shown {
		return false
	}
	name := term_tab_name(p)
	if why := pane_busy(p); len(why) > 0 {
		ask := st.ask if st.ask != nil else ask_alert
		title := fmt.tprintf("Close %s and stop what runs there?", name)
		info := fmt.tprintf("%s Closing the tab ends the shell and every job in it. Cmd-J hides the terminal and keeps it running.", why)
		if !ask(title, info, "Close Tab") {
			nav.set_message(&st.app, "%s stays open", name)
			return false
		}
	}
	terminal_release_buttons(p)
	terminal_remove_pane(t, p)
	if t.ngroups == 0 {
		terminal_show(st, false)
		nav.set_message(&st.app, "%s closed: the last shell. Cmd-J starts a new one.", name)
		return true
	}
	panes_layout(st)
	terminal_keys(st, true)
	terminal_sync_focus(st)
	nav.set_message(&st.app, "%s closed (%d %s left)", name, terminal_count(t), "shell" if terminal_count(t) == 1 else "shells")
	return true
}

// Shows tab k of group gi and gives that group the keyboard (a click on the tab).
terminal_select :: proc(st: ^State, gi, k: int) {
	t := &st.term
	if gi < 0 || gi >= t.ngroups || k < 0 || k >= len(t.groups[gi].tabs) {
		return
	}
	leader_cancel(st)
	t.groups[gi].active = k
	t.focus = gi
	panes_layout(st)
	terminal_keys(st, true)
	terminal_sync_focus(st)
	divider_sync(st)
	st.dirty = true
}

// Cmd-J: shows the panel (and gives the terminal the keyboard), or hides it.
terminal_toggle :: proc(st: ^State) {
	if st.toggle != nil {
		st.toggle(st)
		return
	}
	terminal_show(st, !st.term.shown)
}

// Gives the keyboard to the terminal (true) or the navigator. The terminal taking it
// closes the navigator's open list, input, or Cmd-/ list, as Esc does.
terminal_keys :: proc(st: ^State, want: bool) {
	t := &st.term
	active := terminal_active(t)
	keys := want && t.shown && active != nil && active.surface != nil
	if keys && !t.keys {
		nav.prefix_clear(&st.app) // a count, g, Space, ... waits no more
		for _ in 0 ..< 4 {
			if st.app.mode == .Changes || !nav.close_panel(&st.app) {
				break
			}
		}
	}
	if keys != t.keys {
		t.keys = keys
		st.dirty = true
	}
	if keys {
		st.app.chat.keys = false // one keyboard owner
	}
	if !keys {
		leader_cancel(st)
	}
	divider_sync(st)
	terminal_sync_focus(st)
}

// libghostty's focus follows the app, the key window, and who has the keyboard (zmux:
// keep first responder, the selected pane, Ghostty focus, and occlusion in step): only
// the focused group's shown shell is focused. Self-tests do not take focus from the
// user, so they skip the window check.
terminal_sync_focus :: proc(st: ^State) {
	t := &st.term
	if t.app == nil {
		return
	}
	active := bool(msgSend(NS.BOOL, NS.Application_sharedApplication(), "isActive"))
	if active != t.app_focused {
		t.app_focused = active
		ghostty_app_set_focus(t.app, active)
	}
	key := st.window != nil && bool(msgSend(NS.BOOL, st.window, "isKeyWindow"))
	window_ok := (active && key) || st.unfocused
	focused := terminal_active(t)
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			terminal_set_focused(p, p == focused && t.keys && t.shown && window_ok)
		}
	}
}

// Frees the shells that exited (or that libghostty asked to close and that no longer
// run). Returns how many went.
terminal_reap :: proc(t: ^Terminal) -> int {
	n := 0
	for again := true; again; {
		again = false
		for g in t.groups[:t.ngroups] {
			for p in g.tabs {
				closed := sync.atomic_exchange(&p.closed, false)
				if p.surface == nil || ((closed || !p.visible) && ghostty_surface_process_exited(p.surface)) {
					terminal_remove_pane(t, p)
					n += 1
					again = true
					break
				}
			}
			if again {
				break
			}
		}
	}
	return n
}

// Runs once per pass of the main loop: ticks libghostty when it asked, closes the tabs
// whose shell exited (the panel with the last one), and keeps focus in step.
terminal_loop :: proc(st: ^State) {
	t := &st.term
	if t.app == nil {
		return
	}
	if sync.atomic_load(&t.wake_pending) {
		terminal_tick(t)
	}
	// A shown shell that exited: ghostty asks to close it (closed); a running one it
	// asks for through a key binding: that hides the panel instead.
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			if sync.atomic_load(&p.closed) && p.surface != nil && !ghostty_surface_process_exited(p.surface) {
				sync.atomic_store(&p.closed, false)
				terminal_show(st, false)
			}
		}
	}
	if gone := terminal_reap(t); gone > 0 {
		if t.ngroups == 0 {
			if t.shown {
				terminal_show(st, false)
			}
			nav.set_message(&st.app, "The shell exited. Cmd-J starts a new one.")
		} else {
			panes_layout(st)
			terminal_keys(st, t.keys)
		}
		st.dirty = true
	}
	if t.bars_dirty {
		t.bars_dirty = false
		divider_sync(st)
	}
	leader_check(st)
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			if p.confirm.state != nil {
				terminal_confirm(p)
			}
		}
	}
	terminal_sync_focus(st)
}

@(objc_class = "NSAlert")
NSAlert :: struct {
	using _: NS.Object,
}

G_CLIPBOARD_REQUEST_PASTE :: c.int(0)
G_CLIPBOARD_REQUEST_OSC_52_READ :: c.int(1)

// Asks the user about the waiting clipboard request (a modal alert), then answers it.
@(private = "file")
terminal_confirm :: proc(p: ^Term_Pane) {
	NS.scoped_autoreleasepool()
	title, info, yes, no: string
	if p.confirm.req == G_CLIPBOARD_REQUEST_OSC_52_READ {
		title = "A program in the terminal wants to read the clipboard."
		info = "Allow it only when you trust the program; it gets the text you copied."
		yes, no = "Allow", "Deny"
	} else {
		text := p.confirm.text
		if len(text) > 400 {
			text = fmt.tprintf("%s…", text[:400])
		}
		title = "Paste text that can run commands?"
		info = fmt.tprintf("The text has line breaks or control characters:\n\n%s", text)
		yes, no = "Paste", "Cancel"
	}
	alert := msgSend(^NS.Object, msgSend(^NS.Object, NSAlert, "alloc"), "init")
	defer alert->release()
	ns_title := NS.String.alloc()->initWithOdinString(title)
	defer ns_title->release()
	msgSend(nil, alert, "setMessageText:", ns_title)
	ns_info := NS.String.alloc()->initWithOdinString(info)
	defer ns_info->release()
	msgSend(nil, alert, "setInformativeText:", ns_info)
	for b in ([]string{yes, no}) {
		ns := NS.String.alloc()->initWithOdinString(b)
		msgSend(^NS.Object, alert, "addButtonWithTitle:", ns)
		ns->release()
	}
	FIRST_BUTTON :: 1000 // NSAlertFirstButtonReturn
	terminal_confirm_done(p, msgSend(NS.Integer, alert, "runModal") == FIRST_BUTTON)
}

// Answers the waiting request: the text when allowed, else nothing (as Ghostty's app).
terminal_confirm_done :: proc(p: ^Term_Pane, allow: bool) {
	cf := p.confirm
	p.confirm = {}
	if p.surface != nil && cf.state != nil {
		text := strings.clone_to_cstring(cf.text if allow else "", context.temp_allocator)
		ghostty_surface_complete_clipboard_request(p.surface, text, cf.state, true)
	}
	delete(cf.text, runtime.heap_allocator())
}

// ---------------------------------------------------------------- keys

// What a key does while the terminal has the keyboard.
Terminal_Route :: enum u8 {
	Shell, // to libghostty (Cmd-C, Cmd-V, Cmd-K, ... and every key without a zdit action)
	App, // a zdit shortcut; the terminal keeps the keyboard
	Navigator, // a zdit shortcut that opens something in the navigator: it gets the keyboard
	Close_Tab, // Cmd-W: close the shown shell's tab (asks first while something runs there)
}

// The zdit shortcuts that still work in the terminal: the terminal's own, and the ones
// that open a view, move tabs, or quit. Copy goes to the shell (its selection), and
// Cmd-Option-P only means something in a list.
terminal_route :: proc(act: nav.Key_Action) -> Terminal_Route {
	#partial switch act {
	case .Terminal_Toggle, .Terminal_Focus, .Terminal_Split, .Terminal_New_Tab, .Quit, .New_Window, .Tree_Toggle, .Tab_Next_Global, .Tab_Prev_Global:
		return .App
	case .Palette_Toggle, .Files_Open, .Symbols, .Project_Symbols, .Project_Types, .Grep_Open, .Changes_Open, .History_Open, .PRs_Open, .Branches_Open, .Reveal_Toggle, .Keys_Toggle, .Projects_Open, .Chat_Toggle, .Open_Chooser:
		return .Navigator
	case .Close:
		return .Close_Tab
	}
	return .Shell
}

// A key press while the terminal has the keyboard.
terminal_key_down :: proc(st: ^State, ev: ^NS.Event) {
	flags := ev->modifierFlags()
	chars := ev->charactersIgnoringModifiers()->odinString()
	if terminal_leader(st, ev->keyCode(), chars, flags, ev->isARepeat()) {
		return
	}
	buf: [48]u8
	spec := global_spec(.Command in flags, .Control in flags, .Option in flags, .Shift in flags, ev->keyCode(), chars, buf[:])
	act := nav.global_action(spec)
	switch terminal_route(act) {
	case .Shell:
		if p := terminal_active(&st.term); p != nil {
			terminal_key(p, ev, .Repeat if ev->isARepeat() else .Press)
		}
	case .App:
		run_global(st, act, ev->isARepeat())
	case .Navigator:
		terminal_keys(st, false)
		st.term.palette_from = act == .Palette_Toggle
		run_global(st, act, ev->isARepeat())
	case .Close_Tab:
		if !ev->isARepeat() {
			terminal_close_tab(st)
		}
	}
	st.dirty = st.dirty || act != .None
}

// zmux: TerminalView.sendKey (press, repeat, and release share it). A release goes to the
// surface only when its press did, also after the keyboard moved. Main thread only:
// AppKit reads the keyboard layout there for charactersByApplyingModifiers.
terminal_key :: proc(p: ^Term_Pane, ev: ^NS.Event, action: G_Key_Action) {
	if p.surface == nil {
		return
	}
	code := ev->keyCode()
	if !forward_track(p, code, action != .Release) {
		return
	}
	mods := g_mods(ev->modifierFlags()) | sided_mods(transmute(NS.UInteger)ev->modifierFlags())
	translation := ns_flags(ghostty_surface_key_translation_mods(p.surface, mods))
	unshifted: rune
	for r in chars_with(ev, {}) {
		unshifted = r
		break
	}
	text, _ := terminal_text(ev, translation)
	terminal_send_key(p, action, code, mods, g_mods(translation - {.Control, .Command}), unshifted, text)
}

// One key to libghostty; text "" for none.
terminal_send_key :: proc(p: ^Term_Pane, action: G_Key_Action, code: u16, mods, consumed: G_Mods, unshifted: rune, text: string) {
	input := G_Key {
		action              = action,
		mods                = mods,
		consumed_mods       = consumed,
		keycode             = u32(code),
		unshifted_codepoint = u32(unshifted),
	}
	if len(text) > 0 {
		input.text = strings.clone_to_cstring(text, context.temp_allocator)
	}
	_ = ghostty_surface_key(p.surface, input)
}

// A held key repeats only in the pane that took its press: after Cmd-W hides the
// terminal, or a click moves the keyboard, its repeats stop there. False: drop the key.
key_owner_take :: proc(t: ^Terminal, code: u16, repeat: bool) -> bool {
	if int(code) >= len(t.key_owner) {
		return true
	}
	pane := Key_Owner.Terminal if t.keys else .Navigator
	if !repeat {
		t.key_owner[code] = pane
		return true
	}
	return t.key_owner[code] == .None || t.key_owner[code] == pane
}

// A key went up: the release to the shell its press went to (any tab or group).
terminal_key_up :: proc(t: ^Terminal, ev: ^NS.Event) {
	if code := ev->keyCode(); int(code) < len(t.key_owner) {
		t.key_owner[code] = .None
	}
	leader_key_up(t, ev->keyCode())
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			terminal_key(p, ev, .Release)
		}
	}
}

// Records a press (true) or checks and clears a release; false: drop the release.
forward_track :: proc(p: ^Term_Pane, code: u16, press: bool) -> bool {
	if int(code) >= len(p.forwarded) {
		return press
	}
	if press {
		p.forwarded[code] = true
		return true
	}
	was := p.forwarded[code]
	p.forwarded[code] = false
	return was
}

// A modifier key alone (FlagsChanged), as Ghostty's SurfaceView.flagsChanged: a press or
// release of that key, without text. Goes to the surface while the terminal has the
// keyboard (its shown shell); a release to the shell its press went to.
terminal_flags :: proc(t: ^Terminal, ev: ^NS.Event, has_keys: bool) {
	code := ev->keyCode()
	flags := transmute(NS.UInteger)ev->modifierFlags()
	press, ok := modifier_press(code, flags)
	if !ok || (!has_keys && press) {
		return
	}
	input := G_Key {
		action  = .Press if press else .Release,
		mods    = g_mods(ev->modifierFlags()) | sided_mods(flags),
		keycode = u32(code),
	}
	if press {
		if p := terminal_active(t); p != nil && p.surface != nil && forward_track(p, code, true) {
			_ = ghostty_surface_key(p.surface, input)
		}
		return
	}
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			if p.surface != nil && forward_track(p, code, false) {
				_ = ghostty_surface_key(p.surface, input)
			}
		}
	}
}

// NX_DEVICE*KEYMASK bits of NSEvent.modifierFlags: which side of a modifier is down.
DEVICE_LCTL :: 0x0001
DEVICE_LSHIFT :: 0x0002
DEVICE_RSHIFT :: 0x0004
DEVICE_LCMD :: 0x0008
DEVICE_RCMD :: 0x0010
DEVICE_LALT :: 0x0020
DEVICE_RALT :: 0x0040
DEVICE_RCTL :: 0x2000

// For a FlagsChanged key code: whether that modifier went down (else up); ok is false
// for other keys.
modifier_press :: proc(code: u16, flags: NS.UInteger) -> (press, ok: bool) {
	SHIFT :: 1 << 17
	CTRL :: 1 << 18
	ALT :: 1 << 19
	CMD :: 1 << 20
	CAPS :: 1 << 16
	mask, side: NS.UInteger
	switch code {
	case 0x39: mask = CAPS
	case 0x38: mask, side = SHIFT, DEVICE_LSHIFT
	case 0x3C: mask, side = SHIFT, DEVICE_RSHIFT
	case 0x3B: mask, side = CTRL, DEVICE_LCTL
	case 0x3E: mask, side = CTRL, DEVICE_RCTL
	case 0x3A: mask, side = ALT, DEVICE_LALT
	case 0x3D: mask, side = ALT, DEVICE_RALT
	case 0x37: mask, side = CMD, DEVICE_LCMD
	case 0x36: mask, side = CMD, DEVICE_RCMD
	case:
		return false, false
	}
	if flags & mask == 0 {
		return false, true
	}
	// The other side may still hold the modifier: this key is down only if its side is.
	return side == 0 || flags & side != 0, true
}

// GHOSTTY_MODS_*_RIGHT for the right-side modifiers that are down.
sided_mods :: proc(flags: NS.UInteger) -> G_Mods {
	m: G_Mods
	if flags & DEVICE_RSHIFT != 0 do m |= G_Mods(1 << 6)
	if flags & DEVICE_RCTL != 0 do m |= G_Mods(1 << 7)
	if flags & DEVICE_RALT != 0 do m |= G_Mods(1 << 8)
	if flags & DEVICE_RCMD != 0 do m |= G_Mods(1 << 9)
	return m
}

g_mods :: proc(flags: NS.EventModifierFlags) -> G_Mods {
	m: G_Mods
	if .Shift in flags do m |= G_MODS_SHIFT
	if .Control in flags do m |= G_MODS_CTRL
	if .Option in flags do m |= G_MODS_ALT
	if .Command in flags do m |= G_MODS_SUPER
	if .CapsLock in flags do m |= G_MODS_CAPS
	return m
}

ns_flags :: proc(m: G_Mods) -> NS.EventModifierFlags {
	f: NS.EventModifierFlags
	if m & G_MODS_SHIFT != 0 do f += {.Shift}
	if m & G_MODS_CTRL != 0 do f += {.Control}
	if m & G_MODS_ALT != 0 do f += {.Option}
	if m & G_MODS_SUPER != 0 do f += {.Command}
	if m & G_MODS_CAPS != 0 do f += {.CapsLock}
	return f
}

@(private = "file")
chars_with :: proc(ev: ^NS.Event, flags: NS.EventModifierFlags) -> string {
	s := intrinsics.objc_send(^NS.String, ev, "charactersByApplyingModifiers:", flags)
	return s->odinString() if s != nil else ""
}

// zmux: terminalText. Control characters are sent as the key's character without
// Control (libghostty encodes Control itself); AppKit function-key code points as none.
@(private = "file")
terminal_text :: proc(ev: ^NS.Event, translation: NS.EventModifierFlags) -> (string, bool) {
	text := chars_with(ev, translation)
	if len(text) == 0 {
		return "", false
	}
	if strings.rune_count(text) == 1 {
		r: rune
		for c in text {
			r = c
		}
		if r < 0x20 {
			return chars_with(ev, translation - {.Control}), true
		}
		if r >= 0xF700 && r <= 0xF8FF {
			return "", false
		}
	}
	return text, true
}

// ---------------------------------------------------------------- mouse

// The pointer over a shell, from libghostty's shape.
@(private = "file")
terminal_cursor :: proc(p: ^Term_Pane) {
	switch p.mouse_shape {
	case G_MOUSE_SHAPE_TEXT:
		NS.Cursor.IBeamCursor()->set()
	case G_MOUSE_SHAPE_POINTER:
		NS.Cursor.pointingHandCursor()->set()
	case:
		NS.Cursor.arrowCursor()->set()
	}
	mouse.cursor = -1 // the navigator sets its own again when the pointer comes back
}

@(private = "file")
in_frame :: proc(v: ^NS.View, p: NS.Point, pad: f64 = 0) -> bool {
	f := msgSend(NS.Rect, v, "frame")
	x, y := f64(p.x), f64(p.y)
	return x >= f64(f.origin.x) && x < f64(f.origin.x + f.size.width) && y >= f64(f.origin.y) - pad && y < f64(f.origin.y + f.size.height) + pad
}

// What is under a point of the content view (points, y up): a shown shell (and its
// group), or a tab bar (its group, and the tab: -1 past the last one).
Term_Hit :: struct {
	pane:    ^Term_Pane,
	group:   int, // the shell's group; -1 when none
	bar:     int, // the tab bar's group; -1 when none
	bar_tab: int,
}

terminal_hit :: proc(t: ^Terminal, p: NS.Point) -> (h: Term_Hit) {
	h.group, h.bar, h.bar_tab = -1, -1, -1
	for &g, gi in t.groups[:t.ngroups] {
		if g.bar != nil && !bool(msgSend(NS.BOOL, g.bar, "isHidden")) && in_frame(g.bar, p) {
			f := msgSend(NS.Rect, g.bar, "frame")
			h.bar = gi
			h.bar_tab = term_tab_at(f64(f.size.width), len(g.tabs), f64(p.x - f.origin.x))
		}
		if g.active < len(g.tabs) {
			a := g.tabs[g.active]
			if a.view != nil && a.surface != nil && in_frame(a.view, p) {
				h.pane, h.group = a, gi
			}
		}
	}
	return
}

// Mouse events for the terminal, its tab bars, and the divider, before the navigator's
// mouse_event. True: the event was the terminal's (the navigator does not see it). A
// drag that started in the navigator stays the navigator's; one that started in a shell
// stays that shell's.
terminal_mouse_event :: proc(st: ^State, ev: ^NS.Event) -> bool {
	t := &st.term
	if !t.shown || t.ngroups == 0 || t.divider == nil || ev->window() != st.window || mouse.drag != .None {
		return false
	}
	content := st.window->contentView()
	p := msgSend(NS.Point, content, "convertPoint:fromView:", ev->locationInWindow(), NS.id(nil))
	hit := terminal_hit(t, p)
	over_term := hit.pane != nil
	over_div := in_frame(t.divider, p, TERM_DIVIDER_SLOP)
	#partial switch ev->type() {
	case .LeftMouseDown:
		if over_div {
			t.drag = true
			return true
		}
		if hit.bar >= 0 {
			// A tab: shows it. The bar past the tabs: gives that group the keyboard.
			tab := hit.bar_tab if hit.bar_tab >= 0 else t.groups[hit.bar].active
			terminal_select(st, hit.bar, tab)
			return true
		}
		if over_term {
			if hit.group != t.focus {
				t.focus = hit.group
				divider_sync(st)
			}
			terminal_keys(st, true)
			terminal_mouse_button(hit.pane, ev, .Press, .Left)
			t.mouse_pane = hit.pane
			st.dirty = true
			return true
		}
		if t.keys && in_frame(st.view, p) {
			terminal_keys(st, false) // the click goes on to the navigator
		}
		return false
	case .LeftMouseDragged:
		if t.drag {
			h := f64(content->bounds().size.height)
			if h > 0 {
				t.split = terminal_height((f64(p.y) - TERM_DIVIDER / 2) / h, h) / h
				panes_layout(st)
				st.dirty = true
			}
			return true
		}
		if mp := t.mouse_pane; mp != nil && .Left in mp.buttons {
			terminal_mouse_pos(mp, ev)
			return true
		}
		return false
	case .LeftMouseUp:
		if t.drag {
			t.drag = false
			return true
		}
		if mp := t.mouse_pane; mp != nil && .Left in mp.buttons {
			terminal_mouse_button(mp, ev, .Release, .Left)
			return true
		}
		return false
	case .RightMouseDown, .OtherMouseDown:
		if over_term {
			terminal_mouse_button(hit.pane, ev, .Press, mouse_button_of(ev))
			t.mouse_pane = hit.pane
			return true
		}
	case .RightMouseUp, .OtherMouseUp:
		// The release goes where the press went, wherever the pointer is now.
		if mp := t.mouse_pane; mp != nil && mouse_button_of(ev) in mp.buttons {
			terminal_mouse_button(mp, ev, .Release, mouse_button_of(ev))
			return true
		}
	case .RightMouseDragged, .OtherMouseDragged:
		if mp := t.mouse_pane; mp != nil && mouse_button_of(ev) in mp.buttons {
			terminal_mouse_pos(mp, ev)
			return true
		}
	case .MouseMoved, .MouseEntered, .MouseExited:
		if t.drag {
			return true
		}
		hover := Terminal_Hover.None
		switch {
		case over_div:
			hover = .Divider
		case over_term:
			hover = .Terminal
		case hit.bar >= 0:
			hover = .Tabs
		}
		if hover != .None && t.hover == .None {
			mouse_leave(st)
		}
		if old := t.hover_pane; t.hover == .Terminal && old != nil && old != hit.pane && old.surface != nil {
			ghostty_surface_mouse_pos(old.surface, -1, -1, g_mods(ev->modifierFlags()))
		}
		was, was_pane := t.hover, t.hover_pane
		t.hover, t.hover_pane = hover, hit.pane
		switch hover {
		case .Divider:
			if was != .Divider {
				msgSend(^NS.Cursor, NS.Cursor, "resizeUpDownCursor")->set()
				mouse.cursor = -1
			}
			return true
		case .Terminal:
			terminal_mouse_pos(hit.pane, ev)
			if was != .Terminal || was_pane != hit.pane {
				terminal_cursor(hit.pane)
			}
			return true
		case .Tabs:
			if was != .Tabs {
				NS.Cursor.arrowCursor()->set()
				mouse.cursor = -1
			}
			return true
		case .None:
		}
		return false
	case .ScrollWheel:
		if over_term {
			mods: c.int = 1 if ev->hasPreciseScrollingDeltas() else 0
			mods |= momentum(ev->momentumPhase()) << 1
			ghostty_surface_mouse_scroll(hit.pane.surface, f64(ev->scrollingDeltaX()), f64(ev->scrollingDeltaY()), mods)
			return true
		}
	}
	return false
}

@(private = "file")
terminal_mouse_pos :: proc(p: ^Term_Pane, ev: ^NS.Event) {
	if p.surface == nil || p.view == nil {
		return
	}
	pt := msgSend(NS.Point, p.view, "convertPoint:fromView:", ev->locationInWindow(), NS.id(nil))
	ghostty_surface_mouse_pos(p.surface, f64(pt.x), f64(pt.y), g_mods(ev->modifierFlags()))
}

@(private = "file")
terminal_mouse_button :: proc(p: ^Term_Pane, ev: ^NS.Event, state: G_Mouse_State, button: G_Mouse_Button) {
	if state == .Press {
		p.buttons += {button}
	} else {
		p.buttons -= {button}
	}
	if p.surface == nil {
		return
	}
	terminal_mouse_pos(p, ev)
	_ = ghostty_surface_mouse_button(p.surface, state, button, g_mods(ev->modifierFlags()))
}

// Releases the buttons pressed in a shell (the panel hides with one held down).
terminal_release_buttons :: proc(p: ^Term_Pane) {
	if p.surface != nil {
		for b in p.buttons {
			_ = ghostty_surface_mouse_button(p.surface, .Release, b, 0)
		}
	}
	p.buttons = {}
}

// The same for every shell of the panel.
terminal_release_all :: proc(t: ^Terminal) {
	for g in t.groups[:t.ngroups] {
		for p in g.tabs {
			terminal_release_buttons(p)
		}
	}
	t.mouse_pane = nil
}

// NSEventPhase bits to ghostty_input_mouse_momentum_e (zmux: mouseMomentum).
@(private = "file")
momentum :: proc(phase: NS.EventPhase) -> c.int {
	p := transmute(NS.UInteger)phase
	switch {
	case p & 0x01 != 0: return 1 // began
	case p & 0x02 != 0: return 2 // stationary
	case p & 0x04 != 0: return 3 // changed
	case p & 0x08 != 0: return 4 // ended
	case p & 0x10 != 0: return 5 // cancelled
	case p & 0x20 != 0: return 6 // may begin
	}
	return 0
}

@(private = "file")
mouse_button_of :: proc(ev: ^NS.Event) -> G_Mouse_Button {
	switch ev->buttonNumber() {
	case 1: return .Right
	case 2: return .Middle
	case 3: return .Four
	case 4: return .Five
	}
	return .Unknown
}
