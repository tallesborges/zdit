package navcore

import "base:runtime"
import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"

// Pull request diffs read from Git objects only: one changed file of a pull request,
// from the merge base of its pinned base and head commits to the pinned head. Never the
// index, the working tree, or unsaved edits; nothing here changes Git state or fetches.
//
// pr_diff_files lists the changed files (with the old path of a rename). pr_diff_load
// reads one file's two sides, its hunks, and its patch (`git diff -U3`: what the GitHub
// service's pr_anchor_check takes); pr_diff_open shows it in the diff view (reading it on
// a worker). diff_view_side_line gives a row's real line on a side, for an inline comment.
// commit_diff_load reads one file of a commit the same way (objects_diff_read): from its
// first parent (nothing for a root commit) to the commit, for History (history.odin).
//
// Inputs come from GitHub, so they are checked before Git sees them: commits are full
// object ids (no names, no options), paths are plain relative paths, and paths reach Git
// only after `--` as literal pathspecs. A commit or blob that is not in the repository is
// an error that says to fetch; lazy fetches of a partial clone are off.

Pr_Diff_Status :: enum u8 {
	Modified,
	Added,
	Deleted,
	Renamed,
	Type_Changed, // a file became a link or the reverse
}

// One changed file. old_path is the path at the merge base of a rename; else "".
Pr_Diff_File :: struct {
	status:   Pr_Diff_Status,
	path:     string,
	old_path: string,
}

// One file of a pull request: `base` and `head` are the pinned commits (full object ids);
// `path` the file's path at the head (deleted: its last path); `old_path` the path at
// the merge base of a rename (from pr_diff_files), else "".
Pr_Diff_Request :: struct {
	base, head: string,
	path:       string,
	old_path:   string,
}

// What a pull request diff adds to its Diff_Data. Strings owned (heap).
Pr_Diff :: struct {
	merge_base: string,
	head:       string,
	status:     Pr_Diff_Status,
	patch:      string, // the file's diff with 3 lines of context (pr_anchor_check's `patch`)
	local_path: string, // the head file in the opened folder (relative to it); "": the head is not checked out here
	local_same: bool, // that file has the head's bytes
}

// The sides of a diff: Old is GitHub's LEFT (the merge base), New its RIGHT (the head).
Diff_Side :: enum u8 {
	Old,
	New,
}

@(private = "file")
PR_PATCH_ARGS :: []string{"-p", "-U3", "--inter-hunk-context=0", "--diff-algorithm=myers", "--indent-heuristic", "--no-color", "--no-ext-diff", "--no-textconv", "--src-prefix=a/", "--dst-prefix=b/", "--full-index"}

// A full commit id: 40 (SHA-1) or 64 (SHA-256) lowercase hex digits.
pr_oid_ok :: proc(s: string) -> bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// A path inside a tree: relative, no empty, ".", "..", or ".git" part, no NUL.
pr_path_ok :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > 4096 || strings.index_byte(s, 0) >= 0 {
		return false
	}
	rest := s
	for part in strings.split_iterator(&rest, "/") {
		if len(part) == 0 || part == "." || part == ".." || strings.equal_fold(part, ".git") {
			return false
		}
	}
	return true
}

@(private = "file")
pr_request_error :: proc(req: Pr_Diff_Request) -> string {
	switch {
	case !pr_oid_ok(req.base) || !pr_oid_ok(req.head):
		return "The pull request's commits are not full commit ids."
	case !pr_path_ok(req.path) || len(req.old_path) > 0 && !pr_path_ok(req.old_path):
		return "The file path is not a plain path inside the repository."
	}
	return ""
}

// Runs git read-only in `root`; stdout (heap) when it exits 0.
@(private = "file")
pr_git :: proc(root: string, args: ..string) -> (out: []u8, ok: bool) {
	cmd := make([dynamic]string, context.temp_allocator)
	append(&cmd, "git", "--no-optional-locks", "--literal-pathspecs", "-c", "protocol.allow=never", "-c", "core.quotepath=off")
	append(&cmd, ..args)
	env, _ := os.environ(context.temp_allocator)
	envs := make([dynamic]string, context.temp_allocator)
	append(&envs, ..env)
	append(&envs, "GIT_NO_LAZY_FETCH=1", "GIT_TERMINAL_PROMPT=0")
	state, stdout, stderr, err := process_exec({working_dir = root, command = cmd[:], env = envs[:]}, runtime.heap_allocator())
	delete(stderr, runtime.heap_allocator())
	if err != nil || !state.exited || state.exit_code != 0 {
		delete(stdout, runtime.heap_allocator())
		return nil, false
	}
	return stdout, true
}

// The merge base of two pinned commits; err (static) says which one is missing.
@(private = "file")
pr_merge_base :: proc(root, base, head: string) -> (mb: string, err: string) {
	for oid, i in ([]string{base, head}) {
		out, ok := pr_git(root, "cat-file", "-t", oid)
		is_commit := ok && strings.trim_space(string(out)) == "commit"
		delete(out, runtime.heap_allocator())
		if !is_commit {
			if i == 0 {
				return "", "The pull request's base commit is not in this repository: fetch it first."
			}
			return "", "The pull request's head commit is not in this repository: fetch it first."
		}
	}
	out, ok := pr_git(root, "merge-base", base, head)
	defer delete(out, runtime.heap_allocator())
	id := strings.trim_space(string(out))
	if !ok || !pr_oid_ok(id) {
		return "", "The base and head commits have no merge base here (a shallow clone? fetch more history)."
	}
	return strings.clone(id, runtime.heap_allocator()), ""
}

@(private = "file")
Raw_Entry :: struct {
	old_mode, new_mode: string,
	old_oid, new_oid:   string,
	status:             u8,
	src, dst:           string,
}

// Entries of `git diff-tree -r -z --raw` output (slices of `text`).
@(private = "file")
parse_raw :: proc(text: string, allocator := context.temp_allocator) -> (entries: [dynamic]Raw_Entry, ok: bool) {
	entries = make([dynamic]Raw_Entry, allocator)
	parts := strings.split(text, "\x00", context.temp_allocator)
	for i := 0; i < len(parts); {
		meta := parts[i]
		if len(meta) == 0 {
			i += 1
			continue
		}
		f := strings.fields(meta[1:] if meta[0] == ':' else "", context.temp_allocator)
		if len(f) != 5 || len(f[4]) == 0 || i + 1 >= len(parts) {
			return entries, false
		}
		e := Raw_Entry{old_mode = f[0], new_mode = f[1], old_oid = f[2], new_oid = f[3], status = f[4][0], src = parts[i + 1], dst = parts[i + 1]}
		i += 2
		if e.status == 'R' || e.status == 'C' {
			if i >= len(parts) {
				return entries, false
			}
			e.dst = parts[i]
			i += 1
		}
		append(&entries, e)
	}
	return entries, true
}

// The changed files of a pull request (merge base of base and head → head), with rename
// detection. Strings in `allocator`; err is static text.
pr_diff_files :: proc(root, base, head: string, allocator := context.allocator) -> (files: [dynamic]Pr_Diff_File, merge_base: string, err: string) {
	files = make([dynamic]Pr_Diff_File, allocator)
	if !pr_oid_ok(base) || !pr_oid_ok(head) {
		return files, "", "The pull request's commits are not full commit ids."
	}
	mb, merr := pr_merge_base(root, base, head)
	if len(merr) > 0 {
		return files, "", merr
	}
	defer delete(mb, runtime.heap_allocator())
	out, ok := pr_git(root, "diff-tree", "-r", "-z", "--raw", "-M", "--no-ext-diff", mb, head)
	defer delete(out, runtime.heap_allocator())
	entries, pok := parse_raw(string(out))
	if !ok || !pok {
		return files, "", "git diff-tree failed."
	}
	for e in entries {
		f := Pr_Diff_File{path = strings.clone(e.dst, allocator)}
		switch e.status {
		case 'A':
			f.status = .Added
		case 'D':
			f.status = .Deleted
		case 'R':
			f.status = .Renamed
			f.old_path = strings.clone(e.src, allocator)
		case 'T':
			f.status = .Type_Changed
		case:
			f.status = .Modified
		}
		append(&files, f)
	}
	return files, strings.clone(mb, allocator), ""
}

// Reads one changed file of a pull request: both sides from Git objects (the merge base
// and the head), the hunks, and the patch. Blocks on Git: call it on a worker thread.
// The result (heap) always has `pr`; `error` says what went wrong.
pr_diff_load :: proc(root: string, req: Pr_Diff_Request) -> (data: Diff_Data) {
	context.allocator = runtime.heap_allocator()
	info := new(Pr_Diff)
	info.head = strings.clone(req.head)
	fail :: proc(info: ^Pr_Diff, msg: string) -> Diff_Data {
		return {pr = info, error = msg}
	}
	if msg := pr_request_error(req); len(msg) > 0 {
		return fail(info, msg)
	}
	mb, merr := pr_merge_base(root, req.base, req.head)
	if len(merr) > 0 {
		return fail(info, merr)
	}
	info.merge_base = mb
	data = objects_diff_read(root, mb, req.head, req.path, req.old_path, false, info)
	if len(data.error) == 0 {
		pr_diff_local(root, info, req.path, data.new.text)
	}
	return
}

// One file of a commit: `commit` and its `parent` (the first parent of a merge; "" for
// a root commit, compared with nothing) are full object ids; `path` the file's path in
// the commit (deleted: in the parent), `old_path` its path in the parent of a rename,
// else "". Paths are relative to the opened folder (History lists them so).
Commit_Diff_Request :: struct {
	parent, commit: string,
	path:           string,
	old_path:       string,
}

// Reads one changed file of a commit from Git objects: the parent's and the commit's
// sides, the hunks, and the status (data.pr). Never the index or the working tree.
// Blocks on Git: call it on a worker thread. The result (heap) always has `pr`.
commit_diff_load :: proc(root: string, req: Commit_Diff_Request) -> (data: Diff_Data) {
	context.allocator = runtime.heap_allocator()
	info := new(Pr_Diff)
	info.head = strings.clone(req.commit)
	info.merge_base = strings.clone(req.parent)
	switch {
	case !pr_oid_ok(req.commit) || len(req.parent) > 0 && !pr_oid_ok(req.parent):
		return {pr = info, error = "The commit is not a full commit id."}
	case !pr_path_ok(req.path) || len(req.old_path) > 0 && !pr_path_ok(req.old_path):
		return {pr = info, error = "The file path is not a plain path inside the repository."}
	}
	return objects_diff_read(root, req.parent, req.commit, req.path, req.old_path, true, info)
}

// Reads one file's change from commit `from` to commit `to`, from Git objects only.
// from "": `to` is a root commit, compared with nothing. relative: the paths are
// relative to the opened folder (git's --relative), else to the repository's top.
// Sets info.status and info.patch; `pr` of the result is info.
@(private = "file")
objects_diff_read :: proc(root, from, to, path, old_path_in: string, relative: bool, info: ^Pr_Diff) -> (data: Diff_Data) {
	context.allocator = runtime.heap_allocator()
	fail :: proc(info: ^Pr_Diff, msg: string) -> Diff_Data {
		return {pr = info, error = msg}
	}
	pr := !relative // the messages: a pull request's, else a commit's
	old_path := old_path_in if len(old_path_in) > 0 else path
	paths := []string{old_path, path} if len(old_path_in) > 0 else []string{path}
	// The two commits, or the root commit alone (--root: compared with the empty tree).
	trees := []string{from, to} if len(from) > 0 else []string{"--root", to}

	args := make([dynamic]string, context.temp_allocator)
	append(&args, "diff-tree", "-r", "-z", "--raw", "-M", "--no-commit-id")
	if relative {
		append(&args, "--relative")
	}
	append(&args, ..trees)
	append(&args, "--")
	append(&args, ..paths)
	raw, rok := pr_git(root, ..args[:])
	defer delete(raw)
	entries, pok := parse_raw(string(raw))
	if !rok || !pok {
		return fail(info, "git diff-tree failed.")
	}
	entry: Raw_Entry
	found := false
	for e in entries {
		if e.dst == path && (e.status != 'R' || e.src == old_path) {
			entry, found = e, true
		}
	}
	switch {
	case !found:
		return fail(info, "The file is not changed between the merge base and the head." if pr else "The file is not changed in this commit.")
	case len(old_path_in) > 0 && entry.status != 'R':
		return fail(info, "Git does not find this rename between the merge base and the head." if pr else "Git does not find this rename in this commit.")
	case entry.old_mode == "160000" || entry.new_mode == "160000":
		return fail(info, "A submodule: no text to compare.")
	}
	switch entry.status {
	case 'A':
		info.status = .Added
	case 'D':
		info.status = .Deleted
	case 'R':
		info.status = .Renamed
	case 'T':
		info.status = .Type_Changed
	case:
		info.status = .Modified
	}

	// The two sides: an added file has no old blob, a deleted one no new blob.
	texts: [2][]u8
	for oid, i in ([]string{entry.old_oid, entry.new_oid}) {
		if strings.trim_left(oid, "0") == "" {
			continue
		}
		out, ok := pr_git(root, "cat-file", "blob", oid)
		if !ok {
			delete(texts[0])
			return fail(info, "Git does not have this file's content here (a partial clone?): fetch it first.")
		}
		texts[i] = out
	}
	if len(texts[0]) > MAX_DIFF_SIDE || len(texts[1]) > MAX_DIFF_SIDE {
		delete(texts[0])
		delete(texts[1])
		return fail(info, "The file is too large to compare here.")
	}

	clear(&args)
	append(&args, "diff-tree", "-r", "-M", "--no-commit-id")
	if relative {
		append(&args, "--relative")
	}
	append(&args, ..PR_PATCH_ARGS)
	append(&args, ..trees)
	append(&args, "--")
	append(&args, ..paths)
	patch, dok := pr_git(root, ..args[:])
	hunks, binary, hok := pr_patch_changes(string(patch))
	if !dok || !hok {
		delete(patch)
		delete(hunks)
		delete(texts[0])
		delete(texts[1])
		return fail(info, "git diff failed.")
	}
	info.patch = string(patch)

	data = diff_data_prepare(old_path, texts[0], path, texts[1], hunks)
	data.binary ||= binary
	data.pr = info
	return
}

// Whether the opened folder has the head checked out, and where the file is in it.
@(private = "file")
pr_diff_local :: proc(root: string, info: ^Pr_Diff, path: string, head_text: []u8) {
	if info.status == .Deleted {
		return
	}
	out, ok := pr_git(root, "rev-parse", "--show-prefix", "HEAD")
	defer delete(out)
	if !ok {
		return
	}
	lines := strings.split_lines(string(out), context.temp_allocator)
	if len(lines) < 2 || lines[1] != info.head || !strings.has_prefix(path, lines[0]) {
		return
	}
	rel := path[len(lines[0]):]
	full := join_path(root, rel)
	defer delete(full)
	disk, err := os.read_entire_file(full, context.allocator)
	if err != nil {
		return
	}
	defer delete(disk)
	info.local_path = strings.clone(rel)
	info.local_same = bytes.equal(disk, head_text)
}

// The changes of a patch with context, as zero-context hunks (diff_align's), from the
// added and removed lines of its hunks. binary: Git found a binary file. ok is false for
// a combined diff or a hunk whose lines do not match its header.
pr_patch_changes :: proc(patch: string, allocator := context.allocator) -> (hunks: [dynamic]Diff_Hunk, binary: bool, ok: bool) {
	hunks = make([dynamic]Diff_Hunk, allocator)
	old_left, new_left := 0, 0 // lines of the current hunk still to come
	old_at, new_at := 0, 0 // 1-based lines the next body line has
	run: Diff_Hunk // a change being read: starts and counts as read
	in_run := false
	close_run :: proc(hunks: ^[dynamic]Diff_Hunk, run: Diff_Hunk, in_run: ^bool) {
		if !in_run^ {
			return
		}
		h := run
		if h.old_count == 0 {
			h.old_start -= 1 // no old lines: after the line before
		}
		if h.new_count == 0 {
			h.new_start -= 1
		}
		append(hunks, h)
		in_run^ = false
	}
	rest := patch
	for line in strings.split_lines_iterator(&rest) {
		if old_left > 0 || new_left > 0 {
			if len(line) == 0 {
				return hunks, false, false
			}
			switch line[0] {
			case ' ':
				close_run(&hunks, run, &in_run)
				old_at += 1
				new_at += 1
				old_left -= 1
				new_left -= 1
			case '-':
				if in_run && run.new_count > 0 {
					close_run(&hunks, run, &in_run)
				}
				if !in_run {
					run, in_run = {old_start = old_at, new_start = new_at}, true
				}
				run.old_count += 1
				old_at += 1
				old_left -= 1
			case '+':
				if !in_run {
					run, in_run = {old_start = old_at, new_start = new_at}, true
				}
				run.new_count += 1
				new_at += 1
				new_left -= 1
			case '\\':
			case:
				return hunks, false, false
			}
			if old_left < 0 || new_left < 0 {
				return hunks, false, false
			}
			continue
		}
		if len(line) > 0 && line[0] == '\\' {
			continue // "\ No newline at end of file" after a hunk's last line
		}
		close_run(&hunks, run, &in_run)
		switch {
		case strings.has_prefix(line, "@@@"):
			return hunks, false, false
		case strings.has_prefix(line, "@@ "):
			os_, oc, ns, nc, _, hok := parse_hunk_header(line)
			if !hok {
				return hunks, false, false
			}
			old_left, new_left = oc, nc
			old_at = os_ if oc > 0 else os_ + 1
			new_at = ns if nc > 0 else ns + 1
		case strings.has_prefix(line, "Binary files "), strings.has_prefix(line, "GIT binary patch"):
			binary = true
		}
	}
	close_run(&hunks, run, &in_run)
	return hunks, binary, old_left == 0 && new_left == 0
}

// ---------------------------------------------------------------- views

// Shows one changed file of a pull request in the diff view, reading it on a worker (a
// result for an older read is dropped). The same request shows the same view again and
// reads it again. Returns nil, with a message, when the request is not valid.
pr_diff_open :: proc(app: ^App, req: Pr_Diff_Request) -> ^Diff_View {
	if msg := pr_request_error(req); len(msg) > 0 {
		set_message(app, "%s", msg)
		return nil
	}
	src := Diff_Source{path = req.path, old_path = req.old_path, pr = true, base = req.base, head = req.head}
	if src.old_path == src.path {
		src.old_path = ""
	}
	key := diff_view_key(src)
	defer delete(key)
	v, found := app.diff.views[key]
	if !found {
		v = diff_view_new(app, key, fmt.tprintf("%s @%s", req.path, req.head[:7]), fmt.tprintf("pull request: merge base → head %s", req.head[:7]), src)
	}
	v.has_want = false
	diff_view_read(app, v)
	diff_view_show_doc(app, v)
	if !v.loaded {
		set_message(app, "%s: reading the pull request diff…", req.path)
	}
	return v
}

// The side a row's reader line shows: Old for a removed line, else New.
diff_row_side :: proc(row: Diff_Row) -> Diff_Side {
	return .Old if row.kind == .Removed else .New
}

// The real line (1-based) on `side` of the view's reader line `line`: a pull request
// comment's `line` (side Old: LEFT, New: RIGHT; GitHub's pr_anchor_check says whether the
// PR diff takes a comment there). ok is false when the row has no line on that side
// (a title, a note, hidden lines, an added line's Old side, a removed line's New side).
diff_view_side_line :: proc(v: ^Diff_View, line: int, side: Diff_Side) -> (n: int, ok: bool) {
	row := diff_row_at(v, line)
	#partial switch row.kind {
	case .Context, .Removed, .Added, .Changed:
		l := row.old_line if side == .Old else row.new_line
		if l >= 0 {
			return l + 1, true
		}
	}
	return 0, false
}

// Enter on a code row of a pull request diff: the head's file in the opened folder at
// the row's head line (a removed line: where it was). Only when the head is checked out
// here; never for a file the pull request deletes.
@(private)
pr_diff_open_file :: proc(app: ^App, v: ^Diff_View, line: int) {
	info := v.data.pr
	switch {
	case !v.loaded || info == nil:
		set_message(app, "reading the pull request diff…")
		return
	case info.status == .Deleted:
		set_message(app, "%s: deleted by the pull request; no head file to open", v.src.path)
		return
	case len(info.local_path) == 0:
		set_message(app, "%s: the pull request head %s is not checked out here", v.src.path, v.src.head[:7])
		return
	}
	target, removed := diff_new_target(v, line)
	if !open_path(app, info.local_path) {
		return
	}
	d := app.doc
	app.view.cursor = first_non_blank(d, clamp(target, 0, line_count(d) - 1))
	app.view.want_col = visual_col(d, app.view.cursor)
	ensure_visible(app, true)
	app.mode = .Normal
	note := ""
	switch {
	case !info.local_same:
		note = " (near: the file here differs from the pull request head)"
	case removed:
		note = " (a removed line: where it was)"
	}
	set_message(app, "%s:%d%s", info.local_path, target + 1, note)
}
