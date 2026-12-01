package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import NS "core:sys/darwin/Foundation"

// Files from Finder (and `open -a zdit file`): the Open Documents Apple Event. Each file
// opens in a window of its own, a new zdit process (as Cmd-Shift-N starts), file-first
// (`zdit <file>`, nav.app_init_lone): the file at once, its project (the Git work tree
// it is in, else its folder) read only when a command needs it. A file already open
// elsewhere opens again; no window, tab, or unsaved edit here changes.
//
// At launch from the app (the start script passes --from-app), zdit waits for the
// launch event before it opens anything: Open Application (the Dock, Spotlight, open
// -a) opens as before; Open Documents makes this process the first file's window, with
// no recent project, README, or empty window first, and starts one more for each other
// file. zdit.app declares the types it opens in app/Info.plist.

AE_CORE :: 0x61657674 // 'aevt'
AE_OPEN_DOCUMENTS :: 0x6F646F63 // 'odoc'
AE_OPEN_APPLICATION :: 0x6F617070 // 'oapp'
AE_REOPEN_APPLICATION :: 0x72617070 // 'rapp'
AE_DIRECT_OBJECT :: 0x2D2D2D2D // '----'

// How long a launch from the app waits for its launch event (it comes at once from
// Launch Services; this bounds a launch that has none).
LAUNCH_EVENT_WAIT :: 2 * time.Second

Finder_Launch :: enum u8 {
	Waiting, // the launch event has not come yet
	App, // Open Application, or no event in time
	Documents, // Open Documents: `finder_paths`
}

// Main thread only (Apple Events are handled there).
finder_launch: Finder_Launch
finder_started: bool // the launch is over: documents open new windows at once
finder_paths: [dynamic]string // files of the launch event, before finder_started (heap)
// Starts a window process; nil: spawn_window. Tests record the argv instead.
finder_spawn: proc(argv: []string) -> string

// Installs the Apple Event handlers, from NSApplication's
// applicationWillFinishLaunching: (after AppKit installs its own, before the launch
// event), so the call must come before finishLaunching.
finder_install :: proc(app: ^NS.Application) {
	msgSend(nil, app, "setDelegate:", finder_delegate())
}

// The delegate's class: it installs the handlers and receives the events.
finder_class :: proc() {
	cls := NS.objc_lookUpClass("ZditAppDelegate")
	if cls == nil {
		cls = NS.objc_allocateClassPair(NS.objc_lookUpClass("NSObject"), "ZditAppDelegate", 0)
		will_finish :: proc "c" (self: NS.id, cmd: NS.SEL, note: NS.id) {
			context = runtime.default_context()
			mgr := msgSend(^NS.Object, (^NS.Object)(NS.objc_lookUpClass("NSAppleEventManager")), "sharedAppleEventManager")
			sel := NS.sel_registerName("handleAppleEvent:withReplyEvent:")
			for id in ([]u32{AE_OPEN_DOCUMENTS, AE_OPEN_APPLICATION, AE_REOPEN_APPLICATION}) {
				msgSend(nil, mgr, "setEventHandler:andSelector:forEventClass:andEventID:", (^NS.Object)(self), sel, u32(AE_CORE), id)
			}
		}
		handle :: proc "c" (self: NS.id, cmd: NS.SEL, event: NS.id, reply: NS.id) {
			context = runtime.default_context()
			finder_event((^NS.Object)(event))
		}
		NS.class_addMethod(cls, NS.sel_registerName("applicationWillFinishLaunching:"), cast(NS.IMP)will_finish, "v@:@")
		NS.class_addMethod(cls, NS.sel_registerName("handleAppleEvent:withReplyEvent:"), cast(NS.IMP)handle, "v@:@@")
		NS.objc_registerClassPair(cls)
	}
}

// The app's delegate, made once and kept (the app holds it weakly).
finder_delegate :: proc() -> ^NS.Object {
	@(static) delegate: ^NS.Object
	if delegate == nil {
		finder_class()
		delegate = msgSend(^NS.Object, (^NS.Object)(NS.class_createInstance(NS.objc_lookUpClass("ZditAppDelegate"), 0)), "init")
	}
	return delegate
}

// An Open Application, Reopen, or Open Documents event.
finder_event :: proc(event: ^NS.Object) {
	id := msgSend(u32, event, "eventID")
	if id != AE_OPEN_DOCUMENTS {
		if finder_launch == .Waiting {
			finder_launch = .App
		}
		return
	}
	paths := finder_event_paths(event, context.temp_allocator)
	if finder_started {
		finder_open_windows(paths)
		return
	}
	for p in paths {
		append(&finder_paths, strings.clone(p, runtime.heap_allocator()))
	}
	finder_launch = .Documents
}

// The file paths of an Open Documents event: its direct object, a list of file URLs
// (or one).
finder_event_paths :: proc(event: ^NS.Object, allocator := context.allocator) -> []string {
	out := make([dynamic]string, allocator)
	list := msgSend(^NS.Object, event, "paramDescriptorForKeyword:", u32(AE_DIRECT_OBJECT))
	if list == nil {
		return out[:]
	}
	add :: proc(out: ^[dynamic]string, d: ^NS.Object, allocator: runtime.Allocator) {
		url := msgSend(^NS.Object, d, "fileURLValue")
		if url == nil {
			return
		}
		path := msgSend(^NS.String, url, "path")
		if path != nil {
			append(out, strings.clone(path->odinString(), allocator))
		}
	}
	n := msgSend(NS.Integer, list, "numberOfItems")
	if n == 0 {
		add(&out, list, allocator)
	}
	for i in 1 ..= n {
		add(&out, msgSend(^NS.Object, list, "descriptorAtIndex:", i), allocator)
	}
	return out[:]
}

// A file's project and its path there: the Git work tree above it (a .git folder or
// file), else its folder. A folder is its own project. ok is false when the path does
// not exist.
finder_project :: proc(path: string, allocator := context.allocator) -> (root, rel: string, ok: bool) {
	abs, err := os.get_absolute_path(path, context.temp_allocator)
	if err != nil || !os.exists(abs) {
		return
	}
	abs = disk_path(abs)
	if os.is_dir(abs) {
		return strings.clone(abs, allocator), "", true
	}
	dir := abs[:max(strings.last_index_byte(abs, '/'), 1)]
	for d := dir; len(d) > 1; {
		if os.exists(strings.concatenate({d, "/.git"}, context.temp_allocator)) {
			return strings.clone(d, allocator), strings.clone(abs[len(d) + 1:], allocator), true
		}
		i := strings.last_index_byte(d, '/')
		if i <= 0 {
			break
		}
		d = d[:i]
	}
	return strings.clone(dir, allocator), strings.clone(abs[len(dir) + 1:], allocator), true
}

// The path as the file system stores it (temp allocator): a file URL's path has its
// accents decomposed (NFD) while Git and the folder tree list the names as created, and
// /var is /private/var. The path itself when it cannot be opened.
disk_path :: proc(path: string) -> string {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {})
	if fd < 0 {
		return path
	}
	defer posix.close(fd)
	F_GETPATH :: 50 // sys/fcntl.h
	buf: [1024]u8 // MAXPATHLEN
	if posix.fcntl(fd, posix.FCNTL_Cmd(F_GETPATH), raw_data(buf[:])) == -1 {
		return path
	}
	return strings.clone(string(cstring(raw_data(buf[:]))), context.temp_allocator)
}

// The argv of a new window on `path`: file-first (`zdit -- <file>`), or a folder's
// project.
finder_window_args :: proc(exe, path: string, allocator := context.allocator) -> (argv: []string, ok: bool) {
	root, rel := finder_project(path, context.temp_allocator) or_return
	args := make([dynamic]string, 0, 3, allocator)
	append(&args, exe, "--", strings.clone(root if len(rel) == 0 else strings.concatenate({root, "/", rel}, context.temp_allocator), allocator))
	return args[:], true
}

// A new window for each path, in order. Paths that do not exist are skipped.
finder_open_windows :: proc(paths: []string) {
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		return
	}
	spawn := finder_spawn if finder_spawn != nil else spawn_window
	for p in paths {
		if argv, ok := finder_window_args(exe, p, context.temp_allocator); ok {
			_ = spawn(argv)
		}
	}
}

// A launch from the app: finishes launching (the handlers are installed) and waits for
// the launch event. Open Documents: `opt` becomes the first file's window (its project
// and file), and the other files open windows of their own. Returns true when it
// called finishLaunching.
finder_launch_wait :: proc(app: ^NS.Application, opt: ^Options) -> bool {
	finder_install(app)
	app->finishLaunching()
	deadline := time.tick_now()
	for finder_launch == .Waiting && time.tick_since(deadline) < LAUNCH_EVENT_WAIT {
		NS.scoped_autoreleasepool()
		until := NS.Date_dateWithTimeIntervalSinceNow(0.05)
		if ev := app->nextEventMatchingMask(NS.EventMaskAny, until, NS.DefaultRunLoopMode, true); ev != nil {
			app->sendEvent(ev)
		}
	}
	finder_launch_apply(opt)
	return true
}

// After the launch event: the first existing document is this window's, the others
// new windows. Later documents open new windows at once.
finder_launch_apply :: proc(opt: ^Options) {
	finder_started = true
	if finder_launch != .Documents {
		return
	}
	first := -1
	for p, i in finder_paths {
		if root, rel, ok := finder_project(p); ok {
			opt.dir, opt.file = root, rel
			opt.lone = len(rel) > 0 // a file: file-first; a folder: its project
			first = i
			break
		}
	}
	if first >= 0 {
		finder_open_windows(finder_paths[first + 1:])
	}
	for p in finder_paths {
		delete(p, runtime.heap_allocator())
	}
	clear(&finder_paths)
}

// ZDIT_LAUNCH_PROBE: the windows the launch would start, recorded instead.
@(private = "file")
probe_runs: [dynamic]string

finder_probe_spawn :: proc(argv: []string) -> string {
	append(&probe_runs, strings.join(argv[1:], "\t", runtime.heap_allocator()))
	return ""
}

// Writes the launch's decision: the event, this window's folder and file, and the
// argv (after the program) of each other window, tab-separated. 0, or 1 when the file
// cannot be written.
finder_probe_write :: proc(path: string, opt: Options) -> int {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, fmt.tprintf("event\t%v\ndir\t%s\nfile\t%s\n", finder_launch, opt.dir, opt.file))
	for r in probe_runs {
		strings.write_string(&b, fmt.tprintf("window\t%s\n", r))
	}
	return 0 if os.write_entire_file(path, strings.to_string(b)) == nil else 1
}
