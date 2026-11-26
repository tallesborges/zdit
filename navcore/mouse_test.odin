package navcore

import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
put :: proc(dir, rel, data: string) {
	full := join_path(dir, rel)
	defer delete(full)
	if i := strings.last_index_byte(full, '/'); i > 0 {
		_ = os.make_directory_all(full[:i])
	}
	_ = os.write_entire_file(full, data)
}

@(private = "file")
sh :: proc(dir: string, cmd: ..string) -> bool {
	state, out, errout, err := os.process_exec({working_dir = dir, command = cmd}, context.allocator)
	delete(out)
	delete(errout)
	return err == nil && state.exit_code == 0
}

@(private = "file")
tick_until :: proc(app: ^App, cond: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for !cond(app) {
		app_tick(app)
		time.sleep(time.Millisecond)
		if time.duration_seconds(time.tick_since(start)) > 5 {
			return false
		}
	}
	return true
}

@(private = "file")
rows_text :: proc(tr: ^Tree) -> string {
	b := strings.builder_make(context.temp_allocator)
	for r, i in tr.rows {
		if i > 0 {
			strings.write_byte(&b, ' ')
		}
		n := &tr.nodes[r]
		if n.ignored {
			strings.write_byte(&b, '~')
		}
		strings.write_string(&b, n.name)
	}
	return strings.to_string(b)
}

@(private = "file")
row_of :: proc(tr: ^Tree, path: string) -> int {
	for r, i in tr.rows {
		if tr.nodes[r].path == path {
			return i
		}
	}
	return -1
}

// Ignored paths: hidden by default, shown dimmed on request (folders read only when
// expanded), never in the file list; tracked dotfiles are ordinary entries; .git is hidden.
@(test)
test_ignored_tree :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-ign-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	put(dir, ".gitignore", "target/\n*.log\n.env\nthird_party/\n")
	put(dir, ".config/tool.toml", "x\n")
	put(dir, "src/main.rs", "fn main() {}\n")
	put(dir, "target/debug/app", "bin\n")
	put(dir, "target/debug/deps/a.d", "d\n")
	put(dir, "third_party/ts/lib.c", "c\n")
	put(dir, "logs/run.log", "l\n")
	put(dir, "src/trace.log", "l\n")
	put(dir, ".env", "SECRET=1\n")
	put(dir, "notes.md", "untracked, not ignored\n")
	testing.expect(t, sh(dir, "git", "init", "-q"))
	testing.expect(t, sh(dir, "git", "add", ".gitignore", ".config", "src/main.rs"))

	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	app.tree_rows = 30
	set_viewport(&app, 30, 80, 10)
	testing.expect(t, tick_until(&app, proc(a: ^App) -> bool {return a.files_done}))
	listed := len(app.snap.paths)
	testing.expect_value(t, listed, 4) // .gitignore, .config/tool.toml, src/main.rs, notes.md
	testing.expect_value(t, rows_text(&app.tree), ".config src .gitignore notes.md")

	send_rune :: proc(app: ^App, r: rune) {handle_event(app, r)}
	send_rune(&app, 'I')
	testing.expect(t, app.tree.ign.shown)
	testing.expect(t, tick_until(&app, proc(a: ^App) -> bool {return a.tree.ign.job == nil && len(a.tree.ign.list) > 0}))
	testing.expect_value(t, rows_text(&app.tree), ".config ~logs src ~target ~third_party ~.env .gitignore notes.md")
	// The file list, the picker, and so project search are unchanged.
	testing.expect_value(t, len(app.snap.paths), listed)
	_, has_env := app.snap.index_of[".env"]
	testing.expect(t, !has_env)
	handle_event(&app, Key.Ctrl_P)
	for r in "env" {
		handle_event(&app, r)
	}
	testing.expect_value(t, len(app.picker.matches), 0)
	handle_event(&app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)

	// An ignored folder has no entries until it is expanded; then one level is read.
	target := row_of(&app.tree, "target")
	testing.expect(t, target >= 0)
	testing.expect_value(t, len(app.tree.nodes[app.tree.rows[target]].kids), 0)
	tree_click(&app, target)
	testing.expect_value(t, rows_text(&app.tree), ".config ~logs src ~target ~debug ~third_party ~.env .gitignore notes.md")
	testing.expect_value(t, tree_selected(&app.tree).path, "target")
	tree_click(&app, row_of(&app.tree, "target/debug"))
	testing.expect_value(t, rows_text(&app.tree), ".config ~logs src ~target ~debug ~deps ~app ~third_party ~.env .gitignore notes.md")
	// An ignored file inside a listed folder.
	tree_click(&app, row_of(&app.tree, "src"))
	testing.expect(t, row_of(&app.tree, "src/trace.log") >= 0)
	testing.expect(t, !app.tree.nodes[app.tree.rows[row_of(&app.tree, "src/main.rs")]].ignored)
	// A folder git lists along with its file is shown once.
	tree_click(&app, row_of(&app.tree, "logs"))
	testing.expect(t, row_of(&app.tree, "logs/run.log") >= 0)
	n := 0
	for r in app.tree.rows {
		if app.tree.nodes[r].path == "logs/run.log" {
			n += 1
		}
		testing.expect(t, !is_git_path(app.tree.nodes[r].path), ".git shown")
	}
	testing.expect_value(t, n, 1)
	// Ignored files open like any other.
	tree_click(&app, row_of(&app.tree, "target/debug/app"))
	testing.expect(t, app.doc != nil && app.doc.path == "target/debug/app")
	testing.expect_value(t, app.mode, Mode.Normal)

	// Hiding them keeps the listed folders' state.
	app.mode = .Tree
	send_rune(&app, 'I')
	testing.expect(t, !app.tree.ign.shown)
	testing.expect_value(t, rows_text(&app.tree), ".config src main.rs .gitignore notes.md")
}

@(private = "file")
clip: [dynamic]u8

@(test)
test_mouse_actions :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-mouse-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	put(dir, "docs/a.txt", "alpha beta_gamma, delta\nsecond line\n\nfourth\n")
	put(dir, "b.txt", "bee\n")
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	app.tree_rows = 20
	set_viewport(&app, 20, 80, 10)
	captured: string
	app.copy = proc(text: string) -> bool {
		clear(&clip)
		append(&clip, ..transmute([]u8)text)
		return true
	}
	testing.expect(t, tick_until(&app, proc(a: ^App) -> bool {return a.files_done}))
	testing.expect_value(t, rows_text(&app.tree), "docs b.txt")

	tree_click(&app, 0) // folder: expands, tree keeps focus
	testing.expect_value(t, rows_text(&app.tree), "docs a.txt b.txt")
	testing.expect_value(t, app.mode, Mode.Tree)
	tree_click(&app, 1) // file: opens, code gets focus
	testing.expect(t, app.doc != nil && app.doc.path == "docs/a.txt")
	testing.expect_value(t, app.mode, Mode.Normal)
	tree_click(&app, 2)
	testing.expect_value(t, app.doc.path, "b.txt")
	testing.expect_value(t, len(app.tabs), 2)
	tab_click(&app, 0)
	testing.expect_value(t, app.doc.path, "docs/a.txt")
	tree_click(&app, 0) // collapses
	testing.expect_value(t, rows_text(&app.tree), "docs b.txt")
	testing.expect_value(t, app.mode, Mode.Tree)
	tree_click(&app, 99) // below the last row: nothing
	testing.expect_value(t, app.mode, Mode.Tree)

	// Click places the cursor and focuses the code; drag selects; y copies.
	code_click(&app, code_offset(&app, 0, 6), 1)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view.cursor, 6)
	code_drag(&app, code_offset(&app, 0, 9))
	testing.expect_value(t, app.visual.kind, Visual_Kind.Char)
	handle_event(&app, 'y')
	captured = string(clip[:])
	testing.expect_value(t, captured, "beta")
	// Past the end of a line: its last character. Drag over two lines.
	code_click(&app, code_offset(&app, 0, 200), 1)
	testing.expect_value(t, app.view.cursor, len("alpha beta_gamma, delta") - 1)
	code_drag(&app, code_offset(&app, 1, 5))
	handle_event(&app, 'y')
	testing.expect_value(t, string(clip[:]), "a\nsecond")
	// Double click: the word; triple click: the line.
	code_click(&app, code_offset(&app, 0, 8), 2)
	handle_event(&app, 'y')
	testing.expect_value(t, string(clip[:]), "beta_gamma")
	code_click(&app, code_offset(&app, 1, 2), 3)
	handle_event(&app, 'y')
	testing.expect_value(t, string(clip[:]), "second line\n")
	// A plain click ends a selection.
	code_click(&app, 0, 1)
	code_drag(&app, 3)
	code_click(&app, 1, 1)
	testing.expect_value(t, app.visual.kind, Visual_Kind.None)
	// A click on an empty line, and below the text.
	code_click(&app, code_offset(&app, 2, 10), 1)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 2)
	code_click(&app, code_offset(&app, 99, 0), 1)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), line_count(app.doc) - 1)
	delete(clip)
	clip = nil
}

@(test)
test_horizontal_scroll :: proc(t: ^testing.T) {
	// Tabs expand to the next stop; a code point is one cell; CRLF adds nothing.
	d := doc_from_bytes(strings.clone("t.txt"), transmute([]u8)strings.clone("ab\tc\r\nhéllo wörld\r\n\t\tx\n"))
	defer doc_destroy(d)
	testing.expect_value(t, doc_max_cols(d), 11) // "héllo wörld"; "\t\tx" is 9
	testing.expect_value(t, doc_max_cols(d), 11) // cached
	short := doc_from_bytes(strings.clone("s.txt"), transmute([]u8)strings.clone("abc"))
	defer doc_destroy(short)
	testing.expect_value(t, doc_max_cols(short), 3)

	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-hscroll-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 30 {
		if i == 10 {
			strings.write_string(&b, "\tlong:")
			for _ in 0 ..< 200 {
				strings.write_byte(&b, 'x')
			}
			strings.write_byte(&b, '\n')
		} else {
			strings.write_string(&b, "short line\n")
		}
	}
	put(dir, "wide.txt", strings.to_string(b))
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 10, 40, 10)
	testing.expect(t, tick_until(&app, proc(a: ^App) -> bool {return a.files_done}))
	testing.expect(t, open_path(&app, "wide.txt"))
	app.mode = .Normal
	testing.expect_value(t, doc_max_cols(app.doc), 4 + 5 + 200)
	cursor := app.view.cursor
	scroll_columns(&app, 25)
	testing.expect_value(t, app.view.left, 25)
	testing.expect_value(t, app.view.cursor, cursor) // the cursor stays
	scroll_columns(&app, 10_000)
	testing.expect_value(t, app.view.left, 209 - 40)
	scroll_columns(&app, -10_000)
	testing.expect_value(t, app.view.left, 0)
	// Keyboard motions bring the view back to the cursor.
	scroll_columns(&app, 50)
	handle_event(&app, 'j')
	testing.expect_value(t, app.view.left, 0)
	// $ on the long line scrolls right; scrolling may not go back past that point.
	for _ in 0 ..< 9 {
		handle_event(&app, 'j')
	}
	handle_event(&app, '$')
	far := app.view.left
	testing.expect(t, far >= 209 - 40, "$ scrolls to the end")
	scroll_columns(&app, 5)
	testing.expect_value(t, app.view.left, far)
	scroll_columns(&app, -3)
	testing.expect_value(t, app.view.left, far - 3)
	// Panels block it.
	app.mode = .Picker
	scroll_columns(&app, -3)
	testing.expect_value(t, app.view.left, far - 3)
}
