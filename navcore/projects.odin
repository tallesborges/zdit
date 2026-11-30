package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

// Recent projects: the folders zdit opened, newest first, in a small text file (one
// absolute path per line). main.odin records each normal launch and each project
// opened in a window, and picks the path; tests, self-tests, and timings set none, so
// they never read or write the user's file. Folders under the system's temporary
// folders are not recorded (test fixtures, throwaway clones).
//
// The project list (Cmd-Shift-O or Cmd-Option-N, the project button in the title bar, or "projects"
// in Cmd-P) shows two parts over the view: This Window, the projects open in this
// window (the app sets them: projects_set_window; the shown one is marked), and Recent
// Projects, the recent folders that are not open here and still exist. The last row is
// "Open Folder…". Typing filters both parts by name and path (Space is a letter).
// Enter on a project of this window shows it; on a recent one, or on Open Folder…,
// adds it to this window (and shows it). Cmd-Enter opens the selected folder (or the
// chosen one) in a new window instead. Cmd-Backspace closes a project of this window.
// The choice is left for the app (projects_take); Esc closes the list and the view is
// as it was.

RECENT_MAX :: 30

Project_Row_Kind :: enum u8 {
	Heading, // index 0: This Window, 1: Recent Projects (not selectable)
	Window, // index into Projects.window
	Recent, // index into Projects.all
	Open_Folder,
}

Project_Row :: struct {
	kind:  Project_Row_Kind,
	index: int,
}

// What the list left for the app.
Project_Action :: enum u8 {
	None,
	Open_Here, // show `folder`: a project of this window, or added to it
	Open_New_Window, // `folder` in a new window
	Choose_Here, // the folder chooser, then Open_Here
	Choose_New_Window, // the folder chooser, then Open_New_Window
	Close, // close the project `folder` of this window
}

Projects :: struct {
	open:   bool,
	path:   string, // the recent list file (owned); "" reads and writes nothing
	window: [dynamic]string, // the projects of this window (owned), in the order opened
	active: int, // the shown one, an index into `window`
	all:    [dynamic]string, // the recent folders listed when the list opened (owned)
	rows:   [dynamic]Project_Row, // what the query keeps, with headings
	query:  [dynamic]u8,
	sel:    int, // never a heading while a project or Open Folder… is listed
	scroll: int,
	action: Project_Action, // the last choice, for the app (projects_take)
	chosen: string, // its folder (owned)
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

// Whether another listed folder has the same name as `path`: then the list shows its
// path too.
project_name_shared :: proc(app: ^App, path: string) -> bool {
	ps := &app.projects
	name := project_name(path)
	n := 0
	for p in ps.window {
		n += 1 if project_name(p) == name else 0
	}
	for p in ps.all {
		n += 1 if project_name(p) == name else 0
	}
	if len(ps.window) == 0 && project_name(app.root) == name && path != app.root {
		n += 1
	}
	return n > 1
}

// The projects open in this window (the app's sessions) and the shown one. Without a
// call, the window has one project: this App's folder.
projects_set_window :: proc(app: ^App, roots: []string, active: int) {
	ps := &app.projects
	for p in ps.window {
		delete(p)
	}
	clear(&ps.window)
	for r in roots {
		append(&ps.window, strings.clone(r))
	}
	ps.active = clamp(active, 0, max(len(roots) - 1, 0))
	if ps.open {
		projects_refilter(app)
	}
}

// Whether `path` is open in this window.
@(private)
projects_in_window :: proc(app: ^App, path: string) -> bool {
	ps := &app.projects
	if len(ps.window) == 0 {
		return path == app.root
	}
	for p in ps.window {
		if p == path {
			return true
		}
	}
	return false
}

// Opens the list over the view: this window's projects, then the recent folders, read
// again from the file (another window may have added one), without those open here and
// those that are gone.
projects_open :: proc(app: ^App) {
	ps := &app.projects
	if ps.open {
		return
	}
	prefix_clear(app)
	if len(ps.window) == 0 {
		append(&ps.window, strings.clone(app.root))
		ps.active = 0
	}
	projects_reload(app)
	clear(&ps.query)
	ps.open = true
	projects_refilter(app)
}

@(private)
projects_reload :: proc(app: ^App) {
	ps := &app.projects
	for p in ps.all {
		delete(p)
	}
	clear(&ps.all)
	list := recent_read(ps.path, context.temp_allocator)
	for p in list {
		if !projects_in_window(app, p) && project_is_dir(p) {
			append(&ps.all, strings.clone(p))
		}
	}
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

// The folder of a row ("" for a heading and Open Folder…).
project_row_path :: proc(app: ^App, row: Project_Row) -> string {
	ps := &app.projects
	#partial switch row.kind {
	case .Window:
		return ps.window[row.index]
	case .Recent:
		return ps.all[row.index]
	}
	return ""
}

// Rebuilds the rows for the query: each word of it (any case) must be in the folder's
// path (home as ~). This window's projects first, then the recent ones, each part under
// its heading when it has rows; Open Folder… is always the last row. The selection goes
// to the first project that is not the shown one (with a query: the first match).
projects_refilter :: proc(app: ^App) {
	ps := &app.projects
	clear(&ps.rows)
	words := strings.fields(strings.to_lower(string(ps.query[:]), context.temp_allocator), context.temp_allocator)
	matches :: proc(path: string, words: []string) -> bool {
		hay := strings.to_lower(project_display(path), context.temp_allocator)
		for w in words {
			if !strings.contains(hay, w) {
				return false
			}
		}
		return true
	}
	for part in 0 ..< 2 {
		list := ps.window[:] if part == 0 else ps.all[:]
		heading := false
		for p, i in list {
			if !matches(p, words) {
				continue
			}
			if !heading {
				append(&ps.rows, Project_Row{.Heading, part})
				heading = true
			}
			append(&ps.rows, Project_Row{.Window if part == 0 else .Recent, i})
		}
	}
	append(&ps.rows, Project_Row{kind = .Open_Folder})
	ps.sel = -1
	for row, i in ps.rows {
		if row.kind == .Heading || (row.kind == .Window && row.index == ps.active && len(words) == 0) {
			continue
		}
		ps.sel = i
		break
	}
	if ps.sel < 0 {
		ps.sel = len(ps.rows) - 1
	}
	ps.scroll = 0
	projects_move(app, 0)
}

// Moves the selection by `delta` rows over the headings (in the direction of the move),
// and keeps it in view with its heading.
projects_move :: proc(app: ^App, delta: int) {
	ps := &app.projects
	n := len(ps.rows)
	if n == 0 {
		return
	}
	step := -1 if delta < 0 else 1
	sel := clamp(ps.sel + delta, 0, n - 1)
	for sel >= 0 && sel < n && ps.rows[sel].kind == .Heading {
		sel += step
	}
	if sel < 0 || sel >= n {
		sel = clamp(ps.sel + delta, 0, n - 1)
		for sel >= 0 && sel < n && ps.rows[sel].kind == .Heading {
			sel -= step
		}
	}
	ps.sel = clamp(sel, 0, n - 1)
	top := ps.sel
	if top > 0 && ps.rows[top - 1].kind == .Heading {
		top -= 1
	}
	if top < ps.scroll {
		ps.scroll = top
	} else if ps.sel >= ps.scroll + app.picker_rows {
		ps.scroll = ps.sel - app.picker_rows + 1
	}
}

@(private)
projects_leave :: proc(app: ^App, action: Project_Action, folder: string) {
	ps := &app.projects
	delete(ps.chosen)
	ps.chosen = strings.clone(folder)
	ps.action = action
}

// Enter (new_window: Cmd-Enter): leaves the selected row's choice for the app and
// closes the list.
projects_pick :: proc(app: ^App, new_window := false) {
	ps := &app.projects
	if !ps.open || ps.sel < 0 || ps.sel >= len(ps.rows) {
		return
	}
	row := ps.rows[ps.sel]
	switch row.kind {
	case .Heading:
		return
	case .Open_Folder:
		projects_leave(app, .Choose_New_Window if new_window else .Choose_Here, "")
	case .Window, .Recent:
		projects_leave(app, .Open_New_Window if new_window else .Open_Here, project_row_path(app, row))
	}
	projects_close(app)
}

// Cmd-Backspace: closes the selected project of this window (the app asks first when
// its shell runs, and keeps the last one). The list stays open.
projects_close_selected :: proc(app: ^App) {
	ps := &app.projects
	if !ps.open || ps.sel < 0 || ps.sel >= len(ps.rows) {
		return
	}
	row := ps.rows[ps.sel]
	if row.kind != .Window {
		set_message(app, "only a project of this window can be closed (Cmd-Backspace)")
		return
	}
	projects_leave(app, .Close, ps.window[row.index])
}

// What the last choice left for the app (the folder in temporary memory). Read once.
projects_take :: proc(app: ^App) -> (action: Project_Action, folder: string) {
	ps := &app.projects
	action = ps.action
	folder = strings.clone(ps.chosen, context.temp_allocator)
	delete(ps.chosen)
	ps.chosen = ""
	ps.action = .None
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
			projects_pick(app, false)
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
	for p in ps.window {
		delete(p)
	}
	delete(ps.window)
	delete(ps.rows)
	delete(ps.query)
	delete(ps.chosen)
}
