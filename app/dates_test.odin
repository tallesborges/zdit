package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "core:unicode/utf8"

import MTL "vendor:darwin/Metal"

import nav "../navcore"

// Relative dates in the lists, drawn: Branches (each branch's tip age after its name,
// only when the whole name and the age fit) and History (each commit's info row), on a
// scratch repository with commits in other zones, seen from a fixed "now" (12:00 on
// 2027-01-17 in the tests' New York zone). The selected branch's status bar has the
// exact time. A commit at 22:30 -03:00 is 20:30 in New York: two days ago, not
// yesterday. The chat's Threads tab: the age in the list, the selected thread's exact
// time in its status line. ZDIT_PREVIEW_DIR: the tabs, Branches wide and narrow.

@(private = "file")
DATES_SCRIPT :: `set -e
git init -q -b main work
cd work
git config user.email t@example.com
git config user.name T
git config commit.gpgsign false
c() { GIT_AUTHOR_DATE="$1" GIT_COMMITTER_DATE="$1" git commit -q --allow-empty -m "$2"; }
c '1790866800 -0300' 'Start the parser'
git branch old-topic
c '1800063000 -0300' 'Cache the parser'
git checkout -q -b fresh-work
c '1800198000 +0000' 'Fresh work'
git checkout -q main
git checkout -q -b a-very-long-branch-name-for-a-narrow-pane
c '1800093600 +0000' 'Long name'
git checkout -q main
`

@(private = "file")
DATES_NOW :: 1800205200 // 2027-01-17T17:00:00Z

// The text drawn between x0 and x1 on each screen row, ASCII glyphs only, without blanks.
@(private = "file")
drawn_lines :: proc(r: ^Renderer, x0, x1: int) -> []string {
	gc := &r.gc
	chars := make(map[[4]f32]rune, 256, context.temp_allocator)
	for ch in rune(33) ..= 126 {
		for g in ([]Glyph{glyph_get(gc, ch), ui_glyph(gc, ch)}) {
			chars[{f32(g.u), f32(g.v), f32(g.w), f32(g.h)}] = ch
		}
	}
	Cell :: struct {
		row, x: int,
		ch:     rune,
	}
	cells := make([dynamic]Cell, context.temp_allocator)
	rows := 0
	for i in r.insts {
		x, y := int(i.pos.x + i.size.x / 2), int(i.pos.y + i.size.y / 2)
		if i.uv_size.x == 0 || x < x0 || x >= x1 {
			continue
		}
		if ch, ok := chars[{i.uv.x, i.uv.y, i.uv_size.x, i.uv_size.y}]; ok {
			append(&cells, Cell{y / gc.line_h, x, ch})
			rows = max(rows, y / gc.line_h + 1)
		}
	}
	slice.sort_by(cells[:], proc(a, b: Cell) -> bool {return a.row < b.row || a.row == b.row && a.x < b.x})
	out := make([]string, rows, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	row := 0
	for c in cells {
		if c.row != row {
			out[row] = strings.clone(strings.to_string(b), context.temp_allocator)
			strings.builder_reset(&b)
			row = c.row
		}
		strings.write_rune(&b, c.ch)
	}
	if rows > 0 {
		out[row] = strings.clone(strings.to_string(b), context.temp_allocator)
	}
	return out
}

@(private = "file")
line_with :: proc(lines: []string, prefix: string) -> string {
	for s in lines {
		if strings.has_prefix(s, prefix) {
			return s
		}
	}
	return ""
}

@(test)
test_list_dates :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	made, derr := os.make_directory_temp(tmp, "zdit-app-dates-*", context.allocator)
	if !testing.expect(t, derr == nil) {
		return
	}
	defer {
		_ = os.remove_all(made)
		delete(made)
	}
	state, out, errout, err := nav.process_exec({working_dir = made, command = {"/bin/sh", "-c", DATES_SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, err == nil && state.exit_code == 0, "fixture: %s%s", out, errout) {
		return
	}
	st := state_new()
	defer {
		delete(st.r.insts)
		nav.app_destroy(&st.app)
		state_free(st)
	}
	device := MTL.CreateSystemDefaultDevice()
	if !testing.expect(t, device != nil && renderer_init(&st.r, device), "no Metal device") {
		return
	}
	glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
	nav.app_init(&st.app, fmt.tprintf("%s/work", made))
	st.app.dates.now = proc() -> time.Time {return time.unix(DATES_NOW, 0)}
	W, H :: 1600, 800
	st.layout = layout(&st.app, &st.r.gc, W, H)
	tick :: proc(st: ^State, pred: proc(st: ^State) -> bool) -> bool {
		start := time.tick_now()
		for time.duration_seconds(time.tick_since(start)) < 10 {
			nav.app_tick(&st.app)
			branches_after(st)
			if pred(st) {
				return true
			}
			time.sleep(2 * time.Millisecond)
		}
		return false
	}
	type :: proc(st: ^State, s: string) {
		for ch in s {
			buf, n := utf8.encode_rune(ch)
			handle_key(st, key_event(string(buf[:n]), string(buf[:n]), 0, {}))
		}
	}
	frame :: proc(st: ^State, cols: int) -> []string {
		st.app.changes.cols = cols
		st.layout = layout(&st.app, &st.r.gc, W, H)
		build_frame(&st.r, &st.app, st.layout)
		return drawn_lines(&st.r, st.layout.pane[0], st.layout.pane[0] + st.layout.pane[2])
	}
	preview, has_preview := os.lookup_env("ZDIT_PREVIEW_DIR", context.temp_allocator)

	// Cmd-7: each branch with its tip's age, the newest first.
	handle_key(st, key_event("7", "7", 26, {.Command}))
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {
		b := &st.app.branches
		return b.loaded && len(b.jobs) == 0 && len(b.rows) > 0
	})) {
		return
	}
	lines := frame(st, 0)
	testing.expect_value(t, line_with(lines, "main"), "main2daysago")
	testing.expect_value(t, line_with(lines, "fresh-work"), "fresh-worktoday")
	testing.expect_value(t, line_with(lines, "old-topic"), "old-topic3monthsago")
	long := line_with(lines, "a-very")
	testing.expect(t, long == "a-very-long-branch-name-for-a-narrow-paneyesterday" || strings.has_prefix(long, "a-very-long"), long)
	// The exact time of the selected branch, in its own zone, in the status bar.
	type(st, "gg")
	for _ in 0 ..< len(st.app.branches.rows) {
		r := st.app.branches.rows[st.app.branches.sel]
		if r.kind == .Branch && st.app.branches.branches[r.index].name == "main" {
			break
		}
		type(st, "j")
	}
	testing.expect(t, strings.contains(st.app.message, "main ") && strings.contains(st.app.message, " · committed 2027-01-15 22:30:00 -03:00 (2 days ago) · Cache the parser"), st.app.message)
	if has_preview {
		offscreen_png(t, st, W, H, fmt.tprintf("%s/dates-branches.png", preview))
	}
	// At the narrowest pane: the names stay; an age shows only where the whole name fits.
	lines = frame(st, nav.CHANGES_PANE_MIN)
	testing.expect(t, strings.has_prefix(line_with(lines, "main"), "main"))
	long = line_with(lines, "a-very")
	testing.expect(t, len(long) > 0 && !strings.contains(long, "yesterday"), long)
	if has_preview {
		st.app.changes.cols = nav.CHANGES_PANE_MIN
		offscreen_png(t, st, W, H, fmt.tprintf("%s/dates-branches-narrow.png", preview))
	}

	// Cmd-9: History, each commit's info row with its author date's age.
	handle_key(st, key_event("9", "9", 25, {.Command}))
	if !testing.expect(t, tick(st, proc(st: ^State) -> bool {return len(st.app.history.commits) == 2 && !nav.history_reading(&st.app)})) {
		return
	}
	lines = frame(st, 0)
	n := 0
	for s, i in lines {
		switch s {
		case "Cachetheparser":
			testing.expect(t, i + 1 < len(lines) && strings.contains(lines[i + 1], "2daysago"), lines[i + 1] if i + 1 < len(lines) else "")
			n += 1
		case "Starttheparser":
			testing.expect(t, i + 1 < len(lines) && strings.contains(lines[i + 1], "3monthsago"), lines[i + 1] if i + 1 < len(lines) else "")
			n += 1
		}
	}
	testing.expect_value(t, n, 2)
	if has_preview {
		offscreen_png(t, st, W, H, fmt.tprintf("%s/dates-history.png", preview))
	}

	// The chat's Threads tab (no engine needed to draw it): the list row says "today",
	// the status line has the selected thread's exact time.
	c := &st.app.chat
	append(&c.threads, nav.Chat_Thread{id = strings.clone("t-1"), title = strings.clone("About the parser"), modified = strings.clone("2027-01-17T14:05:09+00:00"), day = nav.date_day("2027-01-17T14:05:09+00:00")})
	c.shown, c.keys, c.tab, c.threads_sel = true, true, .Threads, 1
	st.layout = layout(&st.app, &st.r.gc, W, H)
	build_frame(&st.r, &st.app, st.layout)
	chat := drawn_lines(&st.r, st.layout.chat[0], st.layout.chat[0] + st.layout.chat[2])
	testing.expect(t, slice.contains(chat, "Abouttheparsertoday"), "the thread's row")
	found := false
	for s in chat {
		found ||= strings.has_prefix(s, "updated2027-01-1714:05:09UTC")
	}
	testing.expect(t, found, "the status line's exact time")
	if has_preview {
		offscreen_png(t, st, W, H, fmt.tprintf("%s/dates-chat-threads.png", preview))
	}
}
