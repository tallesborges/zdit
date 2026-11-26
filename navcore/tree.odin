package navcore

import "core:slice"
import "core:strings"

// A folder tree over a file list snapshot. The nodes are built once per snapshot on
// the file list thread (tree_nodes_build); the Tree keeps only view state.
// Directories appear only when they contain listed files, so empty ones are not shown.
Tree_Node :: struct {
	name:   string, // last path component
	lname:  string, // `name` in ASCII lowercase, for sorting
	path:   string, // repo-relative path; for a directory, its prefix without the trailing '/'
	parent: i32,
	depth:  i32, // 0 for top-level entries
	is_dir: bool,
	kids:   [dynamic]i32,
	ignored: bool, // a Git-ignored path, shown only with Tree.ign.shown (ignored.odin)
	lazy:    bool, // an ignored folder whose entries are read from disk when expanded
}

Tree :: struct {
	snap:     ^Snapshot,
	nodes:    []Tree_Node, // snap.nodes; nodes[0] is the root folder
	expanded: map[string]bool, // by directory path (owned keys); survives snapshot changes
	rows:     [dynamic]i32, // visible nodes, top to bottom
	sel:      int, // index into rows
	scroll:   int,
	ign:      Ignored_View, // ignored paths, when shown (ignored.odin)
	q:        Tree_Query, // `/` filter or `f` find (tree_query.odin)
}

tree_destroy :: proc(t: ^Tree) {
	for k in t.expanded {
		delete(k)
	}
	delete(t.expanded)
	delete(t.rows)
	tree_query_free(&t.q)
	ignored_destroy(t)
}

@(private)
Chain_Dir :: struct {
	path: string,
	idx:  i32,
}

// Sibling order: folders first, then files; names compare case-insensitively.
@(private)
Sort_Item :: struct {
	is_dir:      bool,
	lname, name: string,
	idx:         i32,
}

@(private)
sort_item_less :: proc(a, b: Sort_Item) -> bool {
	if a.is_dir != b.is_dir {
		return a.is_dir
	}
	if a.lname != b.lname {
		return a.lname < b.lname
	}
	return a.name < b.name
}

// Shows `snap` in the tree, keeping expanded folders and the selected path.
tree_build :: proc(t: ^Tree, snap: ^Snapshot) {
	// A copy: ignored nodes own their paths, and the merge frees them.
	selected := strings.clone(tree_selected_path(t), context.temp_allocator)
	t.snap = snap
	ignored_merge(t)
	tree_refresh(t)
	if len(selected) > 0 {
		tree_select_path(t, selected)
	}
}

// Builds the folder nodes of a snapshot. Called from snapshot_make.
tree_nodes_build :: proc(snap: ^Snapshot) {
	nodes := &snap.nodes
	reserve(nodes, len(snap.paths) + len(snap.paths) / 2 + 1)
	append(nodes, Tree_Node{parent = -1, depth = -1, is_dir = true})
	// Folders of the previous path. Git lists paths sorted, so most folders are reused
	// from here without a map lookup.
	chain: [dynamic]Chain_Dir
	defer delete(chain)
	for p, pi in snap.paths {
		lp := snap.lower[pi]
		parent := i32(0)
		start := 0
		level := 0
		for {
			i := strings.index_byte(p[start:], '/')
			if i < 0 {
				break
			}
			dir := p[:start + i]
			if level < len(chain) && chain[level].path == dir {
				parent = chain[level].idx
				start += i + 1
				level += 1
				continue
			}
			resize(&chain, level)
			idx, ok := snap.dirs[dir]
			if !ok {
				idx = i32(len(nodes))
				append(nodes, Tree_Node{name = p[start:start + i], lname = lp[start:start + i], path = dir, parent = parent, depth = nodes[parent].depth + 1, is_dir = true})
				append(&nodes[parent].kids, idx)
				snap.dirs[dir] = idx
			}
			append(&chain, Chain_Dir{dir, idx})
			parent = idx
			start += i + 1
			level += 1
		}
		idx := i32(len(nodes))
		append(nodes, Tree_Node{name = p[start:], lname = lp[start:], path = p, parent = parent, depth = nodes[parent].depth + 1})
		append(&nodes[parent].kids, idx)
	}
	items: [dynamic]Sort_Item
	defer delete(items)
	for &n in nodes {
		if len(n.kids) < 2 {
			continue
		}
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
}

// Recomputes the visible rows after expanding or collapsing a folder, or for a filter.
tree_refresh :: proc(t: ^Tree) {
	clear(&t.rows)
	if len(t.nodes) > 0 && tree_filtering(t) {
		tree_add_filtered(t)
	} else if len(t.nodes) > 0 {
		tree_add_rows(t, 0)
	}
	t.sel = clamp(t.sel, 0, max(len(t.rows) - 1, 0))
}

@(private)
tree_add_rows :: proc(t: ^Tree, idx: i32) {
	for k in t.nodes[idx].kids {
		append(&t.rows, k)
		n := &t.nodes[k]
		if n.is_dir && t.expanded[n.path] {
			tree_add_rows(t, k)
		}
	}
}

tree_selected :: proc(t: ^Tree) -> ^Tree_Node {
	if t.sel < 0 || t.sel >= len(t.rows) {
		return nil
	}
	return &t.nodes[t.rows[t.sel]]
}

@(private)
tree_selected_path :: proc(t: ^Tree) -> string {
	if n := tree_selected(t); n != nil {
		return n.path
	}
	return ""
}

tree_move :: proc(t: ^Tree, delta: int, visible_rows: int) {
	if len(t.rows) == 0 {
		return
	}
	t.sel = clamp(t.sel + delta, 0, len(t.rows) - 1)
	tree_scroll_to_sel(t, visible_rows)
}

tree_scroll_to_sel :: proc(t: ^Tree, visible_rows: int) {
	rows := max(visible_rows, 1)
	if t.sel < t.scroll {
		t.scroll = t.sel
	} else if t.sel >= t.scroll + rows {
		t.scroll = t.sel - rows + 1
	}
	t.scroll = clamp(t.scroll, 0, max(len(t.rows) - rows, 0))
}

tree_set_expanded :: proc(t: ^Tree, n: ^Tree_Node, expanded: bool) {
	if !n.is_dir {
		return
	}
	if expanded && n.lazy {
		// Read the folder from disk (again): rebuild with it expanded.
		tree_expand(t, n.path)
		tree_build(t, t.snap)
		return
	}
	if expanded {
		tree_expand(t, n.path)
	} else if n.path in t.expanded {
		key, _ := delete_key(&t.expanded, n.path)
		delete(key)
	}
	tree_refresh(t)
}

// Marks a folder as expanded. The key is copied, because snapshots (which own node
// paths) are replaced when the file list is refreshed.
@(private)
tree_expand :: proc(t: ^Tree, path: string) {
	if path not_in t.expanded {
		t.expanded[strings.clone(path)] = true
	}
}

@(private)
tree_select_path :: proc(t: ^Tree, path: string) -> bool {
	for r, i in t.rows {
		if t.nodes[r].path == path {
			t.sel = i
			return true
		}
	}
	return false
}

// Expands the folders above `path` and selects it. Returns false when it is not listed.
tree_reveal :: proc(t: ^Tree, path: string, visible_rows: int) -> bool {
	if t.snap == nil {
		return false
	}
	if _, ok := t.snap.index_of[path]; !ok {
		return false
	}
	start := 0
	for {
		i := strings.index_byte(path[start:], '/')
		if i < 0 {
			break
		}
		if idx, ok := t.snap.dirs[path[:start + i]]; ok {
			tree_expand(t, t.nodes[idx].path)
		}
		start += i + 1
	}
	tree_refresh(t)
	ok := tree_select_path(t, path)
	if ok {
		// Keep a few rows of context above the revealed entry.
		t.scroll = max(0, t.sel - max(visible_rows, 1) / 3)
		tree_scroll_to_sel(t, visible_rows)
	}
	return ok
}
