package navcore

import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"

// spawn.odin starts programs without fork, so a setlocale on another thread cannot
// stop the process (see the comment there). A fork handler counts forks.

@(private = "file")
forks: int

@(private = "file")
count_fork :: proc "c" () {
	sync.atomic_add(&forks, 1)
}

@(private = "file")
count_once: sync.Once

@(test)
test_spawn_runs_no_fork_handlers :: proc(t: ^testing.T) {
	sync.once_do(&count_once, proc() {
		posix.pthread_atfork(count_fork, nil, nil)
	})
	// The counter sees a real fork.
	before := sync.atomic_load(&forks)
	switch pid := posix.fork(); pid {
	case 0:
		posix._exit(0)
	case -1:
		testing.fail_now(t, "fork failed")
	case:
		for posix.waitpid(pid, nil, {}) == -1 && posix.errno() == .EINTR {
		}
	}
	testing.expect(t, sync.atomic_load(&forks) > before)

	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, derr := os.make_directory_temp(tmp, "zdit-spawn-*", context.allocator)
	testing.expect_value(t, derr, nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}

	before = sync.atomic_load(&forks)
	state, out, errout, err := process_exec({working_dir = dir, command = {"/bin/sh", "-c", "echo out; echo err >&2; : > marker; exit 3"}}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(out), "out\n")
	testing.expect_value(t, string(errout), "err\n")
	testing.expect_value(t, state.exit_code, 3)
	testing.expect(t, !state.success)
	testing.expect(t, os.exists(strings.concatenate({dir, "/marker"}, context.temp_allocator)))

	// A plain name is looked up in PATH; the environment is passed on.
	state, out, _, err = process_exec({command = {"git", "--version"}}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect(t, state.success && strings.has_prefix(string(out), "git version"))
	state, out, _, err = process_exec({command = {"/bin/sh", "-c", "printf %s \"$ZDIT_SPAWN\""}, env = {"ZDIT_SPAWN=yes"}}, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(out), "yes")

	r, w, perr := os.pipe()
	testing.expect_value(t, perr, nil)
	process, serr := process_start({working_dir = dir, command = {"/bin/cat", "marker"}, stdout = w})
	os.close(w)
	testing.expect_value(t, serr, nil)
	buf: [16]byte
	n, _ := os.read(r, buf[:])
	os.close(r)
	testing.expect_value(t, n, 0)
	state, err = os.process_wait(process)
	testing.expect_value(t, err, nil)
	testing.expect(t, state.success)

	_, serr = process_start({command = {"zdit-no-such-program"}})
	testing.expect_value(t, serr, os.Error(.Not_Exist))

	testing.expect_value(t, sync.atomic_load(&forks), before)
}

// No source file starts a program with os.process_start or os.process_exec: they fork.
@(test)
test_no_fork_spawns :: proc(t: ^testing.T) {
	for dir in ([]string{"navcore", "app", "syntax", "perf"}) {
		files, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		testing.expect_value(t, err, nil)
		for f in files {
			if !strings.has_suffix(f.name, ".odin") {
				continue
			}
			data, rerr := os.read_entire_file(f.fullpath, context.temp_allocator)
			testing.expect_value(t, rerr, nil)
			for bad in ([]string{"os." + "process_start(", "os." + "process_exec("}) {
				testing.expectf(t, !strings.contains(string(data), bad), "%s calls %s; use navcore.process_start or process_exec", f.fullpath, bad)
			}
		}
	}
}
