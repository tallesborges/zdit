package main

import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

// Cmd-W in the terminal closes the shown shell's tab (terminal.odin, terminal_close_tab):
// this file says whether that shell is busy, so closing it would end something the user
// may want.
//
// libghostty does not say which process a shell is, and macOS does not let a process
// read another one's environment, so a shell is found by when it started: every pane
// notes when it asked for its shell (pane_register), and the shells this process started
// (its children, or the children of the /usr/bin/login wrapper libghostty uses on
// macOS) are matched to the panes. libghostty starts a shell some time after the request
// (about 0.2 s), so shells of panes opened close together can start in either order. A
// shell is given to a pane only when no other pane can own it: it is the one pane still
// without a shell that asked before the shell started (shells_assign). Two tabs opened
// faster than their shells start stay unmatched until one of them closes; a pane without
// its shell counts as busy. A match is kept. A shell is busy when:
//   - libghostty says closing needs a confirmation (ghostty_surface_needs_confirm_quit:
//     the cursor is not at a prompt, so a command runs in the foreground; with the
//     user's confirm-close-surface = always, always), or
//   - the shell has a child process: a foreground command, or a job in the background
//     (`cmd &`, a stopped job), which libghostty does not see at a prompt, or
//   - its process is not known (not matched, or no longer there): when unsure, ask.
// A shell that already exited is not busy. Read-only: nothing here signals a process.

foreign import libproc "system:proc"

@(private = "file", default_calling_convention = "c")
foreign libproc {
	proc_listchildpids :: proc(ppid: posix.pid_t, buffer: rawptr, buffersize: i32) -> i32 ---
	proc_pidpath :: proc(pid: posix.pid_t, buffer: rawptr, buffersize: u32) -> i32 ---
	proc_pidinfo :: proc(pid: posix.pid_t, flavor: i32, arg: u64, buffer: rawptr, buffersize: i32) -> i32 ---
}

// struct proc_bsdinfo (sys/proc_info.h), PROC_PIDTBSDINFO.
@(private = "file")
Proc_Bsd_Info :: struct {
	flags, status, xstatus, pid, ppid: u32,
	uid, gid, ruid, rgid, svuid, svgid: u32,
	rfu_1:                              u32,
	comm:                               [16]u8,
	name:                               [32]u8,
	nfiles, pgid, pjobc, tdev, tpgid:   u32,
	nice:                               i32,
	start_sec, start_usec:              u64,
}
#assert(size_of(Proc_Bsd_Info) == 136)

@(private = "file")
PROC_PIDTBSDINFO :: 3

// The children of `pid` (temp allocator).
proc_children :: proc(pid: posix.pid_t) -> []posix.pid_t {
	buf := make([]posix.pid_t, 256, context.temp_allocator)
	for len(buf) <= 65536 {
		// The count of pids (libproc divides proc_listpids' bytes).
		n := proc_listchildpids(pid, raw_data(buf), i32(len(buf) * size_of(posix.pid_t)))
		if n <= 0 {
			return nil
		}
		if int(n) < len(buf) {
			out := buf[:n]
			k := 0
			for p in out {
				if p > 0 {
					out[k] = p
					k += 1
				}
			}
			return out[:k]
		}
		buf = make([]posix.pid_t, len(buf) * 4, context.temp_allocator)
	}
	return nil
}

proc_path :: proc(pid: posix.pid_t) -> string {
	buf := make([]u8, 4096, context.temp_allocator)
	n := proc_pidpath(pid, raw_data(buf), u32(len(buf)))
	return string(buf[:n]) if n > 0 else ""
}

// When `pid` started (Unix time, ns), its parent; ok is false when it is gone.
@(private = "file")
proc_start :: proc(pid: posix.pid_t) -> (start_ns: i64, ppid: posix.pid_t, ok: bool) {
	info: Proc_Bsd_Info
	if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size_of(info)) != size_of(info) {
		return 0, 0, false
	}
	return i64(info.start_sec) * 1e9 + i64(info.start_usec) * 1e3, posix.pid_t(info.ppid), true
}

// The shells this process started: under each login wrapper, and the shells it runs
// itself (a pane opened with a command: a program listed in /etc/shells).
@(private = "file")
started_shells :: proc() -> []posix.pid_t {
	out := make([dynamic]posix.pid_t, context.temp_allocator)
	shells := ""
	if data, err := os.read_entire_file("/etc/shells", context.temp_allocator); err == nil {
		shells = strings.concatenate({"\n", string(data), "\n"}, context.temp_allocator)
	}
	for c in proc_children(posix.getpid()) {
		path := proc_path(c)
		switch {
		case path == "/usr/bin/login":
			append(&out, ..proc_children(c))
		case len(path) > 0 && strings.contains(shells, strings.concatenate({"\n", path, "\n"}, context.temp_allocator)):
			append(&out, c)
		}
	}
	return out[:]
}

// Every pane that asked for a shell, in this process (all projects and panels), with
// the time it asked. Guarded by a mutex: tests open shells from several threads.
@(private = "file")
Pane_Registry :: struct {
	mutex: sync.Mutex,
	panes: [dynamic]^Term_Pane,
}

@(private = "file")
registry: Pane_Registry

pane_register :: proc(p: ^Term_Pane) {
	sync.mutex_lock(&registry.mutex)
	defer sync.mutex_unlock(&registry.mutex)
	p.opened_ns = time.to_unix_nanoseconds(time.now())
	p.shell_pid = 0
	if registry.panes.allocator.procedure == nil {
		registry.panes = make([dynamic]^Term_Pane, 0, 16, os.heap_allocator())
	}
	append(&registry.panes, p)
}

pane_unregister :: proc(p: ^Term_Pane) {
	sync.mutex_lock(&registry.mutex)
	defer sync.mutex_unlock(&registry.mutex)
	for q, i in registry.panes {
		if q == p {
			ordered_remove(&registry.panes, i)
			return
		}
	}
}

// Matches the panes without a shell to the shells nobody has yet (see the top of this
// file). Cheap enough to run on each Cmd-W.
@(private = "file")
panes_match :: proc() {
	sync.mutex_lock(&registry.mutex)
	defer sync.mutex_unlock(&registry.mutex)
	claimed := make(map[posix.pid_t]bool, 16, context.temp_allocator)
	waiting := make([dynamic]^Term_Pane, context.temp_allocator)
	for p in registry.panes {
		if p.shell_pid != 0 {
			claimed[posix.pid_t(p.shell_pid)] = true
		} else if p.surface == nil || !ghostty_surface_process_exited(p.surface) {
			append(&waiting, p) // a pane whose shell ended starts no other
		}
	}
	if len(waiting) == 0 {
		return
	}
	free_shells := make([dynamic]Started_Shell, context.temp_allocator)
	for s in started_shells() {
		if s in claimed {
			continue
		}
		if start, _, ok := proc_start(s); ok {
			append(&free_shells, Started_Shell{s, start})
		}
	}
	asked := make([]i64, len(waiting), context.temp_allocator)
	for p, i in waiting {
		asked[i] = p.opened_ns
	}
	for si, i in shells_assign(asked, free_shells[:]) {
		if si >= 0 {
			waiting[i].shell_pid = i32(free_shells[si].pid)
		}
	}
}

Started_Shell :: struct {
	pid:   posix.pid_t,
	start: i64, // Unix time, ns
}

// For each pane still without a shell (`asked`: when it asked for one), the index of its
// shell in `shells` (the shells no pane has), or -1 when that is not certain. Each shell
// belongs to one of these panes and starts after its pane asked, in any order. So a
// shell is a pane's only when that pane is the one left that asked before the shell
// started; each match can make another certain. A pane whose shell has not started, or
// shares its candidates with another pane, gets -1 (temp allocator).
shells_assign :: proc(asked: []i64, shells: []Started_Shell) -> []int {
	out := make([]int, len(asked), context.temp_allocator)
	slice.fill(out, -1)
	taken := make([]bool, len(shells), context.temp_allocator)
	for changed := true; changed; {
		changed = false
		for s, si in shells {
			if taken[si] {
				continue
			}
			owner, n := -1, 0
			for a, i in asked {
				if out[i] < 0 && a - SHELL_CLOCK_SLACK <= s.start {
					owner = i
					n += 1
				}
			}
			if n == 1 {
				out[owner] = si
				taken[si] = true
				changed = true
			}
		}
	}
	return out
}

// Process start times have microseconds and the request time is taken just before;
// this keeps a shell that started in the same instant inside its pane's window.
@(private = "file")
SHELL_CLOCK_SLACK :: 2_000_000 // 2 ms

// The shell of pane `p`, matched now if it was not yet; 0 when it is not known (or is
// gone).
pane_shell_pid :: proc(p: ^Term_Pane) -> posix.pid_t {
	if p.shell_pid == 0 {
		panes_match()
	}
	pid := posix.pid_t(p.shell_pid)
	if pid == 0 {
		return 0
	}
	if start, _, ok := proc_start(pid); !ok || start < p.opened_ns - SHELL_CLOCK_SLACK {
		return 0 // gone, or the number was reused by a later process
	}
	return pid
}

// Why closing pane `p` needs a confirmation, or "" when it does not: what runs there.
pane_busy :: proc(p: ^Term_Pane) -> string {
	if p.surface == nil || ghostty_surface_process_exited(p.surface) {
		return ""
	}
	shell := pane_shell_pid(p)
	if shell > 0 && len(proc_children(shell)) > 0 {
		return "A program or a job (also in the background) still runs in this shell."
	}
	if ghostty_surface_needs_confirm_quit(p.surface) {
		return "A program still runs in this shell."
	}
	if shell == 0 {
		return "zdit cannot tell whether a program runs in this shell."
	}
	return ""
}
