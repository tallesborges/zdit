package navcore

import "base:runtime"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"

// Programs start here with posix_spawn, never with os.process_start or os.process_exec:
// those fork. In a process with threads, fork's prepare step (libSystem_atfork_prepare)
// locks malloc and then the global locale lock. setlocale holds that locale lock while
// it allocates, and libghostty's ghostty_init calls setlocale. A fork at that moment
// stops both threads, and then every thread that allocates. On macOS posix_spawn is one
// system call and runs no fork handlers.

@(private = "file")
POSIX_SPAWN_CLOEXEC_DEFAULT :: 0x4000 // sys/spawn.h

foreign import libc "system:System"

@(private = "file")
foreign libc {
	posix_spawnattr_init :: proc(attr: ^rawptr) -> posix.Errno ---
	posix_spawnattr_setflags :: proc(attr: ^rawptr, flags: i16) -> posix.Errno ---
	posix_spawnattr_destroy :: proc(attr: ^rawptr) -> posix.Errno ---
	posix_spawn_file_actions_init :: proc(fa: ^rawptr) -> posix.Errno ---
	posix_spawn_file_actions_addopen :: proc(fa: ^rawptr, fd: posix.FD, path: cstring, oflag: posix.O_Flags, mode: posix.mode_t) -> posix.Errno ---
	posix_spawn_file_actions_adddup2 :: proc(fa: ^rawptr, fd: posix.FD, newfd: posix.FD) -> posix.Errno ---
	posix_spawn_file_actions_addinherit_np :: proc(fa: ^rawptr, fd: posix.FD) -> posix.Errno ---
	posix_spawn_file_actions_addchdir_np :: proc(fa: ^rawptr, path: cstring) -> posix.Errno ---
	posix_spawn_file_actions_destroy :: proc(fa: ^rawptr) -> posix.Errno ---
}

// The full path of program `name`: $<env_var> when set ("" when that is not a file),
// else the first executable `name` in $PATH, else the Homebrew folders. An app started
// from Finder, the Dock, or a launcher gets launchd's short PATH, without
// /opt/homebrew/bin, so a plain name that works in a terminal is not found there.
find_program :: proc(name, env_var: string, allocator := context.allocator) -> string {
	override, has_override := os.lookup_env(env_var, context.temp_allocator)
	path, _ := os.lookup_env("PATH", context.temp_allocator)
	return find_program_in(name, override if has_override else "", has_override, path, PROGRAM_FALLBACK_DIRS, allocator)
}

PROGRAM_FALLBACK_DIRS :: []string{"/opt/homebrew/bin", "/usr/local/bin"}

find_program_in :: proc(name, override: string, has_override: bool, path: string, fallback_dirs: []string, allocator := context.allocator) -> string {
	if has_override {
		return strings.clone(override, allocator) if os.exists(override) && !os.is_dir(override) else ""
	}
	try :: proc(dir, name: string) -> (string, bool) {
		if len(dir) == 0 {
			return "", false
		}
		p := strings.concatenate({dir, "/", name}, context.temp_allocator)
		cp := strings.clone_to_cstring(p, context.temp_allocator)
		return p, os.exists(p) && !os.is_dir(p) && posix.access(cp, {.X_OK}) == .OK
	}
	for dir in strings.split(path, ":", context.temp_allocator) {
		if p, ok := try(dir, name); ok {
			return strings.clone(p, allocator)
		}
	}
	for dir in fallback_dirs {
		if p, ok := try(dir, name); ok {
			return strings.clone(p, allocator)
		}
	}
	return ""
}

// Like os.process_start: command[0] is looked up in PATH when it has no slash, a nil
// stdin, stdout, or stderr is /dev/null, and a nil env is this process's environment.
// Unlike it, the child gets only those three files.
process_start :: proc(desc: os.Process_Desc) -> (process: os.Process, err: os.Error) {
	if len(desc.command) == 0 {
		return {}, .Invalid_Path
	}
	cargv := make([]cstring, len(desc.command) + 1)
	defer {
		for a in cargv {
			delete(a)
		}
		delete(cargv)
	}
	for a, i in desc.command {
		cargv[i] = strings.clone_to_cstring(a)
	}
	env := posix.environ
	cenv: []cstring
	defer {
		for a in cenv {
			delete(a)
		}
		delete(cenv)
	}
	if desc.env != nil {
		cenv = make([]cstring, len(desc.env) + 1)
		for a, i in desc.env {
			cenv[i] = strings.clone_to_cstring(a)
		}
		env = raw_data(cenv)
	}
	cwd: cstring
	defer delete(cwd)
	if desc.working_dir != "" {
		cwd = strings.clone_to_cstring(desc.working_dir)
	}

	attr, fa: rawptr
	if e := posix_spawnattr_init(&attr); e != .NONE {
		return {}, os.Platform_Error(e)
	}
	defer posix_spawnattr_destroy(&attr)
	if e := posix_spawn_file_actions_init(&fa); e != .NONE {
		return {}, os.Platform_Error(e)
	}
	defer posix_spawn_file_actions_destroy(&fa)
	e := posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT)
	ends := [3]^os.File{desc.stdin, desc.stdout, desc.stderr}
	for f, i in ends {
		if e != .NONE {
			break
		}
		target := posix.FD(i)
		if f == nil {
			e = posix_spawn_file_actions_addopen(&fa, target, "/dev/null", {.RDWR}, {})
		} else if fd := posix.FD(os.fd(f)); fd == target {
			e = posix_spawn_file_actions_addinherit_np(&fa, fd)
		} else {
			e = posix_spawn_file_actions_adddup2(&fa, fd, target)
		}
	}
	if e == .NONE && cwd != nil {
		e = posix_spawn_file_actions_addchdir_np(&fa, cwd)
	}
	pid: posix.pid_t
	if e == .NONE {
		e = posix.posix_spawnp(&pid, cargv[0], &fa, &attr, raw_data(cargv), env)
	}
	if e == .ENOENT {
		return {}, .Not_Exist
	} else if e != .NONE {
		return {}, os.Platform_Error(e)
	}
	process, err = os.process_open(int(pid))
	if err != nil {
		_ = posix.kill(pid, .SIGKILL)
		for posix.waitpid(pid, nil, {}) == -1 && posix.errno() == .EINTR {
		}
	}
	return
}

// Like os.process_exec: runs the program to the end and returns its stdout and stderr,
// allocated with `allocator`. With `pid_out`, the child's pid is stored there (atomically)
// once it runs, so another thread can stop it.
process_exec :: proc(desc: os.Process_Desc, allocator: runtime.Allocator, pid_out: ^i32 = nil) -> (state: os.Process_State, stdout, stderr: []byte, err: os.Error) {
	out_r, out_w := os.pipe() or_return
	defer os.close(out_r)
	err_r, err_w, perr := os.pipe()
	if perr != nil {
		os.close(out_w)
		return {}, nil, nil, perr
	}
	defer os.close(err_r)
	desc := desc
	desc.stdout = out_w
	desc.stderr = err_w
	process, serr := process_start(desc)
	os.close(out_w)
	os.close(err_w)
	if serr != nil {
		return {}, nil, nil, serr
	}
	if pid_out != nil {
		sync.atomic_store(pid_out, i32(process.pid))
	}

	bufs := [2][dynamic]byte{make([dynamic]byte, allocator), make([dynamic]byte, allocator)}
	fds := [2]posix.pollfd{{fd = posix.FD(os.fd(out_r)), events = {.IN}}, {fd = posix.FD(os.fd(err_r)), events = {.IN}}}
	chunk: [16 * 1024]byte
	open := len(fds)
	for open > 0 && err == nil {
		if posix.poll(&fds[0], posix.nfds_t(len(fds)), -1) == -1 {
			if en := posix.errno(); en != .EINTR {
				err = os.Platform_Error(en)
			}
			continue
		}
		for &p, i in fds {
			if p.fd < 0 || p.revents == {} {
				continue
			}
			n := posix.read(p.fd, &chunk[0], len(chunk))
			if n > 0 {
				append(&bufs[i], ..chunk[:n])
			} else if n == 0 || posix.errno() != .EINTR {
				p.fd = -1 // poll skips a negative fd
				open -= 1
			}
		}
	}
	stdout, stderr = bufs[0][:], bufs[1][:]
	if err != nil {
		_ = os.process_kill(process)
		state, _ = os.process_wait(process)
		return
	}
	state, err = os.process_wait(process)
	return
}

