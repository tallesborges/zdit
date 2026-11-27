package navcore

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// An App that never started its file watcher owns no descriptors: destroying it must
// not close one. (A zero File_Watch has fd 0; closing it closed whatever another
// thread had open as descriptor 0, such as the pipe of a git process it was reading.)
@(test)
test_destroy_closes_only_own_files :: proc(t: ^testing.T) {
	null := posix.open("/dev/null", {})
	testing.expect(t, null >= 0)
	defer posix.close(null)
	testing.expect(t, posix.dup2(null, 0) == 0) // descriptor 0: open, and not the App's
	viewer: App
	app_init_viewer(&viewer, ".")
	app_destroy(&viewer)
	testing.expect(t, posix.fcntl(0, .GETFD) != -1, "app_destroy closed descriptor 0")
	zero: App
	app_destroy(&zero)
	testing.expect(t, posix.fcntl(0, .GETFD) != -1, "app_destroy closed descriptor 0")
}

// Changes nobody takes (a project hidden in another tab of the window) stay bounded: past
// MAX_PENDING_CHANGES they become one full check.
@(test)
test_watcher_pending_bound :: proc(t: ^testing.T) {
	w: Watcher
	w.prefix = "/x/"
	defer {
		for ch in w.pending {
			delete(ch.path, runtime.heap_allocator())
		}
		delete(w.pending)
	}
	batch :: proc(w: ^Watcher, from, n: int) {
		paths := make([]cstring, n, context.temp_allocator)
		flags := make([]u32, n, context.temp_allocator)
		ids := make([]u64, n, context.temp_allocator)
		for i in 0 ..< n {
			paths[i] = strings.clone_to_cstring(fmt.tprintf("/x/f%d.txt", from + i), context.temp_allocator)
		}
		watch_callback(nil, w, c.size_t(n), raw_data(paths), raw_data(flags), raw_data(ids))
	}
	batch(&w, 0, 1000)
	testing.expect_value(t, len(w.pending), 1000)
	testing.expect(t, !w.rescan_all)
	for k in 1 ..< MAX_PENDING_CHANGES / 1000 + 2 {
		batch(&w, k * 1000, 1000)
	}
	testing.expect(t, w.rescan_all)
	testing.expect(t, len(w.pending) < MAX_PENDING_CHANGES)
	changes, all := watcher_take(&w)
	watcher_free_changes(changes)
	testing.expect(t, all && !w.rescan_all)
	batch(&w, 0, 10)
	testing.expect_value(t, len(w.pending), 10) // kept one by one again
}
