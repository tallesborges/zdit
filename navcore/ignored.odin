package navcore

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

// Ignored paths in the folder tree: `I` in the tree, or the "ignored" button in the
// sidebar header. Off by default. Only the tree shows them, dimmed; the file list, the
// picker, and project search never include them.
// Git lists the ignored paths in the background when they are turned on and after each
// file list refresh, without entering ignored folders
// (`git ls-files --others --ignored --exclude-standard --directory`). The children of an
// ignored folder are read from disk when it is expanded, one level at a time, and read
// again each time it is expanded. `.git` is never shown.

Ignored_View :: struct {
	shown:    bool,
	root:     string, // not owned
	job:      ^Ignored_Job,
	list:     []u8, // NUL-separated paths from git; folders end with '/'
	for_snap: ^Snapshot, // `list` (or the running job) was made for this file list
	nodes:    [dynamic]Tree_Node, // snapshot nodes plus ignored ones, while shown
	strs:     [dynamic]string, // owned path + lowercase path of each ignored node
}

@(private)
Ignored_Job :: struct {
	root:   string,
	out:    []u8,
	done:   bool, // atomic
	worker: ^thread.Thread,
}

// `I` in the tree: shows or hides the ignored paths.
toggle_ignored :: proc(app: ^App) {
	if !app.has_files {
		return
	}
	if app.files.walked {
		set_message(app, "not a Git folder: the tree already shows every file")
		return
	}
	t := &app.tree
	t.ign.shown = !t.ign.shown
	t.ign.root = app.root
	if t.ign.shown {
		t.ign.for_snap = nil // list them again
		set_message(app, "showing ignored files, dimmed (I hides them)")
		ignored_poll(app)
	} else {
		set_message(app, "ignored files hidden (I shows them)")
	}
	tree_build(t, t.snap)
}

// Called once per frame: starts the git call when the file list changed, and merges
// its result. Returns true when the tree changed.
ignored_poll :: proc(app: ^App) -> bool {
	ign := &app.tree.ign
	changed := false
	if ign.job != nil && sync.atomic_load(&ign.job.done) {
		job := ign.job
		ign.job = nil
		thread.join(job.worker)
		thread.destroy(job.worker)
		delete(ign.list, runtime.heap_allocator())
		ign.list = job.out
		free(job, runtime.heap_allocator())
		if ign.shown {
			tree_build(&app.tree, app.tree.snap)
			changed = true
		}
	}
	if ign.shown && ign.job == nil && app.snap != nil && ign.for_snap != app.snap {
		ign.for_snap = app.snap
		job := new(Ignored_Job, runtime.heap_allocator())
		job.root = app.root
		job.worker = thread.create_and_start_with_poly_data(job, ignored_worker)
		ign.job = job
	}
	return changed
}

@(private)
ignored_worker :: proc(job: ^Ignored_Job) {
	context.allocator = runtime.heap_allocator()
	out, msg, ok := git_ls(job.root, "--others", "--ignored", "--exclude-standard", "--directory")
	delete(msg)
	if ok {
		job.out = out
	}
	sync.atomic_store(&job.done, true)
}

ignored_destroy :: proc(t: ^Tree) {
	ign := &t.ign
	if ign.job != nil {
		thread.join(ign.job.worker)
		thread.destroy(ign.job.worker)
		delete(ign.job.out, runtime.heap_allocator())
		free(ign.job, runtime.heap_allocator())
		ign.job = nil
	}
	ignored_clear(t)
	delete(ign.nodes)
	delete(ign.strs)
	delete(ign.list, runtime.heap_allocator())
	ign.list = nil
}

@(private)
ignored_clear :: proc(t: ^Tree) {
	for &n in t.ign.nodes {
		delete(n.kids)
	}
	clear(&t.ign.nodes)
	for s in t.ign.strs {
		delete(s)
	}
	clear(&t.ign.strs)
}

// Sets t.nodes: the snapshot's nodes, plus the ignored paths while they are shown.
// The snapshot's nodes keep their indices, so snap.dirs stays valid for t.nodes.
@(private)
ignored_merge :: proc(t: ^Tree) {
	ignored_clear(t)
	t.nodes = t.snap.nodes[:] if t.snap != nil else nil
	if !t.ign.shown || t.snap == nil || len(t.ign.list) == 0 {
		return
	}
	nodes := &t.ign.nodes
	reserve(nodes, len(t.snap.nodes) + 64)
	for n in t.snap.nodes {
		c := n
		c.kids = make([dynamic]i32, len(n.kids), len(n.kids))
		copy(c.kids[:], n.kids[:])
		append(nodes, c)
	}
	added := make(map[string]i32, 64, context.temp_allocator)
	touched := make([dynamic]i32, context.temp_allocator)
	list := string(t.ign.list)
	for len(list) > 0 {
		i := strings.index_byte(list, 0)
		entry := list[:i] if i >= 0 else list
		list = list[i + 1:] if i >= 0 else ""
		is_dir := strings.has_suffix(entry, "/")
		p := strings.trim_suffix(entry, "/")
		if len(p) == 0 || p == "." || strings.has_prefix(p, "./") || is_git_path(p) {
			continue
		}
		ignored_add(t, &added, &touched, p, is_dir, lazy = is_dir)
	}
	// Expanded ignored folders, read from disk. The loop also sees the folders it adds.
	for i := len(t.snap.nodes); i < len(nodes); i += 1 {
		if nodes[i].lazy && t.expanded[nodes[i].path] {
			ignored_read_dir(t, &added, &touched, i32(i))
		}
	}
	items := make([dynamic]Sort_Item, context.temp_allocator)
	for p in touched {
		n := &nodes[p]
		clear(&items)
		for k in n.kids {
			c := &nodes[k]
			append(&items, Sort_Item{c.is_dir, c.lname, c.name, k})
		}
		slice.sort_by(items[:], sort_item_less)
		for it, i in items {
			n.kids[i] = it.idx
		}
	}
	t.nodes = nodes[:]
}

@(private)
is_git_path :: proc(p: string) -> bool {
	return p == ".git" || strings.has_prefix(p, ".git/") || strings.contains(p, "/.git/") || strings.has_suffix(p, "/.git")
}

// Adds an ignored path and any missing folders above it. Returns its node.
@(private)
ignored_add :: proc(t: ^Tree, added: ^map[string]i32, touched: ^[dynamic]i32, p: string, is_dir, lazy: bool) -> i32 {
	if idx, ok := added[p]; ok {
		if lazy {
			t.ign.nodes[idx].lazy = true
		}
		return idx
	}
	if idx, ok := t.snap.dirs[p]; ok {
		return idx
	}
	if _, ok := t.snap.index_of[p]; ok {
		return -1 // listed: not ignored after all
	}
	parent := i32(0)
	if slash := strings.last_index_byte(p, '/'); slash >= 0 {
		parent = ignored_add(t, added, touched, p[:slash], true, false)
		if parent < 0 {
			return -1
		}
	}
	nodes := &t.ign.nodes
	// One allocation: the path, then its ASCII-lowercase copy.
	buf := make([]u8, 2 * len(p))
	copy(buf, p)
	for j in 0 ..< len(p) {
		buf[len(p) + j] = lower_byte(p[j])
	}
	s := string(buf)
	append(&t.ign.strs, s)
	path := s[:len(p)]
	lower := s[len(p):]
	base := strings.last_index_byte(path, '/') + 1
	idx := i32(len(nodes))
	append(nodes, Tree_Node{name = path[base:], lname = lower[base:], path = path, parent = parent, depth = nodes[parent].depth + 1, is_dir = is_dir, ignored = true, lazy = lazy})
	append(&nodes[parent].kids, idx)
	append(touched, parent)
	added[path] = idx
	return idx
}

// Adds the entries of an ignored folder, read from disk. Folders inside are lazy too;
// symbolic links are listed as files and not followed.
@(private)
ignored_read_dir :: proc(t: ^Tree, added: ^map[string]i32, touched: ^[dynamic]i32, dir: i32) {
	rel := t.ign.nodes[dir].path
	full := join_path(t.ign.root, rel)
	defer delete(full)
	infos, err := os.read_all_directory_by_path(full, context.allocator)
	defer os.file_info_slice_delete(infos, context.allocator)
	if err != nil {
		return
	}
	for info in infos {
		if info.name == ".git" {
			continue
		}
		p := strings.concatenate({rel, "/", info.name}, context.temp_allocator)
		is_dir := info.type == .Directory
		ignored_add(t, added, touched, p, is_dir, lazy = is_dir)
	}
}
