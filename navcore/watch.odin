package navcore

import "base:runtime"
import "core:c"
import "core:strings"
import "core:sync"
import "core:sys/kqueue"
import "core:sys/posix"
import "core:thread"

// Watches the opened folder with FSEvents (no polling). FSEvents runs the callback on
// a private dispatch queue; it records the changed paths and calls `notify`, and the
// UI thread applies them in app_tick (see refresh.odin).

foreign import CoreServices "system:CoreServices.framework"
foreign import CoreFoundation "system:CoreFoundation.framework"
foreign import libSystem "system:System"

@(private)
FS_Event_Stream_Context :: struct {
	version:          int,
	info:             rawptr,
	retain:           rawptr,
	release:          rawptr,
	copy_description: rawptr,
}

@(private)
FS_Event_Callback :: proc "c" (stream: rawptr, info: rawptr, count: c.size_t, paths: rawptr, flags: [^]u32, ids: [^]u64)

@(private)
CF_Array_Callbacks :: struct {
	version:                                 int,
	retain, release, copy_description, equal: rawptr,
}

@(default_calling_convention = "c")
foreign CoreServices {
	@(private)
	FSEventStreamCreate :: proc(allocator: rawptr, callback: FS_Event_Callback, ctx: ^FS_Event_Stream_Context, paths: rawptr, since_when: u64, latency: f64, flags: u32) -> rawptr ---
	@(private)
	FSEventStreamSetDispatchQueue :: proc(stream: rawptr, queue: rawptr) ---
	@(private)
	FSEventStreamStart :: proc(stream: rawptr) -> b8 ---
	@(private)
	FSEventStreamStop :: proc(stream: rawptr) ---
	@(private)
	FSEventStreamInvalidate :: proc(stream: rawptr) ---
	@(private)
	FSEventStreamRelease :: proc(stream: rawptr) ---
}

@(default_calling_convention = "c")
foreign CoreFoundation {
	@(private)
	kCFTypeArrayCallBacks: CF_Array_Callbacks
	@(private)
	CFStringCreateWithBytes :: proc(alloc: rawptr, bytes: [^]u8, count: int, encoding: u32, external: b8) -> rawptr ---
	@(private)
	CFArrayCreate :: proc(alloc: rawptr, values: [^]rawptr, count: int, callbacks: ^CF_Array_Callbacks) -> rawptr ---
	@(private)
	CFRelease :: proc(cf: rawptr) ---
}

@(default_calling_convention = "c")
foreign libSystem {
	@(private)
	dispatch_queue_create :: proc(label: cstring, attr: rawptr) -> rawptr ---
	@(private)
	dispatch_release :: proc(object: rawptr) ---
	@(private)
	dispatch_sync_f :: proc(queue: rawptr, ctx: rawptr, work: proc "c" (ctx: rawptr)) ---
	@(private)
	realpath :: proc(path: cstring, resolved: [^]u8) -> cstring ---
}

@(private)
CF_STRING_ENCODING_UTF8 :: 0x08000100
@(private)
FS_EVENT_SINCE_NOW :: 0xFFFF_FFFF_FFFF_FFFF
@(private)
FS_CREATE_FILE_EVENTS :: 0x10
@(private)
FS_CREATE_WATCH_ROOT :: 0x04

FS_MUST_SCAN_SUBDIRS :: 0x1
FS_USER_DROPPED :: 0x2
FS_KERNEL_DROPPED :: 0x4
FS_ROOT_CHANGED :: 0x20
FS_ITEM_CREATED :: 0x100
FS_ITEM_REMOVED :: 0x200
FS_ITEM_RENAMED :: 0x800
FS_ITEM_MODIFIED :: 0x1000
FS_ITEM_IS_DIR :: 0x20000

// Batches FSEvents changes before delivering them, so a burst of writes is one update.
WATCH_LATENCY :: 0.05

Change :: struct {
	path:  string, // relative to the root; heap allocator
	flags: u32, // FSEvents item flags, combined for one path within a batch
}

// File changes kept for the main thread; past this, one full check replaces them.
MAX_PENDING_CHANGES :: 20_000

Watcher :: struct {
	prefix:     string, // real path of the root with a trailing '/'
	stream:     rawptr,
	queue:      rawptr,
	mutex:      sync.Mutex,
	pending:    [dynamic]Change, // guarded by mutex; heap allocator
	rescan_all: bool, // guarded by mutex: events were dropped, check everything
	git_changed: bool, // atomic: the Git index, HEAD, or a ref changed
	notify:     proc(), // called on the FSEvents queue after new changes
}

// Starts watching `root`. Returns false when FSEvents is not available for it.
watcher_start :: proc(w: ^Watcher, root: string, notify: proc()) -> bool {
	buf: [1025]u8
	croot := strings.clone_to_cstring(root, context.temp_allocator)
	real := realpath(croot, &buf[0])
	if real == nil {
		return false
	}
	w.prefix = strings.concatenate({string(real), "/"}) if string(real) != "/" else strings.clone("/")
	w.notify = notify

	path := string(real)
	cfpath := CFStringCreateWithBytes(nil, raw_data(path), len(path), CF_STRING_ENCODING_UTF8, false)
	paths := CFArrayCreate(nil, &cfpath, 1, &kCFTypeArrayCallBacks)
	CFRelease(cfpath)
	defer CFRelease(paths)

	ctx := FS_Event_Stream_Context{info = w}
	w.stream = FSEventStreamCreate(nil, watch_callback, &ctx, paths, FS_EVENT_SINCE_NOW, WATCH_LATENCY, FS_CREATE_FILE_EVENTS | FS_CREATE_WATCH_ROOT)
	if w.stream == nil {
		return false
	}
	w.queue = dispatch_queue_create("zdit.watch", nil)
	FSEventStreamSetDispatchQueue(w.stream, w.queue)
	if !FSEventStreamStart(w.stream) {
		watcher_stop(w)
		return false
	}
	return true
}

watcher_stop :: proc(w: ^Watcher) {
	if w.stream != nil {
		FSEventStreamStop(w.stream)
		FSEventStreamInvalidate(w.stream)
		// Wait for a callback that may still run on the queue.
		dispatch_sync_f(w.queue, nil, proc "c" (_: rawptr) {})
		FSEventStreamRelease(w.stream)
		dispatch_release(w.queue)
		w.stream = nil
		w.queue = nil
	}
	changes, _ := watcher_take(w)
	watcher_free_changes(changes)
	delete(w.prefix)
	w.prefix = ""
}

// Takes the changes recorded since the last call.
watcher_take :: proc(w: ^Watcher) -> (changes: [dynamic]Change, rescan_all: bool) {
	sync.mutex_lock(&w.mutex)
	changes = w.pending
	w.pending = nil
	rescan_all = w.rescan_all
	w.rescan_all = false
	sync.mutex_unlock(&w.mutex)
	return
}

watcher_free_changes :: proc(changes: [dynamic]Change) {
	for ch in changes {
		delete(ch.path, runtime.heap_allocator())
	}
	delete(changes)
}

@(private)
watch_callback :: proc "c" (stream: rawptr, info: rawptr, count: c.size_t, paths: rawptr, flags: [^]u32, ids: [^]u64) {
	context = runtime.default_context()
	context.allocator = runtime.heap_allocator()
	w := (^Watcher)(info)
	list := ([^]cstring)(paths)
	added := false
	sync.mutex_lock(&w.mutex)
	for i in 0 ..< int(count) {
		f := flags[i]
		if f & (FS_MUST_SCAN_SUBDIRS | FS_USER_DROPPED | FS_KERNEL_DROPPED | FS_ROOT_CHANGED) != 0 {
			w.rescan_all = true
			added = true
			continue
		}
		p := string(list[i])
		if !strings.has_prefix(p, w.prefix) {
			continue
		}
		rel := strings.trim_right(p[len(w.prefix):], "/")
		if len(rel) == 0 || rel == ".git" {
			continue
		}
		if strings.has_prefix(rel, ".git/") {
			// Staging or a commit changes what the Git changes view shows.
			if rel == ".git/index" || rel == ".git/HEAD" || strings.has_prefix(rel, ".git/refs/") {
				sync.atomic_store(&w.git_changed, true)
				added = true
			}
			continue
		}
		if len(w.pending) >= MAX_PENDING_CHANGES {
			// Nobody takes them (a project shown in another tab of the window, or a
			// long build): check everything once instead of keeping each one.
			for ch in w.pending {
				delete(ch.path)
			}
			clear(&w.pending)
			w.rescan_all = true
			added = true
			continue
		}
		if w.rescan_all {
			added = true
			continue // everything is checked anyway
		}
		append(&w.pending, Change{strings.clone(rel), f})
		added = true
	}
	sync.mutex_unlock(&w.mutex)
	if added && w.notify != nil {
		w.notify()
	}
}

// ---------------------------------------------------------------- Git HEAD

// Watches the HEAD file of the project's worktree when it is outside the folder's
// watcher (a linked worktree's Git folder, or the repository's .git above a subfolder
// project): FSEvents on that Git folder, so a HEAD replaced by a rename (Git writes
// HEAD.lock, then renames it) is seen too. Only HEAD counts; zdit's own Git reads never
// write it.
Head_Watch :: struct {
	dir:     string, // the Git folder as Git named it (owned); "" when not watching
	head:    string, // the real path of its HEAD file (owned)
	stream:  rawptr,
	queue:   rawptr,
	changed: bool, // atomic: HEAD changed, or the Git folder went or moved
	notify:  proc(),
}

// Watches HEAD in Git folder `dir` ("" stops). Cheap when it watches `dir` already.
head_watch_set :: proc(hw: ^Head_Watch, dir: string, notify: proc()) {
	if dir == hw.dir {
		return
	}
	head_watch_stop(hw)
	if len(dir) == 0 {
		return
	}
	hw.dir = strings.clone(dir)
	buf: [1025]u8
	real := realpath(strings.clone_to_cstring(dir, context.temp_allocator), &buf[0])
	if real == nil {
		return
	}
	hw.head = strings.concatenate({string(real), "/HEAD"})
	hw.notify = notify
	path := string(real)
	cfpath := CFStringCreateWithBytes(nil, raw_data(path), len(path), CF_STRING_ENCODING_UTF8, false)
	paths := CFArrayCreate(nil, &cfpath, 1, &kCFTypeArrayCallBacks)
	CFRelease(cfpath)
	defer CFRelease(paths)
	ctx := FS_Event_Stream_Context{info = hw}
	hw.stream = FSEventStreamCreate(nil, head_watch_callback, &ctx, paths, FS_EVENT_SINCE_NOW, WATCH_LATENCY, FS_CREATE_FILE_EVENTS | FS_CREATE_WATCH_ROOT)
	if hw.stream == nil {
		return
	}
	hw.queue = dispatch_queue_create("zdit.head", nil)
	FSEventStreamSetDispatchQueue(hw.stream, hw.queue)
	if !FSEventStreamStart(hw.stream) {
		FSEventStreamInvalidate(hw.stream)
		FSEventStreamRelease(hw.stream)
		dispatch_release(hw.queue)
		hw.stream, hw.queue = nil, nil
	}
}

head_watch_stop :: proc(hw: ^Head_Watch) {
	if hw.stream != nil {
		FSEventStreamStop(hw.stream)
		FSEventStreamInvalidate(hw.stream)
		dispatch_sync_f(hw.queue, nil, proc "c" (_: rawptr) {})
		FSEventStreamRelease(hw.stream)
		dispatch_release(hw.queue)
		hw.stream, hw.queue = nil, nil
	}
	delete(hw.dir)
	delete(hw.head)
	hw.dir, hw.head = "", ""
	sync.atomic_store(&hw.changed, false)
}

@(private)
head_watch_callback :: proc "c" (stream: rawptr, info: rawptr, count: c.size_t, paths: rawptr, flags: [^]u32, ids: [^]u64) {
	context = runtime.default_context()
	hw := (^Head_Watch)(info)
	list := ([^]cstring)(paths)
	for i in 0 ..< int(count) {
		if string(list[i]) == hw.head || flags[i] & (FS_MUST_SCAN_SUBDIRS | FS_USER_DROPPED | FS_KERNEL_DROPPED | FS_ROOT_CHANGED) != 0 {
			sync.atomic_store(&hw.changed, true)
			if hw.notify != nil {
				hw.notify()
			}
			return
		}
	}
}

// ---------------------------------------------------------------- open file

// Watches the open file with kqueue, which reports writes within milliseconds
// (FSEvents takes about 100 ms). A thread blocks in kevent; after an event it waits
// up to FILE_SETTLE for more, so a file written in several chunks is read once.

FILE_SETTLE :: 0.008
@(private)
FILE_SETTLE_MAX :: 0.1
@(private)
O_EVTONLY :: 0x8000
@(private)
TIMER_IDENT :: 2 // the one-shot timer of file_watch_recheck


// A zero File_Watch is valid and owns no descriptors: `kq` and `fd` are only open while
// `worker` runs (its zero `fd` is not a descriptor to close).
File_Watch :: struct {
	kq:      kqueue.KQ,
	fd:      posix.FD, // the watched file, or -1 (only while `worker` is set)
	path:    string, // repo-relative path of the watched file (owned)
	changed: bool, // atomic: the file changed; re-read it
	gone:    bool, // atomic: the file was deleted or replaced; watch the path again
	worker:  ^thread.Thread,
	notify:  proc(),
}

file_watch_start :: proc(fw: ^File_Watch, notify: proc()) -> bool {
	fw.fd = -1
	fw.notify = notify
	kq, err := kqueue.kqueue()
	if err != nil {
		return false
	}
	quit := kqueue.KEvent{ident = 1, filter = .User, flags = {.Add, .Clear}}
	if _, kerr := kqueue.kevent(kq, {quit}, nil, nil); kerr != nil {
		posix.close(posix.FD(kq))
		return false
	}
	fw.kq = kq
	fw.worker = thread.create_and_start_with_poly_data(fw, file_watch_worker)
	if fw.worker == nil {
		posix.close(posix.FD(kq))
		return false
	}
	return true
}

// Watches `rel` (or nothing when it is empty). Cheap when nothing changed.
file_watch_set :: proc(fw: ^File_Watch, root, rel: string) {
	if fw.worker == nil {
		return
	}
	if rel == fw.path && fw.fd >= 0 && !sync.atomic_load(&fw.gone) {
		return
	}
	if fw.fd >= 0 {
		posix.close(fw.fd) // also removes its kqueue filter
		fw.fd = -1
	}
	if rel != fw.path {
		delete(fw.path)
		fw.path = strings.clone(rel)
	}
	sync.atomic_store(&fw.gone, false)
	if len(rel) == 0 {
		return
	}
	joined := join_path(root, rel)
	full := strings.clone_to_cstring(joined, context.temp_allocator)
	delete(joined)
	fd := posix.open(full, transmute(posix.O_Flags)c.int(O_EVTONLY))
	if fd < 0 {
		return // missing: FSEvents reports when it comes back
	}
	ev := kqueue.KEvent{ident = uintptr(fd), filter = .VNode, flags = {.Add, .Clear}}
	ev.fflags.vnode = {.Delete, .Write, .Extend, .Rename, .Revoke}
	if _, err := kqueue.kevent(fw.kq, {ev}, nil, nil); err != nil {
		posix.close(fd)
		return
	}
	fw.fd = fd
}

// Reports the open file as changed after `seconds` (once; a new call replaces the
// timer), so it is read again even when nothing else writes to it.
file_watch_recheck :: proc(fw: ^File_Watch, seconds: f64) {
	if fw.worker == nil {
		return
	}
	ev := kqueue.KEvent{ident = TIMER_IDENT, filter = .Timer, flags = {.Add, .One_Shot}, data = c.long(max(seconds, 0.001) * 1e6)}
	ev.fflags.timer = {.USeconds}
	_, _ = kqueue.kevent(fw.kq, {ev}, nil, nil)
}

file_watch_stop :: proc(fw: ^File_Watch) {
	defer {
		delete(fw.path)
		fw.path = ""
	}
	if fw.worker == nil {
		return // never started: no descriptors to close
	}
	quit := kqueue.KEvent{ident = 1, filter = .User}
	quit.fflags.user = {.Trigger}
	_, _ = kqueue.kevent(fw.kq, {quit}, nil, nil)
	thread.join(fw.worker)
	thread.destroy(fw.worker)
	fw.worker = nil
	if fw.fd >= 0 {
		posix.close(fw.fd)
		fw.fd = -1
	}
	posix.close(posix.FD(fw.kq))
	fw.kq = 0
}

@(private)
file_watch_worker :: proc(fw: ^File_Watch) {
	events: [8]kqueue.KEvent
	for {
		n, err := kqueue.kevent(fw.kq, nil, events[:], nil)
		if err != nil && err != .EINTR {
			return
		}
		got := false
		for ev in events[:max(n, 0)] {
			#partial switch ev.filter {
			case .User:
				return
			case .Timer:
				got = true // file_watch_recheck: read the file again
			case .VNode:
				got = true
				if ev.fflags.vnode & {.Delete, .Rename, .Revoke} != {} {
					sync.atomic_store(&fw.gone, true)
				}
			}
		}
		if !got {
			continue
		}
		// Let a burst of writes finish before the UI reads the file.
		settle: posix.timespec
		settle.tv_nsec = 8_000_000 // FILE_SETTLE
		waited := 0.0
		for waited < FILE_SETTLE_MAX {
			m, _ := kqueue.kevent(fw.kq, nil, events[:], &settle)
			if m <= 0 {
				break
			}
			for ev in events[:m] {
				#partial switch ev.filter {
				case .User:
					return
				case .VNode:
					if ev.fflags.vnode & {.Delete, .Rename, .Revoke} != {} {
						sync.atomic_store(&fw.gone, true)
					}
				}
			}
			waited += FILE_SETTLE
		}
		sync.atomic_store(&fw.changed, true)
		if fw.notify != nil {
			fw.notify()
		}
	}
}
