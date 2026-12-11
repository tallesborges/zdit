package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

// The test program's environment, set before any test starts (setenv is not safe while
// other threads read the environment). navcore/testenv_test.odin does the same for the
// navcore tests and says why git goes around the xcrun shim. The folders are under
// $TMPDIR/zdit-test-env and are kept for the next run: the test runner ends with
// os.exit, which runs no @(fini).
//
// Shells start without the user's zsh startup files: a login shell reads them, and with
// them a test shell took 0.5-3 s to start instead of 0.04 s (measured 2026-11, slower
// under load), which also made shells come up after a test's deadline. libghostty's
// shell integration still runs. The shells keep their history in that folder.
//
// TZ is fixed (a zone with daylight saving time), so dates and their local calendar days
// (dates.odin) are the same on every machine; git's commits in fixtures take it too.

@(init, private = "file")
test_env_init :: proc "contextless" () {
	context = runtime.default_context()
	// `odin build` compiles _test files too: without this, the app's terminal got the
	// empty ZDOTDIR (no zsh config: no colors, no completion) and the git link on PATH.
	when ODIN_TEST {
		tmp, _ := os.temp_directory(context.temp_allocator)
		zdotdir := fmt.tprintf("%s/zdit-test-env/zdotdir", tmp)
		if os.make_directory_all(zdotdir) == nil || os.is_dir(zdotdir) {
			_ = os.set_env("ZDOTDIR", zdotdir)
		}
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
		_ = os.symlink(git, link) // the navcore test program may make the same link
	}
	if target, err := os.read_link(link, context.temp_allocator); err == nil && target == git {
		_ = os.set_env("PATH", fmt.tprintf("%s:%s", dir, path))
	}
}

@(private = "file")
fixed_tz :: proc() {
	_ = os.set_env("TZ", "America/New_York")
	posix.tzset()
}
