package navcore

import "base:runtime"
import "core:bytes"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// An immutable list of repository paths. Each published snapshot stays valid until destroy.
Snapshot :: struct {
	paths:    []string,
	lower:    []string, // ASCII-lowercased paths, for matching
	base:     []i32, // basename offset of each path
	index_of: map[string]int,
	nodes:    [dynamic]Tree_Node, // folder tree, see tree.odin
	dirs:     map[string]i32, // folder path -> node
	bufs:     [dynamic][]u8,
}

// Repository paths, collected on a background thread.
// In a Git work tree: tracked files first (fast), then untracked files that are not
// ignored (this walks the working tree and can take much longer in large repos).
// Elsewhere: a plain directory walk (see walk_files for its limits).
// The worker allocates from the heap allocator, independent of the caller context.
File_List :: struct {
	root:       string,
	snaps:      [2]^Snapshot,
	published:  int, // atomic: number of snapshots in `snaps` that are ready
	done:       bool, // atomic: the worker finished
	ok:         bool, // at least one snapshot exists; valid once done or published > 0
	walked:     bool, // not a Git work tree: paths come from a directory walk
	truncated:  bool, // the walk stopped at MAX_WALK_FILES
	error:      string,
	cached_ms:  f64,
	total_ms:   f64,
	worker:     ^thread.Thread,
}

file_list_start :: proc(fl: ^File_List, root: string) {
	fl.root = root
	fl.worker = thread.create_and_start_with_poly_data(fl, file_list_worker)
}

// The newest published snapshot, or nil.
file_list_latest :: proc(fl: ^File_List) -> ^Snapshot {
	n := sync.atomic_load(&fl.published)
	return fl.snaps[n - 1] if n > 0 else nil
}

file_list_done :: proc(fl: ^File_List) -> bool {
	return sync.atomic_load(&fl.done)
}

file_list_wait :: proc(fl: ^File_List) {
	if fl.worker != nil {
		thread.join(fl.worker)
		thread.destroy(fl.worker)
		fl.worker = nil
	}
}

file_list_destroy :: proc(fl: ^File_List) {
	file_list_wait(fl)
	context.allocator = runtime.heap_allocator()
	for s in fl.snaps {
		if s == nil {
			continue
		}
		snapshot_destroy(s)
	}
	delete(fl.error)
}

// Builds a snapshot from NUL-separated path lists. Takes ownership of `bufs`.
snapshot_make :: proc(bufs: [][]u8) -> ^Snapshot {
	s := new(Snapshot)
	n := 0
	for b in bufs {
		n += bytes.count(b, {0}) + 1
	}
	paths := make([dynamic]string, 0, n)
	s.index_of = make(map[string]int, n)
	for b in bufs {
		add_paths(&paths, &s.index_of, b)
		append(&s.bufs, b)
	}
	s.paths = paths[:]
	total := 0
	for p in s.paths {
		total += len(p)
	}
	lower_buf := make([]u8, total)
	append(&s.bufs, lower_buf)
	s.lower = make([]string, len(s.paths))
	s.base = make([]i32, len(s.paths))
	off := 0
	for p, i in s.paths {
		for j in 0 ..< len(p) {
			lower_buf[off + j] = lower_byte(p[j])
		}
		s.lower[i] = string(lower_buf[off:off + len(p)])
		s.base[i] = i32(basename_offset(p))
		off += len(p)
	}
	tree_nodes_build(s)
	return s
}

snapshot_destroy :: proc(s: ^Snapshot) {
	for &n in s.nodes {
		delete(n.kids)
	}
	delete(s.nodes)
	delete(s.dirs)
	delete(s.paths)
	delete(s.lower)
	delete(s.base)
	delete(s.index_of)
	for b in s.bufs {
		delete(b)
	}
	delete(s.bufs)
	free(s)
}

// Runs `git ls-files -z <args>` and returns its stdout.
// core:os process_exec polls the pipes in a busy loop with a 1 KiB buffer, which was slow
// under load, so this does a plain blocking read. Stderr is discarded.
@(private)
git_ls :: proc(root: string, args: ..string) -> (out: []u8, err_msg: string, ok: bool) {
	cmd := make([dynamic]string, 0, 8)
	defer delete(cmd)
	append(&cmd, "git", "-c", "core.quotepath=off", "ls-files", "-z")
	append(&cmd, ..args)

	r, w, perr := os.pipe()
	if perr != nil {
		return nil, strings.clone("could not create a pipe"), false
	}
	defer os.close(r)
	process, serr := os.process_start({working_dir = root, command = cmd[:], stdout = w})
	os.close(w)
	if serr != nil {
		return nil, strings.clone("could not run git"), false
	}
	buf := make([dynamic]u8, 0, 64 * 1024)
	chunk: [64 * 1024]u8
	for {
		n, rerr := os.read(r, chunk[:])
		if n > 0 {
			append(&buf, ..chunk[:n])
		}
		if rerr != nil || n == 0 {
			break
		}
	}
	state, _ := os.process_wait(process)
	if state.exit_code != 0 {
		delete(buf)
		return nil, strings.clone("git ls-files failed (not a git repository?)"), false
	}
	return buf[:], "", true
}

@(private)
add_paths :: proc(paths: ^[dynamic]string, index_of: ^map[string]int, out: []u8) {
	off := 0
	for off < len(out) {
		i := bytes.index_byte(out[off:], 0)
		end := off + i if i >= 0 else len(out)
		p := string(out[off:end])
		if len(p) > 0 && p not_in index_of {
			index_of[p] = len(paths)
			append(paths, p)
		}
		off = end + 1
	}
}

@(private)
publish :: proc(fl: ^File_List, bufs: [][]u8) {
	s := snapshot_make(bufs)
	idx := sync.atomic_load(&fl.published)
	fl.snaps[idx] = s
	fl.ok = true
	sync.atomic_store(&fl.published, idx + 1)
}

@(private)
file_list_worker :: proc(fl: ^File_List) {
	context.allocator = runtime.heap_allocator()
	t0 := time.tick_now()
	defer {
		fl.total_ms = time.duration_milliseconds(time.tick_since(t0))
		sync.atomic_store(&fl.done, true)
	}
	cached, msg, ok := git_ls(fl.root, "--cached")
	fl.cached_ms = time.duration_milliseconds(time.tick_since(t0))
	if !ok {
		delete(msg)
		buf, werr := walk_files(fl)
		if werr != "" {
			fl.error = strings.clone(werr)
			delete(buf)
			return
		}
		fl.walked = true
		publish(fl, {buf})
		return
	}
	publish(fl, {cached})
	others, msg2, ok2 := git_ls(fl.root, "--others", "--exclude-standard")
	if !ok2 {
		delete(msg2)
		return
	}
	if len(others) == 0 {
		delete(others)
		return
	}
	cached_copy := make([]u8, len(cached))
	copy(cached_copy, cached)
	publish(fl, {cached_copy, others})
}

MAX_WALK_FILES :: 100_000

// Lists files under fl.root without Git, as sorted NUL-separated relative paths.
// Limits: skips `.git` directories, does not follow symbolic links to directories,
// lists symbolic links as files, does not list empty directories, and stops after
// MAX_WALK_FILES files (sets fl.truncated).
@(private)
walk_files :: proc(fl: ^File_List) -> (buf: []u8, err_msg: string) {
	if !os.is_dir(fl.root) {
		return nil, "not a directory"
	}
	// The walker may spell the root differently (for example without a doubled '/'),
	// so take the prefix from the first entry: the walk is breadth-first.
	prefix := -1
	paths := make([dynamic]string)
	defer {
		for p in paths {
			delete(p)
		}
		delete(paths)
	}
	w := os.walker_create(fl.root)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if _, err := os.walker_error(&w); err != nil {
			continue // unreadable directory: skip it
		}
		if len(info.fullpath) == 0 {
			continue
		}
		if prefix < 0 {
			prefix = len(info.fullpath) - len(info.name)
		}
		#partial switch info.type {
		case .Directory:
			if info.name == ".git" {
				os.walker_skip_dir(&w)
			}
		case .Regular, .Symlink:
			if len(paths) >= MAX_WALK_FILES {
				fl.truncated = true
				break
			}
			append(&paths, strings.clone(info.fullpath[prefix:]))
		}
		if fl.truncated {
			break
		}
	}
	slice.sort(paths[:])
	n := 0
	for p in paths {
		n += len(p) + 1
	}
	buf = make([]u8, n)
	off := 0
	for p in paths {
		copy(buf[off:], p)
		off += len(p) + 1
	}
	return buf, ""
}

// The snapshot's paths as one NUL-separated buffer (for rebuilding it, e.g. in benchmarks).
snapshot_bytes :: proc(s: ^Snapshot, allocator := context.allocator) -> []u8 {
	n := 0
	for p in s.paths {
		n += len(p) + 1
	}
	buf := make([]u8, n, allocator)
	off := 0
	for p in s.paths {
		copy(buf[off:], p)
		off += len(p) + 1
	}
	return buf
}
