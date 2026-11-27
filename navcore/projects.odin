package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

// Recent projects: the folders zdit opened, newest first, in a small text file (one
// absolute path per line). main.odin records each normal launch and picks the path;
// tests, self-tests, and timings set none, so they never read or write the user's file.
// Folders under the system's temporary folders are not recorded (test fixtures,
// throwaway clones).
//
// The project list (Cmd-Option-N, the project button in the title bar, or "open a recent
// project" in Cmd-P) shows them over the view, without this window's folder and without
// folders that are gone. Typing filters by name and path (Space is a letter); the last
// row is "Open Folder…". Enter or a click leaves the choice for the app (projects_take),
// which opens it in a new window: this window, its tabs, history, and terminal stay.
// Esc closes the list; the view is as it was.

RECENT_MAX :: 30

// The row of the list that asks for a folder (the app shows the system's folder chooser).
PROJECT_OPEN_FOLDER :: -1

Projects :: struct {
	open:   bool,
	path:   string, // the recent list file (owned); "" reads and writes nothing
	all:    [dynamic]string, // the folders listed when the list opened (owned), newest first
	rows:   [dynamic]int, // indices into `all` that match the query, then PROJECT_OPEN_FOLDER
	query:  [dynamic]u8,
	sel:    int,
	scroll: int,
	// The last Enter, for the app (projects_take): a folder (owned), or the chooser.
	chosen: string,
	choose: bool,
}

// Uses `path` for the recent list ("" keeps nothing).
projects_init :: proc(app: ^App, path: string) {
	delete(app.projects.path)
	app.projects.path = strings.clone(path)
}

// The folders in the file at `path`, newest first: absolute paths, each once, at most
// RECENT_MAX. A missing or unreadable file is an empty list.
recent_read :: proc(path: string, allocator := context.allocator) -> [dynamic]string {
	list := make([dynamic]string, allocator)
	if len(path) == 0 {
		return list
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return list
	}
	outer: for line in strings.split_lines(string(data), context.temp_allocator) {
		p := strings.trim_space(line)
		if len(p) < 2 || p[0] != '/' {
			continue
		}
		p = strings.trim_right(p, "/")
		for q in list {
			if q == p {
				continue outer
			}
		}
		append(&list, strings.clone(p, allocator))
		if len(list) == RECENT_MAX {
			break
		}
	}
	return list
}

@(private = "file")
recent_write :: proc(path: string, list: []string) -> bool {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "# zdit recent projects (written by zdit), newest first\n")
	for p in list {
		strings.write_string(&b, p)
		strings.write_byte(&b, '\n')
	}
	if i := strings.last_index_byte(path, '/'); i > 0 {
		_ = os.make_directory_all(path[:i])
	}
	// Each process writes its own temporary file; the rename replaces the list at once.
	tmp := fmt.tprintf("%s.%d.tmp", path, os.get_pid())
	if os.write_entire_file(tmp, strings.to_string(b)) != nil {
		return false
	}
	if os.rename(tmp, path) != nil {
		_ = os.remove(tmp)
		return false
	}
	return true
}

@(private = "file")
recent_free :: proc(list: ^[dynamic]string) {
	for p in list {
		delete(p)
	}
	delete(list^)
}

// Whether `path` is a folder, also one this user cannot read (os.is_dir opens it).
project_is_dir :: proc(path: string) -> bool {
	st: posix.stat_t
	return posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK && posix.S_ISDIR(st.st_mode)
}

// Whether `root` is in a temporary folder of the system: not a project to remember.
recent_is_temp :: proc(root: string) -> bool {
	under :: proc(root, dir: string) -> bool {
		d := strings.trim_right(dir, "/")
		return len(d) > 0 && (root == d || (strings.has_prefix(root, d) && root[len(d)] == '/'))
	}
	for d in ([]string{"/tmp", "/private/tmp", "/var/folders", "/private/var/folders"}) {
		if under(root, d) {
			return true
		}
	}
	if tmp, err := os.temp_directory(context.temp_allocator); err == nil && under(root, tmp) {
		return true
	}
	return false
}

// Puts `root` first in the list at `path`; folders that are gone are dropped. Returns
// false when nothing was written: no file, a temporary folder, or a write error.
recent_add :: proc(path, root: string) -> bool {
	if len(path) == 0 || len(root) < 2 || root[0] != '/' || strings.index_byte(root, '\n') >= 0 || recent_is_temp(root) {
		return false
	}
	dir := strings.trim_right(root, "/")
	old := recent_read(path)
	defer recent_free(&old)
	list := make([dynamic]string, 0, RECENT_MAX, context.temp_allocator)
	append(&list, dir)
	for p in old {
		if len(list) == RECENT_MAX {
			break
		}
		if p != dir && project_is_dir(p) {
			append(&list, p)
		}
	}
	return recent_write(path, list[:])
}

// Takes `root` out of the list at `path` (a folder found gone when it was opened).
recent_forget :: proc(path, root: string) {
	if len(path) == 0 {
		return
	}
	old := recent_read(path)
	defer recent_free(&old)
	list := make([dynamic]string, 0, len(old), context.temp_allocator)
	for p in old {
		if p != root {
			append(&list, p)
		}
	}
	if len(list) != len(old) {
		_ = recent_write(path, list[:])
	}
}

// The folder's name: the last part of its path.
project_name :: proc(path: string) -> string {
	p := strings.trim_right(path, "/")
	if i := strings.last_index_byte(p, '/'); i >= 0 && i + 1 < len(p) {
		return p[i + 1:]
	}
	return p
}

// `path` with the home folder as ~ (for the list and its filter).
project_display :: proc(path: string, allocator := context.temp_allocator) -> string {
	if home, ok := os.lookup_env("HOME", context.temp_allocator); ok && len(home) > 1 {
		home = strings.trim_right(home, "/")
		if path == home {
			return "~"
		}
		if strings.has_prefix(path, home) && len(path) > len(home) && path[len(home)] == '/' {
			return strings.concatenate({"~", path[len(home):]}, allocator)
		}
	}
	return strings.clone(path, allocator)
}

// Whether another listed folder, or this window's, has the same name as all[i]: then
// the list shows its path too.
project_name_shared :: proc(app: ^App, i: int) -> bool {
	ps := &app.projects
	name := project_name(ps.all[i])
	if project_name(app.root) == name {
		return true
	}
	for p, j in ps.all {
		if j != i && project_name(p) == name {
			return true
		}
	}
	return false
}

// Opens the list over the view: the recent folders, read again from the file (another
// window may have added one), without this window's folder and those that are gone.
projects_open :: proc(app: ^App) {
	ps := &app.projects
	if ps.open {
		return
	}
	prefix_clear(app)
	for p in ps.all {
		delete(p)
	}
	clear(&ps.all)
	list := recent_read(ps.path, context.temp_allocator)
	for p in list {
		if p != app.root && project_is_dir(p) {
			append(&ps.all, strings.clone(p))
		}
	}
	clear(&ps.query)
	ps.open = true
	projects_refilter(app)
}

projects_close :: proc(app: ^App) {
	app.projects.open = false
}

projects_toggle :: proc(app: ^App) {
	if app.projects.open {
		projects_close(app)
	} else {
		projects_open(app)
	}
}

// Rebuilds the rows for the query: each word of it (any case) must be in the folder's
// path (home as ~). Newest first; "Open Folder…" is always the last row.
projects_refilter :: proc(app: ^App) {
	ps := &app.projects
	clear(&ps.rows)
	words := strings.fields(strings.to_lower(string(ps.query[:]), context.temp_allocator), context.temp_allocator)
	for p, i in ps.all {
		hay := strings.to_lower(project_display(p), context.temp_allocator)
		ok := true
		for w in words {
			ok = ok && strings.contains(hay, w)
		}
		if ok {
			append(&ps.rows, i)
		}
	}
	append(&ps.rows, PROJECT_OPEN_FOLDER)
	ps.sel = 0
	ps.scroll = 0
}

projects_move :: proc(app: ^App, delta: int) {
	ps := &app.projects
	ps.sel = clamp(ps.sel + delta, 0, len(ps.rows) - 1)
	if ps.sel < ps.scroll {
		ps.scroll = ps.sel
	} else if ps.sel >= ps.scroll + app.picker_rows {
		ps.scroll = ps.sel - app.picker_rows + 1
	}
}

// Enter: leaves the selected row for the app and closes the list.
projects_pick :: proc(app: ^App) {
	ps := &app.projects
	if ps.sel < 0 || ps.sel >= len(ps.rows) {
		return
	}
	delete(ps.chosen)
	ps.chosen = ""
	ps.choose = false
	if row := ps.rows[ps.sel]; row == PROJECT_OPEN_FOLDER {
		ps.choose = true
	} else {
		ps.chosen = strings.clone(ps.all[row])
	}
	projects_close(app)
}

// What the last Enter left for the app: a folder to open (temporary memory), or the
// folder chooser. Read once.
projects_take :: proc(app: ^App) -> (folder: string, choose: bool) {
	ps := &app.projects
	folder = strings.clone(ps.chosen, context.temp_allocator)
	choose = ps.choose
	delete(ps.chosen)
	ps.chosen = ""
	ps.choose = false
	return
}

@(private)
projects_event :: proc(app: ^App, ev: Event) {
	ps := &app.projects
	switch e in ev {
	case rune:
		if e >= 32 && e != 0x7f {
			buf, n := utf8.encode_rune(e)
			append(&ps.query, ..buf[:n])
			projects_refilter(app)
		}
	case Key:
		#partial switch e {
		case .Escape:
			projects_close(app)
		case .Enter:
			projects_pick(app)
		case .Backspace:
			if len(ps.query) > 0 {
				pop_rune(&ps.query)
				projects_refilter(app)
			}
		case .Up, .Ctrl_P:
			projects_move(app, -1)
		case .Down, .Ctrl_N:
			projects_move(app, 1)
		case .Page_Up:
			projects_move(app, -app.picker_rows)
		case .Page_Down:
			projects_move(app, app.picker_rows)
		}
	}
}

@(private)
projects_destroy :: proc(ps: ^Projects) {
	delete(ps.path)
	for p in ps.all {
		delete(p)
	}
	delete(ps.all)
	delete(ps.rows)
	delete(ps.query)
	delete(ps.chosen)
}
