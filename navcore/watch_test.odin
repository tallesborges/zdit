package navcore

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
