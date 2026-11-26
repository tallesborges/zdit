package navcore

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "../syntax"

@(private = "file")
Env :: struct {
	dir: string,
	app: App,
}

@(private = "file")
make_env :: proc(t: ^testing.T, e: ^Env, files: []string) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-symbols-*", context.allocator)
	testing.expect(t, err == nil)
	e.dir = dir
	for i := 0; i + 1 < len(files); i += 2 {
		put(e, files[i], files[i + 1])
	}
	app_init(&e.app, dir)
	e.app.tree_rows = 20
	set_viewport(&e.app, 20, 100, 30)
	start := time.tick_now()
	for !(e.app.files_done && e.app.watch_started) && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&e.app)
		time.sleep(time.Millisecond)
	}
}

@(private = "file")
free_env :: proc(e: ^Env) {
	app_destroy(&e.app)
	_ = os.remove_all(e.dir)
	delete(e.dir)
}

@(private = "file")
put :: proc(e: ^Env, rel, data: string) {
	if i := strings.last_index_byte(rel, '/'); i >= 0 {
		_ = os.make_directory_all(fmt.tprintf("%s/%s", e.dir, rel[:i]))
	}
	_ = os.write_entire_file(fmt.tprintf("%s/%s", e.dir, rel), data)
}

// The list never shows symbols of another text than the document's.
@(private = "file")
check_invariant :: proc(t: ^testing.T, app: ^App, loc := #caller_location) {
	s := &app.symbols
	if symbols_ready(app) {
		testing.expect(t, bytes.equal(s.result.text, app.doc.text), "symbols shown for another text", loc = loc)
	} else if !s.valid {
		testing.expect(t, len(s.matches) == 0, "rows kept while the list is not ready", loc = loc)
	}
}

// How long a wait for a background parse may take before the test fails. It ends as
// soon as the list is ready; the budget only bounds a hang. The 640 KB fixture below
// parses in about 1 s in a debug build, and took up to 9 s with three test runs sharing
// the CPU (the file is highlighted at the same time).
@(private = "file")
WAIT_SECONDS :: 30

// Ticks until the list is ready and `pred` holds (or WAIT_SECONDS pass).
@(private = "file")
wait_for :: proc(t: ^testing.T, e: ^Env, pred: proc(app: ^App) -> bool = nil, loc := #caller_location) -> bool {
	start := time.tick_now()
	for time.duration_seconds(time.tick_since(start)) < WAIT_SECONDS {
		app_tick(&e.app)
		check_invariant(t, &e.app, loc)
		if symbols_ready(&e.app) && e.app.symbols.job == nil && (pred == nil || pred(&e.app)) {
			return true
		}
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, false, "symbol list not ready in time", loc = loc)
	return false
}

@(private = "file")
type_text :: proc(app: ^App, s: string) {
	for r in s {
		handle_event(app, r)
	}
}

// Labels of the rows, one per line.
@(private = "file")
rows :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for m in app.symbols.matches {
		e := app.symbols.result.entries[m.index]
		fmt.sbprintf(&b, "%s %s %d\n", symbol_kind_tag(e), e.label, e.line + 1)
	}
	return strings.to_string(b)
}

@(private = "file")
selected :: proc(app: ^App) -> string {
	s := &app.symbols
	if !s.valid || s.sel >= len(s.matches) {
		return ""
	}
	return s.result.entries[s.matches[s.sel].index].label
}

@(private = "file")
at_cursor :: proc(app: ^App, n: int) -> string {
	d := app.doc
	return string(d.text[app.view.cursor:min(app.view.cursor + n, len(d.text))])
}

@(private = "file")
RUST_SRC :: `mod net {
    pub struct Conn { fd: i32 }
}

impl<T: Clone> Shape for Wrapper<T> {
    fn area(&self) -> f64 { 1.0 }
}

impl Conn {
    pub fn new() -> Self {
        Conn { fd: 0 }
    }
}

fn main() {
    let c = Conn::new();
}
`

@(test)
test_symbols_list_and_jump :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {"src/lib.rs", RUST_SRC, "pkg/a.go", "package a\n\ntype P struct{}\n\nfunc (p *P) Move() {}\n", "notes.txt", "plain\n"})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Normal
	for _ in 0 ..< 10 {
		handle_event(app, 'j') // line 11, inside Conn::new
	}
	before := app.view

	handle_event(app, Key.Symbols)
	testing.expect_value(t, app.mode, Mode.Symbols)
	check_invariant(t, app)
	if !wait_for(t, &e) {
		return
	}
	testing.expect_value(t, rows(app), `mod net 1
struct net.Conn 2
impl impl Shape for Wrapper<T> 5
fn Wrapper.area 6
impl impl Conn 9
fn Conn.new 10
fn main 15
`)
	// The symbol that holds the cursor is selected first.
	testing.expect_value(t, selected(app), "Conn.new")
	testing.expect_value(t, app.view, before)

	// Fuzzy filter by name; the scope counts too.
	type_text(app, "main")
	testing.expect_value(t, rows(app), "fn main 15\n")
	for _ in 0 ..< 4 {
		handle_event(app, Key.Backspace)
	}
	type_text(app, "wrarea")
	testing.expect_value(t, selected(app), "Wrapper.area")
	type_text(app, "zzz")
	testing.expect_value(t, len(app.symbols.matches), 0)
	handle_event(app, Key.Enter) // nothing to open
	testing.expect_value(t, app.mode, Mode.Symbols)
	for _ in 0 ..< 3 {
		handle_event(app, Key.Backspace)
	}

	// Enter jumps to the name; Ctrl-O comes back exactly.
	handle_event(app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, at_cursor(app, 4), "area")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 5)
	testing.expect_value(t, app.message, "src/lib.rs:6: Wrapper.area")
	handle_event(app, Key.Ctrl_O)
	testing.expect_value(t, app.view, before)

	// Esc closes without moving, also after moving the selection.
	handle_event(app, Key.Symbols)
	testing.expect(t, wait_for(t, &e))
	testing.expect_value(t, app.symbols.parses, 1) // same text: no new parse
	handle_event(app, Key.Up)
	handle_event(app, Key.Up)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.view, before)

	// Go methods are scoped by their receiver.
	testing.expect(t, open_path(app, "pkg/a.go"))
	handle_event(app, Key.Symbols)
	testing.expect(t, wait_for(t, &e))
	testing.expect_value(t, rows(app), "struct P 3\nmethod P.Move 5\n")
	handle_event(app, Key.Escape)

	// Other file types: a message, no panel.
	testing.expect(t, open_path(app, "notes.txt"))
	app.mode = .Normal
	handle_event(app, Key.Symbols)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.message, SYMBOLS_UNSUPPORTED)

	// Opened from the tree, Esc goes back to the tree.
	app.mode = .Tree
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Tree
	handle_event(app, Key.Symbols)
	handle_event(app, Key.Escape)
	testing.expect_value(t, app.mode, Mode.Tree)
}

// A file changed on disk while the list is open: the list is read again from the new
// text (never shown for the old one), and the selection stays on the same symbol.
@(test)
test_symbols_external_edit :: proc(t: ^testing.T) {
	e: Env
	make_env(t, &e, {"src/lib.rs", RUST_SRC})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "src/lib.rs"))
	app.mode = .Normal
	handle_event(app, Key.Symbols)
	if !wait_for(t, &e) {
		return
	}
	type_text(app, "new")
	testing.expect_value(t, selected(app), "Conn.new")
	old_doc := app.doc

	put(&e, "src/lib.rs", strings.concatenate({"fn added_first() {}\nfn new_helper() {}\n\n", RUST_SRC}, context.temp_allocator))
	testing.expect(t, wait_for(t, &e, proc(app: ^App) -> bool {return strings.has_prefix(string(app.doc.text), "fn added_first")}))
	testing.expect(t, app.doc != old_doc)
	testing.expect_value(t, app.mode, Mode.Symbols)
	testing.expect_value(t, string(app.symbols.query[:]), "new") // kept
	testing.expect_value(t, selected(app), "Conn.new")
	testing.expect(t, strings.contains(rows(app), "fn new_helper 2\n"))
	handle_event(app, Key.Enter)
	testing.expect_value(t, at_cursor(app, 3), "new")
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 12) // moved down 3 lines

	// Closed list, changed file: Cmd-R parses the new text, not the cached list.
	parses := app.symbols.parses
	put(&e, "src/lib.rs", "fn only_one() {}\n")
	start := time.tick_now()
	for string(app.doc.text) != "fn only_one() {}\n" && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		time.sleep(2 * time.Millisecond)
	}
	handle_event(app, Key.Symbols)
	check_invariant(t, app)
	testing.expect(t, wait_for(t, &e))
	testing.expect_value(t, rows(app), "fn only_one 1\n")
	testing.expect_value(t, app.symbols.parses, parses + 1)

	// Replaced by a binary file while open: the list closes and says why.
	put(&e, "src/lib.rs", "fn visible() {}\n\x00")
	start = time.tick_now()
	for app.mode == .Symbols && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(app)
		check_invariant(t, app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, app.message, "binary file: no symbols")
}

// Two symbols with the same label: after a change, the selection stays on the same one.
@(test)
test_symbols_same_label :: proc(t: ^testing.T) {
	src := "# Guide\n\n## Examples\n\none\n\n# API\n\n## Examples\n\ntwo\n"
	e: Env
	make_env(t, &e, {"doc.md", src})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "doc.md"))
	app.mode = .Normal
	handle_event(app, Key.Symbols)
	if !wait_for(t, &e) {
		return
	}
	testing.expect_value(t, rows(app), "h1 Guide 1\nh2 Examples 3\nh1 API 7\nh2 Examples 9\n")
	handle_event(app, Key.Down)
	handle_event(app, Key.Down)
	handle_event(app, Key.Down)
	testing.expect_value(t, app.symbols.sel, 3)
	put(&e, "doc.md", strings.concatenate({"Intro line.\n\n", src}, context.temp_allocator))
	testing.expect(t, wait_for(t, &e, proc(app: ^App) -> bool {return strings.has_prefix(string(app.doc.text), "Intro")}))
	testing.expect_value(t, app.symbols.sel, 3)
	handle_event(app, Key.Enter)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 10)
	testing.expect_value(t, at_cursor(app, 8), "Examples")
}

// Switching files while the list is open (or between two opens) never shows the
// previous file's symbols, even when its parse finishes late.
@(test)
test_symbols_file_switch :: proc(t: ^testing.T) {
	big := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 20000 {
		fmt.sbprintf(&big, "fn big_%d() {{ let x = %d; }}\n", i, i)
	}
	e: Env
	make_env(t, &e, {"big.rs", strings.to_string(big), "small.md", "# One\n\n## Two\n", "a.rs", "fn first() {}\nfn second() {}\n"})
	defer free_env(&e)
	app := &e.app
	testing.expect(t, open_path(app, "a.rs"))
	app.mode = .Normal
	handle_event(app, Key.Symbols) // starts a parse of a.rs
	job := app.symbols.job
	testing.expect(t, job != nil)
	// The parse of a.rs ends while a.rs is current, and its result is taken only on the
	// next tick (as in the app): by then another file is current (as a tab switch would
	// make it). Waiting for the worker, not for a slow parse, makes this order certain.
	start := time.tick_now()
	for job != nil && !sync.atomic_load(&job.done) && time.duration_seconds(time.tick_since(start)) < WAIT_SECONDS {
		time.sleep(time.Millisecond)
	}
	testing.expect(t, open_path(app, "small.md"))
	check_invariant(t, app)
	testing.expect(t, wait_for(t, &e))
	testing.expect_value(t, rows(app), "h1 One 1\nh2 Two 3\n")
	testing.expect_value(t, app.symbols.result.lang, syntax.Language.Markdown)
	testing.expect_value(t, app.symbols.parses, 2)

	// The list is ready for small.md; another file becomes current: not ready at once,
	// before any tick, then the other file's list.
	testing.expect(t, open_path(app, "big.rs"))
	testing.expect(t, !symbols_ready(app))
	check_invariant(t, app)
	testing.expect(t, wait_for(t, &e))
	testing.expect_value(t, len(app.symbols.result.entries), 20000)
	testing.expect(t, open_path(app, "small.md"))
	testing.expect(t, !symbols_ready(app))

	// Back to big.rs, panel closed in between: its own list, then a jump.
	testing.expect(t, wait_for(t, &e))
	handle_event(app, Key.Escape)
	testing.expect(t, open_path(app, "big.rs"))
	handle_event(app, Key.Symbols)
	check_invariant(t, app)
	testing.expect(t, wait_for(t, &e))
	testing.expect_value(t, len(app.symbols.result.entries), 20000)
	type_text(app, "big_19999")
	testing.expect_value(t, selected(app), "big_19999")
	handle_event(app, Key.Enter)
	testing.expect_value(t, line_of(app.doc, app.view.cursor), 19999)
	testing.expect_value(t, at_cursor(app, 9), "big_19999")
	fmt.printfln("symbols: %d in big.rs (%d KB), parsed in %.1f ms", len(app.symbols.result.entries), len(app.doc.text) / 1024, app.symbols.result.took_ms)
}
