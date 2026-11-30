package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import NS "core:sys/darwin/Foundation"

import nav "../navcore"
import "../perf"

// --selftest-keys: writes sample files into an empty folder (a Git repository with
// staged files, for the changes view), opens one, and drives the audit shortcuts with
// key events posted to the app's own queue, so they go through handle_key: Ctrl-O,
// Ctrl-I, Tab, * and # on a UTF-8 word, Space f, Cmd-P, Cmd-Shift-F, Cmd-Shift-E, g /, and
// Cmd-W on each panel, then file tabs: Cmd-Shift-] / [, Cmd-W closing tabs (the last
// one keeps the window), and finally Cmd-Q, which must quit.

KEYS_TEST_EVENT :: 10
KEYS_MAIN :: "src/main.rs"
KEYS_UTIL :: "src/util.rs"

K_Check :: enum {
	Opened,
	Moved, // j j j
	Jumped_End, // G
	Picked, // Space f util Enter
	Back_End, // Ctrl-O
	Back_Start, // Ctrl-O
	Forward_End, // Ctrl-I
	Forward_Util, // Tab
	Branch, // Ctrl-O Ctrl-O, gg: drops the places ahead; Ctrl-I has nothing
	Star, // /naïve = Enter, *: the next whole "naïve", not "naïveté"
	Hash, // #
	Star_Back, // Ctrl-O after # and *
	Palette_Toggle, // Cmd-P, Cmd-P
	Grep_Closed, // Cmd-Shift-F, Cmd-W
	G_Slash, // g /
	G_Slash_Closed, // Cmd-W
	Revealed, // Cmd-Shift-E
	Reveal_Back, // Cmd-Shift-E
	Search_Closed, // / n a, Cmd-W
	Changes_Open, // Ctrl-Shift-G
	Changes_Closed, // Cmd-W
	Tab_Next, // Cmd-Shift-]: util.rs tab
	Tab_Prev, // Cmd-Shift-[: main.rs tab, same view
	Tab_Closed, // Cmd-W: closes main.rs, shows util.rs
	Last_Closed, // Cmd-W: no tabs, the tree has focus, the window stays
	No_Tab, // Cmd-W again: nothing to close, the window stays
	Quit, // Cmd-Q
}

K_Step :: struct {
	keys:     [dynamic]Key_Post,
	check:    K_Check,
	retry:    bool,
	deadline: f64,
}

Keys_Test :: struct {
	root:    string,
	steps:   [dynamic]K_Step,
	started: bool,
	failed:  bool, // atomic
	retry:   bool, // atomic
	ack:     sync.Sema,
	window:  int,
	worker:  ^thread.Thread,
	t0:      f64,
	passed:  int, // steps checked and passed, in order
	v_start: nav.View_State, // main.rs after j j j
	v_main:  nav.View_State, // main.rs before the tab switches
	last:    int, // last line of main.rs
}

@(private = "file")
k :: proc(chars: string, code: u16, flags := NS.EventModifierFlags{}, ign := "") -> Key_Post {
	return {chars, ign if len(ign) > 0 else chars, code, flags}
}

@(private = "file")
add :: proc(t: ^Keys_Test, check: K_Check, keys: ..Key_Post) -> ^K_Step {
	append(&t.steps, K_Step{check = check})
	s := &t.steps[len(t.steps) - 1]
	append(&s.keys, ..keys)
	return s
}

@(private = "file")
add_chars :: proc(s: ^K_Step, text: string) {
	for r in text {
		append(&s.keys, k(fmt.aprint(r), 0))
	}
}

keys_setup :: proc(dir: string) -> bool {
	if os.exists(dir) {
		entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil || len(entries) > 0 {
			fmt.eprintfln("zdit: --selftest-keys needs an empty or new folder: %s", dir)
			return false
		}
	}
	if os.make_directory_all(fmt.tprintf("%s/src", dir)) != nil {
		fmt.eprintfln("zdit: cannot create %s/src", dir)
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	for i in 1 ..= 40 {
		switch i {
		case 10:
			strings.write_string(&b, "    let naïve = 1;\n")
		case 20:
			strings.write_string(&b, "    naïveté += naïve;\n")
		case 30:
			strings.write_string(&b, "    return naïve;\n")
		case:
			fmt.sbprintf(&b, "    let v_%d = %d;\n", i, i)
		}
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, KEYS_MAIN), strings.to_string(b))
	_ = os.write_entire_file(fmt.tprintf("%s/%s", dir, KEYS_UTIL), "pub fn util() {}\n")
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", dir), "# Keys\n")
	for cmd in ([][]string{{"git", "init", "-q"}, {"git", "add", "."}}) {
		state, out, errout, err := nav.process_exec({working_dir = dir, command = cmd}, context.allocator)
		delete(out)
		delete(errout)
		if err != nil || state.exit_code != 0 {
			fmt.eprintfln("zdit: %v failed in %s", cmd, dir)
			return false
		}
	}
	return true
}

ktest_make :: proc(root: string) -> ^Keys_Test {
	t := new(Keys_Test)
	t.root = root
	t.t0 = perf.now()
	return t
}

ktest_start :: proc(st: ^State) {
	t := st.ktest
	t.started = true
	t.window = perf.window_number(st.window)
	if !nav.open_path(&st.app, KEYS_MAIN) {
		fmt.eprintfln("selftest-keys FAIL: cannot open %s", KEYS_MAIN)
		sync.atomic_store(&t.failed, true)
		st.quit = true
		return
	}
	st.app.mode = .Normal
	st.dirty = true
	t.last = nav.line_count(st.app.doc) - 1

	j := k("j", 38)
	g := k("g", 5)
	G := k("G", 5, {.Shift}, "g")
	enter := Key_Post{"\r", "\r", 36, {}}
	esc := Key_Post{"\x1b", "\x1b", 53, {}}
	ctrl_o := Key_Post{"\x0f", "o", 31, {.Control}}
	ctrl_i := Key_Post{"\x09", "i", 34, {.Control}}
	tab := Key_Post{"\t", "\t", 48, {}}
	star := k("*", 28, {.Shift}, "8")
	hash := k("#", 20, {.Shift}, "3")
	slash := k("/", 44)
	cmd_p := Key_Post{"p", "p", 35, {.Command}}
	space := Key_Post{" ", " ", 49, {}}
	f_key := Key_Post{"f", "f", 3, {}}
	cmd_w := Key_Post{"w", "w", 13, {.Command}}
	cmd_sf := Key_Post{"f", "F", 3, {.Command, .Shift}}
	cmd_se := Key_Post{"e", "E", 14, {.Command, .Shift}}
	ctrl_sg := Key_Post{"\x07", "G", 5, {.Control, .Shift}}

	add(t, .Opened)
	add(t, .Moved, j, j, j)
	add(t, .Jumped_End, G)
	s := add(t, .Picked, space, f_key)
	add_chars(s, "util")
	append(&s.keys, enter)
	add(t, .Back_End, ctrl_o)
	add(t, .Back_Start, ctrl_o)
	add(t, .Forward_End, ctrl_i)
	add(t, .Forward_Util, tab)
	add(t, .Branch, ctrl_o, ctrl_o, g, g, ctrl_i)
	s = add(t, .Star, slash)
	add_chars(s, "naïve =")
	append(&s.keys, enter, star)
	add(t, .Hash, hash)
	add(t, .Star_Back, ctrl_o, ctrl_o)
	add(t, .Palette_Toggle, cmd_p, cmd_p)
	add(t, .Grep_Closed, cmd_sf, cmd_w)
	add(t, .G_Slash, g, slash)
	add(t, .G_Slash_Closed, cmd_w)
	add(t, .Revealed, cmd_se)
	add(t, .Reveal_Back, cmd_se)
	s = add(t, .Search_Closed, slash)
	add_chars(s, "na")
	append(&s.keys, cmd_w)
	add(t, .Changes_Open, ctrl_sg).retry = true
	add(t, .Changes_Closed, cmd_w)
	cmd_sr := Key_Post{"}", "}", 30, {.Command, .Shift}}
	cmd_sl := Key_Post{"{", "{", 33, {.Command, .Shift}}
	cmd_q := Key_Post{"q", "q", 12, {.Command}}
	add(t, .Tab_Next, esc, cmd_sr)
	add(t, .Tab_Prev, cmd_sl)
	add(t, .Tab_Closed, cmd_w)
	add(t, .Last_Closed, cmd_w)
	add(t, .No_Tab, cmd_w)
	add(t, .Quit, cmd_q)
	t.worker = thread.create_and_start_with_poly_data(t, ktest_worker)
}

@(private = "file")
ktest_worker :: proc(t: ^Keys_Test) {
	for s, i in t.steps {
		for key in s.keys {
			perf.post_key_event(key.chars, key.ign, key.code, key.flags, true, perf.now(), t.window)
			perf.post_key_event(key.chars, key.ign, key.code, key.flags, false, perf.now(), t.window)
		}
		for {
			perf.post_app_event(KEYS_TEST_EVENT, i)
			sync.sema_wait(&t.ack)
			if !sync.atomic_load(&t.retry) {
				break
			}
			sync.atomic_store(&t.retry, false)
			time.sleep(20 * time.Millisecond)
		}
		if sync.atomic_load(&t.failed) {
			break
		}
	}
}

ktest_check :: proc(st: ^State, i: int) {
	t := st.ktest
	defer sync.sema_post(&t.ack)
	if i < 0 || i >= len(t.steps) {
		return
	}
	s := &t.steps[i]
	app := &st.app
	nav.app_tick(app)
	l := layout(app, &st.r.gc, st.px_w, st.px_h)
	st.layout = l
	capture: Capture
	render(&st.r, st.layer, app, l, 0, 0, &capture)
	st.dirty = false
	defer capture.buffer->release()

	d := app.doc
	path := d.path if d != nil else ""
	line := nav.line_of(d, app.view.cursor) if d != nil else -1
	here := string(d.text[app.view.cursor:]) if d != nil else ""
	ok := false
	what: string
	switch s.check {
	case .Opened:
		ok = path == KEYS_MAIN && app.mode == .Normal
		what = "main.rs open in the reader"
	case .Moved:
		t.v_start = app.view
		ok = line == 3
		what = "j j j: line 4"
	case .Jumped_End:
		ok = line == t.last
		what = "G: last line (a jump)"
	case .Picked:
		ok = path == KEYS_UTIL && app.mode == .Normal
		what = "Space f, util, Enter: util.rs open (Space f = file picker)"
	case .Back_End:
		ok = path == KEYS_MAIN && line == t.last
		what = "Ctrl-O: back to the last line of main.rs"
	case .Back_Start:
		ok = path == KEYS_MAIN && app.view == t.v_start
		what = "Ctrl-O: back to line 4, same view"
	case .Forward_End:
		ok = path == KEYS_MAIN && line == t.last
		what = "Ctrl-I: forward to the last line"
	case .Forward_Util:
		ok = path == KEYS_UTIL
		what = "Tab: forward to util.rs"
	case .Branch:
		ok = path == KEYS_MAIN && line == 0 && app.message == "at the newest jump"
		what = "Ctrl-O Ctrl-O, gg (new jump), Ctrl-I: the places ahead were dropped"
	case .Star:
		ok = line == 19 && strings.has_prefix(here, "naïve;") && app.search_word && app.last_search == "naïve"
		what = "/naïve = Enter, *: next whole word \"naïve\" on line 20, \"naïveté\" skipped"
	case .Hash:
		ok = line == 9 && strings.has_prefix(here, "naïve =")
		what = "#: previous whole word, line 10"
	case .Star_Back:
		ok = line == 9 && strings.has_prefix(here, "naïve =")
		what = "Ctrl-O Ctrl-O: back through # and *, to where / left the cursor"
	case .Palette_Toggle:
		ok = app.mode == .Normal && !app.keys.open && path == KEYS_MAIN
		what = "Cmd-P twice: the command palette opens and closes"
	case .Grep_Closed:
		ok = app.mode == .Normal && !st.quit
		what = "Cmd-Shift-F then Cmd-W: project search opens and closes, the app stays"
	case .G_Slash:
		ok = app.mode == .Grep
		what = "g /: project search"
	case .G_Slash_Closed:
		ok = app.mode == .Normal
		what = "Cmd-W: closes it"
	case .Revealed:
		sel := nav.tree_selected(&app.tree)
		ok = app.mode == .Tree && sel != nil && sel.path == KEYS_MAIN
		what = "Cmd-Shift-E: main.rs selected in the tree"
	case .Reveal_Back:
		ok = app.mode == .Normal
		what = "Cmd-Shift-E in the tree: back to the code"
	case .Search_Closed:
		ok = app.mode == .Normal && line == 9
		what = "/ n a, then Cmd-W: the in-file search input closes, the cursor stays"
	case .Changes_Open:
		ok = app.mode == .Changes
		what = "Ctrl-Shift-G: Git changes view"
	case .Changes_Closed:
		ok = app.mode == .Normal && !st.quit
		what = "Cmd-W: closes the changes view, the app stays"
		t.v_main = app.view
	case .Tab_Next:
		ok = path == KEYS_UTIL && len(app.tabs) == 2 && l.text_y > 0 && strip_marked(st, &capture, l)
		what = "Cmd-Shift-]: next tab (util.rs); the tab strip is drawn with the active tab marked"
	case .Tab_Prev:
		ok = path == KEYS_MAIN && app.view == t.v_main
		what = "Cmd-Shift-[: previous tab (main.rs), same cursor and scroll"
	case .Tab_Closed:
		ok = path == KEYS_UTIL && len(app.tabs) == 1 && !st.quit
		what = "Cmd-W: closes the main.rs tab, util.rs shows, the app stays"
	case .Last_Closed:
		ok = d == nil && len(app.tabs) == 0 && app.mode == .Tree && l.text_y == 0 && !st.quit && !strip_marked(st, &capture, l)
		what = "Cmd-W on the last tab: the window stays, the tree has focus, no tab strip"
	case .No_Tab:
		ok = !st.quit && app.message == "no tab to close: Cmd-Q quits"
		what = "Cmd-W with no tabs: nothing closes, the app stays"
	case .Quit:
		// The check may run in the same event batch as the key, before the loop ends.
		ok = st.quit && st.quit_by_key
		what = "Cmd-Q quits"
	}
	if !ok && s.retry {
		if s.deadline == 0 {
			s.deadline = perf.now() + 5
		}
		if perf.now() < s.deadline {
			sync.atomic_store(&t.retry, true)
			return
		}
	}
	fmt.printfln("  %s step %d: %s", "ok  " if ok else "FAIL", i, what)
	if ok {
		t.passed = i + 1
	} else {
		fmt.printfln("       mode %v, file %q, line %d, message %q", app.mode, path, line + 1, app.message)
		sync.atomic_store(&t.failed, true)
		st.quit = true
	}
}

ktest_finish :: proc(st: ^State) -> int {
	t := st.ktest
	if t.worker != nil {
		sync.sema_post(&t.ack, len(t.steps))
		thread.join(t.worker)
	}
	failed := sync.atomic_load(&t.failed)
	if !failed {
		if st.quit_by_key && t.passed >= len(t.steps) - 1 {
			if t.passed == len(t.steps) - 1 {
				fmt.printfln("  ok   step %d: Cmd-Q quits", len(t.steps) - 1)
			}
		} else {
			fmt.printfln("  FAIL the app did not quit on Cmd-Q (or quit early: %d of %d steps checked)", t.passed, len(t.steps) - 1)
			failed = true
		}
	}
	fmt.printfln("selftest-keys: %s (%.0f ms)", "FAIL" if failed else "PASS", (perf.now() - t.t0) * 1000)
	return 1 if failed else 0
}

// Whether the tab strip shows an active tab: accent-colored pixels in the strip row.
@(private = "file")
strip_marked :: proc(st: ^State, c: ^Capture, l: Layout) -> bool {
	px := c.buffer->contentsAsSlice([]u8)[:c.w * c.h * 4]
	for y in 0 ..< min(st.r.gc.line_h, c.h) {
		for x in l.code_x ..< c.w {
			i := (y * c.w + x) * 4 // BGRA
			if int(px[i + 2]) == int(C_ACCENT.r) && int(px[i + 1]) == int(C_ACCENT.g) && int(px[i]) == int(C_ACCENT.b) {
				return true
			}
		}
	}
	return false
}
