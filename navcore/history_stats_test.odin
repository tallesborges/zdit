package navcore

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Commit sizes in the History tab (history.odin, history_stats_tick): what they count
// (first parent, this folder only, binary and renamed files, a root commit, a merge, an
// empty commit), and how they are read (none while the list moves, only the commits on
// screen, at most HISTORY_STATS_JOBS at a time, kept for opening the commit).

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
sh :: proc(dir, script: string) -> (string, bool) {
	state, out, errout, err := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", script}}, context.temp_allocator)
	return strings.concatenate({string(out), string(errout)}, context.temp_allocator), err == nil && state.exit_code == 0
}

// `open`: the folder zdit opens, under the repository ("" for its top).
@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, script: string, open := "") -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-stats-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	if out, ok := sh(dir, script); !testing.expectf(t, ok, "setup failed: %s", out) {
		return false
	}
	root := dir if len(open) == 0 else fmt.tprintf("%s/%s", dir, open)
	app_init(&e.app, root)
	set_viewport(&e.app, 20, 100, 20)
	return wait(&e.app, proc(app: ^App) -> bool {return app.files_done && app.watch_started})
}

@(private = "file")
free_env :: proc(e: ^Env) {
	if len(e.app.root) > 0 {
		app_destroy(&e.app)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if done(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

// Whether every commit on screen has its size.
@(private = "file")
sized :: proc(app: ^App) -> bool {
	for i in history_visible_commits(app) {
		if _, ok := history_commit_stats(app, i); !ok {
			return false
		}
	}
	return len(app.history.jobs) == 0
}

// Commits on screen without a size.
@(private = "file")
missing :: proc(app: ^App) -> int {
	n := 0
	for i in history_visible_commits(app) {
		if _, ok := app.history.files[app.history.commits[i].hash]; !ok {
			n += 1
		}
	}
	return n
}

@(private = "file")
stats_of :: proc(t: ^testing.T, app: ^App, subject: string, loc := #caller_location) -> Commit_Stats {
	h := &app.history
	for c, i in h.commits {
		if c.subject == subject {
			s, ok := history_commit_stats(app, i)
			testing.expectf(t, ok, "%s: no size", subject, loc = loc)
			return s
		}
	}
	testing.expectf(t, false, "no commit %q", subject, loc = loc)
	return {}
}

// 237 commits, newest first: empty, merge side, main work, side work, rename only,
// binary only, mixed, then 230 fillers and the root (past the first page).
@(private = "file")
BIG :: `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
printf 'one\ntwo\n' > a.txt
printf 'b\0i\0n' > bin.dat
git add -A
GIT_AUTHOR_DATE=1600000000 GIT_COMMITTER_DATE=1600000000 git commit -q -m root
i=1
{
while [ $i -le 230 ]; do
	echo "commit refs/heads/main"
	echo "committer Me <me@example.com> $((1700000000 + i)) +0000"
	echo "data <<EOT"; echo "filler $i"; echo "EOT"
	if [ $i = 1 ]; then echo "from refs/heads/main^0"; fi
	echo "M 100644 inline f.txt"; echo "data <<EOT"; echo "$i"; echo "EOT"; echo
	i=$((i + 1))
done
} | git fast-import --quiet
git reset -q --hard
d=1800000000
c() { d=$((d + 1)); GIT_AUTHOR_DATE=$d GIT_COMMITTER_DATE=$d git commit -q "$@"; }
printf 'one\nTWO\n' > a.txt
printf 'x\0y' > bin.dat
printf '1\n2\n3\n' > c.txt
git add -A; c -m mixed
printf 'z\0z' > bin.dat
git add -A; c -m 'binary only'
git mv c.txt d.txt; c -m 'rename only'
git checkout -q -b side
printf 's\n' > s.txt; git add s.txt; c -m 'side work'
git checkout -q main
printf 'm\n' >> a.txt; git add a.txt; c -m 'main work'
d=$((d + 1)); GIT_AUTHOR_DATE=$d GIT_COMMITTER_DATE=$d git merge -q --no-ff -m 'merge side' side
c --allow-empty -m empty
`

@(test)
test_history_stats :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e, BIG) {
		return
	}
	app := &e.app
	h := &app.history
	testing.expect(t, open_path(app, "a.txt"))
	app.mode = .Normal
	changes_set_rows(app, 14) // 7 commits on screen
	start := time.tick_now()
	open_history(app)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.loaded && !history_reading(app)}))
	listed := time.tick_since(start)
	testing.expect_value(t, len(h.commits), HISTORY_PAGE)
	// The list shows before any size is read.
	testing.expect_value(t, len(h.files), 0)
	testing.expect_value(t, h.stats_reads, 0)
	d, due := history_stats_wait(app)
	testing.expect(t, due && d > 0 && d <= HISTORY_STATS_SETTLE)

	// Then the commits on screen, at most two git processes at a time.
	most := 0
	for time.duration_seconds(time.tick_since(start)) < 10 && !sized(app) {
		app_tick(app)
		most = max(most, history_files_jobs(h))
		time.sleep(time.Millisecond)
	}
	sized_in := time.tick_since(start)
	testing.expect(t, sized(app))
	testing.expect(t, most <= HISTORY_STATS_JOBS, fmt.tprintf("%d reads at once", most))
	testing.expect_value(t, len(history_visible_commits(app)), 7)
	testing.expect_value(t, h.stats_reads, 7)
	testing.expect_value(t, len(h.files), 7)
	log.infof("history: list %.1f ms, sizes of 7 commits %.1f ms (%d reads at most at once)", time.duration_milliseconds(listed), time.duration_milliseconds(sized_in), most)

	// What they count: as the opened commit lists them.
	s := stats_of(t, app, "mixed")
	testing.expect(t, s == Commit_Stats{files = 3, added = 4, removed = 1, binaries = 1}, fmt.tprint(s))
	s = stats_of(t, app, "binary only")
	testing.expect(t, s == Commit_Stats{files = 1, binaries = 1}, fmt.tprint(s))
	s = stats_of(t, app, "rename only")
	testing.expect(t, s == Commit_Stats{files = 1}, fmt.tprint(s))
	s = stats_of(t, app, "merge side") // vs its first parent: the side's file
	testing.expect(t, s == Commit_Stats{files = 1, added = 1}, fmt.tprint(s))
	s = stats_of(t, app, "empty")
	testing.expect(t, s == Commit_Stats{}, fmt.tprint(s))

	// Opening a commit whose size was read needs no git.
	jobs := h.stats_reads
	for row, i in h.rows {
		if row.kind == .Commit && h.commits[row.commit].subject == "mixed" {
			h.sel = i
		}
	}
	handle_event(app, 'l')
	testing.expect_value(t, len(h.jobs), 0)
	testing.expect_value(t, h.rows[h.sel + 2].kind, History_Row_Kind.File)
	handle_event(app, 'h')

	// Scrolling: nothing while the list moves, then only the new commits on screen.
	for k in 1 ..= 5 {
		history_scroll(app, 20)
		app_tick(app)
		testing.expectf(t, h.stats_reads == jobs && len(h.jobs) == 0, "step %d: read while scrolling", k)
	}
	want := jobs + missing(app)
	testing.expect(t, want > jobs)
	scroll := h.scroll
	testing.expect(t, wait(app, sized))
	testing.expect_value(t, h.scroll, scroll) // the sizes do not move the list
	testing.expect_value(t, h.stats_reads, want)
	testing.expect_value(t, len(h.files), want)

	// Hidden or on the Changes tab: nothing is read.
	sidebar_show_tab(app, .Changes)
	history_scroll(app, 20)
	time.sleep(HISTORY_STATS_SETTLE + 20 * time.Millisecond)
	for _ in 0 ..< 5 {
		app_tick(app)
	}
	testing.expect_value(t, h.stats_reads, want)
	_, due = history_stats_wait(app)
	testing.expect(t, !due)
	// Back on History: the commits on screen now.
	sidebar_show_tab(app, .History)
	want += missing(app)
	testing.expect(t, wait(app, sized))
	testing.expect_value(t, h.stats_reads, want)
	testing.expect(t, len(h.files) < 30, fmt.tprintf("%d commits read", len(h.files)))

	// A full read again (r) keeps the sizes: nothing is read twice.
	reads := h.stats_reads
	history_scroll(app, -1000)
	history_refresh(app)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return !history_reading(app) && sized(app)}))
	testing.expect_value(t, h.stats_reads, reads)

	// The root, past the first page: compared with nothing.
	handle_event(app, 'G')
	handle_event(app, Key.Enter) // load more
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return !history_reading(app) && !app.history.more}))
	handle_event(app, 'G')
	testing.expect(t, wait(app, sized))
	s = stats_of(t, app, "root")
	testing.expect(t, s == Commit_Stats{files = 2, added = 2, binaries = 1}, fmt.tprint(s))
}

// Opened in a subfolder: sizes count that folder only, as the opened commit does.
@(test)
test_history_stats_folder :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	script := `set -e
git init -q -b main .
git config user.email me@example.com
git config user.name Me
git config commit.gpgsign false
mkdir sub
printf 'a\n' > a.txt
printf '1\n2\n' > sub/s.txt
git add -A
GIT_AUTHOR_DATE=1800000000 GIT_COMMITTER_DATE=1800000000 git commit -q -m both
printf 'b\n' >> a.txt
git add -A
GIT_AUTHOR_DATE=1800000001 GIT_COMMITTER_DATE=1800000001 git commit -q -m outside
`
	if !make_env(t, &e, script, "sub") {
		return
	}
	app := &e.app
	changes_set_rows(app, 10)
	open_history(app)
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.history.loaded && sized(app)}))
	s := stats_of(t, app, "both")
	testing.expect(t, s == Commit_Stats{files = 1, added = 2}, fmt.tprint(s))
	s = stats_of(t, app, "outside")
	testing.expect(t, s == Commit_Stats{}, fmt.tprint(s))
}
