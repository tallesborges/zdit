package main

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:thread"

import nav "../navcore"

// Cmd-Shift-N: a new window on the same folder, as a separate zdit process. It shows
// the file shown here at the same cursor and first line (--line, --top), or only the
// folder when no file is shown. This window is not changed: a list that previews a
// place stays open, and the previewed place (app.doc, app.view) is what the new window
// opens, without a tab, a jump, or a recent-file entry here.

new_window :: proc(st: ^State) {
	app := &st.app
	// A g, Space, [, or ] typed before the shortcut must not prefix the next key.
	app.pending_g = false
	app.pending_space = false
	app.pending_bracket = 0
	exe, err := os.get_executable_path(context.temp_allocator)
	if err != nil {
		nav.set_message(app, "new window: cannot find the zdit program file")
		return
	}
	argv := new_window_args(app, exe, context.temp_allocator)
	spawn := st.spawn if st.spawn != nil else spawn_window
	if reason := spawn(argv); len(reason) > 0 {
		nav.set_message(app, "new window: %s", reason)
	}
}

// The argv for a new window: exe [--line L:C --top T] -- root [file]. Options come
// first and the paths after --, so a file name that starts with - is not an option.
new_window_args :: proc(app: ^nav.App, exe: string, allocator := context.allocator) -> []string {
	args := make([dynamic]string, 0, 8, allocator)
	append(&args, exe)
	d := app.doc
	// A file deleted on disk cannot be opened again; the new window shows the folder.
	file := d != nil && !d.missing
	if file {
		line := nav.line_of(d, app.view.cursor)
		col := nav.visual_col(d, app.view.cursor)
		append(&args, "--line", fmt.aprintf("%d:%d", line + 1, col + 1, allocator = allocator))
		append(&args, "--top", fmt.aprintf("%d", app.view.top + 1, allocator = allocator))
	}
	append(&args, "--", app.root)
	if file {
		append(&args, d.path)
	}
	return args[:]
}

POSIX_SPAWN_SETSID :: 0x0400 // sys/spawn.h
POSIX_SPAWN_CLOEXEC_DEFAULT :: 0x4000

foreign import libc "system:System"

@(private = "file")
foreign libc {
	posix_spawnattr_init :: proc(attr: ^rawptr) -> posix.Errno ---
	posix_spawnattr_setflags :: proc(attr: ^rawptr, flags: i16) -> posix.Errno ---
	posix_spawnattr_destroy :: proc(attr: ^rawptr) -> posix.Errno ---
	posix_spawn_file_actions_init :: proc(fa: ^rawptr) -> posix.Errno ---
	posix_spawn_file_actions_addopen :: proc(fa: ^rawptr, fd: posix.FD, path: cstring, oflag: posix.O_Flags, mode: posix.mode_t) -> posix.Errno ---
	posix_spawn_file_actions_addinherit_np :: proc(fa: ^rawptr, fd: posix.FD) -> posix.Errno ---
	posix_spawn_file_actions_destroy :: proc(fa: ^rawptr) -> posix.Errno ---
}

// Starts argv[0] (a full path: no shell, no PATH search) with this environment, in its
// own session, so a Ctrl-C or a closed terminal of this process does not stop it.
// Stdin is /dev/null; stdout and stderr are shared; no other file is passed on. A
// thread waits for the process, so it leaves no zombie.
spawn_window :: proc(argv: []string) -> string {
	if len(argv) == 0 || !strings.has_prefix(argv[0], "/") {
		return "no program file"
	}
	cargv := make([]cstring, len(argv) + 1, context.temp_allocator)
	for a, i in argv {
		cargv[i] = strings.clone_to_cstring(a, context.temp_allocator)
	}
	attr, fa: rawptr
	if e := posix_spawnattr_init(&attr); e != .NONE {
		return string(posix.strerror(e))
	}
	defer posix_spawnattr_destroy(&attr)
	if e := posix_spawn_file_actions_init(&fa); e != .NONE {
		return string(posix.strerror(e))
	}
	defer posix_spawn_file_actions_destroy(&fa)
	e := posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT)
	if e == .NONE {
		e = posix_spawn_file_actions_addopen(&fa, posix.STDIN_FILENO, "/dev/null", {}, {})
	}
	if e == .NONE {
		e = posix_spawn_file_actions_addinherit_np(&fa, posix.STDOUT_FILENO)
	}
	if e == .NONE {
		e = posix_spawn_file_actions_addinherit_np(&fa, posix.STDERR_FILENO)
	}
	pid: posix.pid_t
	if e == .NONE {
		e = posix.posix_spawn(&pid, cargv[0], &fa, &attr, raw_data(cargv), posix.environ)
	}
	if e != .NONE {
		return string(posix.strerror(e))
	}
	// Heap memory: the thread frees itself when the process ends, maybe after the caller.
	context.allocator = runtime.heap_allocator()
	thread.run_with_poly_data(pid, proc(pid: posix.pid_t) {
		for posix.waitpid(pid, nil, {}) == -1 && posix.errno() == .EINTR {
		}
	})
	return ""
}
