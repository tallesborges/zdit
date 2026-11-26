package navcore

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// The tree's / filter and f find (tree_query.odin), driven by keys as typed.

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
SCRIPT :: `set -e
git init -q .
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
mkdir -p src/auth src/net src/util docs build
for f in src/auth/login.rs src/auth/token.rs src/main.rs src/net/mod.rs src/util/mod.rs docs/auth.md README.md; do echo x > $f; done
echo 'build/' > .gitignore
echo x > build/auth_cache.txt
git add -A && git commit -q -m base
`

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env) -> bool {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-tree-query-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	state, out, errout, perr := os.process_exec({working_dir = dir, command = {"/bin/sh", "-c", SCRIPT}}, context.temp_allocator)
	if !testing.expectf(t, perr == nil && state.exit_code == 0, "setup failed: %s%s", string(out), string(errout)) {
		return false
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 30
	set_viewport(&e.app, 20, 100, 20)
	return wait(&e.app, proc(app: ^App) -> bool {return app.files_done && app.watch_started})
}

@(private = "file")
free_env :: proc(e: ^Env) {
	if len(e.app.root) > 0 {
		app_destroy(&e.app)
	}
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
wait :: proc(app: ^App, done: proc(app: ^App) -> bool) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		if done(app) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	return false
}

@(private = "file")
keys :: proc(app: ^App, evs: ..Event) {
	for e in evs {
		handle_event(app, e)
	}
}

@(private = "file")
type :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// The shown rows, as paths joined by spaces.
@(private = "file")
rows :: proc(app: ^App) -> string {
	t := &app.tree
	parts := make([dynamic]string, context.temp_allocator)
	for r in t.rows {
		append(&parts, t.nodes[r].path)
	}
	return strings.join(parts[:], " ", context.temp_allocator)
}

@(private = "file")
sel :: proc(app: ^App) -> string {
	return tree_selected_path(&app.tree)
}

@(private = "file")
expanded :: proc(app: ^App) -> string {
	ks := make([dynamic]string, context.temp_allocator)
	for k in app.tree.expanded {
		append(&ks, k)
	}
	slice.sort(ks[:])
	return strings.join(ks[:], " ", context.temp_allocator)
}

@(private = "file")
select :: proc(app: ^App, path: string) {
	testing_ok := tree_select_path(&app.tree, path)
	assert(testing_ok, path)
}

@(test)
test_tree_filter :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	app := &e.app
	tr := &app.tree
	testing.expect_value(t, app.mode, Mode.Tree)
	// The ignored files are shown: build/ is listed but never read.
	type(app, "I")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return app.tree.ign.job == nil && strings.contains(rows(app), "build")}))
	tree_set_expanded(tr, &tr.nodes[tr.rows[1]], true) // docs
	select(app, "README.md")
	app.tree_rows = 4
	tr.scroll = 2
	rows0, expanded0 := rows(app), expanded(app)
	testing.expect_value(t, rows0, "build docs docs/auth.md src .gitignore README.md")

	// Typing: every letter is text (h does not move). Matches inside closed folders show,
	// with the folders above them open; build/ is not read.
	type(app, "/")
	testing.expect_value(t, key_context(app), Key_Context.Tree_Filter_Input)
	type(app, "auth")
	testing.expect_value(t, string(tr.q.text[:]), "auth")
	testing.expect_value(t, rows(app), "docs docs/auth.md src src/auth")
	testing.expect_value(t, sel(app), "docs/auth.md")
	testing.expect_value(t, app.message, `filter "auth": 2 matches`)
	testing.expect(t, tree_row_open(tr, 2) && !tree_row_open(tr, 3)) // src is open here, src/auth has no match below
	testing.expect_value(t, expanded(app), expanded0) // not changed
	label, info, _ := tree_query_info(app)
	testing.expect_value(t, label, `filter "auth"`)
	testing.expect_value(t, info, "2 matches")
	for n in tr.nodes {
		testing.expect(t, n.path != "build/auth_cache.txt", "an ignored folder was read")
	}

	// Down moves while typing; Enter ends the typing; then j / k / h move.
	keys(app, Key.Down)
	testing.expect_value(t, sel(app), "src")
	keys(app, Key.Enter)
	testing.expect_value(t, key_context(app), Key_Context.Tree_Filter)
	type(app, "j")
	testing.expect_value(t, sel(app), "src/auth")
	type(app, "h")
	testing.expect_value(t, sel(app), "src")
	type(app, "gg")
	testing.expect_value(t, sel(app), "docs")

	// A file added on disk shows when it matches; the selection stays.
	_ = os.write_entire_file(fmt.tprintf("%s/src/net/auth_net.rs", e.dir), "x\n")
	testing.expect(t, wait(app, proc(app: ^App) -> bool {return strings.contains(rows(app), "auth_net.rs")}), rows(app))
	testing.expect_value(t, rows(app), "docs docs/auth.md src src/auth src/net src/net/auth_net.rs")
	testing.expect_value(t, sel(app), "docs")

	// Esc: the tree as it was, with its selection and scroll.
	keys(app, Key.Escape)
	testing.expect_value(t, key_context(app), Key_Context.Tree)
	testing.expect_value(t, rows(app), rows0)
	testing.expect_value(t, sel(app), "README.md")
	testing.expect_value(t, tr.scroll, 2)
	testing.expect_value(t, expanded(app), expanded0)

	// No match: Enter keeps typing; Backspace back to empty shows the whole tree, once
	// more stops.
	type(app, "/zz")
	testing.expect_value(t, rows(app), "")
	keys(app, Key.Enter)
	testing.expect_value(t, key_context(app), Key_Context.Tree_Filter_Input)
	testing.expect(t, strings.contains(app.message, "no match"))
	keys(app, Key.Backspace, Key.Backspace)
	testing.expect_value(t, rows(app), rows0)
	keys(app, Key.Backspace)
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)

	// Two files with one name: both, under their folders. Enter on one opens it; the
	// whole tree shows it, its folders open.
	type(app, "/mod")
	testing.expect_value(t, rows(app), "src src/net src/net/mod.rs src/util src/util/mod.rs")
	keys(app, Key.Enter, Key.Down, Key.Down)
	testing.expect_value(t, sel(app), "src/util/mod.rs")
	keys(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/util/mod.rs")
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, sel(app), "src/util/mod.rs")
	testing.expect(t, tr.expanded["src"] && tr.expanded["src/util"] && !tr.expanded["src/net"])

	// Leaving the tree (the file picker) ends the filter as Esc does.
	reveal_toggle(app)
	testing.expect_value(t, app.mode, Mode.Tree)
	rows1, sel1 := rows(app), sel(app)
	type(app, "/auth")
	keys(app, Key.Files)
	testing.expect_value(t, app.mode, Mode.Picker)
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, rows(app), rows1)
	keys(app, Key.Escape)
	testing.expect_value(t, sel(app), sel1)

	// A click on a folder row: the filter ends and the whole tree shows that folder open.
	app.mode = .Tree
	type(app, "/auth")
	tree_click(app, 3) // src/auth
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect_value(t, sel(app), "src/auth")
	testing.expect(t, tr.expanded["src/auth"])
	testing.expect(t, strings.contains(rows(app), "src/auth/login.rs"))
}

@(test)
test_tree_find :: proc(t: ^testing.T) {
	e: Env
	defer free_env(&e)
	if !make_env(t, &e) {
		return
	}
	app := &e.app
	tr := &app.tree
	for p in ([]string{"src", "src/net", "src/util"}) {
		for &n in tr.nodes {
			if n.path == p {
				tree_set_expanded(tr, &n, true)
			}
		}
	}
	select(app, "README.md")
	rows0, expanded0 := rows(app), expanded(app)
	testing.expect_value(t, rows0, "docs src src/auth src/net src/net/mod.rs src/util src/util/mod.rs src/main.rs .gitignore README.md")

	// Typing: n and j are letters; the selection follows the first shown match from
	// where f was typed (wrapping).
	type(app, "f")
	testing.expect_value(t, key_context(app), Key_Context.Tree_Find_Input)
	type(app, "n")
	testing.expect_value(t, sel(app), "src/net") // "net" after README.md, wrapped
	type(app, "et")
	keys(app, Key.Backspace, Key.Backspace, Key.Backspace)
	testing.expect_value(t, sel(app), "README.md") // empty: back where it started
	type(app, "mod")
	testing.expect_value(t, sel(app), "src/net/mod.rs")
	testing.expect_value(t, app.message, `find "mod": 1/2 src/net/mod.rs, wrapped`)
	keys(app, Key.Ctrl_N)
	testing.expect_value(t, sel(app), "src/util/mod.rs")
	keys(app, Key.Up)
	testing.expect_value(t, sel(app), "src/net/mod.rs")

	// Enter ends the typing: n / N go on, wrapping; the rows never change.
	keys(app, Key.Enter)
	testing.expect_value(t, key_context(app), Key_Context.Tree_Find)
	testing.expect(t, strings.contains(app.message, "n / N"))
	type(app, "n")
	testing.expect_value(t, sel(app), "src/util/mod.rs")
	type(app, "n")
	testing.expect_value(t, sel(app), "src/net/mod.rs")
	testing.expect(t, strings.has_suffix(app.message, ", wrapped"))
	type(app, "N")
	testing.expect_value(t, sel(app), "src/util/mod.rs")
	label, info, _ := tree_query_info(app)
	testing.expect_value(t, label, `find "mod"`)
	testing.expect_value(t, info, "2/2")
	testing.expect_value(t, rows(app), rows0)
	testing.expect_value(t, expanded(app), expanded0)
	// Tree keys work as usual and the find goes on.
	type(app, "k")
	testing.expect_value(t, sel(app), "src/util")
	type(app, "n")
	testing.expect_value(t, sel(app), "src/util/mod.rs")

	// Esc: the selection goes back to where f was typed.
	keys(app, Key.Escape)
	testing.expect_value(t, key_context(app), Key_Context.Tree)
	testing.expect_value(t, sel(app), "README.md")
	testing.expect_value(t, app.mode, Mode.Tree)

	// Only shown rows count: with src/util closed, one mod.rs.
	for &n in tr.nodes {
		if n.path == "src/util" {
			tree_set_expanded(tr, &n, false)
		}
	}
	type(app, "fmod")
	keys(app, Key.Enter)
	testing.expect_value(t, app.message, `find "mod": 1/1. n / N next / previous, Enter opens, Esc goes back`)
	// Enter opens the file and ends the find.
	keys(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.doc.path, "src/net/mod.rs")
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)

	// No shown match: Enter ends it, the selection goes back, and / is suggested.
	reveal_in_tree(app)
	select(app, "README.md")
	type(app, "fauth.md")
	testing.expect_value(t, sel(app), "README.md")
	keys(app, Key.Enter)
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, app.message, `find "auth.md": no shown name contains it (/ filters all files)`)

	// Esc while typing cancels too; a click ends the find where it clicks.
	type(app, "fmain")
	testing.expect_value(t, sel(app), "src/main.rs")
	keys(app, Key.Escape)
	testing.expect_value(t, sel(app), "README.md")
	type(app, "fmain")
	tree_click(app, 0)
	testing.expect_value(t, tr.q.kind, Tree_Query_Kind.None)
	testing.expect_value(t, sel(app), "docs")
}
