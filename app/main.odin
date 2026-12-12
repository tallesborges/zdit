// zdit: keyboard-first code navigator for macOS, with small edits (navcore/edit.odin). AppKit window, Core Text glyphs, Metal rendering.
package main

import "base:intrinsics"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"
import CA "vendor:darwin/QuartzCore"
import stbi "vendor:stb/image"

import nav "../navcore"
import "../perf"

DEFAULT_FONT_SIZE :: 15

msgSend :: intrinsics.objc_send

Launch :: struct {
	start, main, device, shaders, app, window, font, shown, first_commit, first_present: f64,
}

// One project open in the window: its navigator state and its terminal. Both stay at
// one address while the session lives (worker threads and libghostty keep pointers to
// them); State.sess says which one is shown (sessions.odin).
Session :: struct {
	app:  nav.App,
	term: Terminal, // the terminal pane (terminal.odin)
}

State :: struct {
	using sess: ^Session, // the active project: st.app and st.term are its
	sessions:  [dynamic]^Session, // every project of the window, in the order opened
	window:    ^NS.Window,
	view:      ^NS.View,
	layer:     ^CA.MetalLayer,
	r:         Renderer,
	scale:     f64,
	px_w:      int,
	px_h:      int,
	dirty:     bool,
	quit:      bool,
	input_t:   f64, // oldest key event not yet rendered
	handled_t: f64,
	layout:    Layout,
	test:      ^Self_Test,
	quit_by_key: bool, // Cmd-Q, or Cmd-W with no panel open
	vtest:     ^Visual_Test,
	ktest:     ^Keys_Test,
	mtest:     ^Memory_Test,
	mstest:    ^Mouse_Test,
	// Starts another process with this argv (argv[0]: the program file); "" on
	// success, else the reason. nil: spawn_window. Tests record the argv instead.
	spawn:     proc(argv: []string) -> string,
	// The folder chooser of the project list's "Open Folder…": the folder, or ok =
	// false when cancelled. nil: choose_folder_panel. Tests answer instead.
	choose:    proc(start: string) -> (dir: string, ok: bool),
	// Cmd-O's chooser (files and folders): the path, or ok = false when cancelled.
	// nil: choose_open_panel. Tests answer instead.
	choose_open: proc(start: string) -> (path: string, ok: bool),
	// Asks the user to confirm (a modal alert); true: the `yes` button. nil: ask_alert.
	// Tests answer instead.
	ask:       proc(title, info, yes: string) -> bool,
	// Cmd-J and the status bar's terminal button. nil: terminal_show. Tests record the
	// call instead (no window).
	toggle:    proc(st: ^State),
	// Cmd-D (split: true) and Cmd-N. nil: terminal_new_tab. Tests record the call.
	split_tab: proc(st: ^State, split: bool),
	unfocused: bool, // the window was shown without taking focus (timings, self-tests)
	caret:     Caret_Blink, // the text caret's blink (caret.odin)
	pane_last: Pane_Id, // the pane with the keyboard at the last check (panes.odin)
	pane_prev: Pane_Id, // the one before it: Ctrl-B p
	term_content_h: f64, // tests: the content height in points (no window)
}

Options :: struct {
	dir:      string,
	file:     string,
	measure:  bool,
	shot:     string,
	selftest: bool,
	shots:    string,
	bench:    bool,
	colors:   bool,
	refresh:  bool,
	grep:     string,
	changes:  bool,
	visual:   bool,
	keys:     bool,
	memory:   bool,
	mouse:    bool,
	line:     int, // --line, from 1; 0: not given
	col:      int, // --line N:COL, screen column from 1; 0: not given
	top:      int, // --top, from 1; 0: not given
	from_app: bool, // --from-app: zdit.app's start script; wait for the launch event (finder.odin)
	lone:     bool, // file-first: `file` (relative to `dir`, its project) opens alone (nav.app_init_lone)
}

Parse_Result :: enum {
	Run,
	Help,
	Error, // message in `err` (empty: print the usage)
}

main :: proc() {
	t_main := perf.now()
	opt, res, err := parse_args(os.args[1:])
	switch res {
	case .Help:
		usage()
		return
	case .Error:
		if len(err) > 0 {
			fmt.eprintfln("zdit: %s", err)
		} else {
			usage()
		}
		os.exit(2)
	case .Run:
	}
	os.exit(run(opt, t_main))
}

parse_args :: proc(args: []string) -> (opt: Options, res: Parse_Result, err: string) {
	opt.dir = "."
	positional := 0
	only_positional := false // after --
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		if only_positional {
			if positional >= 2 {
				return opt, .Error, ""
			}
			if positional == 0 {
				opt.dir = a
			} else {
				opt.file = a
			}
			positional += 1
			continue
		}
		switch a {
		case "--":
			only_positional = true
		case "-h", "--help":
			return opt, .Help, ""
		case "--line", "--top":
			if i + 1 >= len(args) {
				return opt, .Error, ""
			}
			v := args[i + 1]
			i += 1
			ok: bool
			if a == "--top" {
				opt.top, ok = strconv.parse_int(v, 10)
				ok = ok && opt.top >= 1
			} else {
				ln, _, c := strings.partition(v, ":")
				opt.line, ok = strconv.parse_int(ln, 10)
				ok = ok && opt.line >= 1
				if ok && len(c) > 0 {
					opt.col, ok = strconv.parse_int(c, 10)
					ok = ok && opt.col >= 1
				}
			}
			if !ok {
				return opt, .Error, fmt.tprintf("%s needs a number from 1: %s", a, v)
			}
		case "--from-app":
			opt.from_app = true
		case "--measure":
			opt.measure = true
		case "--selftest":
			opt.selftest = true
		case "--bench":
			opt.bench = true
		case "--check-colors":
			opt.colors = true
		case "--selftest-refresh":
			opt.refresh = true
		case "--selftest-changes":
			opt.changes = true
		case "--selftest-visual":
			opt.visual = true
		case "--selftest-keys":
			opt.keys = true
		case "--selftest-memory":
			opt.memory = true
		case "--selftest-mouse":
			opt.mouse = true
		case "--selftest-grep":
			if i + 1 >= len(args) {
				return opt, .Error, ""
			}
			opt.grep = args[i + 1]
			opt.selftest = true
			i += 1
		case "--shot", "--shots":
			if i + 1 >= len(args) {
				return opt, .Error, ""
			}
			if a == "--shot" {
				opt.shot = args[i + 1]
			} else {
				opt.shots = args[i + 1]
			}
			i += 1
		case:
			if strings.has_prefix(a, "-") || positional >= 2 {
				return opt, .Error, ""
			}
			if positional == 0 {
				opt.dir = a
			} else {
				opt.file = a
			}
			positional += 1
		}
	}
	if (opt.measure || len(opt.shot) > 0 || opt.colors) && len(opt.file) == 0 {
		return opt, .Error, "--measure, --shot, and --check-colors need a file"
	}
	if (opt.line > 0 || opt.top > 0) && len(opt.file) == 0 {
		return opt, .Error, "--line and --top need a file"
	}
	if opt.top > 0 && opt.line == 0 {
		return opt, .Error, "--top needs --line"
	}
	return opt, .Run, ""
}

usage :: proc() {
	fmt.println(`usage: zdit [--line N[:COL] [--top N]] [--from-app] [--] [folder] [file]
       zdit [--] <file>
       zdit <folder> <file> --measure | --shot out.png
       zdit [folder] [file] --selftest [--shots <dir>]
       zdit <empty-folder> --selftest-refresh [--shots <dir>]
       zdit <empty-folder> --selftest-changes [--shots <dir>]
       zdit <folder> <file> --selftest-grep <text> [--shots <dir>]
       zdit <empty-folder> --selftest-visual [--shots <dir>]
       zdit <empty-folder> --selftest-keys
       zdit <empty-folder> --selftest-memory
       zdit <empty-folder> --selftest-mouse [--shots <dir>]
       zdit [folder] --bench

Opens a folder (default: the current one) with a file tree on the left.
The file is relative to the folder. A file alone (zdit <file>, and the files Finder
opens with zdit) opens file-first: only that file, no tree; its project (the Git work
tree it is in, else its folder) is read when a command needs it (Cmd-B or Cmd-1, Space
f, Cmd-Shift-F, Cmd-0, Cmd-9, Cmd-8, Cmd-7, Cmd-L, g S, gD, gR, ]c), in the same window with the
file, its cursor, unsaved edits, and undo kept. Until then nothing in the folder is
listed or watched and no Git runs; the file itself refreshes when it changes on disk. With no file named, the folder's own README.md
(else readme.md) is shown when it has one; folders below are not searched.
Files come from Git (tracked, then untracked and not ignored); outside Git, from a
walk of the folder.
Syntax colors (Tree-sitter) for Odin, Rust, Go, Markdown, Bash (.sh, .bash, .bashrc,
and files without an extension that start with #! bash or sh), Python (.py .pyi, and
#! python or python3), JSON, TOML, go.mod, Just, JavaScript (.js .mjs .cjs .jsx),
TypeScript (.ts .mts .cts .tsx), HTML (with <script> and <style>), CSS, Swift,
Objective-C (.m, and .h files with @interface, @protocol, @implementation, @class, or
@import), C++ (.cpp .cc .cxx .hpp .hh .hxx), Kotlin (.kt .kts), Java, YAML (.yaml
.yml), and Make (Makefile, makefile, GNUmakefile, .mk), and lock files whose format is
known by name (Cargo.lock, uv.lock, poetry.lock, bun.lock, composer.lock, Podfile.lock,
...); other files (C, other .h files, .mm) are plain.
The languages and file names are listed in syntax/languages.manifest.
A file shows as plain text first and gets its colors when the background parse ends.
Files that change on disk (an editor or agent writes, renames over, deletes, or adds
files) refresh by themselves; the reading position stays on the same text.
The text caret (Insert mode in the code and the chat message, and the typing lines of
the lists, the search, and the tree) blinks while zdit's window has the keyboard, and
shows at once after a key or a focus change; Normal mode's block does not blink. It
follows the system's blink periods and its "Prefer non-blinking cursor" setting.

Tree:  j/k or arrows move, Enter opens a file or toggles a folder, l/h expand/collapse,
       gg/G first/last, Esc back to the code. I shows or hides Git-ignored paths
       (dimmed; also the "ignored" box in the tree header). They stay out of Space f and
       project search; an ignored folder is read when it is expanded.
       / filters the tree: type a name and only the files and folders whose name
       contains it stay, with the folders above them open, also inside closed
       folders (ignored folders that were never opened are not read). Enter ends the
       typing; then j/k move, h goes to the folder above, Enter or l opens the file
       or shows the folder open in the whole tree, / edits the text. Esc (also while
       typing) shows the tree as it was, with its selection and scroll.
       f finds a shown name: the rows stay; type a name and the selection goes to
       the first shown match (Down/Up or Ctrl-N/Ctrl-P: next/previous). While typing,
       every letter is text (n, j, Space too). Enter ends the typing; then n/N go to
       the next/previous match (wrapping), Enter opens a file, the other tree keys work
       as usual, and Esc puts the selection back where f was typed. Names match
       without ASCII case. Leaving the tree ends either one.
       Git: a changed file has its status letter at the right (M modified, A added,
       ? untracked, R renamed, ! conflict) and its name in a soft color: amber for
       modified, renamed, or deleted, green for added or untracked, red for a conflict.
       A folder with changes below it takes the strongest of them (conflict, then
       modified, then added), and a closed one shows a dot in that color (an accent
       dot when the open file is inside). Clean names keep the text color; being open
       or selected does not color a name. The tree reads Git once when shown in a Git
       folder, then follows file and index changes; a commit clears the colors.
Mouse: click a folder to open or close it, a file or a tab to show it; the wheel or
       trackpad scrolls the pane under the pointer; drag the tree's right edge or the Git
       sidebar's left edge to resize it. In the code, click moves the cursor, drag selects (as v), double-click
       selects a word, triple-click a line, Shift-click extends; y or Cmd-C copies.
       The button at the left of the status bar shows or hides the tree (as Cmd-B);
       the >_ button next to it shows or hides the terminal (as Cmd-J; underlined
       while the terminal is open).
       Scroll bars (code: both axes; tree; the Git sidebar's Changes and History)
       show when the content does not fit: drag the thumb, or click the track to move
       one page. In the Git sidebar this moves the list only: the selection and the
       keyboard stay, and History reads more only from its last row. A sideways
       swipe, sideways wheel, or Shift-wheel scrolls long lines; line numbers stay in place.
       In the Space f, gs, gS, project search, and gd / gr lists, a click on
       a result opens it as Enter does (Ctrl-O comes back); the wheel scrolls the list.
Code:  hjkl, w/b/e, gg/G, 0/$, / search, n/N, Ctrl-D/Ctrl-U, PageUp/PageDown.
       f F t T and a character go to it on the line (t, T: next to it; 3fx: the
       third x); ; and , repeat the last one the same way and the other way.
       Line numbers are relative, as Vim's number with relativenumber: the cursor's
       line shows its number, the others how many j or k reach them (12j). A closed
       fold counts as one line; the inline diff's rows have no number.
       zl / zh scroll the code right / left a column (10zl: 10), as in Vim; the line
       numbers stay. The cursor stays while it is on screen, else it moves to the
       nearest column shown; the scroll stops at the end of the cursor's line.
       Esc hides the inline diff (d o), else the search matches; n/N or a new search
       shows them again.
       Markdown: pipe tables show as aligned cells in place (the same drawing as the
       chat's), one row per source line; they keep their natural width and scroll
       sideways like a long line. The file is not changed: the cursor moves over the
       cells (hidden pipes, blanks, ** and link targets are skipped), j/k keep the cell's
       column, and selections, copy, undo, save, and / work on the source. A / match in
       a link's hidden target lands on its label. Insert mode shows the cursor's table
       as source; Esc draws it again. Space t switches the table at the cursor between
       its source and cells. A table with a row of more cells than its header stays
       source. With the cursor on a link, the status bar shows its target; Enter on a
       link ([label](target) or <https://...>) opens it: a project file (relative to the
       Markdown file) in the code, an http or https address in the browser; other
       targets are not opened.
       While / is typed, the matches shown get a letter each (a label, as in
       flash.nvim): typing that letter goes to that match and keeps the search for
       n/N. A letter that follows the query anywhere in the file is never a label, so
       typing it refines the query as before; Enter and Esc work as before.
       v selects characters, V whole lines; motions extend the selection; y or Cmd-C
       copies it to the clipboard; Esc cancels.
       With a selection, if selects the body of the function around it and af the
       whole function with its signature (vif, vaf: the innermost function, method,
       closure, or lambda); ic and ac the same for a class, struct, enum, interface,
       trait, impl, or Markdown section (vic, vac); ia an argument or list item and aa
       the item with its comma and the blanks after it (the last item: the comma
       before it). The same keys again select the next one out. S without a
       selection puts a label on the ends of each syntax node around the cursor
       (innermost first, as flash.nvim's Tree-sitter mode); its letter selects that
       node, Esc or another letter selects nothing. All of them select whole lines as
       V when the code fills its lines, else characters as v, and leave the selection
       as it was when there is nothing to select. From Tree-sitter parses: if and af
       know Odin, Rust, Go, Bash, Python, JavaScript, TypeScript, C++, Objective-C,
       Swift, Kotlin, Java, and Make (a rule; inside: its recipe); ic and ac the same
       without Bash and Make, with Markdown sections and YAML keys (inside: the key's
       value); ia, aa, and S work in every highlighted language.
       iw and aw select the word (aw: with the blanks after it, else before it); i" a"
       i' a' (and i, a with a backtick) the string at the cursor, else the next one on
       its line (a: with the quotes and the blanks after it); i( a( i[ a[ i{ a{ the innermost pair around the
       selection (also ) ] } and b for (, B for {; again: the next pair out; inside a
       block whose braces have lines of their own: its whole lines). With the syntax,
       quotes and brackets in strings and comments are not taken for code ones; files
       without a grammar, comments, and prose go by the text (backslash escapes
       skipped). <> is not a pair: in code it is as often a comparison.
       Option-Up selects the syntax node around the cursor or the selection, each time
       the next larger one (IntelliJ's Extend Selection); Option-Down goes back a step,
       to where it started (Shrink Selection). A motion, an edit, or Esc starts over.
       In the chat, the terminal, and the lists, Option-Up and Option-Down are as before.
       A count before a motion repeats it: 12j, 3w, 5l, 2$, also the arrows, and in a
       selection. 12G, 12gg, or :12 then Enter go to line 12 (one jump: Ctrl-O comes
       back; past the end: the last line). A bare 0 is the line start. Esc cancels a
       count; other keys ignore it. zz, zt, zb scroll the cursor line to the middle,
       top, or bottom (keeping 3 lines of margin) without moving the cursor.
Edit:  small edits of the open file, as in Vim. i a I A o O start Insert mode
       (before, after the cursor, line start, line end, new line below, above): keys
       type, Enter keeps the indentation, Backspace/Delete erase, Tab indents as the
       file does, Esc goes back. In Normal mode x deletes a character, dd a line
       (3dd: three); with a v / V selection, x or d deletes it (V: whole lines); p / P
       put the clipboard after / before (lines: below / above), u undoes, Ctrl-R
       redoes; with a selection, S then a character surrounds it, as Zed's Vim mode
       with its visual surround binding: ( [ { < add a space inside, ) ] } > (or b
       r B a) do not, a quote or other character goes on both sides, and with V the
       pair goes on lines of their own (one undo step); Cmd-V puts the clipboard at the cursor. Nothing is written until Cmd-S, or Ctrl-S in the code: the whole
       file is written at once, with its permissions and line breaks. A file with
       unsaved edits shows ● in its tab and on its tree row (left of its Git letter),
       and "modified" in the status bar; its edits stay while other files are shown.
       When another program changes it meanwhile, the edits stay and Cmd-S asks
       before overwriting; closing its tab, its project, the window, or Cmd-Q asks
       before dropping edits. Read-only: binary and non-UTF-8 files, links, a
       commit's diff, files deleted on disk, previews, and the chat transcript.
Assist: Ctrl-Enter in the code (an editable file) opens the inline assistant, as in
       Zed: a prompt under the v / V selection, or at the cursor without one. Enter
       sends it to ZDX as one model call with no tools and no saved thread (zdx
       --no-thread exec --no-tools --no-system-prompt; the prompt goes in a private file
       that is removed after). @ at a word's start adds a file or thread of this
       project: a file's text from its open buffer (its unsaved edits, said so) or from
       disk, a thread's messages from the engine; each is bounded, and a cut one shows
       on its label, so the first Enter after a cut only shows it. Backspace at the
       prompt's start drops the last reference. Ctrl-L in the prompt lists the models:
       Default (no --model: zdx exec's default), the modes, and the models, from the
       ZDX engine's model picker (read in the background; without the engine only
       Default); type to filter, Enter picks, Esc goes back to the prompt as it was.
       The pick goes to zdx exec as --model and stays for this project until zdit
       quits; the config and the chat's threads do not change. The answer shows under the target as
       removed and added lines; nothing changes until Enter or y accepts it as one edit
       (one u undoes it; Cmd-S saves). Esc or n rejects it, Ctrl-Enter edits the request,
       Esc while it runs stops it. An edit of the file meanwhile refuses the answer, and
       another file shown closes the request.
Folds: za opens or closes the fold at the cursor, zo opens it, zc closes it (on a closed
       fold's line: the fold around it), zM closes every fold of the file, zR opens them
       all. Folds are the file's declarations that span lines (functions, methods,
       types, impls, classes, modules; Markdown sections to the next heading of their
       level), from the same Tree-sitter query as gs, so only the languages gs lists
       have them (Rust, Go, Odin, Python, Bash, Just, Swift, Kotlin, Java, TypeScript,
       Objective-C, Markdown). A closed fold shows its first line with how many lines
       it hides. j/k, counts, and the scroll keys step over it; a search, a jump, a line
       number, or anything else that lands in it opens the folds around that place.
       Selections, search, and copy see every line. Each file keeps its folds while it
       stays open; a change on disk keeps them on the same text. While the inline diff
       (d o) shows, every line shows; a fold key hides the inline diff first.
Search: Ctrl-Shift-F finds literal, case-sensitive text in all files (ripgrep, honors
       .gitignore); Up/Down choose, Enter jumps to the line, Esc closes.
Changes: a sidebar on the right lists the Git changes, read-only: Staged (index vs
       HEAD), Unstaged (working tree vs index), and Untracked files, grouped by folder,
       with +added -removed lines. Cmd-0 or Ctrl-Shift-G shows it and gives it the
       keyboard (again: hides it); the button at the right of the status bar shows or
       hides it. A project folder opened (not a file or a PR review) shows it once,
       without the keyboard, when its first Git read finds changes; Cmd-0 then gives
       it the keyboard. Drag its left edge to resize it: Changes and History share
       the width, it stays when the sidebar is hidden and shown again (until zdit
       quits), and it leaves at least 30 cells of code (a narrower window: the
       sidebar covers the code; one shown by itself does not open there). Until it
       is dragged the width follows the window.
       j/k or arrows choose, l/h or Right/Left open and close a folder or file (an
       open file lists its hunks), Enter or a click jumps to the file or hunk in the
       working tree (a removal: the line before it) and the sidebar stays; Ctrl-O goes
       back. Esc gives the keyboard back, q hides the sidebar, r refreshes. "≈" marks
       a staged hunk under unstaged edits (the line is near).
       Review with the keyboard in the sidebar: ]c / [c select the next / previous
       hunk in the sidebar's order (opening its folder and file, wrapping at the
       ends), and j/k on a hunk row show it too: the code shows the hunk, the sidebar
       keeps the keyboard, and no tab or jump is added. Leaving the sidebar (Esc, a
       click, another panel) keeps the last hunk shown, as one visit: Ctrl-O goes
       back to where the review started. Deleted files are listed
       but cannot be opened. While shown it refreshes when files or the Git index
       change (from a subfolder of a repository, staging needs r).
       f finds a shown folder or file by its name, as in the tree: the rows stay, the
       selection goes to the first match, n/N go on (wrapping), Esc puts the
       selection back. / filters: only the changed files whose path has the text,
       also inside closed folders, under their folders (shown open), in their own
       sections (a file staged and unstaged shows in both). Enter, l, or a click
       ends the filter and shows the row in all changes, then opens it as Enter does;
       h goes to the folder above; / edits the text; Esc, or leaving the sidebar,
       shows all changes with the selection, scroll, and opened folders from before.
       d on a file or hunk shows the file's diff in the reader, read-only, at that
       hunk (staged: HEAD → index; unstaged: index → the file on disk, not unsaved
       edits; untracked: all new). Inline first: old and new line numbers, removed
       lines above the added ones. Its first row shows both modes, the shown one in
       brackets: d s, or a click on the other one, switches to Split (old text left,
       new right, row by row, an empty side across from added or removed lines) and
       back; the next diff opens in the mode chosen last. Unchanged lines more than 3 away
       from a change are one row: Enter or a click shows them. ]c [c go to the next /
       previous change; Enter on a code line opens the file there. It reads again
       when the Git changes do, keeping the cursor on its line.
History: the sidebar's second tab (Tab switches; a click on a tab too) lists the
       commits reachable from HEAD, newest first, unpushed ones too: the subject, then
       the short hash, age, and author. An age counts local calendar days: today,
       yesterday, 3 days ago, 2 weeks ago, 5 months ago, 1 year ago (Branches, PRs,
       and the chat's threads too); the exact time is in the details (a commit's
       diff, a PR's overview, a branch or a chat thread in the status line). Cmd-9
       shows it and gives it the keyboard (again: hides the sidebar); Cmd-0 shows Changes. It reads 200 commits; the last
       row reads 200 more. l/Right or Enter opens a commit to list the files it changed
       (+added -removed, binary, renamed); on a file it shows that commit's change of
       it in the diff view (Inline or Split, as Changes' d), read from Git objects
       only: not the index or the file on disk (Ctrl-O goes back). Lines under its
       title give the commit, author, parent, and "file 2 of 5"; ] f / [ f show the
       commit's next / previous file (the History selection follows). Enter on a code
       line opens the file of that path here at that line, and says "near" when the
       file here (with unsaved edits) is not the commit's; nothing opens for a file
       the commit deleted or one that is not here now. A commit is compared with its
       first parent: a merge too (a note says so), a root commit with nothing. Each commit's second row also shows its size, muted: how many
       files it changed (in this folder) and +added −removed lines in soft green and
       red (binary files count as files only; "no files" for an empty one). Sizes are
       read in the background for the commits on screen once the list stops moving
       (at most two git processes at a time) and kept, so opening one needs no git; a
       narrow sidebar shows the line counts only, or nothing.
       h/Left closes a commit or goes up to it. m (or the "mine" box)
       keeps only commits whose author email is your user.email; without one it stays
       off. r reads again; HEAD, branch, and index changes read it again by themselves.
       Read-only: nothing stages, checks out, or rewrites history. No branch graph.
       f finds a loaded commit (its subject, author name or email, or the start of
       its hash) or a file of an opened commit; n/N go on, Esc goes back. / filters
       all the commits reachable from HEAD, not only the loaded ones: git log runs in
       the background from the newest commit and 200 matches show at a time (the
       last row searches older commits); more typing, HEAD or branch changes, r, and
       m (Only mine, which combines with it) start the search again. Commit bodies
       and diffs are not searched. In the filter, commits and files open as usual,
       and the filter stays while the code shows a diff; Esc, a click on the Changes
       tab, or hiding the sidebar shows all commits with the selection, scroll, and
       opened commits from before. In both tabs the text is literal and matched without ASCII case;
       typing works as in the tree (Space is a letter, Down/Up move, Enter ends it).
PRs:   the sidebar's third tab (Cmd-8; Tab goes Changes, History, PRs, Branches) lists the open
       pull requests of the folder's GitHub repository through gh and its login: this
       branch's PR, then the ones that ask you for a review, then the others. Enter,
       o, or a click shows a PR's overview in the reader: a read-only Markdown page
       with its title, state, branches, head commit, description, comments, and
       reviews. Reading it fetches nothing. Text from GitHub is shown as untrusted
       text. w reviews the PR's files: zdit asks first, then fetches the PR head
       (no branch, tag, or FETCH_HEAD written; Git hooks off) and makes a worktree at
       <repo>-worktrees/pr-<N>, detached at that commit, opened as its own project
       in this window (not added to recent projects). Your checkout, its branches,
       and its edits stay as they were. Cmd-P "back to the project" leaves (the
       worktree stays); "newer head" reads the PR head and, after a question, moves a
       clean review to it; "remove the review worktree" deletes it after a question,
       only when it has no changed, untracked, or ignored files, no unsaved edits or
       review boxes, and no running shell; never forced.
Review: in a review, Cmd-8 lists the PR's changed files as a folder tree (merge base of
       the pinned base and head → the pinned head, from Git objects), with your viewed
       marks from GitHub (✓; ↻ changed since viewed), open threads, and your drafts.
       Enter opens a file's diff (Inline, d s Split); its threads show under their
       lines, outdated ones at the top. ] f / [ f go to the next / previous file;
       Enter on a code line opens the review's file there. v (files) or d v (diff)
       marks the file viewed on GitHub. v on a folder marks all its files viewed
       (closed subfolders too), or, when all are viewed, not viewed; a folder shows
       ✓ or viewed/total. GitHub keeps a mark while new commits leave the file as it
       was and shows ↻ when they change it; a renamed file is a new path there.
       Ctrl-Enter on a line (v / V: lines) opens a
       comment box; on a thread, a reply. Ctrl-Enter in the box saves it as a draft of
       your pending review (only you see it until you submit); Esc closes it and keeps
       the text. S opens the submit box: Tab picks Comment, Approve, or Request
       changes; Ctrl-Enter asks, then submits. Opening a review writes nothing to
       GitHub; one change is sent at a time; Approve is refused when the PR has
       commits newer than the reviewed head. F fetches a missing base commit (asks).
Branches: the sidebar's fourth tab (Cmd-7; Tab goes Changes, History, PRs, Branches)
       lists the repository's worktrees, then its local branches, read in the
       background, one row each. A worktree row has its folder name (with the folder
       above it when two have the same name; ● and the accent bar: this project's),
       "@commit" when detached, and short marks: missing, bare, PR #N (a review
       worktree zdit made), changes (local changes; "…" until read, "?" when git
       failed; nothing when clean), open (a project of this window). A branch row has
       its name (accent: this worktree's, listed first), its tip commit's age when the
       whole name fits, and the worktree that has it checked out. The status bar
       describes the selected item: a worktree's branch or detached commit, review,
       status, and path; a branch's tip, its commit time, subject, upstream, and
       worktree. Enter on a
       worktree reads it again (it must still be that worktree, as listed), then shows
       it as its own project of this window at the worktree's top folder, or the
       project already here in that worktree (a subfolder project too, not one of a
       worktree nested in it); the project shown before keeps its tabs, edits, and
       shell. A PR review worktree resumes its review at its own pinned head (the
       marker is checked as the PRs tab does; a newer head is only offered there); a
       review open here for another repository's or PR's worktree is left as it is,
       and only an overview read for the same repository is shown in it. A missing or bare worktree, or this
       one, is not opened. Enter on a branch shows its commits in History, read from
       Git objects (nothing is checked out), with its commits' files and diffs as
       usual; History's first row names the branch, and b (or Enter on that row) goes
       back to Branches with HEAD's history again. w opens the selected worktree, or
       the one that has the branch checked out. The Space help shows what these keys
       do on the selected row: on a worktree o, l, Enter, Right, and w are one line;
       on a branch Enter shows its history and w its worktree; a row they cannot open
       says "nothing" and why. / filters both parts by name or path
       (it stays while History shows a branch; Esc: all). r reads again. Read-only:
       nothing is created, removed, checked out, pruned, or fetched. Outside a PR
       review, the status bar's right side shows what this project has checked out
       (⎇ branch, with a linked worktree's folder name when it differs, or
       "detached" and the commit), from the last Git changes read; it gives way to
       the left text when the window is narrow.
Symbols: gs lists the declarations in the current file (Tree-sitter: Rust, Go, Odin
       functions, types, impls, modules, macros, file-level constants and variables;
       Markdown headings; Bash functions; Just recipes; TypeScript and TSX classes,
       interfaces, enums, types, namespaces, functions, methods, and file-level
       variables). Rust, Go, Odin, and TypeScript functions and methods show their
       parameters and result as the source declares them. Type
       to filter by name, Up/Down choose, Enter jumps to the name, Esc closes without
       moving, Ctrl-O goes back. Only the open file is read.
       gS finds a declaration in all listed files the same way (by name, with
       its file and line). The index is built in the background the first time it
       opens, shows results while it grows, and follows file changes; files over
       8 MiB, binary files, and files whose symbols take over 5 s are skipped. In the
       code and the tree, gs (or gO) opens this file's list and gS the one of all files
       (Zed Vim mode keys); the Cmd-P palette lists both (type "symbols"), and outside
       the code and the tree it has "symbols in all files". They have no Cmd keys.
       "types in all files" in the Cmd-P palette (IntelliJ: Go to Type) is the same
       list from the same index with only type declarations: structs, classes, enums,
       unions, interfaces, traits, and type aliases. It has no key of its own.
       From either list the palette's other command switches the filter and keeps the
       query. Enter, Esc, Ctrl-O, and the Preview switch work the same in both.
Names: gd goes to the declaration of the name under the cursor, gr lists its uses (Rust,
       Go, Odin, Bash, Swift, Kotlin, TypeScript and TSX; current file only). Names
       match by text, with scopes from the syntax tree: a local wins over a file-level
       name, p.x looks for fields and methods. Several matches open a list (Up/Down,
       Enter jumps, Esc closes); Ctrl-O goes back. Not a language server: no types,
       imports, or other files. Bash: functions and the commands that call them, and
       $variables (every assignment counts as a declaration). Swift and Kotlin: a plain
       x in a type's methods finds its property x (self.x), as in an extension when
       nothing else of that name is declared; p.m() offers every method m of the file.
       TypeScript: a default, namespace, or renamed import declares its name; a plain
       named import (import { x }) is a use of x, so gd on x finds nothing in the file
       and gr lists the import with the calls. A constructor parameter property
       (private r) is a parameter in the constructor and a field for this.r.
       gR lists candidate uses of the name in all listed files of the same language
       (TypeScript and TSX count as one):
       the same name in code (not comments or strings), outside declarations, and not
       shadowed by a local. They are not resolved: another declaration of the same
       name matches too. The search runs in the background, shows rows as it goes,
       follows file changes while open, and reports files skipped (over 8 MiB,
       binary, too slow). On a local name gR says so; gr lists its uses.
       gD looks up the word at the cursor among the declarations of all files (the
       gS index), by exact name: not resolved, gd stays the file's lookup by
       scope. One declaration: the cursor goes there (Ctrl-O comes back). Several:
       the gS list with only them, with file and line (typing there lists
       by name again). None: it says so. It waits while the index is being built or
       updated and runs then, if the cursor did not move.
Preview: every result list (Space f files, Cmd-Shift-F text, gs and gS
       symbols, gd / gr / gR) has a Preview switch: Cmd-Option-P or the "Preview ⌘⌥P"
       button over the list. On, the list is docked under the code (the sidebars stay
       visible) and moving the selection or typing shows the selected place in the
       code, its name or match marked; a file is shown without a tab, a recent-file
       entry, or a jump. Off, the list floats over the code and the selection does not
       move it. Esc goes back to the exact place; Enter or a click keeps the place as
       one jump (Ctrl-O returns). On by default except for files. Each list's choice is
       saved in ~/Library/Application Support/zdit/preferences (or $ZDIT_PREFS).
Keys: after g, z, d, [, ], Space, Space h, or Space b, a pause of half a second shows the keys that can
       follow (a chord typed faster runs at once, with no hint). Space then a pause
       shows the view's own keys in groups, in the code, the tree, the Git sidebar,
       and the gd / gr / gR lists: one line per thing they do, in short (aliases and
       next / previous pairs together), the basic moves last; not the Cmd shortcuts.
       Each line is shown whole; a window too small for all of them says how many
       more. The next key works as usual; Esc cancels.
       Cmd-/ (or Space ? in those views) lists all keys the same way, this view's
       first, and filters them as you type: a key, what it does, a group, or a view
       (Space is a letter there); Esc or Enter goes back to the view as it was. Keys
       cannot be remapped.
Commands: Cmd-P lists the commands of the view (its chords and Cmd / Ctrl-Shift
       shortcuts, one row each with all its keys, in the same groups) and filters them
       as you type: what it does, a key, or a group (Space is a letter there). Enter
       or a click runs the selected one in the view, as its keys would; Esc (or Cmd-P
       again) closes the list and the view is as it was. Up/Down or Ctrl-P/Ctrl-N
       move. Opened from the terminal, the commands are the code's; Esc gives the
       keyboard back to the terminal.
Jumps: Ctrl-O back, Ctrl-I (or Tab in the code) forward again; a new jump after Ctrl-O
       drops the places ahead. * / # find the word under the cursor (whole word).
Review: [ or ] then a key (Esc cancels; pickers and / take [ ] as text).
       ]c [c next / previous Git hunk of the open file (wraps, centered, marked; staged
       and unstaged, untracked as one); in the tree, next / previous changed file,
       selected with its status. Git is read in the background with the sidebar
       hidden too, then kept fresh as files change.
       ]m [m function starts, ]M [M function ends, ]] [[ section starts, ][ [] section
       ends (top-level declarations; Markdown headings), from this file's gs symbols.
       Hunk, function, and section moves are jumps (Ctrl-O). ]b [b next / previous
       tab, ]B [B last / first tab (tab order, not jumps).
       Git gutter: an opened file in a Git folder shows its changes at the left of the
       line numbers, with the Git sidebar hidden too: a green bar on added lines, a
       blue bar on changed lines, a red tick where lines were removed. Staged changes
       are dimmer; a staged change under unstaged edits shows a short dash near its
       place. The first file opened starts one Git read; while a file is shown it
       stays fresh as files and the index change, and other files reuse it. A file
       changed on disk shows no marks until the next read. Not for a commit's diff
       or outside Git.
       d o (or Space h p, preview hunk; not with a selection, where d deletes it)
       shows the Git change at the cursor in place,
       read-only: removed lines as rows between the lines, added working-tree lines
       tinted, with a header that says staged (HEAD → index) or unstaged (index →
       working tree). A staged change of a file with unstaged edits shows its index
       lines as rows too. While shown, ]c [c and the Git sidebar move it; d o or
       Space h p again, or Esc, hides it. The file and the index
       do not change. It waits for a new Git read after the file or the index changes,
       cuts large hunks to fit ("… N more lines"), and needs at least 8 text rows.
       Outline alias: gO as gs. Cmd-R, Cmd-T, Cmd-Shift-R, and Cmd-Option-O are not
       zdit keys.
Zed:   Cmd-Shift-F project search, Cmd-Shift-E show the file in the tree (from the
       tree: back to the code), Cmd-W closes the open panel (picker, search, changes,
       / input), else the active tab. g / also opens project search.
Tabs:  one tab per open file; opening a file that has a tab shows that tab, with its
       cursor and scroll. Cmd-Shift-] / Cmd-Shift-[ next / previous tab (not jumps:
       Ctrl-O / Ctrl-I history is separate). Closing a tab shows the one used before
       it; closing the last one keeps the window and focuses the tree. A middle click
       (the wheel pressed) on a tab closes that tab; another tab closes without being
       shown, and the reader and the jump history stay. At the right, "7/14" counts
       the open files (hover for how many are hidden); when the tabs do not fit, "‹3"
       and "2›" show how many are hidden on each side, and a click shows the next one.
       Space b o (in the code and the tree; Neovim's buffer-only) closes the other tabs
       of this project: the shown file, its place, and the Ctrl-O history stay; the
       terminal, the chat, and other projects are not touched. When other tabs have
       unsaved edits it asks first: Cancel keeps every tab and edit; the answer drops
       those edits. Nothing is saved.
Any:   Space f or Space Space (in the code, the tree, and the Git sidebar; elsewhere
       the Cmd-P palette's "find files by name") finds files by name, Ctrl-O back to
       the previous place, Space e show the current file in the tree, Cmd-B or Cmd-1
       show/hide the tree (Cmd-1 next to Cmd-0 the Git changes and Cmd-9 the history),
       Cmd-Q quit.
Window: Cmd-Shift-N opens a new window on the same folder with the file shown here, at
       the same line and scroll (only the folder, with its README, when no file is
       shown). It is a new zdit process started from this program file; this window,
       its tabs, and its history stay as they are. While a list previews a place, the
       new window opens that place and the list here stays open. A held-down key
       opens one window.
Open:  Cmd-O opens a file or a folder with the system's chooser. A folder is a project of
       this window: shown as it was left when it is open here, else added with its
       README. A file opens in the project of this window that holds it, else in the
       recent project that holds it, else in its folder (both added here). Cancel
       changes nothing; other projects, their edits, and their terminals stay as they
       are.
Projects: a window holds several projects, as in Zed; one is shown. The button after
       the traffic lights (the shown project's initials on its color, its name, and a
       chevron), Cmd-Shift-O (or Cmd-Option-N), or "projects" in Cmd-P lists This Window (the shown one
       has a check mark) and Recent Projects (the folders zdit opened that are not open
       here and still exist), then Open Folder… (the system's folder chooser). Type to
       filter by name or path (Space is a letter); Up/Down choose.
       Enter or a click: a project of this window is shown as it was left (its files,
       tabs, places, tree, Git sidebar, and terminal); a recent or chosen folder is
       added to this window and shown (with its README, as at launch). Cmd-Enter or
       the ↗ button opens the folder in a new window instead (a new zdit process with
       its own terminal; this window stays).
       Cmd-Backspace or the × button closes a project of this window: when its shell
       still runs, zdit asks first (closing ends that shell and its jobs; files are not
       touched); the last project stays (Cmd-Q quits). Esc or a click outside closes
       the list. Keys and clicks go to the shown project only. A hidden project does no
       Git, search, or index work; its file changes are applied when it is shown, and
       its terminal keeps running (jobs go on). Projects are not reopened at the next
       launch. Each normal launch and each added project is recorded (at most 30;
       folders in the system's temporary folders are not) in
       ~/Library/Application Support/zdit/recent-projects (or $ZDIT_RECENT_PROJECTS);
       self-tests, --measure, --shot, and --bench do not. Local folders only.
Panes: Ctrl-B is the window's leader, as in zmux: press it, release, then a key. h j k
       l give the keyboard to the pane at the left, below, above, or right: the folder
       tree, the code, the Git sidebar, the chat pane, and the terminal's groups (only
       panes that show: nothing hidden opens). The chat comes back as it was left, the
       message or the transcript with its cursor and scroll. p goes back to the pane
       that had the keyboard before: after Enter on a file reference in the chat,
       Ctrl-B p returns to the transcript, also with the Git sidebar between them.
       H J K L resize: the divider at that side of the focused pane moves 4 cells (the
       terminal 40 points) so the pane grows that way, within each pane's limits; only
       the tree's edge, the Git sidebar's and the chat's left edges, and the terminal's
       top move (not the chat input's height). The tree and the chat have one edge
       each: H and L move it left and right (in the tree H narrows it, in the chat L). H J K L again, pressed or held, go on
       without Ctrl-B; any other key ends it and goes on as usual, and so does a pause a
       little longer than the system's delay before a held key repeats. Esc cancels.
       While it waits (2 s at most) the status bar says what it takes. In a list or an
       input over the code (Space f, /, ...) Ctrl-B is not the leader.
Chat:  Cmd-L shows the ZDX chat pane at the right edge and gives it the keyboard (again:
       hides it). It takes a third of the window (40 to 72 cells); drag its left edge
       (or Ctrl-B H / L) to set any width from 30 cells up to one that leaves a few
       columns of code. The speech bubble in the status bar,
       left of the Changes button, shows the pane with the keyboard or hides it (filled,
       with an accent line, while the pane is shown); it attaches no selected code. It
       talks to the ZDX engine service (zdx service start engine;
       $ZDX_HOME/run/engine.sock): ZDX works in this folder
       with its usual tools and settings, as in its terminal chat. Enter sends,
       Shift-Enter or Option-Enter adds a line, Cmd-V pastes; the reply streams in with
       its tool calls (✓ done, ✗ failed). Ctrl-C stops the running turn, Cmd-W or Cmd-L
       hides the pane. In Insert mode Up/Down, PageUp/PageDown, Home/End, and the
       wheel scroll the transcript. Esc gives Normal mode (below); Esc again gives the
       keyboard to the code (a click in the pane takes it again).
       @ at a word's start (Insert mode) lists this project's threads and files; type
       to filter, Up/Down or Ctrl-N/Ctrl-P choose, Enter or Tab puts the reference in
       (a file as its path in backquotes, a thread as its id and title: ZDX reads
       them itself),
       Esc keeps the @ as text. Nothing else is sent with the message.
       File references in the text (src/app.odin, src/app.odin:12, path:12-20,
       path#L12, absolute paths in the folder) are underlined: a click opens the file
       at that line (Ctrl-O comes back). Cmd-N starts a new conversation. Tab shows
       Threads: this project's recent conversations (as the engine lists them, the
       newest 8): Enter or a click shows one with its history and continues it; one
       the engine does not let an editor continue (a worker's) is shown read-only;
       n new, r reload. A thread that runs elsewhere (the TUI, the bot) streams here
       too. Each project of the window has its own chat.
       Model: the status line's right end shows what the thread runs (its model, or
       mode:<name> → its model). Ctrl-L (or a click on it) lists the default, the
       configured modes, and the models; Ctrl-T the thinking levels of the current
       model. Type to filter, Up/Down choose, Enter picks, Esc goes back. A pick is
       stored on this thread and applies from its next message; in a new conversation
       it waits for the first one. Default clears the thread's own model and level.
       Other threads and the ZDX config are not changed. A model keeps the thinking
       level shown when it has it.
       Code: with code selected (v or V, or a drag), Cmd-L puts a chip of it (the file's
       name and lines, e.g. cart.py:19–27) at the message's cursor and gives the
       keyboard back to the message right after it; nothing is sent. The exact text is
       kept, partial lines too. Esc Esc gives the keyboard to the code and the message's
       cursor waits there, so text and chips mix: type, Esc Esc, select, Cmd-L, type
       on (moved in Normal mode first: the chip goes before the cursor's character).
       Cmd-Shift-> (Cmd-Shift-.) does the same as Cmd-L with code selected; with
       nothing selected it only says so: it never opens or hides the pane.
       In the message a chip is one character: Left/Right and Option-Left/Right step
       over it, Backspace or Delete removes it. With the cursor on a chip (just after
       it, else just before it), Ctrl-E shows its code in place of the transcript
       (Up/Down scroll, Esc back) and Ctrl-G opens it in the code at its place; Cmd-L
       comes back to the message where it was. A click on a chip opens it too. Enter
       sends the question with the chips in place: in the message's own text each chip
       is a Markdown link and its code a <zdit-selection v="2" ...> block after the
       question (the format is documented in navcore/selection_text.odin), so the
       model, the ZDX terminal chat, and other surfaces read it as written; messages
       from before (v="1") still show their code. In the transcript a sent chip shows
       as ▸name:lines in its place: its name opens the file there, ▸ shows its saved
       text under the message (also when the file changed since); Ctrl-E with the
       cursor on no chip shows or hides all of them.
       The input takes 1 to 6 rows by its text. Option-Up / Option-Down make it a row
       taller / shorter (down to one; the transcript keeps two), Option-0 gives it back
       to its text; or drag the line over it, and double-click that line to reset.
       Modes: a small part of Vim, not all of it. The input starts in Insert mode
       (keys type; the status line says INSERT). Esc gives Normal mode (NORMAL): in
       the message h j k l (and the arrows, Backspace), w b e, 0 ^ $, f F t T ; ,,
       gg G (12G: line 12) move (h l w b e 0 $ f t as in the code);
       v and V select characters or lines (VISUAL, V-LINE; motions extend it, a chip
       is one character): y copies it to the chat's register (p puts it back, chips
       too), Cmd-C to the clipboard (each chip as its reference, e.g.
       src/cart.py:19:1-27:1), d or x deletes it, c changes it, X D Y C S take whole
       lines, Esc ends it; x X delete a character, D C to the line's end, s S; d c y take a
       motion (w b e 0 ^ $ h l j k) or double (dd cc yy), with a count before either
       (2dw, d2w, 3x); p P put what d, c, or y took, after or before (whole lines for
       dd/yy; chips too); u undoes (a stretch of Insert typing is one change) and
       Ctrl-R redoes; i a I A o O type again (before, after, line start, line end, a
       new line below, above). A chip is one character and one word. Deleted and
       copied text stays in the chat (not the clipboard). Enter sends in both modes.
       k on the message's first line goes up into the transcript (VIEW), read-only,
       with a cursor on a character: h l w b e 0 ^ $ f F t T ; , move as in the code
       (with a count, on the transcript's lines, across wrapped rows); j k (and the
       arrows), Ctrl-D Ctrl-U move by the rows shown and keep the column; gg G go to
       the first and last row. v and V select characters or lines (VISUAL, V-LINE),
       motions extend the selection, y or Cmd-C copies it to the clipboard (a wrapped
       row adds no line break), Esc cancels. Enter opens the file reference or chip
       under the cursor, else the next one on its row; za shows or hides that chip's
       code; yy copies the cursor's line. j on the last row, or i a I A o O, go back
       to the message. Edits there are refused: sent messages never change.
       Pipe tables in messages show as aligned cells (│ between columns, a rule under
       the header, long cells wrapped, links as their underlined label); a table the
       pane cannot hold, or with a row of more cells than its header, stays text. The
       cursor and selections move over what is drawn and copy the Markdown source. On
       a link the status line shows its target; Enter or a click opens it: a project
       file in the code, an http or https address in the browser, nothing else.
       / in the transcript finds literal, case-sensitive text in this thread's whole
       transcript (rows off screen too, and a table link's hidden target), as / in the
       code: every match is marked while it is typed, the view shows the next one
       after the cursor, and the matches shown get a letter that goes there. Enter
       goes to the next match, n/N go on (wrapping), Esc while typing puts the cursor
       and the view back. A match in a link's target shows on its label with the target
       in the status line; nothing opens. Esc then hides the marks, n/N show them again.
       / does not search the message being typed or other threads.
       Shift-Tab (in Insert or Normal mode, on any line of the message) goes to the
       transcript at the place last read in this thread (the first time: the lowest
       row shown); Shift-Tab there goes back to the message, its cursor and mode as
       they were. Plain Tab still shows Threads. Ctrl-D and Ctrl-U also scroll the transcript from the message. Esc in
       Normal mode gives the keyboard to the code. Cmd-L (and a click in the input)
       comes back in Insert mode, where typing stopped when nothing moved since.
Terminal: Cmd-J (or the >_ button in the status bar) shows a shell in a panel under the
       code, as wide as the window, and gives it the keyboard; Cmd-J again hides the
       panel. The shell (the login shell, in the folder) starts the first time and
       keeps running, with its jobs, while the panel is hidden. Ctrl-` + "`" + ` moves the
       keyboard to the terminal and back to the code (with the panel hidden: shows it).
       A click picks the pane; drag the line above the panel to resize it.
       With the panel shown, Cmd-N starts a new shell in a new tab, and Cmd-D splits
       the terminal right: a second group of tabs beside the first (two groups at
       most; the window needs 400 points for it). Cmd-N adds to the group that has the
       keyboard. With more than one shell each group has a tab bar (the shell's title,
       else "Terminal N"; the shown tab underlined, in the accent color while it has
       the keyboard); a click on a tab shows it, a click on a shell gives it the
       keyboard. Hidden tabs and the hidden panel keep their shells and jobs running.
       Cmd-W in the terminal closes the shown tab and ends its shell (the next tab of
       the group is shown; with the last shell the panel closes). It asks first when
       something may still run there: a command in the foreground, a job in the
       background or stopped, or a shell zdit cannot match to its tab (two tabs opened
       within a fraction of a second); Cancel keeps it all. Cmd-J hides without ending
       anything. Other tabs and projects are not touched.
       Ctrl-B is the window's leader here too (Panes, below); its groups are panes side
       by side (each keeps its shown tab; nothing is split or opened). Ctrl-B Ctrl-B
       sends one Ctrl-B to the shell; any key that is not the leader's cancels it and
       goes to the shell as usual. Plain Ctrl-H and Ctrl-L go to the shell as before.
       In the terminal, keys go to the shown shell of that group (Cmd-C copies its
       selection, Cmd-V pastes, Cmd-K clears) except Cmd-J, Ctrl-` + "`" + `, Cmd-N,
       Cmd-D, Cmd-W, Cmd-Q, Cmd-Shift-N, Cmd-B, and Cmd-Shift-] /
       Cmd-Shift-[; Cmd-P (the command palette), Cmd-O, Cmd-Shift-O, Cmd-Shift-F,
       Cmd-0, Ctrl-Shift-G, Cmd-Shift-E, Cmd-Option-N, and
       Cmd-/ give the keyboard to the code and open their view there. When a shell
       exits its tab closes (its group too when it was the last one there); with the
       last shell the panel closes and the next Cmd-J starts a new one. Each project
       of the window has its own panel, tabs, and shells. Settings: the Ghostty
       config, then ~/Library/Application Support/zdit/ghostty (or
       $ZDIT_GHOSTTY_CONFIG).

  --line N[:COL]  with a file: put the cursor on line N (screen column COL), centered
              unless --top is given
  --top N     with --line: line N is the first line shown
  --          the arguments after it are the folder and the file, also when they start
              with -
  --from-app  zdit.app's start script: wait for the launch event; files from Finder (or
              open -a zdit) open one window each, on the file's Git project (else its
              folder), this window the first one's. With ZDIT_LAUNCH_PROBE=<file> (open
              --env), it writes what it would open there and quits, with no window
              (a check of the install: open -g -n --env ZDIT_LAUNCH_PROBE=... -a zdit f)
  --measure   file only, no tree: scripted keys, print launch and key-to-present timings
  --shot      file only, no tree: save the first frame (device pixels) as PNG, with
              syntax colors (waits up to 5 s for highlighting)
  --check-colors  file only: render the file and check that each highlighted token on
              screen is drawn in its kind's color; exit 0 when all pass
  --selftest  drive the folder UI with posted key events, check the state, exit 0 on pass
              (with a file: walk the tree to it, open it, use Space f, Ctrl-O, Space e, Cmd-B)
  --selftest-refresh  write test files into an empty folder, open them, then change them
              from a shell (in-place write, rename over, delete, recreate, add) and check
              that zdit shows each change
  --selftest-changes  make a Git repository with staged, unstaged, untracked, and
              deleted changes in an empty folder, open the changes view, jump to
              staged and unstaged hunks, Ctrl-O back, then stage and edit from a shell
              and check that the view refreshes
  --selftest-visual  write a sample file into an empty folder, then select with v / V,
              copy with y and Cmd-C to a private pasteboard, change the file from a
              shell while selecting, search with / and hide the matches with Esc, and
              check text, pixels, and the system clipboard
  --selftest-keys  write sample files into an empty folder and drive Ctrl-O / Ctrl-I /
              Tab, * and #, Space f, Cmd-P, Cmd-Shift-F, Cmd-Shift-E, g /, and Cmd-W on each
              panel through the key handler; the last Cmd-W must quit
  --selftest-memory  write sample files into an empty folder and repeat a round of
              redraws (scrolling, picker, project search, changes, symbols, tabs, tree,
              an external edit) 40 times; check that the main thread's temporary
              allocator does not grow, and report resident size and footprint
  --selftest-mouse  make a small Git folder in an empty folder and drive the mouse with
              Core Graphics events posted to this process at screen points: tree
              clicks, tabs, scrolling, hover, code click / drag / double-click /
              Shift-click, Cmd-C, sidebar resize, the ignored toggle, and the
              status bar's sidebar button (tooltip, hide, show after a resize), and
              the scroll bars (thumb drags, a track click, sideways scrolling)
  --selftest-grep  open the file, search the project for <text> with Ctrl-Shift-F, check
              every match against the files, jump to one, Ctrl-O back, refine the query
  --bench     headless: file list, fuzzy match, tree build, project symbol index, and
              file load timings
Env: ZDIT_FONT_SIZE (points), ZDIT_GHOSTTY_CONFIG (terminal settings file),
     ZDIT_RECENT_PROJECTS (the recent projects file), ZDIT_GH (the gh program for the
     PRs tab; default: gh in PATH, else /opt/homebrew/bin, else /usr/local/bin),
     ZDIT_FONTS (jetbrains-sf, the default: JetBrains Mono for code, SF Pro for names,
     paths, and labels in the tree and the lists; system: SF Mono everywhere, the
     earlier look. JetBrains Mono is built in; if it cannot be read, SF Mono is used).`)
}

// The file a launch shows: the one named, else in a normal session the folder's README
// (navcore/readme.odin). False when the named file cannot be read (the reason is in
// app.message).
// `zdit <file>` (also the windows of Finder's files): file-first, on the file's project
// (its Git work tree, else its folder). A folder, or a folder and a file, as before.
lone_resolve :: proc(opt: ^Options) {
	if len(opt.file) == 0 && !opt.lone && os.exists(opt.dir) && !os.is_dir(opt.dir) {
		if r, rel, ok := finder_project(opt.dir); ok {
			opt.dir, opt.file, opt.lone = r, rel, true
		}
	}
}

launch_open :: proc(app: ^nav.App, opt: Options, normal: bool) -> bool {
	if len(opt.file) > 0 && !opt.selftest {
		if !nav.open_path(app, opt.file) {
			return false
		}
		app.mode = .Normal
		app.message = ""
	} else if len(opt.file) == 0 && normal {
		nav.open_default_file(app)
	}
	return true
}

run :: proc(opt: Options, t_main: f64) -> int {
	NS.scoped_autoreleasepool()
	launch: Launch
	launch.main = t_main
	launch.start, _ = perf.process_start()

	opt := opt
	if opt.refresh {
		if !refresh_setup(opt.dir) {
			return 1
		}
		opt.selftest = true
		opt.file = REFRESH_TARGET
	}
	if opt.visual && !visual_setup(opt.dir) {
		return 1
	}
	if opt.keys && !keys_setup(opt.dir) {
		return 1
	}
	if opt.memory && !memory_setup(opt.dir) {
		return 1
	}
	if opt.mouse && !mouse_setup(opt.dir) {
		return 1
	}
	if opt.changes {
		if !changes_setup(opt.dir) {
			return 1
		}
		opt.selftest = true
		opt.file = CHANGES_TARGET
	}
	// From zdit.app: Finder's files decide what this window opens (finder.odin).
	launched := false
	if opt.from_app {
		app := NS.Application_sharedApplication()
		probe, probing := os.lookup_env("ZDIT_LAUNCH_PROBE", context.allocator)
		if probing {
			finder_spawn = finder_probe_spawn // record, start nothing
		} else {
			app->setActivationPolicy(.Regular)
		}
		launched = finder_launch_wait(app, &opt)
		if probing {
			return finder_probe_write(probe, opt)
		}
	}
	lone_resolve(&opt)
	root, err := os.get_absolute_path(opt.dir, context.allocator)
	if err != nil || !os.is_dir(root) {
		fmt.eprintfln("zdit: not a directory: %s", opt.dir)
		return 1
	}
	st := state_new()
	measure, shot := opt.measure, opt.shot
	still := len(shot) > 0 || opt.colors // one frame, then exit
	// --measure and --shot keep the earlier single-file view, so timings stay comparable.
	if measure || still {
		nav.app_init_viewer(&st.app, root)
	} else if opt.lone {
		nav.app_init_lone(&st.app, root) // its project when a command needs it
	} else {
		nav.app_init(&st.app, root)
	}
	if opt.bench {
		return run_bench(&st.app)
	}
	// The user's preferences, only for a normal session: timings and self-tests run with
	// the defaults and never write the file.
	normal := !(measure || still || opt.selftest || opt.visual || opt.keys || opt.memory || opt.mouse)
	if normal {
		st.app.prs.source = nav.prs_github_source() // the PRs tab (Cmd-8); new sessions copy it
		nav.prefs_load(&st.app, prefs_path())
		// The recent projects: this folder first (not a temporary folder).
		nav.projects_init(&st.app, recent_projects_path())
		if !opt.lone {
			nav.recent_add(st.app.projects.path, root) // file-first: once its project opens
		}
		if !opt.lone && len(opt.file) == 0 {
			nav.changes_auto_show_arm(&st.app) // a folder opened: its changes, when it has some
		}
	}
	if !launch_open(&st.app, opt, normal) {
		fmt.eprintfln("zdit: %s", st.app.message)
		return 1
	}
	if opt.selftest {
		st.test = selftest_make(opt.file, opt.shots)
		st.test.refresh = opt.refresh
		st.test.changes = opt.changes
		st.test.grep = opt.grep
		st.test.root = root
	}
	st.app.copy = clipboard_copy
	st.app.open_url = web_url_open
	st.app.paste = paste_text
	if opt.visual {
		st.vtest = vtest_make(root, opt.shots)
	}
	if opt.keys {
		st.ktest = ktest_make(root)
	}
	if opt.memory {
		st.mtest = mtest_make(root)
	}
	if opt.mouse {
		st.mstest = mstest_make(root, opt.shots)
	}
	// Wake the event loop when a file's syntax colors are ready.
	st.app.hl.notify = proc() {
		perf.post_app_event()
	}

	app := NS.Application_sharedApplication()
	app->setActivationPolicy(.Regular)
	launch.app = perf.now()

	device := MTL.CreateSystemDefaultDevice()
	launch.device = perf.now()
	if device == nil || !renderer_init(&st.r, device) {
		fmt.eprintln("zdit: Metal is not available")
		return 1
	}
	launch.shaders = perf.now()

	rect := NS.Rect{{0, 0}, {1200, 800}}
	style := NS.WindowStyleMaskTitled | NS.WindowStyleMaskClosable | NS.WindowStyleMaskMiniaturizable | NS.WindowStyleMaskResizable
	st.window = NS.Window.alloc()->initWithContentRect(rect, style, .Buffered, false)
	st.window->center()
	st.window->setReleasedWhenClosed(false)
	msgSend(nil, st.window, "setAnimationBehavior:", NS.Integer(2)) // NSWindowAnimationBehaviorNone
	// The content view frames the navigator's view and, after Cmd-J, the terminal's.
	the_state = st
	window_guard_install(st) // the close button asks before unsaved edits go
	st.term.dir = root
	st.term.notify = proc() {
		perf.post_app_event(TERMINAL_WAKE_EVENT)
	}
	defer for s in st.sessions {
		terminal_destroy(&s.term)
	}
	content := container_view_new(msgSend(NS.Rect, st.window->contentView(), "frame"))
	content->setWantsLayer(true)
	st.window->setContentView(content)
	set_layer_color(content, C_BG)
	st.view = NS.View.alloc()->initWithFrame(content->bounds())
	content->addSubview(st.view)
	mouse_init(st)
	chrome_init(st)

	st.layer = CA.MetalLayer.layer()
	st.layer->setDevice(device)
	st.layer->setPixelFormat(.BGRA8Unorm)
	st.layer->setFramebufferOnly(!still && len(opt.shots) == 0)
	st.layer->setMaximumDrawableCount(3)
	msgSend(nil, st.layer, "setContentsGravity:", NS.AT("topLeft"))
	st.view->setLayer(st.layer)
	st.view->setWantsLayer(true)
	st.scale = f64(st.window->backingScaleFactor())
	msgSend(nil, st.layer, "setContentsScale:", NS.Float(st.scale))
	launch.window = perf.now()

	size_pt := f64(DEFAULT_FONT_SIZE)
	if s, ok := os.lookup_env("ZDIT_FONT_SIZE", context.temp_allocator); ok {
		if v, ok2 := strconv.parse_f64(s); ok2 && v >= 6 && v <= 72 {
			size_pt = v
		}
	}
	env, env_set := os.lookup_env("ZDIT_FONTS", context.temp_allocator)
	fonts, warning := font_set_from_env(env, env_set)
	if len(warning) > 0 {
		fmt.eprintln(warning)
	}
	glyph_cache_init(&st.r.gc, device, size_pt, st.scale, fonts)
	launch.font = perf.now()

	if !launched {
		finder_install(app) // Finder's files open new windows
		app->finishLaunching()
	}
	finder_started = true
	if measure || len(shot) > 0 || opt.selftest || opt.visual || opt.keys || opt.memory || opt.mouse {
		perf.show_without_focus(st.window)
		st.unfocused = true
	} else {
		st.window->makeKeyAndOrderFront(nil)
		app->activateIgnoringOtherApps(true)
	}
	// Commit the window to the window server now, so the first drawable is not dropped.
	CA.transaction_flush()
	launch.shown = perf.now()

	update_size(st)
	l := layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	if opt.line > 0 && st.app.doc != nil && !opt.selftest {
		// After the first layout, so --top holds for this window's rows.
		nav.view_restore(&st.app, opt.line - 1, opt.col - 1, opt.top - 1)
		l = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	capture: Capture
	if still {
		wait_for_highlight(&st.app, 5)
		l = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
	}
	first := render(&st.r, st.layer, &st.app, l, 0, 0, &capture if still else nil)
	launch.first_commit = perf.now()
	if still {
		code := 0
		if opt.colors {
			code = check_colors(st, &capture, l) // reads BGRA, so before save_capture
		}
		if len(shot) > 0 {
			code = max(code, save_capture(&capture, shot))
		}
		return code
	}
	// After the first frame, so the icon decode stays out of the launch path.
	app_icon_set(app)
	if normal {
		caret_init(&st.caret)
	}

	script: ^perf.Key_Script
	if measure {
		script = perf.script_make(perf.window_number(st.window))
		fmt.printfln("WINDOW %d", script.window_number)
		perf.script_start(script)
	}

	for !st.quit {
		NS.scoped_autoreleasepool()
		// Frame scratch (fmt.tprintf, sort keys, ...) lives for one pass of this loop.
		// Nothing kept across passes may point into it; worker threads have their own.
		free_all(context.temp_allocator)
		if nav.app_tick(&st.app) {
			st.dirty = true
		}
		if st.test != nil && !st.test.started && st.app.files_done {
			selftest_start(st)
		}
		if st.vtest != nil && !st.vtest.started && st.app.files_done {
			vtest_start(st)
		}
		if st.ktest != nil && !st.ktest.started && st.app.files_done {
			ktest_start(st)
		}
		if st.mtest != nil && !st.mtest.started && st.app.files_done {
			mtest_start(st)
		}
		if st.mstest != nil && !st.mstest.started && st.app.files_done {
			mstest_start(st)
		}
		if caret_update(st, perf.now(), caret_window_key(st)) {
			st.dirty = true // the caret's blink changed phase
		}
		wait := NS.Date.distantFuture()
		if st.dirty {
			wait = NS.Date.distantPast()
		} else if st.app.has_files && !st.app.files_done {
			wait = NS.Date_dateWithTimeIntervalSinceNow(0.016) // poll the background file list
		} else {
			// One timed wait for the which-key hint or the History sizes; nothing runs
			// until the first is due.
			d, ok := nav.key_hint_wait(&st.app)
			if sd, sok := nav.history_stats_wait(&st.app); sok && (!ok || sd < d) {
				d, ok = sd, true
			}
			if ld, lok := leader_wait(st); lok && (!ok || ld < d) {
				d, ok = ld, true // the terminal leader's timeout: its hint goes
			}
			if st.caret.next >= 0 {
				if cd := time.Duration(st.caret.next * f64(time.Second)); !ok || cd < d {
					d, ok = cd, true // the caret's next blink
				}
			}
			if ok {
				wait = NS.Date_dateWithTimeIntervalSinceNow(NS.TimeInterval(time.duration_seconds(d)) + 0.002)
			}
		}
		ev := app->nextEventMatchingMask(NS.EventMaskAny, wait, NS.DefaultRunLoopMode, true)
		for ev != nil {
			if ev->type() == .KeyDown {
				handle_key(st, ev)
			} else if ev->type() == .KeyUp {
				terminal_key_up(&st.term, ev)
				app->sendEvent(ev)
			} else if ev->type() == .FlagsChanged {
				terminal_flags(&st.term, ev, st.term.keys)
				app->sendEvent(ev)
			} else if ev->type() == .ApplicationDefined && ev->subtype() == TERMINAL_WAKE_EVENT {
				terminal_tick(&st.term)
				sessions_background(st)
			} else if ev->type() == .ApplicationDefined && ev->subtype() == SELFTEST_EVENT && st.test != nil {
				selftest_check(st, int(ev->data1()))
			} else if ev->type() == .ApplicationDefined && ev->subtype() == VISUAL_TEST_EVENT && st.vtest != nil {
				vtest_check(st, int(ev->data1()))
			} else if ev->type() == .ApplicationDefined && ev->subtype() == KEYS_TEST_EVENT && st.ktest != nil {
				ktest_check(st, int(ev->data1()))
			} else if ev->type() == .ApplicationDefined && ev->subtype() == MEMORY_TEST_EVENT && st.mtest != nil {
				mtest_check(st, int(ev->data1()))
			} else if ev->type() == .ApplicationDefined && ev->subtype() == MOUSE_TEST_EVENT && st.mstest != nil {
				mstest_check(st, int(ev->data1()))
			} else {
				if !terminal_mouse_event(st, ev) {
					mouse_event(st, ev)
				}
				app->sendEvent(ev)
			}
			ev = app->nextEventMatchingMask(NS.EventMaskAny, NS.Date.distantPast(), NS.DefaultRunLoopMode, true)
		}
		palette_after(st)
		projects_after(st)
		tabs_after(st)
		prs_after(st)
		branches_after(st)
		pane_track(st) // the pane the keyboard was in before (Ctrl-B p)
		chrome_tick(st)
		terminal_loop(st)
		sessions_background(st)
		app->updateWindows()
		if !msgSend(NS.BOOL, st.window, "isVisible") {
			break
		}
		if update_size(st) {
			st.dirty = true
		}
		if st.dirty {
			l = layout(&st.app, &st.r.gc, st.px_w, st.px_h)
			st.layout = l
			caret_update(st, perf.now(), caret_window_key(st)) // a new focus shows it at once
			st.r.term_shown = st.term.shown
			st.r.leader_hint = leader_hint(st)
			render(&st.r, st.layer, &st.app, l, st.input_t, st.handled_t)
			chrome_sync(st)
			st.dirty = false
			st.input_t = 0
			st.handled_t = 0
		}
		if st.mtest != nil {
			mtest_frame_done(st)
		}
		if script != nil && perf.script_done(script) {
			break
		}
	}
	if st.test != nil {
		return selftest_finish(st)
	}
	if st.vtest != nil {
		return vtest_finish(st)
	}
	if st.ktest != nil {
		return ktest_finish(st)
	}
	if st.mtest != nil {
		return mtest_finish(st)
	}
	if st.mstest != nil {
		return mstest_finish(st)
	}
	if script != nil {
		// Let the last presented handlers arrive.
		deadline := perf.now() + 0.5
		for perf.now() < deadline {
			last := (st.r.frame_count - 1) % MAX_FRAME_RECORDS
			if sync.atomic_load(&st.r.frames[last].presented) != 0 {
				break
			}
			time.sleep(5 * time.Millisecond)
		}
		launch.first_present = sync.atomic_load(&st.r.frames[first].presented)
		if perf.key_lines_enabled() {
			fmt.printfln("LAUNCH %.6f %.6f", launch.start, launch.first_commit)
		}
		report(st, script, launch)
	}
	return 0
}

// Tracks the content size in device pixels and the backing scale.
update_size :: proc(st: ^State) -> bool {
	scale := f64(st.window->backingScaleFactor())
	b := st.view->bounds()
	w := int(f64(b.size.width) * scale + 0.5)
	h := int(f64(b.size.height) * scale + 0.5)
	changed := false
	if scale != st.scale {
		st.scale = scale
		msgSend(nil, st.layer, "setContentsScale:", NS.Float(scale))
		glyph_cache_set_scale(&st.r.gc, scale)
		changed = true
	}
	if w != st.px_w || h != st.px_h {
		st.px_w = w
		st.px_h = h
		st.layer->setDrawableSize(NS.Size{NS.Float(w), NS.Float(h)})
		changed = true
	}
	return changed
}

// The table's name for a Cmd or Ctrl-Shift key ("Cmd-Shift-R", "Cmd-/") or Ctrl-`, or
// "" for other keys. With Shift or Option the key is named by its key code (US
// positions): they change the character. Without them the character is used, as the
// user's layout types it (charactersIgnoringModifiers). Ctrl-` is the key left of 1,
// named by its key code too (` is a dead key on some layouts).
global_spec :: proc(cmd, ctrl, option, shift: bool, code: u16, chars: string, buf: []u8) -> string {
	grave := ctrl && !cmd && !option && !shift && code == KEY_GRAVE
	if !cmd && !(ctrl && shift) && !grave {
		return ""
	}
	name := chars
	if shift || option || grave || code == KEY_RETURN || code == KEY_KEYPAD_ENTER || code == KEY_DELETE {
		name = us_key_name(code) // Return and Delete type control characters
	}
	if len(name) == 0 {
		return ""
	}
	upper: [8]u8
	if len(name) == 1 && name[0] >= 'a' && name[0] <= 'z' {
		upper[0] = name[0] - 32
		name = string(upper[:1])
	}
	return fmt.bprintf(buf, "%s%s%s%s%s", "Cmd-" if cmd else "", "Ctrl-" if ctrl else "", "Option-" if option else "", "Shift-" if shift else "", name)
}

// The key at a macOS key code on a US keyboard, as the table names it; "" for others.
us_key_name :: proc(code: u16) -> string {
	NAMES := [?]string {
		0 = "A", 1 = "S", 2 = "D", 3 = "F", 4 = "H", 5 = "G", 6 = "Z", 7 = "X", 8 = "C", 9 = "V",
		11 = "B", 12 = "Q", 13 = "W", 14 = "E", 15 = "R", 16 = "Y", 17 = "T", 18 = "1", 19 = "2",
		20 = "3", 21 = "4", 22 = "6", 23 = "5", 24 = "=", 25 = "9", 26 = "7", 27 = "-", 28 = "8",
		29 = "0", 30 = "]", 31 = "O", 32 = "U", 33 = "[", 34 = "I", 35 = "P", 36 = "Enter", 37 = "L", 38 = "J",
		39 = "'", 40 = "K", 41 = ";", 42 = "\\", 43 = ",", 44 = "/", 45 = "N", 46 = "M", 47 = ".",
		50 = "`", 51 = "Backspace", 76 = "Enter",
	}
	return NAMES[code] if int(code) < len(NAMES) else ""
}

KEY_RETURN :: 36
KEY_DELETE :: 51 // Backspace
KEY_KEYPAD_ENTER :: 76

CHAT_ATTACH_HINT :: "no code selected: select it in the code (v, V, or a drag), then Cmd-Shift-> or Cmd-L adds it to the chat"

// Runs a global shortcut of the table (nav.BINDINGS).
run_global :: proc(st: ^State, act: nav.Key_Action, repeat: bool) {
	if k, ok := nav.global_event(act); ok {
		nav.handle_event(&st.app, k)
		return
	}
	#partial switch act {
	case .Quit:
		if confirm_drop_all(st, "Quit zdit", st.sessions[:]) {
			st.quit = true
			st.quit_by_key = true
		}
	case .Save:
		edit_save_key(st)
	case .PR_Review:
		nav.prs_review_request(&st.app, 0)
	case .PR_Leave:
		review_leave(st)
	case .PR_Update:
		nav.prs_review_check(&st.app, true)
	case .PR_Remove:
		nav.prs_review_remove_check(&st.app)
	case .PR_Viewed:
		nav.prr_toggle_viewed_shown(&st.app)
	case .PR_File_Next, .PR_File_Prev:
		nav.prr_file_step(&st.app, act == .PR_File_Next)
	case .PR_Submit:
		if st.app.prs.review.on {
			nav.prr_submit_open(&st.app)
		} else {
			nav.set_message(&st.app, "submit: open a PR review first (the PRs tab, Cmd-8, w)")
		}
	case .Paste:
		if !nav.prr_compose_paste(&st.app) {
			nav.edit_paste(&st.app)
		}
	case .Chat_Toggle:
		if !repeat {
			// With code selected: attach it to the message being typed (nothing is
			// sent). Else show or hide the pane.
			if !nav.chat_attach_selection(&st.app) {
				nav.chat_toggle(&st.app)
			}
			if st.app.chat.keys {
				chat_take_keys(st)
			}
		}
	case .Chat_Attach:
		// Cmd-Shift-> (Cmd-Shift-.): only the attach half of Cmd-L. Without a selection
		// it says how, and the pane stays as it is.
		if !repeat {
			if nav.chat_attach_selection(&st.app) {
				chat_take_keys(st)
			} else if st.app.chat.keys {
				nav.chat_set_status(&st.app.chat, CHAT_ATTACH_HINT, false)
			} else {
				nav.set_message(&st.app, "%s", CHAT_ATTACH_HINT)
			}
		}
	case .Close:
		if st.app.chat.keys {
			nav.chat_hide(&st.app) // the chat pane has the keyboard: it closes, as a panel
			return
		}
		// Closes the focused panel first, else the active tab. Only single-file mode
		// (no folder, no tabs) closes the window; in a folder Cmd-Q quits.
		if nav.close_panel(&st.app) {
			return
		}
		if d := st.app.doc; d != nil && nav.tab_index(&st.app, d) >= 0 && !confirm_drop_doc(st, &st.app, d) {
			return
		}
		if !nav.tab_close(&st.app) && confirm_drop_all(st, "Quit zdit", st.sessions[:]) {
			st.quit = true
			st.quit_by_key = true
		}
	case .Copy:
		if st.app.mode == .Normal {
			nav.visual_copy(&st.app)
		}
	case .New_Window:
		if !repeat {
			new_window(st)
		}
	case .Open_Chooser:
		if !repeat {
			open_chooser(st)
		}
	case .Project_New_Window:
		if !repeat && st.app.projects.open {
			nav.projects_pick(&st.app, true)
		}
	case .Project_Close:
		if !repeat && st.app.projects.open {
			nav.projects_close_selected(&st.app)
		}
	case .Terminal_Toggle:
		if !repeat {
			terminal_toggle(st)
		}
	case .Terminal_Focus:
		if !repeat {
			if !st.term.shown {
				terminal_show(st, true)
			} else {
				terminal_keys(st, !st.term.keys)
			}
		}
	case .Terminal_Split, .Terminal_New_Tab:
		if !repeat {
			if st.split_tab != nil {
				st.split_tab(st, act == .Terminal_Split)
			} else {
				terminal_new_tab(st, act == .Terminal_Split)
			}
		}
	}
}

// After the Cmd-P palette closed: runs the command it left for the app (Cmd-W, Cmd-Q,
// Cmd-J, ...). Opened from the terminal (the navigator took the keyboard for it), the
// command runs as the terminal would: Esc, and the commands that keep the terminal's
// keyboard (terminal_route .App), give it back; Cmd-W hides the panel; the others stay in
// the code. Never typed into the shell.
palette_after :: proc(st: ^State) {
	if st.app.keys.open && st.app.keys.run {
		return
	}
	act, app_only, cancelled := nav.palette_take(&st.app)
	from_term := st.term.palette_from
	st.term.palette_from = false
	if from_term && st.term.shown {
		if cancelled || (act != .None && terminal_route(act) == .App) {
			terminal_keys(st, true)
		}
		if act == .Close && app_only {
			terminal_close_tab(st) // as Cmd-W in the terminal
			return
		}
	}
	if app_only {
		run_global(st, act, false)
	}
	if act != .None || cancelled {
		st.dirty = true
	}
}

handle_key :: proc(st: ^State, ev: ^NS.Event) {
	caret_show(st) // a key: the caret shows at once
	defer pane_track(st)
	if !key_owner_take(&st.term, ev->keyCode(), ev->isARepeat()) {
		return
	}
	if st.term.keys {
		terminal_key_down(st, ev)
		return
	}
	// The window's leader (Ctrl-B, terminal_leader.odin) in the code, the tree, the Git
	// sidebar, and the chat pane; the terminal's goes through terminal_key_down.
	if terminal_leader(st, ev->keyCode(), ev->charactersIgnoringModifiers()->odinString(), ev->modifierFlags(), ev->isARepeat()) {
		return
	}
	if st.app.chat.keys && st.app.chat.shown {
		chat_key_down(st, ev)
		return
	}
	flags := ev->modifierFlags()
	if .Command in flags {
		st.dirty = true
		nav.prefix_clear(&st.app) // a count, g, z, Space, [, or ] does not prefix a shortcut
		buf: [48]u8
		spec := global_spec(true, .Control in flags, .Option in flags, .Shift in flags, ev->keyCode(), ev->charactersIgnoringModifiers()->odinString(), buf[:])
		if act := nav.global_action(spec); act != .None {
			run_global(st, act, ev->isARepeat())
		}
		return
	}
	if st.input_t == 0 {
		st.input_t = f64(ev->timestamp())
	}
	st.dirty = true
	app := &st.app
	switch ev->keyCode() {
	case 48: // Tab (Shift-Tab is ignored)
		if .Shift not_in flags && .Control not_in flags {
			nav.handle_event(app, nav.Key.Tab)
		}
	case 53:
		nav.handle_event(app, nav.Key.Escape)
	case 36, 76:
		if .Control in flags && app.mode == .Normal {
			if ev->isARepeat() {
				return // held down: one Ctrl-Enter opens a box; only a new press saves it
			}
			nav.handle_event(app, nav.Key.Assist) // Ctrl-Enter in the code: the inline assistant
		} else {
			nav.handle_event(app, nav.Key.Enter)
		}
	case 51:
		nav.handle_event(app, nav.Key.Backspace)
	case 123:
		nav.handle_event(app, nav.Key.Left)
	case 124:
		nav.handle_event(app, nav.Key.Right)
	case 125, 126: // Down, Up; with Option in the code: Shrink / Extend Selection (expand.odin)
		ctx := nav.key_context(app)
		switch {
		case .Option in flags && (ctx == .Reader || ctx == .Visual) && app.assist.phase == .None:
			nav.handle_event(app, nav.Key.Shrink_Selection if ev->keyCode() == 125 else nav.Key.Expand_Selection)
		case ev->keyCode() == 125:
			nav.handle_event(app, nav.Key.Down)
		case:
			nav.handle_event(app, nav.Key.Up)
		}
	case 116:
		nav.handle_event(app, nav.Key.Page_Up)
	case 121:
		nav.handle_event(app, nav.Key.Page_Down)
	case 117: // forward delete
		nav.handle_event(app, nav.Key.Delete)
	case:
		if .Control in flags && .Shift in flags {
			buf: [48]u8
			spec := global_spec(false, true, .Option in flags, true, ev->keyCode(), "", buf[:])
			if act := nav.global_action(spec); act != .None {
				run_global(st, act, ev->isARepeat())
			}
		} else if .Control in flags {
			buf: [48]u8
			chars := ev->charactersIgnoringModifiers()->odinString()
			if act := nav.global_action(global_spec(false, true, .Option in flags, false, ev->keyCode(), chars, buf[:])); act != .None {
				run_global(st, act, ev->isARepeat()) // Ctrl-`
			}
			switch chars {
			case "l":
				nav.handle_event(app, nav.Key.Ctrl_L) // the inline assistant's model list
			case "o":
				nav.handle_event(app, nav.Key.Ctrl_O)
			case "d":
				nav.handle_event(app, nav.Key.Ctrl_D)
			case "u":
				nav.handle_event(app, nav.Key.Ctrl_U)
			case "p":
				nav.handle_event(app, nav.Key.Ctrl_P)
			case "n":
				nav.handle_event(app, nav.Key.Ctrl_N)
			case "i":
				nav.handle_event(app, nav.Key.Ctrl_I)
			case "r":
				nav.handle_event(app, nav.Key.Ctrl_R)
			case "s":
				// Ctrl-S: as Cmd-S, in the code only (Normal, Insert, a selection); other
				// views keep it free. The terminal gets it before this (handle_key's top).
				if app.mode == .Normal && app.doc != nil {
					edit_save_key(st)
				}
			}
		} else {
			for r in ev->characters()->odinString() {
				// Skip control characters, DEL, and AppKit function-key code points.
				if r >= 32 && r != 0x7f && !(r >= 0xF700 && r <= 0xF8FF) {
					nav.handle_event(app, r)
				}
			}
		}
	}
	st.handled_t = perf.now()
}

save_capture :: proc(c: ^Capture, path: string) -> int {
	px := c.buffer->contentsAsSlice([]u8)[:c.w * c.h * 4]
	for i := 0; i < len(px); i += 4 {
		px[i], px[i + 2] = px[i + 2], px[i] // BGRA -> RGBA
	}
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	if stbi.write_png(cpath, i32(c.w), i32(c.h), 4, raw_data(px), i32(c.w * 4)) == 0 {
		fmt.eprintfln("zdit: cannot write %s", path)
		return 1
	}
	fmt.printfln("wrote %s (%dx%d device pixels)", path, c.w, c.h)
	return 0
}

report :: proc(st: ^State, s: ^perf.Key_Script, l: Launch) {
	scale, fps := perf.screen_info(st.window)
	fmt.printfln("zdit (AppKit + Core Text + Metal), scale %.1f, screen max %d fps, drawable %dx%d", scale, fps, st.px_w, st.px_h)
	ms :: proc(a, b: f64) -> f64 {
		return (b - a) * 1000
	}
	fmt.println("launch (process start = fork time from proc_pidinfo):")
	fmt.printfln("  main() entered            %7.1f ms   CPU timestamp", ms(l.start, l.main))
	fmt.printfln("  NSApplication             %7.1f ms   CPU timestamp", ms(l.start, l.app))
	fmt.printfln("  Metal device              %7.1f ms   CPU timestamp", ms(l.start, l.device))
	fmt.printfln("  shaders + pipeline        %7.1f ms   CPU timestamp", ms(l.start, l.shaders))
	fmt.printfln("  window + layer            %7.1f ms   CPU timestamp", ms(l.start, l.window))
	fmt.printfln("  font + ASCII atlas        %7.1f ms   CPU timestamp", ms(l.start, l.font))
	fmt.printfln("  window shown              %7.1f ms   CPU timestamp", ms(l.start, l.shown))
	fmt.printfln("  first text frame commit   %7.1f ms   CPU timestamp", ms(l.start, l.first_commit))
	if l.first_present > 0 {
		fmt.printfln("  first text frame on glass %7.1f ms   REAL: CAMetalDrawable.presentedTime", ms(l.start, l.first_present))
	} else {
		fmt.println("  first text frame on glass       n/a   (presentedTime was 0; see tools/measure.py)")
	}

	n := perf.script_count(s)
	handled, commit, present, build: [dynamic]f64
	missing := 0
	for i in 0 ..< n {
		t := s.posted[i]
		found := false
		for &f in st.r.frames[:min(st.r.frame_count, MAX_FRAME_RECORDS)] {
			if abs(f.input_t - t) < 1e-4 {
				append(&handled, ms(t, f.handled_t))
				append(&commit, ms(t, f.commit_t))
				append(&build, f.build_ms)
				p := sync.atomic_load(&f.presented)
				if p > 0 {
					append(&present, ms(t, p))
				}
				if perf.key_lines_enabled() {
					fmt.printfln("KEY %d %.6f %.6f %.6f", i, t, f.commit_t, p)
				}
				found = true
				break
			}
		}
		if !found {
			missing += 1
		}
	}
	fmt.printfln("scripted keys: %d posted, %d rendered, %d presented (25 PageDown, 25 PageUp, 20 j; 120 ms apart)", n, len(commit), len(present))
	perf.print_stats("key post -> navcore handled (CPU)", handled[:])
	perf.print_stats("frame build + encode + commit (CPU)", build[:])
	perf.print_stats("key post -> frame committed (CPU)", commit[:])
	perf.print_stats("key post -> presented (REAL presentedTime)", present[:])
	if missing > 0 {
		fmt.printfln("  %d keys had no frame", missing)
	}
}

// $ZDIT_PREFS, else ~/Library/Application Support/zdit/preferences.
prefs_path :: proc() -> string {
	if p, ok := os.lookup_env("ZDIT_PREFS", context.temp_allocator); ok {
		return p
	}
	home, ok := os.lookup_env("HOME", context.temp_allocator)
	if !ok {
		return ""
	}
	return fmt.tprintf("%s/Library/Application Support/zdit/preferences", home)
}
