package navcore

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

import "../syntax"

// Every key zdit understands, in one table (BINDINGS): the keys as typed, what they do,
// and in which views. The which-key hint (a pause after g, z, d, [, ], Space, Space h,
// Space b, or i and a with a selection), the Space overview, the Cmd-/ list, and the Cmd-P palette (keys.odin) show
// it. Prefix chords (g d, z z, ] c, Space e, ...) and the Cmd and Ctrl-Shift shortcuts run through
// it: chord_action and global_action read the table, so what is shown is what runs (the
// palette runs a row's action the same way). Single keys (j, n,
// Enter, ...) are handled by each view's event procedure; keymap_test.odin checks that
// those procedures and the table agree, key by key. Keys cannot be remapped.

// The views, as the table names them. key_context says which one has the keyboard.
Key_Context :: enum u8 {
	Reader, // the code, no selection
	Visual, // the code, with a v / V selection
	Tree,
	Tree_Find, // the tree after f and the typing: n / N (tree_query.odin)
	Tree_Find_Input, // f: typing the name to find
	Tree_Filter, // the tree filtered by /, after the typing
	Tree_Filter_Input, // /: typing the name to keep
	Changes,
	Changes_Find, // the Changes tab after f and the typing: n / N (sidebar_query.odin)
	Changes_Find_Input, // f in Changes: typing the text to find
	Changes_Filter, // the Changes tab filtered by /, after the typing
	Changes_Filter_Input, // / in Changes: typing the path to keep
	History, // the History tab of the Git sidebar
	History_Find,
	History_Find_Input,
	History_Filter,
	History_Filter_Input,
	PRs, // the PRs tab of the Git sidebar (prs.odin)
	PR_Review, // the PRs tab of a PR review session: the PR's files (pr_review.odin)
	PR_Compose, // a review's comment, reply, or submit box: typing (pr_review.odin)
	Branches, // the Branches tab of the Git sidebar (branches.odin)
	Branches_Filter, // the Branches tab filtered by /, after the typing
	Branches_Filter_Input, // / in Branches: typing the name or path to keep
	Files, // Ctrl-P, Space f
	Search, // the / input
	Line_Jump, // the : input
	Grep, // Cmd-Shift-F
	Symbols, // gs
	Project_Symbols, // g S (outside the code and the tree: the Cmd-P palette)
	Locations, // gd / gr with several places
	Project_Uses, // gR
	Keys, // the Cmd-/ list
	Palette, // the Cmd-P command palette
	Projects, // the recent projects list (projects.odin)
	Insert, // the code in Insert mode: keys type (edit.odin)
	Pick, // S: labels on the syntax nodes around the cursor (syntax_select.odin)
}

Key_Contexts :: bit_set[Key_Context]

KEY_CONTEXT_NAMES := [Key_Context]string {
	.Reader          = "reader",
	.Visual          = "selection",
	.Tree            = "folder tree",
	.Tree_Find       = "tree find",
	.Tree_Find_Input = "tree find: typing",
	.Tree_Filter     = "tree filter",
	.Tree_Filter_Input = "tree filter: typing",
	.Changes         = "Git changes",
	.Changes_Find    = "changes find",
	.Changes_Find_Input = "changes find: typing",
	.Changes_Filter  = "changes filter",
	.Changes_Filter_Input = "changes filter: typing",
	.History         = "Git history",
	.History_Find    = "history find",
	.History_Find_Input = "history find: typing",
	.History_Filter  = "history filter",
	.History_Filter_Input = "history filter: typing",
	.PRs             = "pull requests",
	.PR_Review       = "pull request files",
	.PR_Compose      = "pull request box: typing",
	.Branches        = "worktrees and branches",
	.Branches_Filter = "branches filter",
	.Branches_Filter_Input = "branches filter: typing",
	.Files           = "find files",
	.Search          = "/ search",
	.Line_Jump       = ": go to line",
	.Grep            = "find in files",
	.Symbols         = "symbols",
	.Project_Symbols = "all symbols",
	.Locations       = "gd / gr list",
	.Project_Uses    = "gR list",
	.Keys            = "keys",
	.Palette         = "commands",
	.Projects        = "recent projects",
	.Insert          = "insert",
	.Pick            = "S labels",
}

@(private)
READ :: Key_Contexts{.Reader, .Visual}
@(private)
FILTER_LISTS :: Key_Contexts{.Files, .Grep, .Symbols, .Project_Symbols}
@(private)
CMD_LISTS :: Key_Contexts{.Locations, .Project_Uses}
@(private)
RESULT_LISTS :: FILTER_LISTS + CMD_LISTS
// Views without text entry, where Space is a prefix: Space e, Space f, ..., and a pause
// shows every key of the view. In text entry Space is a letter.
SPACE_CONTEXTS :: Key_Contexts{.Reader, .Visual, .Tree, .Tree_Find, .Tree_Filter, .Changes, .Changes_Find, .Changes_Filter, .History, .History_Find, .History_Filter, .PRs, .PR_Review, .Branches, .Branches_Filter, .Locations, .Project_Uses}
// Each tab of the Git sidebar, also while a find goes on (n / N).
@(private)
CHANGES_TAB :: Key_Contexts{.Changes, .Changes_Find}
@(private)
HISTORY_TAB :: Key_Contexts{.History, .History_Find}
@(private)
PRS_TAB :: Key_Contexts{.PRs}
@(private)
PR_FILES :: Key_Contexts{.PR_Review}
// The Branches tab, also while its filter is on (after the typing).
@(private)
BRANCHES_TAB :: Key_Contexts{.Branches, .Branches_Filter}
// The Git sidebar, any tab.
@(private)
SIDEBAR :: CHANGES_TAB + HISTORY_TAB + PRS_TAB + PR_FILES + {.Branches}
// A tab filtered by /, after the typing.
@(private)
SIDEBAR_FILTER :: Key_Contexts{.Changes_Filter, .History_Filter, .Branches_Filter}
// Typing the text of a find or a filter in the sidebar.
@(private)
SIDEBAR_FIND_INPUT :: Key_Contexts{.Changes_Find_Input, .History_Find_Input}
@(private)
SIDEBAR_FILTER_INPUT :: Key_Contexts{.Changes_Filter_Input, .History_Filter_Input, .Branches_Filter_Input}
// The folder tree, also while a find goes on (n / N).
@(private)
TREE :: Key_Contexts{.Tree, .Tree_Find}
@(private)
EVERYWHERE :: ~Key_Contexts{}

// What a chord or a global shortcut runs (key_run, global_event). Single keys are
// .None: their view's event procedure handles them.
Key_Action :: enum u8 {
	None,
	First_Line, // g g in the reader (12gg: line 12)
	Tree_Top,
	List_Top,
	Grep_Open,
	Declaration,
	Uses,
	Project_Uses,
	Project_Declaration, // gD: declarations of the name under the cursor in all files (project_decl.odin)
	Changes_Hunk_Next, // ]c in the Changes sidebar: the next hunk, shown; the keyboard stays (changes_peek.odin)
	Changes_Hunk_Prev,
	Symbols,
	Project_Symbols,
	Project_Types, // Go to type (the Cmd-P palette)
	Reveal_In_Tree,
	Files_Open, // Space f: the Ctrl-P list
	Keys_Open,
	Scroll_Middle,
	Scroll_Right, // zl: the code n columns to the left (the view right)
	Scroll_Left, // zh
	Scroll_Top,
	Scroll_Bottom,
	Tab_Next,
	Tab_Prev,
	Tab_Last,
	Tab_First,
	Hunk_Next,
	Hunk_Prev,
	Func_Start_Next,
	Func_Start_Prev,
	Func_End_Next,
	Func_End_Prev,
	Section_Start_Next,
	Section_Start_Prev,
	Section_End_Next,
	Section_End_Prev,
	Changed_File_Next,
	Changed_File_Prev,
	Inline_Diff,
	Close_Other_Tabs, // Space b o: the app asks about unsaved edits, then closes them
	Fold_Toggle, // za (fold.odin)
	Fold_Open, // zo
	Fold_Close, // zc
	Fold_Close_All, // zM
	Fold_Open_All, // zR
	Table_Source, // Space t: the Markdown table at the cursor as its source, or as cells again (md_reader.odin)
	// Global shortcuts (Cmd, Ctrl-Shift, and Ctrl-`): global_event, or the app for Close,
	// Quit, Copy, New_Window, the Terminal_ actions, and the ones marked (app).
	Palette_Toggle,
	Tree_Toggle,
	Changes_Open,
	History_Open,
	Branches_Open, // Cmd-7: the Branches tab
	Reveal_Toggle,
	Tab_Next_Global,
	Tab_Prev_Global,
	Preview_Toggle,
	Keys_Toggle,
	Close,
	Quit,
	Copy,
	New_Window,
	Terminal_Toggle,
	Terminal_Focus,
	Terminal_Split, // Cmd-D: a new shell in a split at the right (app)
	Terminal_New_Tab, // Cmd-N: a new shell in a new tab (app)
	Projects_Open, // the project list
	Open_Chooser, // Cmd-O: a file or folder from the system's chooser (the app)
	Project_New_Window, // the project list: the selected folder in a new window (app)
	Project_Close, // the project list: close the selected project of this window (app)
	Chat_Toggle, // Cmd-L: the ZDX chat pane (app)
	Delete_Line, // dd (edit.odin)
	Diff_Split, // d s: a diff view Inline or Split (diff_view.odin)
	Save, // Cmd-S: write the open file's edits (app)
	Paste, // Cmd-V: the clipboard at the cursor in the code (app)
	Chat_Attach, // Cmd-Shift-. (Cmd-Shift->): the code selection to the chat input, as Cmd-L (app)
	PRs_Open, // Cmd-8: the PRs tab
	PR_Review, // the palette: review the PR's files in its review worktree (app; prs.odin)
	PR_Leave, // back from a PR review to its project; the worktree stays (app)
	PR_Update, // a PR review: read the PR head, offer to move to a newer one (app)
	PR_Remove, // remove a clean review worktree (app)
	PR_Viewed, // d v in a PR review's diff: the file viewed on GitHub (again: not) (the d s row)
	PR_File_Next, // ] f in a commit's diff or a PR review: the next changed file's diff (the d s row; key_prefix_event)
	PR_File_Prev, // [ f
	PR_Submit, // the palette: a PR review's submit box
	// Text objects: inner then outer, in syntax.Text_Object order (key_run counts on it).
	Select_Function_Inner, // i f with a selection: the function's body (syntax_select.odin)
	Select_Function_Outer, // a f: the whole function
	Select_Class_Inner, // i c: the class's body
	Select_Class_Outer, // a c: the whole class
	Select_Argument_Inner, // i a: the argument or list item
	Select_Argument_Outer, // a a: with its comma
	Select_Word_Inner, // i w
	Select_Word_Outer, // a w
	Select_Dquote_Inner, // i "
	Select_Dquote_Outer,
	Select_Squote_Inner, // i '
	Select_Squote_Outer,
	Select_Backtick_Inner, // i `
	Select_Backtick_Outer,
	Select_Paren_Inner, // i ( i ) i b
	Select_Paren_Outer,
	Select_Square_Inner, // i [ i ]
	Select_Square_Outer,
	Select_Brace_Inner, // i { i } i B
	Select_Brace_Outer,
}

// How a binding takes text: none, letters (no Space), or letters and Space.
Key_Text :: enum u8 {
	None,
	Letters,
	Letters_And_Space,
}

// What a key is for. The Space overview, the prefix hints, and the Cmd-/ list show the
// keys under these headings, in this order; Cmd-/ also finds a key by its group's name
// and words. A key's group says what it does; its `ctx` says where it works.
Key_Group :: enum u8 {
	Unset, // never in the table (a test checks)
	Move,
	Fold,
	Jump,
	Search,
	Select,
	Symbols,
	Edit,
	Git,
	Files,
	Tabs,
	Terminal,
	Chat,
	Lists,
	Help,
}

KEY_GROUP_NAMES := [Key_Group]string {
	.Unset    = "",
	.Move     = "Move",
	.Fold     = "Folds",
	.Jump     = "Jump",
	.Search   = "Search",
	.Select   = "Select & copy",
	.Symbols  = "Symbols & references",
	.Edit     = "Edit & save",
	.Git      = "Git review",
	.Files    = "Files & tree",
	.Tabs     = "Tabs & windows",
	.Terminal = "Terminal",
	.Chat     = "Chat",
	.Lists    = "Lists & input",
	.Help     = "Help",
}

// More words Cmd-/ finds a group by.
KEY_GROUP_ALSO := [Key_Group]string {
	.Unset    = "",
	.Move     = "motion cursor scroll page rows navigate",
	.Fold     = "folding collapse expand outline hide",
	.Jump     = "go to places history line function section",
	.Search   = "find filter match",
	.Select   = "selection visual yank clipboard",
	.Symbols  = "declaration definition outline uses names",
	.Edit     = "insert change type delete paste undo save write modify",
	.Git      = "changes diff hunk",
	.Files    = "folder sidebar explorer open",
	.Tabs     = "buffer window close quit",
	.Terminal = "shell console panel dock",
	.Chat     = "zdx agent ai assistant ask conversation thread",
	.Lists    = "list input open close type filter preview",
	.Help     = "keys keybindings shortcuts which-key",
}

Binding :: struct {
	keys:  []string, // each as typed: "j", "Down", "g d", "Space e", "Ctrl-O", "Cmd-Shift-F"
	label: string, // shown instead of the keys when set ("1-9", "type")
	does:  string,
	ctx:   Key_Contexts,
	act:   Key_Action, // .None: a single key handled by the view
	text:  Key_Text, // typing into the view's input; `keys` is empty
	also:  string, // more words to search for (other names, the editor it comes from)
	group: Key_Group,
	// A key of the window's leader, Ctrl-B (the app handles it: app/terminal_leader.odin);
	// listed so it can be found, never run here.
	terminal: bool,
	// A key of the chat pane while it has the keyboard (app/render_chat.odin handles
	// it); listed so it can be found, never run here.
	chat:     bool,
	// A command with no key of its own: the Cmd-P palette runs it (`label` says so).
	palette:  bool,
	// The selected rows it is for (key_target); empty: any. A key may have more lines
	// in one view, one for each of these sets, when the sets do not overlap.
	on:       Key_Targets,
}

// What the selected row of the view is, for the keys whose meaning depends on it
// (Binding.on). Only the Branches tab has such keys (branches_key_target).
Key_Target :: enum u8 {
	None, // a view without such keys
	Nothing_Selected, // no row: the list is empty, not read (yet), or the filter matches none
	Worktree, // a worktree that opens here
	Worktree_Review, // a PR review worktree zdit made, which resumes here
	Worktree_Here, // the worktree this project is in
	Worktree_Missing, // listed by Git, its folder gone
	Worktree_Bare,
	Worktree_Review_Elsewhere, // a PR review worktree that cannot resume here
	Branch, // a branch no worktree has checked out
	Branch_Worktree, // a branch checked out in a worktree that opens here; and so on
	Branch_Review,
	Branch_Here,
	Branch_Missing,
	Branch_Review_Elsewhere,
}

Key_Targets :: bit_set[Key_Target]

// The selected row of the view `ctx` (the keyboard's, or the one Cmd-/ was opened from).
key_target :: proc(app: ^App, ctx: Key_Context) -> Key_Target {
	if ctx in BRANCHES_TAB {
		return branches_key_target(app)
	}
	return .None
}

// Whether `b` is for the selected row `target` (see Binding.on).
binding_for :: proc(b: ^Binding, target: Key_Target) -> bool {
	return b.on == {} || target in b.on
}

// In table order within a group (key_sheet): what the Space overview and the Cmd-/
// list show.
BINDINGS := [?]Binding {
	// The code: moving.
	{keys = {"h", "Left"}, does = "left", ctx = READ, group = .Move},
	{keys = {"j", "Down"}, does = "down", ctx = READ, group = .Move},
	{keys = {"k", "Up"}, does = "up", ctx = READ, group = .Move},
	{keys = {"l", "Right"}, does = "right", ctx = READ, group = .Move},
	{keys = {"w"}, does = "next word", ctx = READ, group = .Move},
	{keys = {"b"}, does = "previous word", ctx = READ, group = .Move},
	{keys = {"e"}, does = "end of the word", ctx = READ, also = "word end Vim", group = .Move},
	// Editing (edit.odin).
	{keys = {"i", "a", "I", "A", "o", "O"}, label = "i a I A o O", does = "Insert mode (before / after the cursor, at the line's start / end, on a new line below / above)", ctx = {.Reader}, also = "insert edit type change Vim", group = .Edit},
	{keys = {"x"}, does = "delete the character (3x: three; a selection: the selection)", ctx = READ, also = "delete remove cut edit", group = .Edit},
	{keys = {"d"}, does = "with a selection: delete it (V: whole lines)", ctx = {.Visual}, also = "delete remove cut selection edit Vim", group = .Edit},
	{keys = {"S"}, does = "with a selection: surround it with the next character typed (( adds spaces, ) or b not; quotes, [ ] { } < >; V: on lines of their own)", ctx = {.Visual}, also = "surround wrap quote brackets parentheses vim-surround Zed edit", group = .Edit},
	{keys = {"d d"}, does = "delete the line (3dd: three lines)", ctx = {.Reader}, act = .Delete_Line, also = "delete remove line comment edit Vim", group = .Edit},
	{keys = {"p", "P"}, does = "put the clipboard after / before the cursor (lines: below / above)", ctx = {.Reader}, also = "paste put edit Vim", group = .Edit},
	{keys = {"u", "Ctrl-R"}, does = "undo, redo an edit", ctx = {.Reader}, also = "undo redo edit", group = .Edit},
	{keys = {"Ctrl-Enter"}, does = "inline assistant for the selection or cursor (zdx, no tools; the answer shows before anything changes, Enter accepts)", ctx = READ + {.Insert}, also = "ai assist assistant zdx model rewrite generate edit Zed inline pull request comment reply thread draft pending", group = .Edit},
	{keys = {"Cmd-S"}, does = "save the open file's edits (asks before overwriting a change on disk)", ctx = EVERYWHERE, act = .Save, also = "write save file edit", group = .Edit},
	{keys = {"Ctrl-S"}, does = "in the code: save, as Cmd-S", ctx = READ + {.Insert}, also = "write save file edit Vim", group = .Edit},
	{keys = {"Cmd-V"}, does = "in the code: put the clipboard at the cursor", ctx = READ + {.Insert}, act = .Paste, also = "paste clipboard edit", group = .Edit},
	{label = "type", does = "Insert mode: the text goes in at the cursor", ctx = {.Insert}, text = .Letters_And_Space, also = "insert edit type", group = .Edit},
	{keys = {"Enter"}, does = "Insert mode: a new line (with the indentation)", ctx = {.Insert}, also = "newline return edit", group = .Edit},
	{keys = {"Backspace", "Delete"}, does = "Insert mode: delete the character before / after the cursor", ctx = {.Insert}, also = "erase edit", group = .Edit},
	{keys = {"Tab"}, does = "Insert mode: indent (a tab, or four spaces, as the file does)", ctx = {.Insert}, also = "indent edit", group = .Edit},
	{keys = {"Left", "Right", "Up", "Down"}, does = "Insert mode: move the cursor", ctx = {.Insert}, also = "arrows edit", group = .Edit},
	{keys = {"PgUp", "PgDn"}, does = "Insert mode: a page up / down", ctx = {.Insert}, also = "page edit", group = .Edit},
	{keys = {"Esc"}, does = "Insert mode: back to Normal mode", ctx = {.Insert}, also = "normal mode edit Vim", group = .Edit},
	{keys = {"f", "F"}, label = "f F + character", does = "to the next / previous character on the line (3fx: the third)", ctx = READ, also = "find char jump line Vim", group = .Move},
	{keys = {"t", "T"}, label = "t T + character", does = "to just before / after the character (t: forward, T: backward)", ctx = READ, also = "till char jump line Vim", group = .Move},
	{keys = {";", ","}, does = "repeat the last f F t T, the same way / the other way", ctx = READ, also = "find char again Vim", group = .Move},
	{keys = {"0"}, does = "start of the line", ctx = READ, group = .Move},
	{keys = {"$"}, does = "end of the line", ctx = READ, group = .Move},
	{keys = {"g g"}, does = "first line (12gg: line 12)", ctx = READ, act = .First_Line, group = .Move},
	{keys = {"G"}, does = "last line (12G: line 12)", ctx = READ, group = .Move},
	{keys = {"1", "2", "3", "4", "5", "6", "7", "8", "9"}, label = "1-9", does = "count for the next key (12j)", ctx = READ, also = "repeat number", group = .Move},
	{keys = {"Ctrl-D"}, does = "half a page down", ctx = READ, group = .Move},
	{keys = {"Ctrl-U"}, does = "half a page up", ctx = READ, group = .Move},
	{keys = {"PgDn"}, does = "page down", ctx = READ, group = .Move},
	{keys = {"PgUp"}, does = "page up", ctx = READ, group = .Move},
	{keys = {"z z"}, does = "cursor line to the middle", ctx = READ, act = .Scroll_Middle, also = "center scroll", group = .Move},
	{keys = {"z t"}, does = "cursor line to the top", ctx = READ, act = .Scroll_Top, also = "scroll", group = .Move},
	{keys = {"z b"}, does = "cursor line to the bottom", ctx = READ, act = .Scroll_Bottom, also = "scroll", group = .Move},
	{keys = {"z l"}, does = "scroll right a column (10zl: 10)", ctx = READ, act = .Scroll_Right, also = "horizontal sideways long lines Vim", group = .Move},
	{keys = {"z h"}, does = "scroll left a column (10zh: 10)", ctx = READ, act = .Scroll_Left, also = "horizontal sideways long lines Vim", group = .Move},
	// The code: folds.
	{keys = {"Space t"}, does = "Markdown: table as source or cells (the table at the cursor; tables show as cells)", ctx = READ, act = .Table_Source, also = "table pipe grid render raw source toggle view markdown preview columns cells", group = .Fold},
	{keys = {"Enter"}, does = "Markdown: open the link at the cursor ([label](target): a project file here, http or https with the system); diff view: show hidden unchanged lines, or open the file at the line", ctx = {.Reader}, also = "link url open follow browser markdown gx diff view expand context unchanged", group = .Jump},
	{keys = {"z a"}, does = "open or close the fold at the cursor", ctx = READ, act = .Fold_Toggle, also = "toggle collapse expand function block", group = .Fold},
	{keys = {"z o"}, does = "open the fold at the cursor", ctx = READ, act = .Fold_Open, also = "expand unfold", group = .Fold},
	{keys = {"z c"}, does = "close the fold at the cursor", ctx = READ, act = .Fold_Close, also = "collapse", group = .Fold},
	{keys = {"z M"}, does = "close every fold of the file", ctx = READ, act = .Fold_Close_All, also = "collapse all outline", group = .Fold},
	{keys = {"z R"}, does = "open every fold of the file", ctx = READ, act = .Fold_Open_All, also = "expand all unfold", group = .Fold},
	// The code: searching.
	{keys = {"/"}, does = "search in this file", ctx = READ, also = "find", group = .Search},
	{keys = {":"}, does = "go to a line number", ctx = READ, also = "jump", group = .Jump},
	{keys = {"n"}, does = "next match", ctx = READ, also = "search", group = .Search},
	{keys = {"N"}, does = "previous match", ctx = READ, also = "search", group = .Search},
	{keys = {"*"}, does = "search the word under the cursor, forward", ctx = READ, group = .Search},
	{keys = {"#"}, does = "search the word under the cursor, backward", ctx = READ, group = .Search},
	{keys = {"Esc"}, does = "hide the inline diff, else the match highlights", ctx = {.Reader}, also = "search", group = .Search},
	// The code: selecting.
	{keys = {"v"}, does = "select characters (again: stop)", ctx = READ, also = "visual", group = .Select},
	{keys = {"V"}, does = "select lines (again: stop)", ctx = READ, also = "visual line", group = .Select},
	{keys = {"y"}, does = "copy the selection", ctx = {.Visual}, also = "yank clipboard", group = .Select},
	{keys = {"Cmd-C"}, does = "copy the selection", ctx = {.Visual}, act = .Copy, also = "clipboard", group = .Select},
	{keys = {"Esc"}, does = "stop selecting", ctx = {.Visual}, also = "visual", group = .Select},
	{keys = {"i f"}, does = "select the body of the function around the selection (again: the next function out)", ctx = {.Visual}, act = .Select_Function_Inner, also = "vif inner function method closure lambda text object treesitter tree-sitter textobjects Vim", group = .Select},
	{keys = {"a f"}, does = "select the whole function around the selection, with its signature (again: the next one out)", ctx = {.Visual}, act = .Select_Function_Outer, also = "vaf around function method closure lambda definition text object treesitter tree-sitter textobjects Vim", group = .Select},
	{keys = {"i c"}, does = "select the body of the class around the selection: struct, enum, interface, trait, impl, Markdown section (again: the next one out)", ctx = {.Visual}, act = .Select_Class_Inner, also = "vic inner class struct enum interface trait impl type section text object treesitter tree-sitter textobjects Zed", group = .Select},
	{keys = {"a c"}, does = "select the whole class around the selection, with its header (again: the next one out)", ctx = {.Visual}, act = .Select_Class_Outer, also = "vac around class struct enum interface trait impl type declaration section text object treesitter tree-sitter textobjects Zed", group = .Select},
	{keys = {"i a"}, does = "select the argument or list item at the selection (again: the item of the list around)", ctx = {.Visual}, act = .Select_Argument_Inner, also = "via inner argument parameter list item element field comma text object treesitter tree-sitter Zed targets.vim", group = .Select},
	{keys = {"a a"}, does = "select the argument or list item with its comma (the last item: the comma before it)", ctx = {.Visual}, act = .Select_Argument_Outer, also = "vaa around argument parameter list item element field comma separator text object treesitter tree-sitter Zed targets.vim", group = .Select},
	{keys = {"Option-Up"}, does = "select a larger syntax node (from the cursor: the smallest; again: the next one out)", ctx = READ, also = "extend expand grow selection syntax node tree-sitter IntelliJ JetBrains Alt-Up Zed [x", group = .Select},
	{keys = {"Option-Down"}, does = "the selection before the last Option-Up (past the first: where it started)", ctx = READ, also = "shrink selection syntax node tree-sitter IntelliJ JetBrains Alt-Down Zed ]x", group = .Select},
	{keys = {"i w"}, does = "select the word at the cursor (letters, digits, _; or a run of other characters, or of blanks)", ctx = {.Visual}, act = .Select_Word_Inner, also = "viw inner word text object Vim", group = .Select},
	{keys = {"a w"}, does = "select the word with the blanks after it (none: before it)", ctx = {.Visual}, act = .Select_Word_Outer, also = "vaw around word whitespace text object Vim", group = .Select},
	{keys = {"i \""}, does = "select inside the \" \" string at the cursor (else the next one on the line)", ctx = {.Visual}, act = .Select_Dquote_Inner, also = "vi\" inner double quote quotes string text object Vim", group = .Select},
	{keys = {"a \""}, does = "select the \" \" string with its quotes and the blanks after it", ctx = {.Visual}, act = .Select_Dquote_Outer, also = "va\" around double quote quotes string text object Vim", group = .Select},
	{keys = {"i '"}, does = "select inside the ' ' string at the cursor (else the next one on the line)", ctx = {.Visual}, act = .Select_Squote_Inner, also = "vi' inner single quote quotes string char text object Vim", group = .Select},
	{keys = {"a '"}, does = "select the ' ' string with its quotes and the blanks after it", ctx = {.Visual}, act = .Select_Squote_Outer, also = "va' around single quote quotes string char text object Vim", group = .Select},
	{keys = {"i `"}, does = "select inside the ` ` string at the cursor (else the next one on the line)", ctx = {.Visual}, act = .Select_Backtick_Inner, also = "vi` inner backtick backquote template raw string code span text object Vim", group = .Select},
	{keys = {"a `"}, does = "select the ` ` string with its backticks and the blanks after it", ctx = {.Visual}, act = .Select_Backtick_Outer, also = "va` around backtick backquote template raw string code span text object Vim", group = .Select},
	{keys = {"i (", "i )", "i b"}, does = "select inside the ( ) around the selection (again: the next pair out)", ctx = {.Visual}, act = .Select_Paren_Inner, also = "vi( vib inner parentheses parens brackets block text object Vim", group = .Select},
	{keys = {"a (", "a )", "a b"}, does = "select the ( ) pair with its parentheses", ctx = {.Visual}, act = .Select_Paren_Outer, also = "va( vab around parentheses parens brackets block text object Vim", group = .Select},
	{keys = {"i [", "i ]"}, does = "select inside the [ ] around the selection (again: the next pair out)", ctx = {.Visual}, act = .Select_Square_Inner, also = "vi[ inner square brackets array index text object Vim", group = .Select},
	{keys = {"a [", "a ]"}, does = "select the [ ] pair with its brackets", ctx = {.Visual}, act = .Select_Square_Outer, also = "va[ around square brackets array index text object Vim", group = .Select},
	{keys = {"i {", "i }", "i B"}, does = "select inside the { } around the selection: a block's whole lines (again: the next pair out)", ctx = {.Visual}, act = .Select_Brace_Inner, also = "vi{ viB inner braces curly block text object Vim", group = .Select},
	{keys = {"a {", "a }", "a B"}, does = "select the { } pair with its braces", ctx = {.Visual}, act = .Select_Brace_Outer, also = "va{ vaB around braces curly block text object Vim", group = .Select},
	{keys = {"S"}, does = "select a syntax node around the cursor; labels mark each node's ends, and a label's letter selects that node", ctx = {.Reader}, also = "tree-sitter treesitter flash node scope block expression statement expand select", group = .Select},
	{label = "label", does = "select the node with that label (another letter: nothing)", ctx = {.Pick}, text = .Letters, also = "tree-sitter treesitter flash node", group = .Select},
	{keys = {"Esc"}, does = "close the labels; nothing is selected", ctx = {.Pick}, also = "cancel", group = .Select},
	// Names in the code.
	{keys = {"g d"}, does = "go to the declaration", ctx = READ, act = .Declaration, also = "definition", group = .Symbols},
	{keys = {"g r"}, does = "uses in this file", ctx = READ, act = .Uses, also = "references", group = .Symbols},
	{keys = {"g R"}, does = "uses in all files", ctx = READ, act = .Project_Uses, also = "references project", group = .Symbols},
	{keys = {"g D"}, does = "declarations with this name in all files (by name, not resolved)", ctx = READ, act = .Project_Declaration, also = "definition declaration project go to exact name", group = .Symbols},
	{keys = {"g s", "g O"}, does = "symbols in this file", ctx = READ + TREE, act = .Symbols, also = "outline Zed Helix", group = .Symbols},
	{keys = {"g S"}, does = "symbols in all files", ctx = READ + TREE, act = .Project_Symbols, also = "project symbols Zed Helix go to symbol IntelliJ", group = .Symbols},
	{keys = {"g /"}, does = "find text in files", ctx = READ + TREE, act = .Grep_Open, also = "grep search Zed", group = .Search},
	// Review motions.
	{keys = {"] c"}, does = "next change", ctx = READ, act = .Hunk_Next, also = "hunk Git diff", group = .Git},
	{keys = {"[ c"}, does = "previous change", ctx = READ, act = .Hunk_Prev, also = "hunk Git diff", group = .Git},
	{keys = {"d o", "Space h p"}, does = "preview hunk: removed and added lines here (again: hide)", ctx = {.Reader}, act = .Inline_Diff, also = "inline diff show change expand Git Zed", group = .Git},
	{keys = {"d s", "d v", "] f", "[ f"}, does = "diff view: Inline or Split; next / previous file of a commit (History) or PR review; PR review: viewed", ctx = {.Reader}, act = .Diff_Split, also = "split side by side unified inline diff view columns GitHub toggle pull request reviewed seen checkbox next previous file", group = .Git},
	{keys = {"] c"}, does = "next changed file", ctx = TREE, act = .Changed_File_Next, also = "Git", group = .Git},
	{keys = {"[ c"}, does = "previous changed file", ctx = TREE, act = .Changed_File_Prev, also = "Git", group = .Git},
	{keys = {"] m"}, does = "next function start", ctx = READ, act = .Func_Start_Next, also = "method", group = .Jump},
	{keys = {"[ m"}, does = "previous function start", ctx = READ, act = .Func_Start_Prev, also = "method", group = .Jump},
	{keys = {"] M"}, does = "next function end", ctx = READ, act = .Func_End_Next, also = "method", group = .Jump},
	{keys = {"[ M"}, does = "previous function end", ctx = READ, act = .Func_End_Prev, also = "method", group = .Jump},
	{keys = {"] ]"}, does = "next section start", ctx = READ, act = .Section_Start_Next, group = .Jump},
	{keys = {"[ ["}, does = "previous section start", ctx = READ, act = .Section_Start_Prev, group = .Jump},
	{keys = {"] ["}, does = "next section end", ctx = READ, act = .Section_End_Next, group = .Jump},
	{keys = {"[ ]"}, does = "previous section end", ctx = READ, act = .Section_End_Prev, group = .Jump},
	{keys = {"] b"}, does = "next tab", ctx = READ + TREE, act = .Tab_Next, also = "buffer", group = .Tabs},
	{keys = {"[ b"}, does = "previous tab", ctx = READ + TREE, act = .Tab_Prev, also = "buffer", group = .Tabs},
	{keys = {"] B"}, does = "last tab", ctx = READ + TREE, act = .Tab_Last, also = "buffer", group = .Tabs},
	{keys = {"[ B"}, does = "first tab", ctx = READ + TREE, act = .Tab_First, also = "buffer", group = .Tabs},
	// Places.
	{keys = {"Ctrl-O"}, does = "back to the previous place", ctx = READ + TREE + SIDEBAR, also = "jump history", group = .Jump},
	{keys = {"Ctrl-I", "Tab"}, does = "forward again", ctx = READ, also = "jump history", group = .Jump},
	{keys = {"Ctrl-I"}, does = "forward again", ctx = TREE + SIDEBAR, also = "jump history", group = .Jump},
	{keys = {"Space f", "Space Space"}, does = "find files by name", ctx = READ + TREE + SIDEBAR, act = .Files_Open, also = "picker open go to file Helix Ctrl-P", group = .Files},
	{keys = {"Space e"}, does = "show this file in the tree", ctx = READ + TREE, act = .Reveal_In_Tree, also = "reveal Helix", group = .Files},
	// The folder tree.
	{keys = {"j", "Down"}, does = "next row", ctx = TREE + {.Tree_Filter}, group = .Move},
	{keys = {"k", "Up"}, does = "previous row", ctx = TREE + {.Tree_Filter}, group = .Move},
	{keys = {"l", "Right"}, does = "open the folder or the file", ctx = TREE, also = "expand", group = .Files},
	{keys = {"h", "Left"}, does = "close the folder, or go to its parent", ctx = TREE, also = "collapse", group = .Files},
	{keys = {"Enter"}, does = "open the file, or open or close the folder", ctx = TREE, group = .Files},
	{keys = {"G"}, does = "last row", ctx = TREE + {.Tree_Filter}, group = .Move},
	{keys = {"g g"}, does = "first row", ctx = TREE + {.Tree_Filter}, act = .Tree_Top, group = .Move},
	{keys = {"PgDn", "Ctrl-D"}, does = "page down", ctx = TREE + {.Tree_Filter}, group = .Move},
	{keys = {"PgUp", "Ctrl-U"}, does = "page up", ctx = TREE + {.Tree_Filter}, group = .Move},
	{keys = {"I"}, does = "show or hide ignored files", ctx = TREE, also = "gitignore", group = .Files},
	{keys = {"/"}, does = "filter: only names that contain the text (all files)", ctx = TREE, also = "search narrow tree filter", group = .Search},
	{keys = {"f"}, does = "find: select a shown name that contains the text", ctx = TREE, also = "search jump tree find", group = .Search},
	{keys = {"Esc"}, does = "back to the code", ctx = {.Tree}, group = .Files},
	// The tree: f, then typing.
	{label = "type", does = "the name to find (every letter, n and Space too)", ctx = {.Tree_Find_Input}, text = .Letters_And_Space, group = .Search},
	{keys = {"Down", "Ctrl-N"}, does = "next name found", ctx = {.Tree_Find_Input}, group = .Search},
	{keys = {"Up", "Ctrl-P"}, does = "previous name found", ctx = {.Tree_Find_Input}, group = .Search},
	{keys = {"Enter"}, does = "end the typing: then n / N go on", ctx = {.Tree_Find_Input}, group = .Search},
	{keys = {"Backspace"}, does = "delete the last letter (empty: stop)", ctx = {.Tree_Find_Input, .Tree_Filter_Input} + SIDEBAR_FIND_INPUT + SIDEBAR_FILTER_INPUT, group = .Search},
	{keys = {"Esc"}, does = "stop: the selection goes back", ctx = {.Tree_Find_Input}, group = .Search},
	// The tree after f and Enter: tree keys, and these.
	{keys = {"n"}, does = "next name found (wraps)", ctx = {.Tree_Find}, also = "find again", group = .Search},
	{keys = {"N"}, does = "previous name found (wraps)", ctx = {.Tree_Find}, also = "find again", group = .Search},
	{keys = {"Esc"}, does = "stop finding: the selection goes back", ctx = {.Tree_Find}, group = .Search},
	// The tree: /, then typing.
	{label = "type", does = "the name to keep (every letter, Space too)", ctx = {.Tree_Filter_Input}, text = .Letters_And_Space, group = .Search},
	{keys = {"Down", "Ctrl-N"}, does = "next row", ctx = {.Tree_Filter_Input}, group = .Move},
	{keys = {"Up", "Ctrl-P"}, does = "previous row", ctx = {.Tree_Filter_Input}, group = .Move},
	{keys = {"Enter"}, does = "end the typing: then j / k move", ctx = {.Tree_Filter_Input}, group = .Search},
	{keys = {"Esc"}, does = "stop filtering: the tree as it was", ctx = {.Tree_Filter_Input, .Tree_Filter}, group = .Search},
	// The tree after / and Enter.
	{keys = {"l", "Right", "Enter"}, does = "open the file, or show the folder in the whole tree", ctx = {.Tree_Filter}, also = "open", group = .Files},
	{keys = {"h", "Left"}, does = "go to the folder above", ctx = {.Tree_Filter}, also = "parent", group = .Files},
	{keys = {"/"}, does = "edit the filter text", ctx = {.Tree_Filter}, group = .Search},
	// The Git changes sidebar.
	{keys = {"j", "Down"}, does = "next row", ctx = PRS_TAB + PR_FILES + BRANCHES_TAB, group = .Move},
	{keys = {"k", "Up"}, does = "previous row", ctx = PRS_TAB + PR_FILES + BRANCHES_TAB, group = .Move},
	// Changes and History: the code shows the selected row (changes_peek.odin).
	{keys = {"j", "Down"}, does = "next row; the code shows it (a file: all its changes), the keyboard stays here", ctx = CHANGES_TAB + HISTORY_TAB + {.Changes_Filter, .History_Filter}, also = "auto show diff whole file follow", group = .Move},
	{keys = {"k", "Up"}, does = "previous row; the code shows it (a file: all its changes), the keyboard stays here", ctx = CHANGES_TAB + HISTORY_TAB + {.Changes_Filter, .History_Filter}, also = "auto show diff whole file follow", group = .Move},
	{keys = {"G"}, does = "last row", ctx = SIDEBAR + SIDEBAR_FILTER, group = .Move},
	{keys = {"g g"}, does = "first row", ctx = SIDEBAR + SIDEBAR_FILTER, act = .List_Top, group = .Move},
	{keys = {"l", "Right"}, does = "expand the folder or the file's hunks, or go into it (on a hunk: open the file there)", ctx = CHANGES_TAB, also = "expand", group = .Git},
	{keys = {"h", "Left"}, does = "close it, or go to its folder", ctx = CHANGES_TAB, also = "collapse", group = .Git},
	{keys = {"o", "Enter"}, does = "open the file itself at the change, editable (a folder: open or close it)", ctx = CHANGES_TAB, also = "open hunk show", group = .Git},
	{keys = {"d"}, does = "go to the diff of all changes in the file (the one shown, or its staged, unstaged, or untracked part from a hunk), read-only; d s in it: Inline or Split", ctx = CHANGES_TAB, also = "diff view split side by side unified compare review hunks", group = .Git},
	{keys = {"] c"}, does = "next hunk, shown in the code; the keyboard stays here", ctx = CHANGES_TAB, act = .Changes_Hunk_Next, also = "change diff review preview Vim", group = .Git},
	{keys = {"[ c"}, does = "previous hunk, shown in the code; the keyboard stays here", ctx = CHANGES_TAB, act = .Changes_Hunk_Prev, also = "change diff review preview Vim", group = .Git},
	{keys = {"r"}, does = "read Git again", ctx = CHANGES_TAB + HISTORY_TAB, also = "refresh reload", group = .Git},
	{keys = {"q"}, does = "hide the sidebar", ctx = SIDEBAR, also = "close", group = .Git},
	{keys = {"Esc"}, does = "back to the code; the sidebar stays", ctx = {.Changes, .History, .PRs, .PR_Review, .Branches}, group = .Git},
	{keys = {"PgDn", "Ctrl-D"}, does = "page down", ctx = SIDEBAR + SIDEBAR_FILTER, group = .Move},
	{keys = {"PgUp", "Ctrl-U"}, does = "page up", ctx = SIDEBAR + SIDEBAR_FILTER, group = .Move},
	{keys = {"Tab"}, does = "the History tab", ctx = CHANGES_TAB, also = "commits log switch", group = .Git},
	{keys = {"/"}, does = "filter: only changed files whose path has the text", ctx = CHANGES_TAB, also = "search narrow changes filter", group = .Search},
	{keys = {"f"}, does = "find: select a shown folder or file that has the text", ctx = CHANGES_TAB, also = "search jump changes find", group = .Search},
	// The History tab of the Git sidebar.
	{keys = {"Tab"}, does = "the PRs tab", ctx = HISTORY_TAB, also = "switch pull requests", group = .Git},
	{keys = {"l", "Right"}, does = "show the commit's files, or the file's diff", ctx = HISTORY_TAB + {.History_Filter}, also = "expand open", group = .Git},
	{keys = {"h", "Left"}, does = "hide the commit's files, or go to the commit", ctx = HISTORY_TAB + {.History_Filter}, also = "collapse", group = .Git},
	{keys = {"o", "Enter"}, does = "show or hide the files; on a file, go to its diff (the one shown) in that commit, read-only", ctx = HISTORY_TAB + {.History_Filter}, also = "open commit diff load more", group = .Git},
	{keys = {"m"}, does = "only my commits (again: all authors)", ctx = HISTORY_TAB + {.History_Filter}, also = "mine author filter user.email", group = .Git},
	{keys = {"b"}, does = "the Branches tab (from a branch's commits: back to it; History shows HEAD's commits again)", ctx = HISTORY_TAB, also = "branches worktrees back return list HEAD", group = .Git},
	{keys = {"/"}, does = "filter: commits whose subject, author, or hash has the text (all history)", ctx = HISTORY_TAB, also = "search narrow history log grep filter", group = .Search},
	{keys = {"f"}, does = "find: select a loaded commit or file that has the text", ctx = HISTORY_TAB, also = "search jump history find", group = .Search},
	// The PRs tab of the Git sidebar.
	{keys = {"Tab"}, does = "the Branches tab", ctx = PRS_TAB, also = "switch worktrees", group = .Git},
	{keys = {"o", "l", "Enter", "Right"}, does = "show the PR's overview: description and conversation", ctx = PRS_TAB, also = "open pull request body comments reviews", group = .Git},
	{keys = {"w"}, does = "review the PR's files in its own worktree (asks before it fetches)", ctx = PRS_TAB, also = "pull request checkout worktree review files", group = .Git},
	{keys = {"r"}, does = "read the pull requests from GitHub again", ctx = PRS_TAB, also = "refresh reload", group = .Git},
	// The PRs tab of a PR review: the PR's changed files.
	{keys = {"Tab"}, does = "the Branches tab", ctx = PR_FILES, also = "switch worktrees", group = .Git},
	{keys = {"o", "l", "Enter", "Right"}, does = "PR review: the file's diff (merge base → the pinned head), the overview, the submit box, or open / close the folder", ctx = PR_FILES, also = "pull request open diff overview conversation", group = .Git},
	{keys = {"h", "Left"}, does = "PR review: close the folder, or go to the folder above", ctx = PR_FILES, also = "collapse parent", group = .Git},
	{keys = {"v"}, does = "PR review: mark the file viewed on GitHub (again: not viewed); on a folder, all its files (all viewed: not viewed)", ctx = PR_FILES, also = "pull request reviewed seen checkbox GitHub folder directory all recursive", group = .Git},
	{keys = {"S"}, does = "PR review: the submit box (Tab: Comment, Approve, Request changes; asks before it sends)", ctx = PR_FILES, also = "pull request submit approve request changes comment review finish", group = .Git},
	{keys = {"r"}, does = "PR review: read the PR from GitHub and its files from Git again", ctx = PR_FILES, also = "refresh reload", group = .Git},
	{keys = {"F"}, does = "PR review: fetch the PR's base commit when it is not here (asks first)", ctx = PR_FILES, also = "pull request fetch base merge base", group = .Git},
	// The Branches tab of the Git sidebar: worktrees, then local branches.
	{keys = {"Tab"}, does = "the Changes tab", ctx = {.Branches}, also = "switch", group = .Git},
	// What o, l, Enter, Right, and w do depends on the selected row (branches_key_target):
	// one line for each, so the help shows only what the keys do there.
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "open worktree (on a worktree: shown here as its project)", ctx = BRANCHES_TAB, on = {.Worktree}, also = "open switch worktree session project", group = .Git},
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "resume its PR review (on a PR review worktree zdit made: at the review's pinned head)", ctx = BRANCHES_TAB, on = {.Worktree_Review}, also = "open switch worktree session project review pull request", group = .Git},
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "nothing: already open as this project (on the worktree this project is in)", ctx = BRANCHES_TAB, on = {.Worktree_Here}, also = "open worktree current", group = .Git},
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "nothing: its folder is gone (on a worktree Git lists without its folder; git worktree prune clears it)", ctx = BRANCHES_TAB, on = {.Worktree_Missing}, also = "open worktree missing prune", group = .Git},
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "nothing: a bare repository has no files (on a bare worktree)", ctx = BRANCHES_TAB, on = {.Worktree_Bare}, also = "open worktree bare", group = .Git},
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "nothing: resume this PR review from PRs (on a PR review worktree that cannot resume here: Cmd-8, w; the status bar says why)", ctx = BRANCHES_TAB, on = {.Worktree_Review_Elsewhere}, also = "open worktree review pull request", group = .Git},
	{keys = {"o", "l", "Enter", "Right"}, does = "view commit history (on a branch: in History, read-only; nothing is checked out)", ctx = BRANCHES_TAB, on = {.Branch, .Branch_Worktree, .Branch_Review, .Branch_Here, .Branch_Missing, .Branch_Review_Elsewhere}, also = "open branch log commits inspect", group = .Git},
	{keys = {"w"}, does = "open associated worktree (on a branch: the worktree that has it checked out)", ctx = BRANCHES_TAB, on = {.Branch_Worktree}, also = "worktree switch session project checked out", group = .Git},
	{keys = {"w"}, does = "resume the PR review of its worktree (on a branch checked out in a PR review worktree zdit made)", ctx = BRANCHES_TAB, on = {.Branch_Review}, also = "worktree switch session project checked out review pull request", group = .Git},
	{keys = {"w"}, does = "nothing: its worktree is this project (on a branch checked out where this project is)", ctx = BRANCHES_TAB, on = {.Branch_Here}, also = "worktree checked out current", group = .Git},
	{keys = {"w"}, does = "nothing: its worktree's folder is gone (on a branch checked out in a worktree without its folder)", ctx = BRANCHES_TAB, on = {.Branch_Missing}, also = "worktree checked out missing", group = .Git},
	{keys = {"w"}, does = "nothing: resume its PR review from PRs (on a branch of a PR review worktree that cannot resume here: Cmd-8, w)", ctx = BRANCHES_TAB, on = {.Branch_Review_Elsewhere}, also = "worktree checked out review pull request", group = .Git},
	{keys = {"w"}, does = "nothing: no worktree has it checked out (on a branch; Enter shows its commits)", ctx = BRANCHES_TAB, on = {.Branch}, also = "worktree checked out", group = .Git},
	{keys = {"o", "l", "Enter", "Right", "w"}, does = "nothing: no worktree or branch is selected (the list is empty, not read yet, or the filter matches none)", ctx = BRANCHES_TAB, on = {.Nothing_Selected}, also = "open worktree branch empty", group = .Git},
	{keys = {"r"}, does = "read the worktrees and branches again", ctx = BRANCHES_TAB, also = "refresh reload", group = .Git},
	{keys = {"/"}, does = "filter: worktrees and branches whose name or path has the text", ctx = {.Branches}, also = "search narrow branches worktrees filter", group = .Search},
	// A PR review's box: typing.
	{label = "type", does = "the comment, reply, or summary text", ctx = {.PR_Compose}, text = .Letters_And_Space, also = "comment review write", group = .Git},
	{keys = {"Enter"}, does = "the box: a new line", ctx = {.PR_Compose}, also = "newline", group = .Git},
	{keys = {"Backspace", "Delete"}, does = "the box: delete the character before / after the cursor", ctx = {.PR_Compose}, also = "erase", group = .Git},
	{keys = {"Left", "Right", "Up", "Down"}, does = "the box: move the cursor", ctx = {.PR_Compose}, also = "arrows", group = .Git},
	{keys = {"Tab"}, does = "the submit box: Comment, Approve, or Request changes", ctx = {.PR_Compose}, also = "approve request changes event", group = .Git},
	{keys = {"Ctrl-Enter"}, does = "the box: save the comment or reply to your pending review (only you see it until you submit); the submit box: submit, after a question", ctx = {.PR_Compose}, also = "save send draft pending submit approve", group = .Git},
	{keys = {"Esc"}, does = "the box: close it; its text stays for later (nothing is sent)", ctx = {.PR_Compose}, also = "cancel close keep", group = .Git},
	// The sidebar: f, then typing.
	{label = "type", does = "the text to find (every letter, n and Space too)", ctx = SIDEBAR_FIND_INPUT, text = .Letters_And_Space, group = .Search},
	{keys = {"Down", "Ctrl-N"}, does = "next match", ctx = SIDEBAR_FIND_INPUT, group = .Search},
	{keys = {"Up", "Ctrl-P"}, does = "previous match", ctx = SIDEBAR_FIND_INPUT, group = .Search},
	{keys = {"Enter"}, does = "end the typing: then n / N go on", ctx = SIDEBAR_FIND_INPUT, group = .Search},
	{keys = {"Esc"}, does = "stop: the selection goes back", ctx = SIDEBAR_FIND_INPUT, group = .Search},
	// The sidebar after f and Enter: the tab's keys, and these.
	{keys = {"n"}, does = "next match (wraps)", ctx = {.Changes_Find, .History_Find}, also = "find again", group = .Search},
	{keys = {"N"}, does = "previous match (wraps)", ctx = {.Changes_Find, .History_Find}, also = "find again", group = .Search},
	{keys = {"Esc"}, does = "stop finding: the selection goes back", ctx = {.Changes_Find, .History_Find}, group = .Search},
	// The sidebar: /, then typing.
	{label = "type", does = "the path to keep (every letter, Space too)", ctx = {.Changes_Filter_Input}, text = .Letters_And_Space, group = .Search},
	{label = "type", does = "a subject, author, or hash to keep (every letter, Space too)", ctx = {.History_Filter_Input}, text = .Letters_And_Space, group = .Search},
	{label = "type", does = "a worktree's or branch's name or path to keep (every letter, Space too)", ctx = {.Branches_Filter_Input}, text = .Letters_And_Space, group = .Search},
	{keys = {"Down", "Ctrl-N"}, does = "next row", ctx = SIDEBAR_FILTER_INPUT, group = .Move},
	{keys = {"Up", "Ctrl-P"}, does = "previous row", ctx = SIDEBAR_FILTER_INPUT, group = .Move},
	{keys = {"Enter"}, does = "end the typing: then j / k move", ctx = SIDEBAR_FILTER_INPUT, group = .Search},
	{keys = {"Esc"}, does = "stop filtering: the list as it was", ctx = SIDEBAR_FILTER_INPUT + SIDEBAR_FILTER, group = .Search},
	// The sidebar after / and Enter.
	{keys = {"l", "Right", "o", "Enter"}, does = "show the row in all changes and open it", ctx = {.Changes_Filter}, also = "open", group = .Git},
	{keys = {"h", "Left"}, does = "go to the folder above", ctx = {.Changes_Filter}, also = "parent", group = .Git},
	{keys = {"r"}, does = "search the history again", ctx = {.History_Filter}, also = "refresh", group = .Search},
	{keys = {"/"}, does = "edit the filter text", ctx = SIDEBAR_FILTER, group = .Search},
	// The gd / gr and gR lists.
	{keys = {"j", "Down", "Ctrl-N"}, does = "next row", ctx = CMD_LISTS, group = .Move},
	{keys = {"k", "Up", "Ctrl-P"}, does = "previous row", ctx = CMD_LISTS, group = .Move},
	{keys = {"G"}, does = "last row", ctx = CMD_LISTS, group = .Move},
	{keys = {"g g"}, does = "first row", ctx = CMD_LISTS, act = .List_Top, group = .Move},
	{keys = {"PgDn", "Ctrl-D"}, does = "page down", ctx = CMD_LISTS, group = .Move},
	{keys = {"PgUp", "Ctrl-U"}, does = "page up", ctx = CMD_LISTS, group = .Move},
	{keys = {"l", "Right", "Enter"}, does = "go to the place", ctx = CMD_LISTS, also = "open", group = .Lists},
	{keys = {"q", "Esc"}, does = "close the list", ctx = CMD_LISTS, group = .Lists},
	// Lists with a filter: files, symbols, text in files.
	{label = "type", does = "filter the list", ctx = FILTER_LISTS - {.Grep}, text = .Letters, also = "query search letters", group = .Lists},
	{label = "type", does = "the text to find (Space too)", ctx = {.Grep}, text = .Letters_And_Space, also = "query search letters", group = .Lists},
	{keys = {"Backspace"}, does = "delete the last letter", ctx = FILTER_LISTS, group = .Lists},
	{keys = {"Down", "Ctrl-N"}, does = "next row", ctx = FILTER_LISTS, group = .Move},
	{keys = {"Up", "Ctrl-P"}, does = "previous row", ctx = FILTER_LISTS, group = .Move},
	{keys = {"PgDn"}, does = "page down", ctx = FILTER_LISTS, group = .Move},
	{keys = {"PgUp"}, does = "page up", ctx = FILTER_LISTS, group = .Move},
	{keys = {"Enter"}, does = "open the selected row", ctx = FILTER_LISTS, group = .Lists},
	{keys = {"Esc"}, does = "close the list", ctx = FILTER_LISTS, group = .Lists},
	{keys = {"Cmd-Option-P"}, does = "preview on or off", ctx = RESULT_LISTS, act = .Preview_Toggle, group = .Lists},
	// The / and : inputs.
	{label = "type", does = "the text to find; a match's label (the letter shown on it) goes there", ctx = {.Search}, text = .Letters_And_Space, also = "label jump flash", group = .Search},
	{label = "type", does = "the line number", ctx = {.Line_Jump}, text = .Letters_And_Space, group = .Jump},
	{keys = {"Enter"}, does = "find it, then n and N repeat", ctx = {.Search}, group = .Search},
	{keys = {"Enter"}, does = "go to the line", ctx = {.Line_Jump}, group = .Jump},
	{keys = {"Backspace"}, does = "delete the last letter (empty: close)", ctx = {.Search}, group = .Search},
	{keys = {"Esc"}, does = "close", ctx = {.Search}, group = .Search},
	{keys = {"Backspace"}, does = "delete the last letter (empty: close)", ctx = {.Line_Jump}, group = .Jump},
	{keys = {"Esc"}, does = "close", ctx = {.Line_Jump}, group = .Jump},
	// The Cmd-/ list.
	{label = "type", does = "filter: keys, what they do, view names (Space too)", ctx = {.Keys}, text = .Letters_And_Space, group = .Lists},
	{keys = {"Backspace"}, does = "delete the last letter", ctx = {.Keys}, group = .Lists},
	{keys = {"Down", "Ctrl-N"}, does = "next row", ctx = {.Keys}, group = .Move},
	{keys = {"Up", "Ctrl-P"}, does = "previous row", ctx = {.Keys}, group = .Move},
	{keys = {"PgDn"}, does = "page down", ctx = {.Keys}, group = .Move},
	{keys = {"PgUp"}, does = "page up", ctx = {.Keys}, group = .Move},
	{keys = {"Enter", "Esc"}, does = "close; the view is as it was", ctx = {.Keys}, group = .Lists},
	// The Cmd-P palette.
	{label = "type", does = "filter: what a command does, its keys, a group (Space too)", ctx = {.Palette}, text = .Letters_And_Space, group = .Lists},
	{keys = {"Backspace"}, does = "delete the last letter", ctx = {.Palette}, group = .Lists},
	{keys = {"Down", "Ctrl-N"}, does = "next row", ctx = {.Palette}, group = .Move},
	{keys = {"Up", "Ctrl-P"}, does = "previous row", ctx = {.Palette}, group = .Move},
	{keys = {"PgDn"}, does = "page down", ctx = {.Palette}, group = .Move},
	{keys = {"PgUp"}, does = "page up", ctx = {.Palette}, group = .Move},
	{keys = {"Enter"}, does = "run the command in the view", ctx = {.Palette}, group = .Lists},
	{keys = {"Esc"}, does = "close; the view is as it was", ctx = {.Palette}, group = .Lists},
	// The recent projects list.
	{label = "type", does = "filter the projects by name or path (Space too)", ctx = {.Projects}, text = .Letters_And_Space, also = "query search letters", group = .Lists},
	{keys = {"Backspace"}, does = "delete the last letter", ctx = {.Projects}, group = .Lists},
	{keys = {"Down", "Ctrl-N"}, does = "next row", ctx = {.Projects}, group = .Move},
	{keys = {"Up", "Ctrl-P"}, does = "previous row", ctx = {.Projects}, group = .Move},
	{keys = {"PgDn"}, does = "page down", ctx = {.Projects}, group = .Move},
	{keys = {"PgUp"}, does = "page up", ctx = {.Projects}, group = .Move},
	{keys = {"Enter"}, does = "show it here: a project of this window, or add a recent one (Open Folder…: choose one)", ctx = {.Projects}, also = "switch launch add workspace", group = .Lists},
	{keys = {"Cmd-Enter"}, does = "open the selected folder in a new window", ctx = {.Projects}, act = .Project_New_Window, also = "launch separate window", group = .Lists},
	{keys = {"Cmd-Backspace"}, does = "close the selected project of this window", ctx = {.Projects}, act = .Project_Close, also = "remove session", group = .Lists},
	{keys = {"Esc"}, does = "close the list; this window is as it was", ctx = {.Projects}, group = .Lists},
	// Space, where it is a prefix.
	{keys = {"Space ?"}, does = "search all keys", ctx = SPACE_CONTEXTS, act = .Keys_Open, also = "help keybindings shortcuts", group = .Help},
	{keys = {"Space"}, label = "Space (pause)", does = "show this view's keys", ctx = SPACE_CONTEXTS, also = "help which-key", group = .Help},
	// Everywhere.
	{keys = {"Cmd-P"}, does = "run a command by name (again: close)", ctx = EVERYWHERE, act = .Palette_Toggle, also = "command palette actions Zed", group = .Help},
	{label = "palette", palette = true, does = "symbols in all files", ctx = EVERYWHERE - (READ + TREE), act = .Project_Symbols, also = "project Zed go to symbol IntelliJ g S", group = .Symbols},
	{label = "palette", palette = true, does = "types in all files (structs, classes, enums, ...)", ctx = EVERYWHERE, act = .Project_Types, also = "go to type class IntelliJ Cmd-P", group = .Symbols},
	{keys = {"Cmd-Shift-F", "Ctrl-Shift-F"}, does = "find text in files", ctx = EVERYWHERE, act = .Grep_Open, also = "grep search", group = .Search},
	{keys = {"Cmd-0", "Ctrl-Shift-G"}, does = "Git changes sidebar", ctx = EVERYWHERE, act = .Changes_Open, also = "diff", group = .Git},
	{keys = {"Cmd-9"}, does = "Git history: the commits", ctx = EVERYWHERE, act = .History_Open, also = "log commits sidebar", group = .Git},
	{keys = {"Cmd-8"}, does = "pull requests of the GitHub repository", ctx = EVERYWHERE, act = .PRs_Open, also = "PR GitHub review sidebar", group = .Git},
	{keys = {"Cmd-7"}, does = "Git worktrees and local branches (switch to a worktree, inspect a branch)", ctx = EVERYWHERE, act = .Branches_Open, also = "branch worktree switch checkout list sidebar", group = .Git},
	{label = "palette", palette = true, does = "review the PR's files in its own worktree (asks before it fetches)", ctx = EVERYWHERE, act = .PR_Review, also = "pull request checkout worktree review files", group = .Git},
	{label = "palette", palette = true, does = "PR review: back to the project (the review worktree stays)", ctx = EVERYWHERE, act = .PR_Leave, also = "pull request leave exit", group = .Git},
	{label = "palette", palette = true, does = "PR review: check for a newer head and move to it (asks first)", ctx = EVERYWHERE, act = .PR_Update, also = "pull request update pull fetch new commits", group = .Git},
	{label = "palette", palette = true, does = "PR review: remove the review worktree (asks; only when nothing would be lost)", ctx = EVERYWHERE, act = .PR_Remove, also = "pull request delete clean worktree", group = .Git},
	{label = "palette", palette = true, does = "PR review: the submit box (Comment, Approve, Request changes; asks before it sends)", ctx = EVERYWHERE, act = .PR_Submit, also = "pull request submit approve request changes finish", group = .Git},
	{label = "palette", palette = true, does = "PR review: mark the shown file viewed on GitHub (again: not viewed; d v in its diff)", ctx = EVERYWHERE, act = .PR_Viewed, also = "pull request reviewed seen checkbox", group = .Git},
	{label = "palette", palette = true, does = "next changed file's diff of the commit (History) or PR review shown (] f)", ctx = EVERYWHERE, act = .PR_File_Next, also = "pull request commit history next file", group = .Git},
	{label = "palette", palette = true, does = "previous changed file's diff of the commit (History) or PR review shown ([ f)", ctx = EVERYWHERE, act = .PR_File_Prev, also = "pull request commit history previous file", group = .Git},
	{keys = {"Cmd-B", "Cmd-1"}, does = "show or hide the folder tree", ctx = EVERYWHERE, act = .Tree_Toggle, also = "sidebar files explorer project JetBrains", group = .Files},
	{keys = {"Cmd-Shift-E"}, does = "this file in the tree, or back to the code", ctx = EVERYWHERE, act = .Reveal_Toggle, also = "reveal explorer Zed", group = .Files},
	{keys = {"Cmd-Shift-]"}, does = "next tab", ctx = EVERYWHERE, act = .Tab_Next_Global, group = .Tabs},
	{keys = {"Cmd-Shift-["}, does = "previous tab", ctx = EVERYWHERE, act = .Tab_Prev_Global, group = .Tabs},
	{keys = {"Cmd-W"}, does = "close the panel, else the tab (in the terminal: its shell's tab)", ctx = EVERYWHERE, act = .Close, also = "shell terminal tab", group = .Tabs},
	{keys = {"Space b o"}, does = "close the other tabs of this project (this file's stays; asks before dropping unsaved edits)", ctx = READ + {.Tree}, act = .Close_Other_Tabs, also = "only buffers buffer BufOnly close others Neovim LazyVim Zed", group = .Tabs},
	{keys = {"Cmd-Shift-N"}, does = "new window on this folder", ctx = EVERYWHERE, act = .New_Window, group = .Tabs},
	{keys = {"Cmd-Shift-O", "Cmd-Option-N"}, does = "projects: switch, add a recent one, or open one in a new window", ctx = EVERYWHERE, act = .Projects_Open, also = "open recent project folder switch launcher workspace window JetBrains Zed", group = .Tabs},
	{keys = {"Cmd-O"}, does = "open a file or a folder (the system's chooser): a folder as a project of this window", ctx = EVERYWHERE, act = .Open_Chooser, also = "open file folder project finder browse macOS Zed", group = .Files},
	{keys = {"Cmd-/"}, does = "search all keys (again: close)", ctx = EVERYWHERE, act = .Keys_Toggle, also = "help keybindings shortcuts", group = .Help},
	{keys = {"Cmd-Q"}, does = "quit", ctx = EVERYWHERE, act = .Quit, group = .Tabs},
	{keys = {"Cmd-J"}, does = "show or hide the terminal (the shell stays)", ctx = EVERYWHERE, act = .Terminal_Toggle, also = "bottom dock Zed", group = .Terminal},
	{keys = {"Ctrl-`"}, does = "keyboard to the terminal, or back to the code", ctx = EVERYWHERE, act = .Terminal_Focus, also = "focus toggle Zed", group = .Terminal},
	{keys = {"Cmd-D"}, does = "split the terminal right: a new shell beside it (two at most)", ctx = EVERYWHERE, act = .Terminal_Split, also = "split pane side by side shell Zed", group = .Terminal},
	{keys = {"Cmd-N"}, does = "a new shell in a new terminal tab", ctx = EVERYWHERE, act = .Terminal_New_Tab, also = "new tab shell console Zed", group = .Terminal},
	{keys = {"Cmd-L"}, does = "the ZDX chat pane (again: hide); with code selected, a chip of it at the message's cursor", ctx = EVERYWHERE, act = .Chat_Toggle, also = "zdx agent ai assistant conversation threads Cursor", group = .Chat},
	{keys = {"Cmd-Shift-."}, does = "the selected code as a chip at the chat message's cursor (Cmd-Shift->; as Cmd-L, but never opens or hides the pane alone)", ctx = EVERYWHERE, act = .Chat_Attach, also = "Cmd-Shift-> ⌘⇧> add selection attach chip zdx agent ai Cursor", group = .Chat},
	{keys = {"Cmd-N"}, does = "in the chat pane: a new conversation", ctx = EVERYWHERE, also = "new chat thread", group = .Chat, chat = true},
	{keys = {"@"}, does = "in the chat message or the inline assistant's prompt, at a word's start: a file or thread of this project (Enter or Tab picks, Esc keeps the @)", ctx = EVERYWHERE, also = "mention reference file thread context attach", group = .Chat, chat = true},
	{keys = {"Tab"}, does = "in the chat pane: this project's conversations (Enter switches)", ctx = EVERYWHERE, also = "threads switch change chat history resume", group = .Chat, chat = true},
	{keys = {"Ctrl-L"}, does = "in the chat pane: this thread's model (or a mode, or the default)", ctx = EVERYWHERE, also = "model picker switch llm provider fast smart", group = .Chat, chat = true},
	{keys = {"Ctrl-T"}, does = "in the chat pane: the thinking level of its model", ctx = EVERYWHERE, also = "reasoning effort thinking level", group = .Chat, chat = true},
	{keys = {"Ctrl-C"}, does = "in the chat pane: stop the running turn", ctx = EVERYWHERE, also = "cancel interrupt", group = .Chat, chat = true},
	{keys = {"Ctrl-E"}, does = "in the chat input: the saved code of the chip at the cursor (else all of the thread's)", ctx = EVERYWHERE, also = "selection snippet excerpt expand collapse attachment chip peek", group = .Chat, chat = true},
	{keys = {"Ctrl-G"}, does = "in the chat input: open the chip at the cursor in the code (Cmd-L: back)", ctx = EVERYWHERE, also = "go to source selection chip reference jump", group = .Chat, chat = true},
	{keys = {"Backspace", "Delete"}, does = "in the chat input: remove the chip (or character) before / after the cursor", ctx = EVERYWHERE, also = "chip selection attachment delete", group = .Chat, chat = true},
	{keys = {"Option-Up", "Option-Down"}, does = "in the chat pane: the input a row taller / shorter", ctx = EVERYWHERE, also = "composer height resize grow shrink", group = .Chat, chat = true},
	{keys = {"Option-0"}, does = "in the chat pane: the input's height by its text again", ctx = EVERYWHERE, also = "composer height reset auto", group = .Chat, chat = true},
	{keys = {"Esc"}, does = "in the chat input: Normal mode (again: the keyboard to the code)", ctx = EVERYWHERE, also = "vim mode insert normal", group = .Chat, chat = true},
	{keys = {"i", "a", "I", "A", "o", "O"}, label = "i a I A o O", does = "in the chat's Normal mode: type again (before, after, line start, line end, new line below, above)", ctx = EVERYWHERE, also = "vim insert mode", group = .Chat, chat = true},
	{keys = {"w", "b", "e", "f", "F", "t", "T", ";", ","}, label = "w b e  f F t T ; ,", does = "in the chat's message (Normal mode, v / V too) and transcript: the code's word and character motions, with a count; ; and , repeat the last f F t T of any view", ctx = EVERYWHERE, also = "vim motion word find char till repeat shared", group = .Chat, chat = true},
	{keys = {"h", "j", "k", "l"}, label = "hjkl 0 ^ $ gg G", does = "in the chat's Normal mode: move in the message (k on its first line: the transcript)", ctx = EVERYWHERE, also = "vim motion word line", group = .Chat, chat = true},
	{keys = {"d", "c", "y"}, label = "d c y + motion · dd cc yy · x X D C s S", does = "in the chat's Normal mode: delete, change, copy (a chip is one character)", ctx = EVERYWHERE, also = "vim operator delete change yank cut", group = .Chat, chat = true},
	{keys = {"p", "P"}, does = "in the chat's Normal mode: put what was deleted or copied after / before", ctx = EVERYWHERE, also = "vim paste put register", group = .Chat, chat = true},
	{keys = {"u", "Ctrl-R"}, does = "in the chat's Normal mode: undo, redo", ctx = EVERYWHERE, also = "vim undo redo", group = .Chat, chat = true},
	{keys = {"/", "n", "N"}, label = "/  n  N", does = "in the chat transcript (Normal mode): find text in this thread's transcript (link targets too; a letter on a match goes there), next / previous match", ctx = EVERYWHERE, also = "vim search find transcript view incsearch label flash url link", group = .Chat, chat = true},
	{keys = {"Enter"}, label = "Enter  za  yy", does = "in the chat transcript (Normal mode): open the line's reference or a table's link, show its chip's code, copy the line", ctx = EVERYWHERE, also = "vim transcript view read-only open copy link url table markdown", group = .Chat, chat = true},
	{keys = {"Ctrl-B h", "Ctrl-B j", "Ctrl-B k", "Ctrl-B l"}, label = "Ctrl-B h j k l", does = "the pane at the left / below / above / right gets the keyboard (tree, code, Git sidebar, chat, terminal)", ctx = EVERYWHERE, also = "leader prefix focus pane window move zmux tmux", group = .Tabs, terminal = true},
	{keys = {"Ctrl-B p"}, does = "back to the pane that had the keyboard before (the chat after a link)", ctx = EVERYWHERE, also = "leader prefix previous pane back return zmux tmux", group = .Tabs, terminal = true},
	{keys = {"Ctrl-B H", "Ctrl-B J", "Ctrl-B K", "Ctrl-B L"}, label = "Ctrl-B H J K L", does = "resize the pane toward that side (the tree, the chat: H / L move their one edge); H J K L again or held go on", ctx = EVERYWHERE, also = "leader prefix resize grow shrink divider width height zmux tmux", group = .Tabs, terminal = true},
	{keys = {"Ctrl-B Ctrl-B"}, does = "in the terminal: one Ctrl-B to the shell", ctx = EVERYWHERE, also = "leader prefix literal send zmux tmux", group = .Terminal, terminal = true},
}

// A key typed before another: g, z, d, [, ], Space; Space h, a group after Space; and i
// or a with a selection (a text object follows).
Key_Prefix :: enum u8 {
	None,
	G,
	Z,
	D,
	Open_Bracket,
	Close_Bracket,
	Space,
	Space_H, // Space h: Git hunks
	Space_B, // Space b: tabs (buffers, as Neovim's leader b)
	Inner, // i with a selection: a text object follows (i f)
	Around, // a with a selection (a f)
}

KEY_PREFIX_NAMES := [Key_Prefix]string {
	.None          = "",
	.G             = "g",
	.Z             = "z",
	.D             = "d",
	.Open_Bracket  = "[",
	.Close_Bracket = "]",
	.Space         = "Space",
	.Space_H       = "Space h",
	.Space_B       = "Space b",
	.Inner         = "i",
	.Around        = "a",
}

// The prefix waiting for its next key, or .None.
key_pending :: proc(app: ^App) -> Key_Prefix {
	switch {
	case app.pending_g:
		return .G
	case app.pending_z:
		return .Z
	case app.pending_d:
		return .D
	case app.pending_bracket == '[':
		return .Open_Bracket
	case app.pending_bracket == ']':
		return .Close_Bracket
	case app.pending_space_h:
		return .Space_H
	case app.pending_space_b:
		return .Space_B
	case app.pending_space:
		return .Space
	case app.pending_obj == 'i':
		return .Inner
	case app.pending_obj == 'a':
		return .Around
	}
	return .None
}

// The group prefix that `p` then `r` starts in `ctx` (Space then h: Space h), when the
// table has chords after it there; else .None.
@(private)
key_group_prefix :: proc(ctx: Key_Context, p: Key_Prefix, r: rune) -> Key_Prefix {
	if p == .None {
		return .None
	}
	rb: [8]u8
	buf: [32]u8
	spec := fmt.bprintf(buf[:], "%s %s", KEY_PREFIX_NAMES[p], key_rune_name(r, rb[:]))
	for name, g in KEY_PREFIX_NAMES {
		if g == .None || name != spec {
			continue
		}
		for &b in BINDINGS {
			if b.act != .None && ctx in b.ctx && len(binding_after(&b, g)) > 0 {
				return g
			}
		}
	}
	return .None
}

// Whether the view `ctx` takes typed text (the table has a "type" row for it): its input
// shows a text caret.
key_context_types :: proc(ctx: Key_Context) -> bool {
	for &b in BINDINGS {
		if b.text != .None && ctx in b.ctx && !b.chat {
			return true
		}
	}
	return false
}

// The view that has the keyboard.
key_context :: proc(app: ^App) -> Key_Context {
	if app.projects.open {
		return .Projects
	}
	if app.keys.open {
		return .Palette if app.keys.run else .Keys
	}
	switch app.mode {
	case .Normal:
		if app.select.open {
			return .Pick
		}
		if c := &app.prs.rs.compose; c.kind != .None && c.open {
			return .PR_Compose
		}
		if app.edit.insert && app.doc != nil {
			return .Insert
		}
		return .Visual if app.visual.kind != .None else .Reader
	case .Search:
		return .Line_Jump if app.search_line else .Search
	case .Tree:
		switch app.tree.q.kind {
		case .Filter:
			return .Tree_Filter_Input if app.tree.q.typing else .Tree_Filter
		case .Find:
			return .Tree_Find_Input if app.tree.q.typing else .Tree_Find
		case .None:
		}
		return .Tree
	case .Changes:
		if app.changes.tab == .PRs {
			return .PR_Review if app.prs.review.on else .PRs
		}
		if app.changes.tab == .Branches {
			if q := &app.branches.q; q.kind == .Filter {
				return .Branches_Filter_Input if q.typing else .Branches_Filter
			}
			return .Branches
		}
		hist := app.changes.tab == .History
		q := &app.history.q if hist else &app.changes.q
		switch q.kind {
		case .Filter:
			if hist {
				return .History_Filter_Input if q.typing else .History_Filter
			}
			return .Changes_Filter_Input if q.typing else .Changes_Filter
		case .Find:
			if hist {
				return .History_Find_Input if q.typing else .History_Find
			}
			return .Changes_Find_Input if q.typing else .Changes_Find
		case .None:
		}
		return .History if hist else .Changes
	case .Picker:
		return .Files
	case .Grep:
		return .Grep
	case .Symbols:
		return .Symbols
	case .Project_Symbols:
		return .Project_Symbols
	case .Locations:
		return .Locations
	case .Project_Uses:
		return .Project_Uses
	}
	return .Reader
}

// A rune as the table writes it: "Space" for ' ', else the character.
@(private)
key_rune_name :: proc(r: rune, buf: []u8) -> string {
	if r == ' ' {
		return "Space"
	}
	b, n := utf8.encode_rune(r)
	copy(buf, b[:n])
	return string(buf[:n])
}

// What `p` then `r` runs in `ctx`, or .None when it is not a chord there.
chord_action :: proc(ctx: Key_Context, p: Key_Prefix, r: rune) -> Key_Action {
	if p == .None {
		return .None
	}
	rb: [8]u8
	buf: [32]u8
	spec := fmt.bprintf(buf[:], "%s %s", KEY_PREFIX_NAMES[p], key_rune_name(r, rb[:]))
	for &b in BINDINGS {
		if b.act == .None || ctx not_in b.ctx {
			continue
		}
		for k in b.keys {
			if k == spec {
				return b.act
			}
		}
	}
	return .None
}

// Whether `spec` is a global shortcut: Cmd, Ctrl with Shift, or Ctrl-` (the terminal).
is_global_spec :: proc(spec: string) -> bool {
	return strings.has_prefix(spec, "Cmd-") || strings.has_prefix(spec, "Ctrl-Shift-") || spec == "Ctrl-`"
}

// The global shortcut `spec` ("Cmd-Shift-F"), or .None. Global shortcuts work in every
// view; the action decides what it does there (Cmd-C copies only a selection).
global_action :: proc(spec: string) -> Key_Action {
	if !is_global_spec(spec) {
		return .None
	}
	for &b in BINDINGS {
		if b.act == .None {
			continue
		}
		for k in b.keys {
			if k == spec {
				return b.act
			}
		}
	}
	return .None
}

// The event a global action sends to handle_event; ok is false for the actions the app
// runs itself (Close, Quit, Copy, New_Window, the Terminal_ actions, and the project
// list's Project_New_Window and Project_Close).
global_event :: proc(act: Key_Action) -> (k: Key, ok: bool) {
	#partial switch act {
	case .Palette_Toggle:
		return .Palette, true
	case .Files_Open:
		return .Files, true // Space f from the palette
	case .Symbols:
		return .Symbols, true
	case .Project_Symbols:
		return .Project_Symbols, true
	case .Project_Types:
		return .Project_Types, true
	case .Grep_Open:
		return .Grep, true
	case .Changes_Open:
		return .Changes, true
	case .History_Open:
		return .History, true
	case .PRs_Open:
		return .PRs, true
	case .Branches_Open:
		return .Branches, true
	case .Tree_Toggle:
		return .Toggle_Tree, true
	case .Reveal_Toggle:
		return .Reveal, true
	case .Tab_Next_Global:
		return .Next_Tab, true
	case .Tab_Prev_Global:
		return .Prev_Tab, true
	case .Preview_Toggle:
		return .Preview_Toggle, true
	case .Keys_Toggle:
		return .Keys, true
	case .Projects_Open:
		return .Projects, true
	}
	return {}, false
}

// Whether `act` has a chord in the table (key_run runs it).
@(private)
action_has_chord :: proc(act: Key_Action) -> bool {
	for &b in BINDINGS {
		if b.act != act {
			continue
		}
		for k in b.keys {
			if strings.index_byte(k, ' ') > 0 {
				return true
			}
		}
	}
	return false
}

// Runs a chord. `count` is the count typed before the prefix (12gg).
@(private)
key_run :: proc(app: ^App, act: Key_Action, count: int) {
	#partial switch act {
	case .First_Line:
		if app.doc != nil {
			line_jump(app, count if count > 0 else 1)
		}
	case .Tree_Top:
		tree_move(&app.tree, -len(app.tree.rows), app.tree_rows)
	case .List_Top:
		#partial switch app.mode {
		case .Changes:
			if app.changes.tab == .PRs && app.prs.review.on {
				prr_move(app, -len(app.prs.rs.rows))
			} else if app.changes.tab == .History {
				history_move(app, -len(app.history.rows))
			} else if app.changes.tab == .PRs {
				prs_move(app, -len(app.prs.rows))
			} else if app.changes.tab == .Branches {
				branches_move_describe(app, -len(app.branches.rows))
			} else {
				changes_move_peek(app, -len(app.changes.rows))
			}
		case .Locations:
			locations_move(app, -len(app.nav.locs))
		case .Project_Uses:
			puses_move(app, -len(app.puses.matches))
		}
	case .Grep_Open:
		open_grep(app)
	case .Declaration, .Uses, .Project_Uses:
		if app.doc != nil {
			nav_request(app, .Declaration if act == .Declaration else .Uses if act == .Uses else .Project_Uses)
		}
	case .Changes_Hunk_Next, .Changes_Hunk_Prev:
		changes_hunk_step(app, act == .Changes_Hunk_Next)
	case .Delete_Line:
		if app.doc != nil {
			edit_delete_lines(app, max(count, 1))
		}
	case .Project_Declaration:
		if app.doc != nil {
			pdecl_request(app)
		}
	case .Symbols:
		open_symbols(app)
	case .Project_Symbols:
		open_project_symbols(app)
	case .Reveal_In_Tree:
		reveal_in_tree(app)
	case .Files_Open:
		open_picker(app)
	case .Keys_Open:
		keys_open(app)
	case .Scroll_Right, .Scroll_Left:
		n := max(count, 1)
		scroll_columns_keys(app, n if act == .Scroll_Right else -n)
	case .Scroll_Middle, .Scroll_Top, .Scroll_Bottom:
		if app.doc != nil {
			scroll_cursor_line(app, 'z' if act == .Scroll_Middle else 't' if act == .Scroll_Top else 'b')
		}
	case .Tab_Next, .Tab_Prev, .Tab_Last, .Tab_First:
		review_tab(app, act == .Tab_Next || act == .Tab_Last, act == .Tab_Last || act == .Tab_First)
	case .Fold_Toggle:
		review_request(app, .Fold_Toggle)
	case .Fold_Open:
		review_request(app, .Fold_Open)
	case .Fold_Close:
		review_request(app, .Fold_Close)
	case .Fold_Close_All:
		review_request(app, .Fold_Close_All)
	case .Fold_Open_All:
		fold_open_all(app)
	case .Hunk_Next:
		review_request(app, .Hunk_Next)
	case .Hunk_Prev:
		review_request(app, .Hunk_Prev)
	case .Func_Start_Next:
		review_request(app, .Func_Start_Next)
	case .Func_Start_Prev:
		review_request(app, .Func_Start_Prev)
	case .Func_End_Next:
		review_request(app, .Func_End_Next)
	case .Func_End_Prev:
		review_request(app, .Func_End_Prev)
	case .Section_Start_Next:
		review_request(app, .Section_Start_Next)
	case .Section_Start_Prev:
		review_request(app, .Section_Start_Prev)
	case .Section_End_Next:
		review_request(app, .Section_End_Next)
	case .Section_End_Prev:
		review_request(app, .Section_End_Prev)
	case .Changed_File_Next:
		review_request(app, .File_Next)
	case .Changed_File_Prev:
		review_request(app, .File_Prev)
	case .Inline_Diff:
		inline_toggle(app)
	case .Diff_Split:
		diff_view_toggle(app)
	case .PR_Viewed:
		prr_toggle_viewed_shown(app)
	case .PR_File_Next, .PR_File_Prev:
		if !history_diff_file_step(app, act == .PR_File_Next) {
			prr_file_step(app, act == .PR_File_Next)
		}
	case .Table_Source:
		md_reader_toggle(app)
	case .Close_Other_Tabs:
		app.close_others = true // the app runs it: unsaved edits need its question
	case .Select_Function_Inner ..= .Select_Brace_Outer:
		if app.doc != nil {
			// The actions come in pairs (inner, then outer), in Text_Object order.
			k := int(act) - int(Key_Action.Select_Function_Inner)
			select_request(app, {obj = syntax.Text_Object(k / 2), inner = k % 2 == 0})
		}
	}
}

// The key after a prefix (g, z, d, [, ], Space, Space h, Space b, i, a) in a view without
// text entry. Returns true when the key was used: a chord of the table, a group prefix
// (Space h, Space b: it waits for its next key), Esc (it only cancels the prefix), or
// any key after [, ], z, d, Space h, Space b, i, or a (they take the next key). Otherwise the key goes on as if no prefix had
// been typed: g j moves down, Space j too.
@(private)
key_prefix_event :: proc(app: ^App, ev: Event, count: int) -> bool {
	p := key_pending(app)
	app.pending_g, app.pending_z, app.pending_d, app.pending_space, app.pending_space_h, app.pending_space_b, app.pending_bracket = false, false, false, false, false, false, 0
	app.pending_obj = 0
	if p == .None {
		return false
	}
	if k, ok := ev.(Key); ok && k == .Escape {
		return true
	}
	r, is_rune := ev.(rune)
	if is_rune {
		ctx := key_context(app)
		if act := chord_action(ctx, p, r); act != .None {
			if act == .Diff_Split {
				// One row of the table (the Space overview has no room for more):
				// d s, and a PR review's d v, ] f, [ f.
				switch {
				case p == .D && r == 'v':
					act = .PR_Viewed
				case p == .Close_Bracket:
					act = .PR_File_Next
				case p == .Open_Bracket:
					act = .PR_File_Prev
				}
			}
			key_run(app, act, count)
			return true
		}
		#partial switch key_group_prefix(ctx, p, r) {
		case .Space_H:
			app.pending_space_h = true
			return true
		case .Space_B:
			app.pending_space_b = true
			return true
		}
	}
	#partial switch p {
	case .Z, .D:
		if is_rune {
			set_message(app, "%s%c: not a command", KEY_PREFIX_NAMES[p], r)
		}
		return true
	case .Inner, .Around:
		if is_rune {
			set_message(app, "%s%c: not a text object (%s)", KEY_PREFIX_NAMES[p], r, "f c a w \" ' ` ( [ { b B")
		}
		return true
	case .Space_H, .Space_B:
		if is_rune {
			set_message(app, "%s %c: not a command", KEY_PREFIX_NAMES[p], r)
		}
		return true
	case .Open_Bracket, .Close_Bracket:
		if is_rune {
			set_message(app, "%s%c: not a motion%s", KEY_PREFIX_NAMES[p], r, " in the tree" if app.mode == .Tree else "")
		}
		return true
	}
	return false
}

// ---------------------------------------------------------------- which-key hint

// How long a prefix waits before its hint shows. A chord typed faster runs at once and
// shows nothing: the hint never delays a key.
KEY_HINT_DELAY :: 500 * time.Millisecond

Key_Hint :: struct {
	prefix: Key_Prefix, // the prefix the hint is for
	since:  time.Tick, // when it was typed
	shown:  bool,
}

// After each event: a prefix that is now pending starts the hint's wait; else it ends.
@(private)
key_hint_after_event :: proc(app: ^App) {
	p := key_pending(app)
	if p == .None {
		app.hint = {}
		return
	}
	app.hint = {prefix = p, since = time.tick_now()}
}

// Called each frame: shows the hint when its wait is over. Returns true to redraw.
key_hint_tick :: proc(app: ^App) -> bool {
	h := &app.hint
	if h.prefix == .None || h.shown {
		return false
	}
	if key_pending(app) != h.prefix {
		app.hint = {}
		return false
	}
	if time.tick_since(h.since) < KEY_HINT_DELAY {
		return false
	}
	h.shown = true
	return true
}

// How long the event loop may sleep before the hint is due; ok is false when no hint
// waits (then nothing needs a timer).
key_hint_wait :: proc(app: ^App) -> (wait: time.Duration, ok: bool) {
	h := &app.hint
	if h.prefix == .None || h.shown || key_pending(app) != h.prefix {
		return 0, false
	}
	return max(KEY_HINT_DELAY - time.tick_since(h.since), 0), true
}

// Whether the hint is on screen now.
key_hint_visible :: proc(app: ^App) -> bool {
	return app.hint.shown && app.hint.prefix != .None && key_pending(app) == app.hint.prefix
}

// Sorts binding indices for showing: by group (Key_Group order), then keys that do the
// same thing side by side (g s next to g O: both "symbols in this file"), then table
// order. The Space overview, the prefix hints, and the Cmd-/ list all use it.
key_sheet_sort :: proc(rows: []int) {
	// For each row, the first table index among `rows` that does the same thing.
	Keyed :: struct {
		group:      Key_Group,
		first, idx: int,
	}
	keyed := make([]Keyed, len(rows), context.temp_allocator)
	for i, k in rows {
		first := i
		for j in rows {
			if j < first && BINDINGS[j].group == BINDINGS[i].group && BINDINGS[j].does == BINDINGS[i].does {
				first = j
			}
		}
		keyed[k] = {BINDINGS[i].group, first, i}
	}
	slice.sort_by(keyed, proc(a, b: Keyed) -> bool {
		if a.group != b.group {
			return a.group < b.group
		}
		if a.first != b.first {
			return a.first < b.first
		}
		return a.idx < b.idx
	})
	for kd, k in keyed {
		rows[k] = kd.idx
	}
}

// The keys of the hint, as indices into BINDINGS in key_sheet_sort order: after Space,
// every key of the view (for its selected row: Binding.on); after another prefix, its chords in the view.
key_hint_rows :: proc(app: ^App, out: ^[dynamic]int) {
	clear(out)
	p := key_pending(app)
	if p == .None {
		return
	}
	ctx := key_context(app)
	target := key_target(app, ctx)
	for &b, i in BINDINGS {
		if ctx not_in b.ctx || !binding_for(&b, target) {
			continue
		}
		if p == .Space || len(binding_after(&b, p, context.temp_allocator)) > 0 {
			append(out, i)
		}
	}
	key_sheet_sort(out[:])
}

// One line of the hint: the keys (as shown after the prefix), what they do in short,
// and the group. Keys that do the same thing are one line.
Key_Overview_Item :: struct {
	keys, does: string,
	group:      Key_Group,
	binding:    int, // the first of its bindings (BINDINGS index)
}

// The hint's lines after a pause on a prefix: after Space, the keys of the view itself
// (not the Cmd shortcuts, which work everywhere, the chat's and the terminal's own keys,
// typing, or the pause itself), one line per thing they do (aliases together, "next" and
// "previous" pairs in one line), in key_sheet_sort order with the basic moves last;
// after another prefix, its chords. Space ? and Cmd-/ list everything, whole.
key_overview :: proc(app: ^App, out: ^[dynamic]Key_Overview_Item) {
	clear(out)
	p := key_pending(app)
	rows := make([dynamic]int, context.temp_allocator)
	key_hint_rows(app, &rows)
	for i in rows {
		b := &BINDINGS[i]
		keys: string
		if p == .Space {
			if b.chat || b.terminal || len(b.keys) == 0 || has_only_global_keys(b) {
				continue
			}
			keys = binding_keys(b)
		} else {
			keys = binding_after(b, p)
		}
		if p == .Space && b.act == .None && len(b.keys) == 1 && b.keys[0] == "Space" {
			continue // the pause that shows this
		}
		does := overview_does(b.does)
		if n := len(out); n > 0 && out[n - 1].group == b.group && out[n - 1].does == does {
			out[n - 1].keys = strings.concatenate({out[n - 1].keys, ", ", keys}, context.temp_allocator)
			continue
		}
		// A pair in one line: "next change" and "previous change" as "next / previous
		// change"; "page down" and "page up" as "page down / up".
		if pair := overview_pair_of(out[:], b.group, does); pair >= 0 {
			o := &out[pair]
			o.keys = strings.concatenate({o.keys, ", ", keys}, context.temp_allocator)
			o.does = overview_pair_text(o.does, does)
			continue
		}
		append(out, Key_Overview_Item{keys, does, b.group, i})
	}
	if p == .Space {
		// The basic moves (h j k l, w b, ...) last: a window too small for every line
		// drops them first, and the keys that are less known stay.
		slice.stable_sort_by(out[:], proc(a, b: Key_Overview_Item) -> bool {
			return a.group != .Move && b.group == .Move
		})
	}
}

// The line of `out` in `group` that `does` pairs with: "next X" with "previous X",
// "X down" with "X up". -1 when none.
@(private = "file")
overview_pair_of :: proc(out: []Key_Overview_Item, group: Key_Group, does: string) -> int {
	for o, i in out {
		if o.group != group {
			continue
		}
		if strings.has_prefix(does, "previous ") && o.does == strings.concatenate({"next ", does[len("previous "):]}, context.temp_allocator) {
			return i
		}
		if strings.has_suffix(does, " up") && len(does) > 3 && o.does == strings.concatenate({does[:len(does) - 3], " down"}, context.temp_allocator) {
			return i
		}
	}
	return -1
}

@(private = "file")
overview_pair_text :: proc(first, second: string) -> string {
	if strings.has_prefix(second, "previous ") {
		return strings.concatenate({"next / previous ", second[len("previous "):]}, context.temp_allocator)
	}
	return strings.concatenate({first, " / up"}, context.temp_allocator)
}

@(private = "file")
has_only_global_keys :: proc(b: ^Binding) -> bool {
	for k in b.keys {
		if !is_global_spec(k) {
			return false
		}
	}
	return true
}

// What a key does, in short for the hint: without the details in parentheses and after
// a semicolon (Cmd-/ shows them), and at most OVERVIEW_DOES_MAX cells, cut at a comma.
OVERVIEW_DOES_MAX :: 44

overview_does :: proc(does: string) -> string {
	s := does
	if i := strings.index(s, " ("); i > 0 {
		s = s[:i]
	}
	if i := strings.index(s, "; "); i > 0 {
		s = s[:i]
	}
	if utf8.rune_count(s) > OVERVIEW_DOES_MAX {
		cut := s[:min(len(s), OVERVIEW_DOES_MAX + 1)]
		if i := strings.last_index(cut, ", "); i > 0 {
			s = s[:i]
		}
	}
	return s
}

// The keys of `b` that follow prefix `p` ("d" of "g d"), joined by ", "; "" when none.
binding_after :: proc(b: ^Binding, p: Key_Prefix, allocator := context.temp_allocator) -> string {
	name := KEY_PREFIX_NAMES[p]
	parts := make([dynamic]string, context.temp_allocator)
	for k in b.keys {
		if len(k) > len(name) + 1 && strings.has_prefix(k, name) && k[len(name)] == ' ' {
			append(&parts, k[len(name) + 1:])
		}
	}
	return strings.join(parts[:], ", ", allocator)
}

// The keys of `b` as shown: its label, or its keys joined by ", " ("/" is a key).
binding_keys :: proc(b: ^Binding, allocator := context.temp_allocator) -> string {
	if len(b.label) > 0 {
		return b.label
	}
	return strings.join(b.keys, ", ", allocator)
}

// The views of `b`, for the Cmd-/ list: "everywhere", or their names.
binding_where :: proc(b: ^Binding, allocator := context.temp_allocator) -> string {
	if b.ctx == EVERYWHERE {
		return "everywhere"
	}
	parts := make([dynamic]string, context.temp_allocator)
	for c in Key_Context {
		if c in b.ctx {
			append(&parts, KEY_CONTEXT_NAMES[c])
		}
	}
	return strings.join(parts[:], ", ", allocator)
}
