// Measurement helpers: launch timing, scripted key events, and stats (macOS only).
// All times are seconds in the CACurrentMediaTime base (mach absolute time),
// the same base as NSEvent.timestamp and CAMetalDrawable.presentedTime.
package perf

import "base:intrinsics"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"

msgSend :: intrinsics.objc_send

foreign import QuartzCore "system:QuartzCore.framework"
foreign import libSystem "system:System"

@(default_calling_convention = "c")
foreign QuartzCore {
	CACurrentMediaTime :: proc() -> f64 ---
}

@(default_calling_convention = "c")
foreign libSystem {
	proc_pidinfo :: proc(pid: c.int, flavor: c.int, arg: u64, buffer: rawptr, buffersize: c.int) -> c.int ---
	getpid :: proc() -> c.int ---
}

now :: proc "contextless" () -> f64 {
	return CACurrentMediaTime()
}

// Process start (fork time, so it includes exec and dyld), in media time.
process_start :: proc() -> (t: f64, ok: bool) {
	PROC_PIDTBSDINFO :: 3
	BSDINFO_SIZE :: 136 // struct proc_bsdinfo; pbi_start_tvsec at 120, pbi_start_tvusec at 128
	buf: [BSDINFO_SIZE]u8
	if proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &buf, BSDINFO_SIZE) != BSDINFO_SIZE {
		return 0, false
	}
	sec := (^u64)(&buf[120])^
	usec := (^u64)(&buf[128])^
	start_wall := f64(sec) + f64(usec) / 1e6
	wall := f64(time.time_to_unix_nano(time.now())) / 1e9
	return now() - (wall - start_wall), true
}

// ---------------------------------------------------------------- scripted keys

Key_Kind :: enum {
	Page_Down,
	Page_Up,
	J,
}

Key_Script :: struct {
	keys:          []Key_Kind,
	posted:        []f64, // media time written into each keyDown NSEvent
	count:         int, // atomic: keys posted so far
	done:          bool, // atomic
	window_number: int,
	delay:         f64,
	interval:      f64,
	hold:          f64,
	worker:        ^thread.Thread,
}

// 25 page downs, 25 page ups, 20 `j`. Every key changes what is on screen.
script_make :: proc(window_number: int) -> ^Key_Script {
	s := new(Key_Script)
	keys := make([dynamic]Key_Kind)
	for _ in 0 ..< 25 do append(&keys, Key_Kind.Page_Down)
	for _ in 0 ..< 25 do append(&keys, Key_Kind.Page_Up)
	for _ in 0 ..< 20 do append(&keys, Key_Kind.J)
	s.keys = keys[:]
	s.posted = make([]f64, len(s.keys))
	s.window_number = window_number
	s.delay = 1.0
	s.interval = 0.12
	s.hold = 0.04
	return s
}

script_start :: proc(s: ^Key_Script) {
	s.worker = thread.create_and_start_with_poly_data(s, script_worker)
}

script_count :: proc(s: ^Key_Script) -> int {
	return sync.atomic_load(&s.count)
}

script_done :: proc(s: ^Key_Script) -> bool {
	return sync.atomic_load(&s.done)
}

@(private)
script_worker :: proc(s: ^Key_Script) {
	// tools/measure.py sends a line on stdin once its screen observer runs.
	if _, ok := os.lookup_env("ZDIT_WAIT_GO", context.temp_allocator); ok {
		buf: [16]u8
		_, _ = os.read(os.stdin, buf[:])
	}
	time.sleep(time.Duration(s.delay * f64(time.Second)))
	for k, i in s.keys {
		t := now()
		s.posted[i] = t
		sync.atomic_store(&s.count, i + 1)
		post_key(k, true, t, s.window_number)
		// Hold the key like a person does.
		time.sleep(time.Duration(s.hold * f64(time.Second)))
		post_key(k, false, now(), s.window_number)
		time.sleep(time.Duration((s.interval - s.hold) * f64(time.Second)))
	}
	sync.atomic_store(&s.done, true)
	post_app_event()
}

// Posts a synthetic key event to this app's event queue (NSApp postEvent is thread safe).
// It skips the HID and WindowServer part of the input path.
post_key :: proc(k: Key_Kind, down: bool, t: f64, window_number: int) {
	switch k {
	case .Page_Down:
		post_key_event("\uF72D", "\uF72D", 121, {.Function}, down, t, window_number)
	case .Page_Up:
		post_key_event("\uF72C", "\uF72C", 116, {.Function}, down, t, window_number)
	case .J:
		post_key_event("j", "j", 38, {}, down, t, window_number)
	}
}

post_key_event :: proc(chars, chars_ignoring: string, code: u16, flags: NS.EventModifierFlags, down: bool, t: f64, window_number: int) {
	NS.scoped_autoreleasepool()
	c := NS.String.alloc()->initWithOdinString(chars)
	ci := NS.String.alloc()->initWithOdinString(chars_ignoring)
	type := NS.EventType.KeyDown if down else NS.EventType.KeyUp
	ev := msgSend(
		^NS.Event,
		NS.Event,
		"keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:characters:charactersIgnoringModifiers:isARepeat:keyCode:",
		type,
		NS.Point{},
		flags,
		NS.TimeInterval(t),
		NS.Integer(window_number),
		NS.id(nil),
		c,
		ci,
		NS.BOOL(false),
		code,
	)
	NS.Application_sharedApplication()->postEvent(ev, false)
	c->release()
	ci->release()
}

// Posts an application-defined event; `subtype` and `data1` identify it to the receiver.
post_app_event :: proc(subtype: i16 = 0, data1: int = 0) {
	NS.scoped_autoreleasepool()
	ev := NS.Event_otherEventWithType(.ApplicationDefined, {}, {}, 0, 0, nil, subtype, NS.Integer(data1), 0)
	NS.Application_sharedApplication()->postEvent(ev, false)
}

window_number :: proc(ns_window: rawptr) -> int {
	return int(msgSend(NS.Integer, (^NS.Window)(ns_window), "windowNumber"))
}

// Centers the window on the menu-bar display (where tools/frame_observer looks) and
// shows it above other apps without taking keyboard focus from them.
show_without_focus :: proc(ns_window: rawptr) {
	w := (^NS.Window)(ns_window)
	screens := NS.Screen_screens()
	if screens->count() > 0 {
		sf := screens->objectAs(0, ^NS.Screen)->frame()
		wf := w->frame()
		w->setFrameOrigin({sf.origin.x + (sf.size.width - wf.size.width) / 2, sf.origin.y + (sf.size.height - wf.size.height) / 2})
	}
	msgSend(nil, w, "orderFrontRegardless")
}

// Prints one line per scripted key when ZDIT_KEY_LINES is set (read by tools/measure.py).
key_lines_enabled :: proc() -> bool {
	_, ok := os.lookup_env("ZDIT_KEY_LINES", context.temp_allocator)
	return ok
}

screen_info :: proc(ns_window: rawptr) -> (scale: f64, max_fps: int) {
	w := (^NS.Window)(ns_window)
	scale = f64(w->backingScaleFactor())
	screen := msgSend(^NS.Screen, w, "screen")
	if screen != nil {
		max_fps = int(msgSend(NS.Integer, screen, "maximumFramesPerSecond"))
	}
	return
}

// ---------------------------------------------------------------- stats

Stats :: struct {
	n:                     int,
	min, median, p95, max: f64,
}

stats :: proc(ms: []f64) -> (s: Stats) {
	if len(ms) == 0 {
		return
	}
	v := slice.clone(ms, context.temp_allocator)
	slice.sort(v)
	s.n = len(v)
	s.min = v[0]
	s.max = v[len(v) - 1]
	s.median = v[len(v) / 2]
	s.p95 = v[min(len(v) - 1, int(f64(len(v)) * 0.95))]
	return
}

print_stats :: proc(label: string, ms: []f64) {
	s := stats(ms)
	fmt.printfln("  %-44s n=%-3d median %6.2f  p95 %6.2f  min %6.2f  max %6.2f ms", label, s.n, s.median, s.p95, s.min, s.max)
}
