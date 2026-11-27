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

// The terminal pane: one libghostty shell in a panel under the navigator, as wide as the
// window. Cmd-J shows or hides it; Ctrl-` moves the keyboard between it and the
// navigator. The shell starts in the project root the first time the panel opens, and it
// stays, with its jobs, while the panel is hidden. When the shell exits the panel closes;
// the next Cmd-J starts a new shell. libghostty owns the PTY, the emulation, and the
// drawing (in its own layer in Terminal.view); zdit's loop gives it keys, mouse events,
// focus, and its size. Nothing of libghostty runs before the first Cmd-J.
// Ported from zmux (GhosttyHost.swift, TerminalView.swift) through the zdterm spike.

TERMINAL_WAKE_EVENT :: 14 // ApplicationDefined subtype: libghostty asked for a tick

TERM_DIVIDER :: 2.0 // points: the line between the navigator and the terminal
TERM_DIVIDER_SLOP :: 4.0 // points on each side of it that start a drag
TERM_MIN :: 80.0 // points
NAV_MIN :: 200.0 // points kept for the navigator: a docked result list needs rows
TERM_SPLIT :: 0.4 // the terminal's share of the window height at first

KEY_GRAVE :: 50 // the ` key (US position)

Terminal :: struct {
	app:            G_App, // nil until the first Cmd-J
	config:         G_Config,
	surface:        G_Surface, // nil: no shell (not started yet, or it exited)
	view:           ^NS.View, // libghostty's view (it makes it layer-hosting)
	divider:        ^NS.View,
	dir:            string, // the project root: where the shell starts
	shown:          bool, // the panel is on screen
	keys:           bool, // the terminal has the keyboard; else the navigator
	split:          f64, // the terminal's share of the content height
	drag:           bool, // the divider is being dragged
	// What libghostty was told last.
	visible:        bool,
	focused:        bool,
	app_focused:    bool,
	last_px:        [2]int,
	last_scale:     f64,
	forwarded:      [256]bool, // key codes whose press (or modifier) went to the surface
	key_owner:      [256]Key_Owner, // the pane that took each held key's press
	buttons:        bit_set[G_Mouse_Button], // pressed in the terminal, not released yet
	hover:          Terminal_Hover, // what the pointer is over
	mouse_shape:    c.int,
	closed:         bool, // atomic: close_surface_cb (the shell exited, or a key binding)
	confirm:        Terminal_Confirm, // a clipboard request waiting for the user
	wake_pending:   bool, // atomic: one wake in the queue at a time
	notify:         proc(), // wakes the main loop; nil in tests (they tick by hand)
	no_user_config: bool, // tests: zdit's settings only
	palette_from:   bool, // the Cmd-P palette was opened from the terminal (palette_after)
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
	Terminal,
	Divider,
}

@(objc_class = "NSWorkspace")
NSWorkspace :: struct {
	using _: NS.Object,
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

// Makes the libghostty app. "" on success, else why not.
terminal_start :: proc(t: ^Terminal) -> string {
	if t.app != nil {
		return ""
	}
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
			switch action.tag {
			case G_ACTION_MOUSE_SHAPE:
				t.mouse_shape = action.u.mouse_shape
				if t.hover == .Terminal {
					terminal_cursor(t)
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
		// The clipboard and close callbacks get the surface's userdata; it is the
		// ^Terminal too (terminal_open).
		read_clipboard_cb = proc "c" (userdata: rawptr, loc: c.int, state: rawptr) -> bool {
			context = runtime.default_context()
			t := (^Terminal)(userdata)
			NS.scoped_autoreleasepool()
			pb := pasteboard()
			if pb == nil || t.surface == nil {
				return false
			}
			s := intrinsics.objc_send(^NS.String, pb, "stringForType:", NS.AT(PASTEBOARD_TEXT))
			if s == nil {
				return false
			}
			ghostty_surface_complete_clipboard_request(t.surface, s->UTF8String(), state, false)
			return true
		},
		confirm_read_clipboard_cb = proc "c" (userdata: rawptr, text: cstring, state: rawptr, req: c.int) {
			// Ghostty asks before an unsafe paste or a program's clipboard read. The main
			// loop asks the user (terminal_confirm); one request at a time, as Ghostty's
			// app: another one meanwhile gets nothing.
			t := (^Terminal)(userdata)
			if t.surface == nil {
				return
			}
			if t.confirm.state != nil || text == nil {
				ghostty_surface_complete_clipboard_request(t.surface, "", state, true)
				return
			}
			context = runtime.default_context()
			t.confirm = {state, strings.clone_from_cstring(text, runtime.heap_allocator()), req}
			if t.notify != nil {
				t.notify()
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
			t := (^Terminal)(userdata)
			sync.atomic_store(&t.closed, true)
			if t.notify != nil {
				context = runtime.default_context()
				t.notify()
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

// Starts a shell in t.dir in t.view, which must exist. command: "" for the user's login
// shell. "" on success, else why not.
terminal_open :: proc(t: ^Terminal, scale: f64, command := "") -> string {
	cfg := ghostty_surface_config_new()
	cfg.userdata = t
	cfg.platform_tag = G_PLATFORM_MACOS
	cfg.nsview = t.view
	cfg.scale_factor = scale
	if len(t.dir) > 0 {
		cfg.working_directory = strings.clone_to_cstring(t.dir, context.temp_allocator)
	}
	if len(command) > 0 {
		cfg.command = strings.clone_to_cstring(command, context.temp_allocator)
	}
	t.surface = ghostty_surface_new(t.app, &cfg)
	if t.surface == nil {
		return "the shell did not start (ghostty_surface_new)"
	}
	sync.atomic_store(&t.closed, false)
	// A new surface starts visible and focused in libghostty; say what is true.
	t.visible, t.focused = false, false
	ghostty_surface_set_occlusion(t.surface, false)
	ghostty_surface_set_focus(t.surface, false)
	t.last_px, t.last_scale = {}, 0
	t.forwarded = {}
	t.buttons = {}
	return ""
}

// Ends the shell and drops its view: libghostty's layer in it keeps a pointer to the
// freed renderer, so a new shell gets a new view (as zmux makes a view per surface).
terminal_free :: proc(t: ^Terminal) {
	if t.confirm.state != nil {
		delete(t.confirm.text, runtime.heap_allocator())
		t.confirm = {}
	}
	if t.surface != nil {
		ghostty_surface_free(t.surface)
		t.surface = nil
	}
	if t.view != nil {
		msgSend(nil, t.view, "removeFromSuperview")
		t.view->release()
		t.view = nil
	}
	t.forwarded = {}
	t.buttons = {}
	t.hover = .None
	t.visible, t.focused = false, false
	sync.atomic_store(&t.closed, false)
}

terminal_destroy :: proc(t: ^Terminal) {
	terminal_free(t)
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
terminal_sync_geometry :: proc(t: ^Terminal) {
	if !t.visible || t.surface == nil || t.view == nil {
		return
	}
	window := intrinsics.objc_send(^NS.Window, t.view, "window")
	if window == nil {
		return
	}
	scale := f64(window->backingScaleFactor())
	size := intrinsics.objc_send(NS.Size, t.view, "convertSizeToBacking:", t.view->bounds().size)
	terminal_set_size(t, int(size.width), int(size.height), scale)
}

terminal_set_size :: proc(t: ^Terminal, w, h: int, scale: f64) {
	px := [2]int{w, h}
	if t.surface == nil || px.x < 1 || px.y < 1 || (px == t.last_px && scale == t.last_scale) {
		return
	}
	t.last_px, t.last_scale = px, scale
	if t.view != nil {
		if layer := t.view->layer(); layer != nil {
			intrinsics.objc_send(nil, layer, "setContentsScale:", NS.Float(scale))
		}
	}
	ghostty_surface_set_content_scale(t.surface, scale, scale)
	ghostty_surface_set_size(t.surface, u32(px.x), u32(px.y))
}

// Hidden keeps the surface, the PTY, and the shell; libghostty only stops drawing
// (ghostty_surface_set_occlusion takes "visible").
terminal_set_visible :: proc(t: ^Terminal, visible: bool) {
	if t.surface == nil || t.visible == visible {
		return
	}
	t.visible = visible
	ghostty_surface_set_occlusion(t.surface, visible)
	if visible {
		terminal_sync_geometry(t)
	} else {
		terminal_set_focused(t, false)
	}
}

terminal_set_focused :: proc(t: ^Terminal, focused: bool) {
	if t.surface == nil || t.focused == focused {
		return
	}
	t.focused = focused
	ghostty_surface_set_focus(t.surface, focused)
}

// ---------------------------------------------------------------- the view

// An NSView subclass with only: a flipped coordinate system (libghostty takes mouse
// points from the top left, as zmux), and the new size sent from setFrameSize:, so the
// grid follows a live window resize (AppKit runs its own loop then, not zdit's).
@(private = "file")
terminal_view_new :: proc(t: ^Terminal) -> ^NS.View {
	cls := NS.objc_lookUpClass("ZditTerminalView")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSView"), "ZditTerminalView", 0)
		NS.class_addIvar(cls, "zdit_terminal", size_of(rawptr), 3, "^v")
		set_frame_size :: proc "c" (self: NS.id, cmd: NS.SEL, size: NS.Size) {
			super := cast(proc "c" (_: NS.id, _: NS.SEL, _: NS.Size))NS.class_getMethodImplementation(NS.objc_lookUpClass("NSView"), cmd)
			super(self, cmd, size)
			context = runtime.default_context()
			if t := terminal_of(self); t != nil {
				terminal_sync_geometry(t)
			}
		}
		backing_changed :: proc "c" (self: NS.id, cmd: NS.SEL) {
			super := cast(proc "c" (_: NS.id, _: NS.SEL))NS.class_getMethodImplementation(NS.objc_lookUpClass("NSView"), cmd)
			super(self, cmd)
			context = runtime.default_context()
			if t := terminal_of(self); t != nil {
				terminal_sync_geometry(t)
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
	NS.object_setInstanceVariable(v, "zdit_terminal", t)
	return v
}

@(private = "file")
terminal_of :: proc "contextless" (view: NS.id) -> ^Terminal {
	p: rawptr
	NS.object_getInstanceVariable(view, "zdit_terminal", &p)
	return (^Terminal)(p)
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

// Frames the navigator, the divider, and the terminal in the content view (points, y up).
panes_layout :: proc(st: ^State) {
	t := &st.term
	content := st.window->contentView()
	if content == nil || st.view == nil {
		return
	}
	b := content->bounds()
	w, h := f64(b.size.width), f64(b.size.height)
	if !t.shown || t.view == nil {
		set_frame(st.view, 0, 0, w, h)
		return
	}
	th := terminal_height(t.split, h)
	set_frame(t.view, 0, 0, w, th)
	set_frame(t.divider, 0, th, w, TERM_DIVIDER)
	set_frame(st.view, 0, th + TERM_DIVIDER, w, max(h - th - TERM_DIVIDER, 1))
}

@(private = "file")
set_frame :: proc(v: ^NS.View, x, y, w, h: f64) {
	msgSend(nil, v, "setFrame:", NS.Rect{{NS.Float(x), NS.Float(y)}, {NS.Float(w), NS.Float(h)}})
}

set_layer_color :: proc(v: ^NS.View, c: Color) {
	color := NS.Color.colorWithSRGBRed(NS.Float(c.r) / 255, NS.Float(c.g) / 255, NS.Float(c.b) / 255, 1)
	msgSend(nil, v->layer(), "setBackgroundColor:", msgSend(rawptr, color, "CGColor"))
}

// The divider shows where the keyboard is: the accent while the terminal has it.
@(private = "file")
divider_sync :: proc(st: ^State) {
	t := &st.term
	if t.divider != nil {
		set_layer_color(t.divider, C_ACCENT if t.keys else C_BORDER)
	}
}

// ---------------------------------------------------------------- the panel

// Shows or hides the panel. Showing starts libghostty and the shell when there is none
// and gives the terminal the keyboard; hiding gives it to the navigator and keeps the
// shell.
terminal_show :: proc(st: ^State, shown: bool) {
	t := &st.term
	st.dirty = true
	if !shown {
		if !t.shown {
			return
		}
		t.shown = false
		t.drag = false
		t.hover = .None
		terminal_release_buttons(t)
		if t.view != nil {
			msgSend(nil, t.view, "setHidden:", NS.BOOL(true))
		}
		msgSend(nil, t.divider, "setHidden:", NS.BOOL(true))
		terminal_set_visible(t, false)
		terminal_keys(st, false)
		panes_layout(st)
		return
	}
	if t.surface != nil && ghostty_surface_process_exited(t.surface) {
		terminal_free(t) // a shell that ended while the panel was hidden
	}
	if t.app == nil {
		if why := terminal_start(t); len(why) > 0 {
			nav.set_message(&st.app, "terminal: %s", why)
			return
		}
	}
	content := st.window->contentView()
	if t.divider == nil {
		t.divider = NS.View.alloc()->initWithFrame({})
		t.divider->setWantsLayer(true)
		content->addSubview(t.divider)
		track_mouse(t.divider)
	}
	if t.view == nil {
		t.view = terminal_view_new(t)
		content->addSubview(t.view)
		track_mouse(t.view)
	}
	if t.split <= 0 {
		t.split = TERM_SPLIT
	}
	t.shown = true
	msgSend(nil, t.view, "setHidden:", NS.BOOL(false))
	msgSend(nil, t.divider, "setHidden:", NS.BOOL(false))
	panes_layout(st)
	if t.surface == nil {
		if why := terminal_open(t, f64(st.window->backingScaleFactor())); len(why) > 0 {
			nav.set_message(&st.app, "terminal: %s", why)
			terminal_show(st, false)
			return
		}
	}
	terminal_set_visible(t, true)
	terminal_keys(st, true)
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
	keys := want && t.shown && t.surface != nil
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
	divider_sync(st)
	terminal_sync_focus(st)
}

// libghostty's focus follows the app, the key window, and who has the keyboard (zmux:
// keep first responder, the selected pane, Ghostty focus, and occlusion in step).
// Self-tests do not take focus from the user, so they skip the window check.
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
	key := bool(msgSend(NS.BOOL, st.window, "isKeyWindow"))
	window_ok := (active && key) || st.unfocused
	terminal_set_focused(t, t.keys && t.shown && window_ok)
}

// Runs once per pass of the main loop: ticks libghostty when it asked, frees a shell that
// exited, and keeps focus in step.
terminal_loop :: proc(st: ^State) {
	t := &st.term
	if t.app == nil {
		return
	}
	if sync.atomic_load(&t.wake_pending) {
		terminal_tick(t)
	}
	if sync.atomic_load(&t.closed) {
		sync.atomic_store(&t.closed, false)
		if t.surface != nil && !ghostty_surface_process_exited(t.surface) {
			// A Ghostty key binding asked to close a running shell: hide it instead.
			terminal_show(st, false)
		} else {
			terminal_free(t)
			terminal_show(st, false)
			nav.set_message(&st.app, "The shell exited. Cmd-J starts a new one.")
		}
		st.dirty = true
	}
	if t.confirm.state != nil {
		terminal_confirm(t)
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
terminal_confirm :: proc(t: ^Terminal) {
	NS.scoped_autoreleasepool()
	title, info, yes, no: string
	if t.confirm.req == G_CLIPBOARD_REQUEST_OSC_52_READ {
		title = "A program in the terminal wants to read the clipboard."
		info = "Allow it only when you trust the program; it gets the text you copied."
		yes, no = "Allow", "Deny"
	} else {
		text := t.confirm.text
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
	terminal_confirm_done(t, msgSend(NS.Integer, alert, "runModal") == FIRST_BUTTON)
}

// Answers the waiting request: the text when allowed, else nothing (as Ghostty's app).
terminal_confirm_done :: proc(t: ^Terminal, allow: bool) {
	cf := t.confirm
	t.confirm = {}
	if t.surface != nil && cf.state != nil {
		text := strings.clone_to_cstring(cf.text if allow else "", context.temp_allocator)
		ghostty_surface_complete_clipboard_request(t.surface, text, cf.state, true)
	}
	delete(cf.text, runtime.heap_allocator())
}

// ---------------------------------------------------------------- keys

// What a key does while the terminal has the keyboard.
Terminal_Route :: enum u8 {
	Shell, // to libghostty (Cmd-C, Cmd-V, Cmd-K, ... and every key without a zdit action)
	App, // a zdit shortcut; the terminal keeps the keyboard
	Navigator, // a zdit shortcut that opens something in the navigator: it gets the keyboard
	Hide, // Cmd-W: hide the panel; the shell stays
}

// The zdit shortcuts that still work in the terminal: the terminal's own, and the ones
// that open a view, move tabs, or quit. Copy goes to the shell (its selection), and
// Cmd-Option-P only means something in a list.
terminal_route :: proc(act: nav.Key_Action) -> Terminal_Route {
	#partial switch act {
	case .Terminal_Toggle, .Terminal_Focus, .Quit, .New_Window, .Tree_Toggle, .Tab_Next_Global, .Tab_Prev_Global:
		return .App
	case .Palette_Toggle, .Files_Open, .Symbols, .Project_Symbols, .Project_Types, .Grep_Open, .Changes_Open, .History_Open, .Reveal_Toggle, .Keys_Toggle, .Projects_Open:
		return .Navigator
	case .Close:
		return .Hide
	}
	return .Shell
}

// A key press while the terminal has the keyboard.
terminal_key_down :: proc(st: ^State, ev: ^NS.Event) {
	flags := ev->modifierFlags()
	buf: [48]u8
	spec := global_spec(.Command in flags, .Control in flags, .Option in flags, .Shift in flags, ev->keyCode(), ev->charactersIgnoringModifiers()->odinString(), buf[:])
	act := nav.global_action(spec)
	switch terminal_route(act) {
	case .Shell:
		terminal_key(&st.term, ev, .Repeat if ev->isARepeat() else .Press)
	case .App:
		run_global(st, act, ev->isARepeat())
	case .Navigator:
		terminal_keys(st, false)
		st.term.palette_from = act == .Palette_Toggle
		run_global(st, act, ev->isARepeat())
	case .Hide:
		if !ev->isARepeat() {
			terminal_show(st, false)
		}
	}
	st.dirty = st.dirty || act != .None
}

// zmux: TerminalView.sendKey (press, repeat, and release share it). A release goes to the
// surface only when its press did, also after the keyboard moved. Main thread only:
// AppKit reads the keyboard layout there for charactersByApplyingModifiers.
terminal_key :: proc(t: ^Terminal, ev: ^NS.Event, action: G_Key_Action) {
	if t.surface == nil {
		return
	}
	code := ev->keyCode()
	if !forward_track(t, code, action != .Release) {
		return
	}
	mods := g_mods(ev->modifierFlags()) | sided_mods(transmute(NS.UInteger)ev->modifierFlags())
	translation := ns_flags(ghostty_surface_key_translation_mods(t.surface, mods))
	unshifted: rune
	for r in chars_with(ev, {}) {
		unshifted = r
		break
	}
	text, _ := terminal_text(ev, translation)
	terminal_send_key(t, action, code, mods, g_mods(translation - {.Control, .Command}), unshifted, text)
}

// One key to libghostty; text "" for none.
terminal_send_key :: proc(t: ^Terminal, action: G_Key_Action, code: u16, mods, consumed: G_Mods, unshifted: rune, text: string) {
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
	_ = ghostty_surface_key(t.surface, input)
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

// A key went up: the release to the surface if its press went there.
terminal_key_up :: proc(t: ^Terminal, ev: ^NS.Event) {
	if code := ev->keyCode(); int(code) < len(t.key_owner) {
		t.key_owner[code] = .None
	}
	terminal_key(t, ev, .Release)
}

// Records a press (true) or checks and clears a release; false: drop the release.
forward_track :: proc(t: ^Terminal, code: u16, press: bool) -> bool {
	if int(code) >= len(t.forwarded) {
		return press
	}
	if press {
		t.forwarded[code] = true
		return true
	}
	was := t.forwarded[code]
	t.forwarded[code] = false
	return was
}

// A modifier key alone (FlagsChanged), as Ghostty's SurfaceView.flagsChanged: a press or
// release of that key, without text. Goes to the surface while the terminal has the
// keyboard; a release also when its press went there.
terminal_flags :: proc(t: ^Terminal, ev: ^NS.Event, has_keys: bool) {
	if t.surface == nil {
		return
	}
	code := ev->keyCode()
	flags := transmute(NS.UInteger)ev->modifierFlags()
	press, ok := modifier_press(code, flags)
	if !ok || (!has_keys && press) || !forward_track(t, code, press) {
		return
	}
	input := G_Key {
		action  = .Press if press else .Release,
		mods    = g_mods(ev->modifierFlags()) | sided_mods(flags),
		keycode = u32(code),
	}
	_ = ghostty_surface_key(t.surface, input)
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

// The pointer over the terminal, from libghostty's shape.
@(private = "file")
terminal_cursor :: proc(t: ^Terminal) {
	switch t.mouse_shape {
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

// Mouse events for the terminal and the divider, before the navigator's mouse_event.
// True: the event was the terminal's (the navigator does not see it). A drag that
// started in the navigator stays the navigator's.
terminal_mouse_event :: proc(st: ^State, ev: ^NS.Event) -> bool {
	t := &st.term
	if !t.shown || t.view == nil || ev->window() != st.window || mouse.drag != .None {
		return false
	}
	content := st.window->contentView()
	p := msgSend(NS.Point, content, "convertPoint:fromView:", ev->locationInWindow(), NS.id(nil))
	live := t.surface != nil
	over_term := live && in_frame(t.view, p)
	over_div := in_frame(t.divider, p, TERM_DIVIDER_SLOP)
	#partial switch ev->type() {
	case .LeftMouseDown:
		if over_div {
			t.drag = true
			return true
		}
		if over_term {
			terminal_keys(st, true)
			terminal_mouse_button(t, ev, .Press, .Left)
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
		if live && .Left in t.buttons {
			terminal_mouse_pos(t, ev)
			return true
		}
		return false
	case .LeftMouseUp:
		if t.drag {
			t.drag = false
			return true
		}
		if .Left in t.buttons {
			terminal_mouse_button(t, ev, .Release, .Left)
			return true
		}
		return false
	case .RightMouseDown, .OtherMouseDown:
		if over_term {
			terminal_mouse_button(t, ev, .Press, mouse_button_of(ev))
			return true
		}
	case .RightMouseUp, .OtherMouseUp:
		// The release goes where the press went, wherever the pointer is now.
		if b := mouse_button_of(ev); b in t.buttons {
			terminal_mouse_button(t, ev, .Release, b)
			return true
		}
	case .RightMouseDragged, .OtherMouseDragged:
		if live && mouse_button_of(ev) in t.buttons {
			terminal_mouse_pos(t, ev)
			return true
		}
	case .MouseMoved, .MouseEntered, .MouseExited:
		if t.drag {
			return true
		}
		hover := Terminal_Hover.Divider if over_div else .Terminal if over_term else .None
		if hover != .None && t.hover == .None {
			mouse_leave(st)
		}
		if t.hover == .Terminal && hover != .Terminal && live {
			ghostty_surface_mouse_pos(t.surface, -1, -1, g_mods(ev->modifierFlags()))
		}
		was := t.hover
		t.hover = hover
		switch hover {
		case .Divider:
			if was != .Divider {
				msgSend(^NS.Cursor, NS.Cursor, "resizeUpDownCursor")->set()
				mouse.cursor = -1
			}
			return true
		case .Terminal:
			terminal_mouse_pos(t, ev)
			if was != .Terminal {
				terminal_cursor(t)
			}
			return true
		case .None:
		}
		return false
	case .ScrollWheel:
		if over_term {
			mods: c.int = 1 if ev->hasPreciseScrollingDeltas() else 0
			mods |= momentum(ev->momentumPhase()) << 1
			ghostty_surface_mouse_scroll(t.surface, f64(ev->scrollingDeltaX()), f64(ev->scrollingDeltaY()), mods)
			return true
		}
	}
	return false
}

@(private = "file")
terminal_mouse_pos :: proc(t: ^Terminal, ev: ^NS.Event) {
	p := msgSend(NS.Point, t.view, "convertPoint:fromView:", ev->locationInWindow(), NS.id(nil))
	ghostty_surface_mouse_pos(t.surface, f64(p.x), f64(p.y), g_mods(ev->modifierFlags()))
}

@(private = "file")
terminal_mouse_button :: proc(t: ^Terminal, ev: ^NS.Event, state: G_Mouse_State, button: G_Mouse_Button) {
	if state == .Press {
		t.buttons += {button}
	} else {
		t.buttons -= {button}
	}
	if t.surface == nil {
		return
	}
	terminal_mouse_pos(t, ev)
	_ = ghostty_surface_mouse_button(t.surface, state, button, g_mods(ev->modifierFlags()))
}

// Releases the buttons pressed in the terminal (the panel hides with one held down).
terminal_release_buttons :: proc(t: ^Terminal) {
	if t.surface != nil {
		for b in t.buttons {
			_ = ghostty_surface_mouse_button(t.surface, .Release, b, 0)
		}
	}
	t.buttons = {}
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
