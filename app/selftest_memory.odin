package main

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// --selftest-memory: writes sample files into an empty folder (a Git repository), opens
// two tabs, and repeats one round of redraws many times with key events posted to the
// app's own queue: scrolling, the file picker, project search, the changes view, the
// symbol list, tab switches, the tree, and an external edit of the open file. After
// each round it samples the main thread's temporary allocator (an Odin arena) and the
// process memory (resident size and physical footprint). It passes when the arena stops
// growing after the first rounds. Process memory is reported, not checked: Metal,
// AppKit, and the heap move it for other reasons.

MEMORY_TEST_EVENT :: 11
MEMORY_MAIN :: "src/main.rs"
MEMORY_OTHER :: "src/util.rs"
MEMORY_ROUNDS :: 40
MEMORY_FILES :: 2000
MEMORY_WARMUP :: 3 // rounds before the baseline sample
// The arena holds at most the scratch of the pass being handled. More growth than this
// from the baseline round to any later one means it keeps memory from earlier passes.
MEMORY_MAX_GROWTH :: 64 * 1024

M_Wait :: enum {
	None,
	Grep, // project search results are in
	Changes, // the changes view has read Git
	Symbols, // the symbol list is ready
	Edited, // the open file shows the external edit
}

M_Step :: struct {
	keys:     [dynamic]Key_Post,
	wait:     M_Wait,
	edit:     bool, // the worker rewrites the open file before the check
	sample:   bool, // last step of a round
	deadline: f64,
}

Memory_Sample :: struct {
	frames:         int, // frames rendered so far
	used, capacity: uint, // temp arena at the sample, bytes
	peak:           uint, // most temp arena use at the end of a loop pass in this round
	resident:       u64, // bytes
	footprint:      u64, // bytes
}

Memory_Test :: struct {
	root:    string,
	steps:   [dynamic]M_Step,
	samples: [dynamic]Memory_Sample,
	started: bool,
	failed:  bool, // atomic
	retry:   bool, // atomic
	ack:     sync.Sema,
	window:  int,
	worker:  ^thread.Thread,
	t0:      f64,
	round:   int, // atomic: rounds the worker has started (for the external edit)
	ack_due: bool, // a check ran in this loop pass; mtest_frame_done releases the worker
	peak:    uint, // most temp arena use at the end of a loop pass, since the last sample
	base:    string, // MEMORY_MAIN as written by memory_setup
}

memory_setup :: proc(dir: string) -> bool {
	if os.exists(dir) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil || len(entries) > 0 {
			fmt.eprintfln("zdit: --selftest-memory needs an empty or new folder: %s", dir)
			return false
		}
	}
	if os.make_directory_all(fmt.tprintf("%s/src", dir)) != nil {
		fmt.eprintfln("zdit: cannot create %s/src", dir)
		return false
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, MEMORY_MAIN), memory_main_text(0, context.temp_allocator))
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, MEMORY_OTHER), "pub fn util() -> i32 {\n    let x = 1;\n    x\n}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", dir), "# Memory\n\n## Rounds\n")
	// Enough files that each picker keystroke needs real scratch memory.
	_ = os.make_directory_all(fmt.tprintf("%s/gen", dir))
	for i in 0 ..< MEMORY_FILES {
		_ = os.write_entire_file(fmt.tprintf("%s/gen/file_%04d.txt", dir, i), "x\n")
	}
	for cmd in ([][]string{{"git", "init", "-q"}, {"git", "add", "."}}) {
		state, out, errout, err := os.process_exec({working_dir = dir, command = cmd}, context.allocator)
		delete(out)
		delete(errout)
		if err != nil || state.exit_code != 0 {
			fmt.eprintfln("zdit: %v failed in %s", cmd, dir)
			return false
		}
	}
	return true
}

// The open file's text in round `n` (the external edit adds a line per round).
@(private = "file")
memory_main_text :: proc(n: int, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintf(&b, "// edit %d\n", n)
	strings.write_string(&b, "struct Point { x: i32, y: i32 }\n\n")
	for i in 0 ..< 120 {
		fmt.sbprintf(&b, "fn step_%d(p: Point) -> i32 {{\n    let v = p.x + %d; // \"text\" %d\n    v\n}}\n\n", i, i, i)
	}
	return strings.to_string(b)
}

mtest_make :: proc(root: string) -> ^Memory_Test {
	t := new(Memory_Test)
	t.root = root
	t.t0 = perf.now()
	return t
}

@(private = "file")
mk :: proc(chars: string, code: u16, flags := NS.EventModifierFlags{}, ign := "") -> Key_Post {
	return {chars, ign if len(ign) > 0 else chars, code, flags}
}

@(private = "file")
madd :: proc(t: ^Memory_Test, wait: M_Wait, keys: ..Key_Post) -> ^M_Step {
	append(&t.steps, M_Step{wait = wait})
	s := &t.steps[len(t.steps) - 1]
	append(&s.keys, ..keys)
	return s
}

@(private = "file")
mtext :: proc(s: ^M_Step, text: string) {
	for r in text {
		append(&s.keys, mk(fmt.aprint(r), 0))
	}
}

mtest_start :: proc(st: ^State) {
	t := st.mtest
	t.started = true
	t.window = perf.window_number(st.window)
	app := &st.app
	if !nav.open_path(app, MEMORY_OTHER) || !nav.open_path(app, MEMORY_MAIN) {
		fmt.eprintfln("selftest-memory FAIL: cannot open the sample files")
		sync.atomic_store(&t.failed, true)
		st.quit = true
		return
	}
	app.mode = .Normal
	st.dirty = true
	t.base = strings.clone(string(app.doc.text[len("// edit 0\n"):])) // the document is replaced on each edit

	j, k_ := mk("j", 38), mk("k", 40)
	g := mk("g", 5)
	G := mk("G", 5, {.Shift}, "g")
	esc := Key_Post{"\x1b", "\x1b", 53, {}}
	backspace := Key_Post{"\x7f", "\x7f", 51, {}}
	down := Key_Post{"\uF701", "\uF701", 125, {.Function}}
	up := Key_Post{"\uF700", "\uF700", 126, {.Function}}
	ctrl_d := Key_Post{"\x04", "d", 2, {.Control}}
	ctrl_u := Key_Post{"\x15", "u", 32, {.Control}}
	cmd_p := Key_Post{"p", "p", 35, {.Command}}
	cmd_r := Key_Post{"r", "r", 15, {.Command}}
	cmd_b := Key_Post{"b", "b", 11, {.Command}}
	cmd_sf := Key_Post{"f", "F", 3, {.Command, .Shift}}
	ctrl_sg := Key_Post{"\x07", "G", 5, {.Control, .Shift}}
	cmd_sr := Key_Post{"}", "}", 30, {.Command, .Shift}}
	cmd_sl := Key_Post{"{", "{", 33, {.Command, .Shift}}

	for _ in 0 ..< MEMORY_ROUNDS {
		s := madd(t, .None)
		for _ in 0 ..< 20 {
			append(&s.keys, j)
		}
		for _ in 0 ..< 20 {
			append(&s.keys, k_)
		}
		append(&s.keys, ctrl_d, ctrl_d, ctrl_u, G, g, g)
		s = madd(t, .None, cmd_p)
		mtext(s, "mai")
		append(&s.keys, down, up, esc)
		s = madd(t, .Grep, cmd_sf)
		for _ in 0 ..< len("step_1") {
			append(&s.keys, backspace) // project search keeps its query
		}
		mtext(s, "step_1")
		s = madd(t, .Changes, esc, ctrl_sg, down, down)
		s = madd(t, .Symbols, esc, cmd_r)
		mtext(s, "st")
		madd(t, .None, down, down, esc, cmd_sr, cmd_sl, cmd_b, cmd_b)
		s = madd(t, .Edited)
		s.edit = true
		s.sample = true
	}
	t.worker = thread.create_and_start_with_poly_data(t, mtest_worker)
}

@(private = "file")
mtest_worker :: proc(t: ^Memory_Test) {
	for s, i in t.steps {
		for key in s.keys {
			perf.post_key_event(key.chars, key.ign, key.code, key.flags, true, perf.now(), t.window)
			perf.post_key_event(key.chars, key.ign, key.code, key.flags, false, perf.now(), t.window)
			// Wait until the event loop has drawn this key, so each key gets a frame of
			// its own (a sleep here is stretched by timer coalescing in the background).
			perf.post_app_event(MEMORY_TEST_EVENT, -1)
			sync.sema_wait(&t.ack)
		}
		if s.edit {
			n := sync.atomic_add(&t.round, 1) + 1
			text := strings.concatenate({fmt.tprintf("// edit %d\n", n), t.base})
			_ = os.write_entire_file(fmt.tprintf("%s/%s", t.root, MEMORY_MAIN), text)
			delete(text)
			free_all(context.temp_allocator)
		}
		for {
			perf.post_app_event(MEMORY_TEST_EVENT, i)
			sync.sema_wait(&t.ack)
			if !sync.atomic_load(&t.retry) {
				break
			}
			sync.atomic_store(&t.retry, false)
			time.sleep(10 * time.Millisecond)
		}
		if sync.atomic_load(&t.failed) {
			break
		}
	}
}

// Runs on the main thread when the check event for step `i` arrives (-1: only wait for
// the frame). It does not draw: the event loop draws as it does for typed keys, and
// releases the worker after that (mtest_frame_done).
mtest_check :: proc(st: ^State, i: int) {
	t := st.mtest
	t.ack_due = true
	if i < 0 || i >= len(t.steps) {
		return
	}
	s := &t.steps[i]
	app := &st.app
	ready := true
	switch s.wait {
	case .None:
	case .Grep:
		ready = app.mode == .Grep && app.grep.done && len(app.grep.hits) > 0
	case .Changes:
		ready = app.mode == .Changes && app.changes.result != nil && app.changes.job == nil
	case .Symbols:
		ready = app.mode == .Symbols && nav.symbols_ready(app) && len(app.symbols.matches) > 0
	case .Edited:
		want := fmt.tprintf("// edit %d\n", sync.atomic_load(&t.round))
		ready = app.mode == .Normal && app.doc != nil && strings.has_prefix(string(app.doc.text), want)
	}
	if !ready {
		if s.deadline == 0 {
			s.deadline = perf.now() + 5
		}
		if perf.now() < s.deadline {
			sync.atomic_store(&t.retry, true)
			return
		}
		fmt.printfln("  FAIL step %d: waited 5 s for %v (mode %v, message %q)", i, s.wait, app.mode, app.message)
		sync.atomic_store(&t.failed, true)
		st.quit = true
		return
	}
	if s.sample {
		m := memory_sample(st)
		m.peak = max(t.peak, m.used)
		t.peak = 0
		append(&t.samples, m)
		if len(t.samples) == MEMORY_ROUNDS {
			st.quit = true
		}
	}
}

// Called by the event loop at the end of each pass, after it drew the frame.
mtest_frame_done :: proc(st: ^State) {
	t := st.mtest
	t.peak = max(t.peak, runtime.global_default_temp_allocator_data.arena.total_used)
	if t.ack_due {
		t.ack_due = false
		sync.sema_post(&t.ack)
	}
}

@(private = "file")
memory_sample :: proc(st: ^State) -> Memory_Sample {
	a := &runtime.global_default_temp_allocator_data.arena
	m := Memory_Sample {
		frames   = st.r.frame_count,
		used     = a.total_used,
		capacity = a.total_capacity,
	}
	m.resident, m.footprint = process_memory()
	return m
}

foreign import libSystem "system:System"

@(default_calling_convention = "c")
foreign libSystem {
	@(private = "file")
	proc_pid_rusage :: proc(pid: c.int, flavor: c.int, buffer: rawptr) -> c.int ---
	@(private = "file")
	getpid :: proc() -> c.int ---
}

// Resident size and physical footprint (what Activity Monitor shows as Memory), from
// proc_pid_rusage(RUSAGE_INFO_V2).
@(private = "file")
process_memory :: proc() -> (resident, footprint: u64) {
	RUSAGE_INFO_V2 :: 2
	// struct rusage_info_v2: uuid[16], then u64 fields; ri_resident_size at 64,
	// ri_phys_footprint at 72.
	buf: [512]u8
	if proc_pid_rusage(getpid(), RUSAGE_INFO_V2, &buf[0]) != 0 {
		return 0, 0
	}
	return (^u64)(&buf[64])^, (^u64)(&buf[72])^
}

mtest_finish :: proc(st: ^State) -> int {
	t := st.mtest
	if t.worker != nil {
		sync.sema_post(&t.ack, len(t.steps))
		thread.join(t.worker)
	}
	failed := sync.atomic_load(&t.failed)
	n := len(t.samples)
	if n < MEMORY_ROUNDS {
		fmt.printfln("  FAIL only %d of %d rounds ran", n, MEMORY_ROUNDS)
		failed = true
	}
	if n > MEMORY_WARMUP {
		mb :: proc(b: u64) -> f64 {
			return f64(b) / (1 << 20)
		}
		kb :: proc(b: uint) -> f64 {
			return f64(b) / 1024
		}
		first, base, last := t.samples[0], t.samples[MEMORY_WARMUP - 1], t.samples[n - 1]
		rounds := n - MEMORY_WARMUP
		frames := last.frames - base.frames
		fmt.printfln("  %d rounds, %d frames after %d warm-up rounds (%d frames per round)", rounds, frames, MEMORY_WARMUP, frames / max(rounds, 1))
		max_used, max_peak: uint
		for s in t.samples[MEMORY_WARMUP - 1:] {
			max_used = max(max_used, s.used)
			max_peak = max(max_peak, s.peak)
		}
		growth := int(max_peak) - int(base.peak)
		fmt.printfln("  temp arena (main thread), used at the sample:            round 1 %.1f KB, round %d %.1f KB, last %.1f KB, max after warm-up %.1f KB", kb(first.used), MEMORY_WARMUP, kb(base.used), kb(last.used), kb(max_used))
		fmt.printfln("  temp arena (main thread), most used at the end of a loop pass: round 1 %.1f KB, round %d %.1f KB, last %.1f KB, max after warm-up %.1f KB", kb(first.peak), MEMORY_WARMUP, kb(base.peak), kb(last.peak), kb(max_peak))
		fmt.printfln("  temp arena (main thread), capacity: round 1 %.1f KB, round %d %.1f KB, last %.1f KB", kb(first.capacity), MEMORY_WARMUP, kb(base.capacity), kb(last.capacity))
		fmt.printfln("  process resident size:              round 1 %.1f MB, round %d %.1f MB, last %.1f MB (%+.1f KB per round after warm-up)", mb(first.resident), MEMORY_WARMUP, mb(base.resident), mb(last.resident), (f64(last.resident) - f64(base.resident)) / 1024 / f64(rounds))
		fmt.printfln("  process physical footprint:         round 1 %.1f MB, round %d %.1f MB, last %.1f MB (%+.1f KB per round after warm-up)", mb(first.footprint), MEMORY_WARMUP, mb(base.footprint), mb(last.footprint), (f64(last.footprint) - f64(base.footprint)) / 1024 / f64(rounds))
		trend := strings.builder_make(context.temp_allocator)
		for m, i in t.samples {
			if (i + 1) % 10 == 0 {
				fmt.sbprintf(&trend, " r%d %.1f/%.1f", i + 1, mb(m.resident), mb(m.footprint))
			}
		}
		fmt.printfln("  resident/footprint MB every 10 rounds:%s", strings.to_string(trend))
		if last.capacity > base.capacity || growth > MEMORY_MAX_GROWTH || int(max_used) - int(base.used) > MEMORY_MAX_GROWTH {
			fmt.printfln("  FAIL the temp arena keeps growing: frame scratch memory is not freed")
			failed = true
		} else {
			fmt.printfln("  ok   the temp arena does not grow after warm-up")
		}
	}
	fmt.printfln("selftest-memory: %s (%.0f ms)", "FAIL" if failed else "PASS", (perf.now() - t.t0) * 1000)
	return 1 if failed else 0
}
