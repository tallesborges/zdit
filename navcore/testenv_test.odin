package navcore

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

TEST_TZ :: "America/New_York"

// The test program's environment, set before any test starts (setenv is not safe while
// other threads read the environment). app/testenv_test.odin does the same for the app
// tests. Its folders are under $TMPDIR/zdit-test-env and are kept for the next run: the
// test runner ends with os.exit, which runs no @(fini).
//
// git without the xcrun shim: the tests run git many times (fixtures and the code under
// test), and on macOS /usr/bin/git is a shim that runs the selected developer folder's
// git through xcrun. Each git took twice as long (77 ms against 39 ms) and the parallel
// tests waited on each other: the navcore tests took 33 s instead of 17-22 s (measured
// 2026-11). When the first git on PATH is that shim, a folder with a link to the same
// git goes first on PATH.
//
// TZ is fixed (a zone with daylight saving time), so dates and their local calendar days
// (dates.odin) are the same on every machine; git's commits in fixtures take it too.

@(init, private = "file")
test_env_init :: proc "contextless" () {
	context = runtime.default_context()
	// `odin build` compiles _test files too: without this, the app would set these.
	when ODIN_TEST {
		git_without_shim()
		fixed_tz()
	}
}

@(private = "file")
git_without_shim :: proc() {
	path := os.get_env("PATH", context.allocator)
	first := ""
	for d in strings.split(path, ":", context.temp_allocator) {
		if len(d) > 0 && os.exists(fmt.tprintf("%s/git", d)) {
			first = d
			break
		}
	}
	if first != "/usr/bin" {
		return
	}
	dev := os.get_env("DEVELOPER_DIR", context.allocator)
	if len(dev) == 0 {
		dev, _ = os.read_link("/var/db/xcode_select_link", context.allocator)
	}
	git := fmt.tprintf("%s/usr/bin/git", dev)
	if len(dev) == 0 || !os.exists(git) {
		return
	}
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir := fmt.aprintf("%s/zdit-test-env/git", tmp)
	link := fmt.tprintf("%s/git", dir)
	_ = os.make_directory_all(dir)
	if target, err := os.read_link(link, context.temp_allocator); err != nil || target != git {
		_ = os.remove(link)
		_ = os.symlink(git, link) // the app's test program may make the same link
	}
	if target, err := os.read_link(link, context.temp_allocator); err == nil && target == git {
		_ = os.set_env("PATH", fmt.tprintf("%s:%s", dir, path))
	}
}

@(private = "file")
fixed_tz :: proc() {
	_ = os.set_env("TZ", TEST_TZ)
	posix.tzset()
}
