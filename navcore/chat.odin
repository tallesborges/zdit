package navcore

import "base:runtime"
import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:unicode/utf8"

// The Chat pane: a ZDX conversation about this project, through the ZDX engine
// service's socket (engine.odin). The engine runs the agent, its tools, and the
// threads; zdit lists the project's threads (catalog resumable), shows one (thread_view),
// sends messages (submit, the editor panel's instruction layer), and follows the
// thread's events while it runs (subscribe). Replies are Markdown: the transcript is one
// read-only Markdown document, highlighted like any .md file and wrapped to the pane;
// its pipe tables are drawn as cells (md_table.odin). File references in it (`path`,
// `path:12`, `path:12-20`) open in the code.
//
// Socket calls run on worker threads (Chat_Job); each posts its reply lines to the
// inbox and wakes the UI loop; chat_poll applies them on the main thread. `gen` changes
// with the shown thread: replies for an earlier one are dropped.

Chat_Tab :: enum u8 {
	Chat,
	Threads,
}

// A thread of this project the engine lists (catalog resumable): newest first.
Chat_Thread :: struct {
	id, title, modified: string, // owned
	day:                 Day, // modified's local calendar day
}

Chat_Item_Kind :: enum u8 {
	User,
	Agent,
	Tool,
	Notice,
	Error,
}

Tool_Mark :: enum u8 {
	Pending,
	Ok,
	Failed,
}

// One entry of the transcript: a message, a tool call, or a notice.
Chat_Item :: struct {
	kind: Chat_Item_Kind,
	text: [dynamic]u8, // message text (Markdown), a tool's target, a notice
	who:  string, // owned: speaker of a message, name of a tool
	time: string, // owned: as the engine shows it ("07:18 PM")
	id:   string, // owned: a tool call's id
	mark: Tool_Mark,
	open: bool, // a reply still streaming
	sels: [dynamic]Code_Sel, // code attached to a user message (heap strings)
}

// Code attached to a message: a snapshot of a selection in a project file. `path` is
// relative to the project; lines and columns start at 1, columns count characters;
// `end` is the place just after the last selected character; `text` is the selected
// text as it was taken (the file may change later). Strings are heap memory.
Code_Sel :: struct {
	path:                 string,
	start_line, start_col: int,
	end_line, end_col:     int,
	text:                 string,
}

// What a transcript line is, for the renderer.
Chat_Line :: enum u8 {
	Blank,
	User_Head,
	Agent_Head,
	User,
	Agent,
	Tool,
	Notice,
	Error,
	Sel_Head, // an attached selection: "▸ path:range" (a click opens or expands it)
	Excerpt, // its saved text, when expanded (a fenced code block)
}

// A file reference in the transcript: bytes [start, end) of the document open `path`
// (relative to the project) at `line` (from 1; 0: none).
Chat_Link :: struct {
	start, end: int,
	path:       string, // owned
	line:       int,
	col:        int, // from 1, in characters; 0: the line's first non-blank
}

// Transcript bytes that name an attached selection (a chip in a message, or the head
// line of its shown text), and which one.
Chat_Sel_Row :: struct {
	start, end: int,
	item, sel:  int,
	chip:       bool, // a chip in the message's text
}

Chat_Msg_Kind :: enum u8 {
	Caps,
	Threads,
	Reopen,
	View,
	Submit,
	Title_Gen,
	Title_Set,
	Cancel,
	Sub_Line,
	Sub_End,
	Picker,
	Model_Set,
}

// A reply line (or a failure) from a worker.
@(private)
Chat_Msg :: struct {
	kind: Chat_Msg_Kind,
	gen:  int,
	line: string, // heap
	err:  string, // heap; "" when a line came
	// A thread_view parsed on the worker (`line` is "" then): a big thread takes long
	// to read, and the UI must not wait.
	view: ^Chat_View,
}

@(private)
Chat_View :: struct {
	items:   [dynamic]Chat_Item,
	title:   string, // heap
	running: bool,
}

@(private)
Chat_Job :: struct {
	chat:    ^Chat,
	kind:    Chat_Msg_Kind,
	gen:     int,
	socket:  string, // heap
	line:    string, // heap: the request
	timeout: int, // seconds per read; 0: none (a subscription)
	pre:     string, // heap: a request sent first on its own connection ("" none); its error ends the job
	sub:     bool, // read lines until the stream ends
	fd:      posix.FD, // guarded by chat.mutex; -1 when not connected
	stop:    bool, // guarded by chat.mutex
	done:    bool, // atomic
	notify:  proc(),
	worker:  ^thread.Thread,
}

Chat :: struct {
	shown:      bool, // the pane is open
	keys:       bool, // its input has the keyboard
	tab:        Chat_Tab,
	cols:       int, // width set by dragging its left edge; 0: automatic
	socket:     string, // owned; "" until first used (engine_socket_path)
	root:       string, // the project (app.root)
	started:    bool, // the thread list and the capabilities were asked for
	caps_ok:    bool,
	can_title:  bool, // the engine can name a new thread (generate, update_thread)
	caps_error: string, // owned: why sending is off ("" when not known yet or fine)
	threads:    [dynamic]Chat_Thread,
	threads_sel: int,
	threads_loading: bool,
	threads_error: string, // owned
	// The shown thread.
	thread_id:  string, // owned
	title:      string, // owned
	saved:      bool, // the engine has it (shown from thread_view or sent to)
	refused:    string, // owned: why it cannot be continued here ("" when it can)
	loading:    bool, // its thread_view is on the way
	items:      [dynamic]Chat_Item,
	working:    bool, // a turn runs
	thinking:   bool, // the model is reasoning (no text yet)
	sending:    bool, // a submit is on the way
	pending:    string, // owned: a message waiting for the subscription
	titled:     bool, // a title was asked for this thread
	status:     string, // owned: the line over the input
	status_bad: bool,
	gen:        int,
	// The transcript as a Markdown document, its line kinds, and its file references.
	doc:        ^Document,
	kinds:      [dynamic]Chat_Line,
	links:      [dynamic]Chat_Link,
	dirty:      bool, // the items changed: build the document again
	exists:     map[string]bool, // owned keys: file references already checked on disk
	// Wrapped rows of `doc` at `rows_cols` cells: byte ranges.
	rows:       [dynamic][2]int,
	rows_cols:  int,
	rows_doc:   ^Document,
	// The pipe tables of `doc`, laid out at `rows_cols` (md_table.odin), and for each of
	// `rows` its table and row there ({-1, 0}: a row of text). A table's rows are the
	// byte range of the source line they show.
	tables:     [dynamic]Md_Table,
	row_table:  [dynamic][2]int,
	scroll:     int, // first row shown
	follow:     bool, // keep the last row in view
	view_rows:  int, // rows the transcript area shows, set by the UI
	anchor:     int, // byte of the first row shown: kept in view when the width changes
	anchor_cols: int, // the wrap width `anchor` was taken at (0: none)
	// The message being typed: bytes, the cursor a byte offset; and the code chips in
	// it (Cmd-L in the code with a selection): draft[k] is the k-th SEL_CHIP of input.
	input:      [dynamic]u8,
	cur:        int,
	draft:      [dynamic]Code_Sel,
	input_set:  int, // rows of the input set by hand (drag, Option-Up/Down); 0: by its text
	input_scroll: int, // first input row shown
	peek:       int, // the draft chip whose saved text shows in place of the transcript, plus one
	peek_scroll: int, // its first line shown
	// The input's modes (chat_vim.odin).
	vim:        Chat_Vim,
	focus:      Chat_Focus,
	vim_count:  int,
	vim_op:     u8, // 'd', 'c', or 'y' waiting for its motion; 0: none
	vim_op_count: int,
	vim_g:      bool, // g typed: gg follows
	vim_z:      bool, // z typed in the transcript: za follows
	want:       int, // the column (in characters) j and k keep
	reg:        Chat_Register,
	undo, redo: [dynamic]Chat_Snap,
	tpos:       int, // Normal mode in the transcript (VIEW): its cursor, a byte of `doc`
	twant:      int, // the cell in a row j and k keep there (max(int): the row's end)
	tvis:       Visual_Kind, // v or V in the transcript: from `tanchor` to the cursor
	tanchor:    int,
	vim_find:   u8, // f, F, t, or T typed (the message or the transcript): its character follows
	refs:       Ref_Picker, // @ in the message: a file or thread of the project (refs.odin)
	dvis:       Visual_Kind, // v or V in the message (Normal mode): from `danchor` to the cursor
	danchor:    int,
	tfrom:      Chat_Vim, // the message's mode when the transcript took the keyboard
	tmarks:     map[string]int, // owned keys: each thread's place last read in VIEW
	search:     Chat_Search, // / in VIEW (chat_search.odin)
	ins_cur, ins_at, ins_len: int, // where Insert mode stopped, the cursor and length after its Esc
	has_pending: bool, // a message waits for the subscription
	pending_sels: [dynamic]Code_Sel, // its selections
	sel_rows:   [dynamic]Chat_Sel_Row,
	expanded:   map[[2]int]bool, // item and selection shown with their text
	// The model and thinking level of the shown thread (catalog picker), and the picker
	// list while it is open (Ctrl-L, Ctrl-T).
	models:     Chat_Models,
	pick:       Chat_Pick,
	pick_wanted: Chat_Pick, // asked for before the models came: opens when they do
	pick_query: [dynamic]u8,
	pick_sel:   int,
	pick_scroll: int,
	// Workers.
	mutex:      sync.Mutex,
	inbox:      [dynamic]Chat_Msg, // guarded by mutex
	jobs:       [dynamic]^Chat_Job,
	sub:        ^Chat_Job, // the shown thread's subscription
	sub_ready:  bool,
}

CHAT_REQUIRED :: [?]string{"ordinary_submit", "zdit_submit", "subscribe_thread", "thread_views", "catalog", "reopen_thread"}
CHAT_TIMEOUT :: 30 // seconds, as zdx's socket client
CHAT_TITLE_TIMEOUT :: 120

// ---------------------------------------------------------------- opening

// Cmd-L: shows the pane with the keyboard; from it, hides it. The first time it lists
// the project's threads and starts a new conversation.
chat_toggle :: proc(app: ^App) {
	c := &app.chat
	if !project_activate(app) {
		set_message(app, "open a folder to chat about it")
		return
	}
	if c.shown && c.keys {
		chat_hide(app)
		return
	}
	c.shown = true
	c.keys = true
	chat_snap(c)
	chat_resume_insert(c) // ready to type, where typing stopped
	chat_start(app)
}

chat_hide :: proc(app: ^App) {
	app.chat.shown = false
	app.chat.keys = false
}

// Asks for the capabilities and the thread list once; starts a new thread.
chat_start :: proc(app: ^App) {
	c := &app.chat
	if c.started {
		return
	}
	c.started = true
	c.root = app.root
	c.follow = true
	if len(c.socket) == 0 {
		c.socket = engine_socket_path()
	}
	chat_job(app, .Caps, engine_request("status"))
	chat_refresh_threads(app)
	if len(c.thread_id) == 0 {
		chat_new(app)
	}
}

chat_refresh_threads :: proc(app: ^App) {
	c := &app.chat
	c.threads_loading = true
	chat_job(app, .Threads, engine_request("catalog", {"kind", jq("resumable")}, {"root", jq(c.root)}))
}

// A new conversation: a new thread id (the engine creates the thread on the first
// message), subscribed to before it exists.
chat_new :: proc(app: ^App) {
	c := &app.chat
	chat_switch(app, new_thread_id())
	c.saved = false
	chat_subscribe(app)
	chat_load_models(app)
	chat_set_status(c, "", false)
}

// Shows thread `id` of the list: its history, then follows it.
chat_open_thread :: proc(app: ^App, id: string, title: string) {
	c := &app.chat
	chat_switch(app, strings.clone(id))
	delete(c.title)
	c.title = strings.clone(title)
	c.saved = true
	c.loading = true
	c.tab = .Chat
	chat_job(app, .Reopen, engine_request("catalog", {"kind", jq("reopen")}, {"root", jq(c.root)}, {"thread_id", jq(id)}))
	chat_load_view(app)
	chat_subscribe(app)
	chat_load_models(app)
	chat_set_status(c, "", false)
}

// Leaves the shown thread for `id` (owned).
@(private)
chat_switch :: proc(app: ^App, id: string) {
	c := &app.chat
	c.gen += 1
	chat_sub_stop(c)
	delete(c.thread_id)
	c.thread_id = id
	delete(c.title)
	c.title = ""
	delete(c.refused)
	c.refused = ""
	delete(c.pending)
	c.pending = ""
	c.has_pending = false
	code_sels_free(&c.pending_sels)
	clear(&c.expanded)
	c.peek, c.anchor_cols = 0, 0
	c.focus, c.tvis, c.dvis = .Draft, .None, .None // the cursors belong to the thread left
	chat_models_clear(&c.models) // the picked model belongs to the thread left
	c.pick, c.pick_wanted = .None, .None
	chat_items_clear(c)
	c.working, c.thinking, c.sending, c.loading, c.titled = false, false, false, false, false
	c.scroll, c.follow = 0, true
	c.dirty = true
}

@(private)
chat_load_view :: proc(app: ^App) {
	c := &app.chat
	chat_job(app, .View, engine_request("thread_view", {"thread_id", jq(c.thread_id)}))
}

@(private)
chat_subscribe :: proc(app: ^App) {
	c := &app.chat
	chat_sub_stop(c)
	c.sub_ready = false
	c.sub = chat_job(app, .Sub_Line, engine_request("subscribe", {"renderer", "false"}, {"thread_id", jq(c.thread_id)}), sub = true)
}

// A version 4 UUID (heap).
new_thread_id :: proc() -> string {
	b: [16]u8
	crypto.rand_bytes(b[:])
	b[6] = b[6] & 0x0f | 0x40
	b[8] = b[8] & 0x3f | 0x80
	return fmt.aprintf("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x", b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
}

// ---------------------------------------------------------------- sending

// Sends the typed message. Waits for the subscription when it is not ready yet.
chat_send :: proc(app: ^App) {
	c := &app.chat
	text := strings.trim_space(string(c.input[:]))
	switch {
	case len(text) == 0 && len(c.draft) == 0:
		return
	case len(c.refused) > 0:
		chat_set_status(c, fmt.tprintf("this thread cannot be continued here: %s (Cmd-N: a new one)", c.refused), true)
		return
	case len(c.caps_error) > 0:
		chat_set_status(c, c.caps_error, true)
		return
	case c.sending || c.has_pending:
		chat_set_status(c, "the last message is still being sent", true)
		return
	}
	item := Chat_Item{kind = .User, who = strings.clone("You", runtime.heap_allocator())}
	append(&item.text, ..transmute([]u8)text) // its chips, in order: item.sels
	for sel in c.draft {
		append(&item.sels, code_sel_clone(sel))
	}
	append(&c.items, item)
	delete(c.pending)
	c.pending = strings.clone(text)
	c.has_pending = true
	code_sels_free(&c.pending_sels)
	c.pending_sels, c.draft = c.draft, {}
	clear(&c.input)
	c.cur, c.input_scroll, c.peek, c.dvis = 0, 0, 0, .None
	chat_snaps_clear(&c.undo) // a sent message is not undone
	chat_snaps_clear(&c.redo)
	chat_insert_mode(c, false)
	c.follow = true
	c.dirty = true
	if c.sub == nil {
		chat_subscribe(app)
	}
	chat_flush(app)
}

// Submits the waiting message once the subscription is open (the engine sends the
// turn's events only to subscriptions that exist when it starts).
@(private)
chat_flush :: proc(app: ^App) {
	c := &app.chat
	if !c.has_pending || !c.sub_ready {
		if c.has_pending {
			chat_set_status(c, "connecting to the ZDX engine…", false)
		}
		return
	}
	// The attached code goes in the message's own text (selection_text.odin).
	text := sel_text_compose(c.pending, c.pending_sels[:])
	line := engine_request("submit", {"thread_id", jq(c.thread_id)}, {"root", jq(c.root)}, {"ordinary", "true"}, {"zdit", "true"}, {"text", jq(text)}, {"images", "[]"}, {"follow", jq("none")}, {"delivery", jq("queue")})
	pre := ""
	if !c.saved && len(c.models.pending) > 0 {
		// A model picked before the first message is stored with the thread's root, so
		// the first turn already runs it (as the TUI does).
		pre = engine_request("update_thread", {"thread_id", jq(c.thread_id)}, {"root", jq(c.root)}, {"config_root", jq(c.root)}, {"model", jq(c.models.pending)})
	}
	chat_job(app, .Submit, line, pre = pre)
	if !c.saved && !c.titled && c.can_title {
		c.titled = true
		title_text := sel_text_plain(c.pending, c.pending_sels[:])
		chat_job(app, .Title_Gen, engine_request("generate", {"kind", jq("title")}, {"root", jq(c.root)}, {"text", jq(title_text)}, {"thread_id", jq(c.thread_id)}), timeout = CHAT_TITLE_TIMEOUT)
	}
	delete(c.pending)
	c.pending = ""
	c.has_pending = false
	code_sels_free(&c.pending_sels)
	c.sending = true
	chat_set_status(c, "sending…", false)
}

// Ctrl-C: stops the running turn of the shown thread.
chat_cancel :: proc(app: ^App) {
	c := &app.chat
	if !c.working && !c.sending {
		return
	}
	chat_job(app, .Cancel, engine_request("cancel", {"thread_id", jq(c.thread_id)}))
	chat_set_status(c, "stopping…", false)
}

// ---------------------------------------------------------------- workers

// Starts a socket call on a worker thread. Its reply comes to chat_poll as `kind`.
@(private)
chat_job :: proc(app: ^App, kind: Chat_Msg_Kind, line: string, sub := false, timeout := CHAT_TIMEOUT, pre := "") -> ^Chat_Job {
	c := &app.chat
	if len(c.socket) == 0 {
		c.socket = engine_socket_path()
	}
	j := new(Chat_Job, runtime.heap_allocator())
	j^ = {
		chat    = c,
		kind    = kind,
		gen     = c.gen,
		socket  = strings.clone(c.socket, runtime.heap_allocator()),
		line    = strings.clone(line, runtime.heap_allocator()),
		pre     = strings.clone(pre, runtime.heap_allocator()),
		timeout = 0 if sub else timeout,
		sub     = sub,
		fd      = -1,
		notify  = app.hl.notify,
	}
	append(&c.jobs, j)
	j.worker = thread.create_and_start_with_poly_data(j, chat_worker)
	return j
}

@(private = "file")
chat_post :: proc(c: ^Chat, kind: Chat_Msg_Kind, gen: int, line, err: string, notify: proc()) {
	sync.mutex_lock(&c.mutex)
	append(&c.inbox, Chat_Msg{kind = kind, gen = gen, line = strings.clone(line, runtime.heap_allocator()), err = strings.clone(err, runtime.heap_allocator())})
	sync.mutex_unlock(&c.mutex)
	if notify != nil {
		notify()
	}
}

@(private = "file")
chat_worker :: proc(j: ^Chat_Job) {
	context.allocator = runtime.heap_allocator()
	c := j.chat
	defer sync.atomic_store(&j.done, true)
	if len(j.pre) > 0 {
		if why := chat_pre_call(j); len(why) > 0 {
			chat_post(c, j.kind, j.gen, "", why, j.notify)
			return
		}
	}
	fd, why := engine_connect(j.socket, j.timeout)
	sync.mutex_lock(&c.mutex)
	stopped := j.stop
	if !stopped {
		j.fd = fd
	}
	sync.mutex_unlock(&c.mutex)
	if stopped {
		if fd >= 0 {
			posix.close(fd)
		}
		return
	}
	end :: proc(j: ^Chat_Job, err: string) {
		chat_post(j.chat, .Sub_End if j.sub else j.kind, j.gen, "", err, j.notify)
	}
	if fd < 0 {
		end(j, why)
		return
	}
	defer {
		sync.mutex_lock(&c.mutex)
		j.fd = -1
		sync.mutex_unlock(&c.mutex)
		posix.close(fd)
	}
	if !engine_write_line(fd, j.line) {
		end(j, "cannot send to the ZDX engine")
		return
	}
	r := Line_Reader{fd = fd}
	defer line_reader_destroy(&r)
	got := false
	for {
		line, ok := line_read(&r)
		if !ok {
			break
		}
		got = true
		if view := chat_parse_view(line) if j.kind == .View else nil; view != nil {
			sync.mutex_lock(&c.mutex)
			append(&c.inbox, Chat_Msg{kind = .View, gen = j.gen, view = view})
			sync.mutex_unlock(&c.mutex)
			if j.notify != nil {
				j.notify()
			}
		} else {
			chat_post(c, j.kind, j.gen, line, "", j.notify)
		}
		delete(line)
		if !j.sub {
			return
		}
	}
	if j.sub {
		end(j, "")
	} else if !got {
		end(j, "the ZDX engine did not answer")
	}
}

// The job's `pre` request: "" when it was answered without an error, else why not.
@(private = "file")
chat_pre_call :: proc(j: ^Chat_Job) -> string {
	fd, why := engine_connect(j.socket, CHAT_TIMEOUT)
	if fd < 0 {
		return why
	}
	defer posix.close(fd)
	if !engine_write_line(fd, j.pre) {
		return "cannot send to the ZDX engine"
	}
	r := Line_Reader{fd = fd}
	defer line_reader_destroy(&r)
	line, ok := line_read(&r, context.temp_allocator)
	if !ok {
		return "the ZDX engine did not answer"
	}
	v, vok := json_line(line, context.temp_allocator)
	if !vok {
		return "the ZDX engine sent a reply zdit cannot read"
	}
	if jstr(v, "reply") == "error" {
		return strings.clone(jstr(v, "message"), context.temp_allocator)
	}
	return ""
}

// Stops the subscription of the shown thread (its worker ends at once).
@(private)
chat_sub_stop :: proc(c: ^Chat) {
	if c.sub == nil {
		return
	}
	sync.mutex_lock(&c.mutex)
	c.sub.stop = true
	if c.sub.fd >= 0 {
		posix.shutdown(c.sub.fd, .RDWR)
	}
	sync.mutex_unlock(&c.mutex)
	c.sub = nil
	c.sub_ready = false
}

@(private = "file")
chat_job_free :: proc(j: ^Chat_Job) {
	thread.join(j.worker)
	thread.destroy(j.worker)
	delete(j.socket, runtime.heap_allocator())
	delete(j.line, runtime.heap_allocator())
	delete(j.pre, runtime.heap_allocator())
	free(j, runtime.heap_allocator())
}

// Ends every call and frees the pane's state (the app is closing).
chat_stop :: proc(app: ^App) {
	c := &app.chat
	sync.mutex_lock(&c.mutex)
	for j in c.jobs {
		j.stop = true
		if j.fd >= 0 {
			posix.shutdown(j.fd, .RDWR)
		}
	}
	sync.mutex_unlock(&c.mutex)
	for j in c.jobs {
		chat_job_free(j)
	}
	delete(c.jobs)
	for m in c.inbox {
		delete(m.line, runtime.heap_allocator())
		delete(m.err, runtime.heap_allocator())
		if m.view != nil {
			chat_view_free(m.view)
		}
	}
	delete(c.inbox)
	chat_items_clear(c)
	delete(c.items)
	chat_threads_clear(c)
	delete(c.threads)
	chat_links_clear(c)
	delete(c.links)
	delete(c.kinds)
	delete(c.rows)
	chat_tables_clear(c)
	delete(c.tables)
	delete(c.row_table)
	for k in c.exists {
		delete(k)
	}
	delete(c.exists)
	if c.doc != nil {
		highlight_retire(&app.hl, c.doc)
	}
	delete(c.input)
	chat_vim_free(c)
	chat_search_free(c)
	ref_picker_destroy(&c.refs)
	code_sels_free(&c.draft)
	delete(c.draft)
	code_sels_free(&c.pending_sels)
	delete(c.pending_sels)
	delete(c.sel_rows)
	delete(c.expanded)
	chat_models_clear(&c.models)
	delete(c.models.modes)
	delete(c.models.list)
	delete(c.pick_query)
	for s in ([]string{c.socket, c.caps_error, c.threads_error, c.thread_id, c.title, c.refused, c.pending, c.status}) {
		delete(s)
	}
	c^ = {}
}

@(private = "file")
chat_items_clear :: proc(c: ^Chat) {
	chat_items_free(&c.items)
}

// Item strings are heap memory: workers make them too (chat_items_from_view).
@(private = "file")
chat_items_free :: proc(items: ^[dynamic]Chat_Item) {
	for &it in items {
		delete(it.text)
		delete(it.who, runtime.heap_allocator())
		delete(it.time, runtime.heap_allocator())
		delete(it.id, runtime.heap_allocator())
		code_sels_free(&it.sels)
		delete(it.sels)
	}
	clear(items)
}

@(private = "file")
chat_threads_clear :: proc(c: ^Chat) {
	for t in c.threads {
		delete(t.id)
		delete(t.title)
		delete(t.modified)
	}
	clear(&c.threads)
}

@(private = "file")
chat_links_clear :: proc(c: ^Chat) {
	for l in c.links {
		delete(l.path)
	}
	clear(&c.links)
}

chat_set_status :: proc(c: ^Chat, s: string, bad: bool) {
	delete(c.status)
	c.status = strings.clone(s)
	c.status_bad = bad
}

// ---------------------------------------------------------------- replies

// Applies the replies that came. Returns true when something changed.
chat_poll :: proc(app: ^App) -> bool {
	c := &app.chat
	sync.mutex_lock(&c.mutex)
	msgs := c.inbox
	c.inbox = {}
	sync.mutex_unlock(&c.mutex)
	changed := c.dirty
	for m in msgs {
		if m.view != nil {
			if m.gen == c.gen {
				chat_apply_view(c, m.view)
			} else {
				chat_view_free(m.view)
			}
			changed = true
			continue
		}
		if m.gen == c.gen || m.kind == .Caps || m.kind == .Threads {
			chat_apply(app, m)
		}
		delete(m.line, runtime.heap_allocator())
		delete(m.err, runtime.heap_allocator())
		changed = true
	}
	delete(msgs)
	for i := 0; i < len(c.jobs); {
		if sync.atomic_load(&c.jobs[i].done) {
			chat_job_free(c.jobs[i])
			ordered_remove(&c.jobs, i)
		} else {
			i += 1
		}
	}
	if c.dirty {
		chat_build_doc(app)
	}
	return changed
}

@(private = "file")
chat_apply :: proc(app: ^App, m: Chat_Msg) {
	c := &app.chat
	if len(m.err) > 0 {
		#partial switch m.kind {
		case .Threads:
			c.threads_loading = false
			delete(c.threads_error)
			c.threads_error = strings.clone(m.err)
		case .Caps:
			delete(c.caps_error)
			c.caps_error = strings.clone(m.err)
			chat_set_status(c, m.err, true)
		case .Sub_End:
			if c.sub != nil {
				c.sub = nil
				c.sub_ready = false
				chat_set_status(c, m.err, true)
			}
		case .Title_Gen, .Title_Set:
		case .Picker:
			delete(c.models.error)
			c.models.error = strings.clone(m.err)
		case:
			c.sending = false
			c.loading = false
			chat_set_status(c, m.err, true)
		}
		return
	}
	if m.kind == .Sub_End {
		if c.sub != nil {
			c.sub = nil
			c.sub_ready = false
			c.working = false
			chat_set_status(c, "the ZDX engine closed the connection; the next message reconnects", true)
		}
		return
	}
	v, ok := json_line(m.line)
	if !ok {
		chat_set_status(c, "the ZDX engine sent a reply zdit cannot read", true)
		return
	}
	defer json.destroy_value(v)
	reply := jstr(v, "reply")
	if reply == "error" {
		msg := jstr(v, "message")
		#partial switch m.kind {
		case .Reopen:
			delete(c.refused)
			c.refused = strings.clone(msg)
		case .View:
			c.loading = false
			if jstr(v, "code") != "not_found" {
				chat_set_status(c, msg, true)
			}
		case .Threads:
			c.threads_loading = false
			delete(c.threads_error)
			c.threads_error = strings.clone(msg)
		case .Caps:
			delete(c.caps_error)
			c.caps_error = strings.clone(msg)
		case .Sub_Line:
			chat_set_status(c, msg, true)
			c.sub = nil
		case .Title_Gen, .Title_Set:
		case .Picker:
			delete(c.models.error)
			c.models.error = strings.clone(msg)
		case .Model_Set:
			chat_set_status(c, fmt.tprintf("model: %s", msg), true)
		case:
			c.sending = false
			chat_set_status(c, msg, true)
		}
		return
	}
	switch m.kind {
	case .Caps:
		report := jget(v, "report")
		have := jarr(report, "capabilities")
		has :: proc(have: json.Array, want: string) -> bool {
			for h in have {
				if s, is := h.(json.String); is && s == want {
					return true
				}
			}
			return false
		}
		missing := ""
		for want in CHAT_REQUIRED {
			if !has(have, want) {
				missing = want
				break
			}
		}
		c.can_title = has(have, "generate") && has(have, "update_thread")
		delete(c.caps_error)
		c.caps_error = ""
		c.caps_ok = len(missing) == 0
		if !c.caps_ok {
			c.caps_error = fmt.aprintf("the ZDX engine service does not support %s yet; update and restart it", missing)
			chat_set_status(c, c.caps_error, true)
		}
	case .Threads:
		c.threads_loading = false
		delete(c.threads_error)
		c.threads_error = ""
		chat_threads_clear(c)
		for t in jarr(jget(v, "body"), "threads") {
			modified := jstr(t, "modified")
			append(&c.threads, Chat_Thread{id = strings.clone(jstr(t, "id")), title = strings.clone(jstr(t, "title")), modified = strings.clone(modified), day = date_day(modified)})
		}
		c.threads_sel = clamp(c.threads_sel, 0, len(c.threads))
	case .Reopen:
		delete(c.refused)
		c.refused = ""
	case .View:
		c.loading = false // parsed on the worker (chat_apply_view); here only a refusal
	case .Submit:
		c.sending = false
		first := !c.saved
		c.saved = true
		if first && len(c.models.pending) > 0 {
			delete(c.models.pending)
			c.models.pending = ""
			chat_load_models(app)
		}
		if !c.working {
			chat_set_status(c, "ZDX is working… (Ctrl-C stops)", false)
		}
	case .Title_Gen:
		if t := strings.trim_space(jstr(v, "text")); len(t) > 0 {
			chat_job(app, .Title_Set, engine_request("update_thread", {"thread_id", jq(c.thread_id)}, {"config_root", jq(c.root)}, {"title", jq(t)}))
		}
	case .Title_Set:
		if t := jstr(v, "title"); len(t) > 0 {
			delete(c.title)
			c.title = strings.clone(t)
		}
		chat_refresh_threads(app)
	case .Picker:
		chat_models_take(c, jget(v, "body"))
		if want := c.pick_wanted; want != .None {
			c.pick_wanted = .None
			if chat_pick_open(app, want) {
				chat_set_status(c, "", false)
			}
		}
	case .Model_Set:
		if l := jstr(v, "model_label"); len(l) > 0 {
			chat_set_status(c, fmt.tprintf("model %s for this thread", l), false)
		}
		chat_load_models(app)
	case .Cancel:
	case .Sub_Line:
		if reply == "ok" {
			c.sub_ready = true
			chat_flush(app)
		} else if reply == "event" {
			chat_event(app, jget(v, "event"))
		}
	case .Sub_End:
	}
}

// One event of the shown thread's subscription.
@(private = "file")
chat_event :: proc(app: ^App, ev: json.Value) {
	c := &app.chat
	switch jstr(ev, "type") {
	case "turn_started":
		c.working, c.thinking = true, true
		chat_set_status(c, "ZDX is working… (Ctrl-C stops)", false)
	case "agent":
		c.working = true
		chat_agent_event(c, jget(ev, "event"))
	case "turn_ended":
		c.working, c.thinking = false, false
		chat_set_status(c, "", false)
		chat_load_view(app) // the saved turn replaces what streamed
		chat_refresh_threads(app) // a new thread is listed once saved
	case "inputs_dropped":
		chat_set_status(c, "the message was dropped (the turn was stopped)", true)
	}
	c.dirty = true
}

@(private = "file")
chat_agent_event :: proc(c: ^Chat, e: json.Value) {
	switch jstr(e, "type") {
	case "reasoning_delta":
		c.thinking = true
	case "assistant_delta":
		c.thinking = false
		last := &c.items[len(c.items) - 1] if len(c.items) > 0 else nil
		if last == nil || last.kind != .Agent || !last.open {
			append(&c.items, Chat_Item{kind = .Agent, who = strings.clone("ZDX", runtime.heap_allocator()), open = true})
			last = &c.items[len(c.items) - 1]
		}
		append(&last.text, ..transmute([]u8)jstr(e, "text"))
	case "assistant_completed":
		if len(c.items) > 0 && c.items[len(c.items) - 1].open {
			c.items[len(c.items) - 1].open = false
		}
	case "tool_requested", "tool_input_completed":
		id := jstr(e, "id")
		it := chat_tool(&c.items, id)
		if it == nil {
			append(&c.items, Chat_Item{kind = .Tool, who = strings.clone(jstr(e, "name"), runtime.heap_allocator()), id = strings.clone(id, runtime.heap_allocator())})
			it = &c.items[len(c.items) - 1]
		}
		if h := tool_input_head(jstr(e, "name"), jget(e, "input")); len(h) > 0 {
			clear(&it.text)
			append(&it.text, ..transmute([]u8)h)
		}
		c.thinking = false
	case "tool_completed":
		if it := chat_tool(&c.items, jstr(e, "id")); it != nil {
			it.mark = .Ok if jbool(jget(e, "result"), "ok") else .Failed
		}
	case "error":
		chat_note(&c.items, .Error, jstr(e, "message"))
	case "notice":
		chat_note(&c.items, .Notice, jstr(e, "message"))
	case "provider_retry":
		chat_set_status(c, fmt.tprintf("retrying (%d/%d): %s", jint(e, "attempt"), jint(e, "max_retries"), jstr(e, "message")), true)
	case "turn_finished":
		st := jget(e, "status")
		if s := jstr(st, "status"); s == "failed" {
			chat_note(&c.items, .Error, fmt.tprintf("turn failed: %s", jstr(st, "message")))
		}
	}
}

@(private = "file")
chat_tool :: proc(items: ^[dynamic]Chat_Item, id: string) -> ^Chat_Item {
	for i := len(items) - 1; i >= 0; i -= 1 {
		if items[i].kind == .Tool && items[i].id == id {
			return &items[i]
		}
	}
	return nil
}

@(private = "file")
chat_note :: proc(items: ^[dynamic]Chat_Item, kind: Chat_Item_Kind, text: string) {
	it := Chat_Item{kind = kind}
	append(&it.text, ..transmute([]u8)text)
	append(items, it)
}

// Reads a thread_view reply (on a worker thread): its items, title, and whether a
// turn runs. nil for another reply (a refusal), which the main thread reads.
@(private = "file")
chat_parse_view :: proc(line: string) -> ^Chat_View {
	context.allocator = runtime.heap_allocator()
	v, ok := json_line(line)
	if !ok {
		return nil
	}
	defer json.destroy_value(v)
	if jstr(v, "reply") != "view" {
		return nil
	}
	body := jget(v, "body")
	view := new(Chat_View)
	view.title = strings.clone(jstr(body, "title"))
	if r := jget(body, "run"); r != nil {
		_, null := r.(json.Null)
		view.running = !null
	}
	view.items = chat_items_from_view(jarr(body, "activity"))
	return view
}

@(private = "file")
chat_apply_view :: proc(c: ^Chat, view: ^Chat_View) {
	c.loading = false
	if len(view.title) > 0 {
		delete(c.title)
		c.title = strings.clone(view.title)
	}
	if view.running {
		c.working = true // a turn runs elsewhere: its events follow
	}
	chat_items_clear(c)
	delete(c.items)
	c.items = view.items
	delete(view.title, runtime.heap_allocator())
	free(view, runtime.heap_allocator())
	c.dirty = true
}

@(private = "file")
chat_view_free :: proc(view: ^Chat_View) {
	items := view.items
	chat_items_free(&items)
	delete(items)
	delete(view.title, runtime.heap_allocator())
	free(view, runtime.heap_allocator())
}

// The thread_view activity as items: messages, tool calls with their outcome, and
// notices. Reasoning and usage are left out. Heap memory.
@(private = "file")
chat_items_from_view :: proc(activity: json.Array) -> (items: [dynamic]Chat_Item) {
	context.allocator = runtime.heap_allocator()
	for a in activity {
		switch jstr(a, "type") {
		case "message":
			kind: Chat_Item_Kind
			switch jstr(a, "role") {
			case "user":
				kind = .User
			case "assistant":
				kind = .Agent
			case:
				continue
			}
			who := jstr(a, "speaker")
			it := Chat_Item{kind = kind, who = strings.clone(who if len(who) > 0 else ("You" if kind == .User else "ZDX")), time = strings.clone(jstr(a, "time"))}
			msg := strings.trim_right_space(jstr(a, "text"))
			if kind == .User {
				// The attached code (selection_text.odin): folded out of the text.
				msg, it.sels = sel_text_parse(msg)
			}
			append(&it.text, ..transmute([]u8)msg)
			for art in jarr(a, "artifacts") {
				s := fmt.tprintf("\n\nattachment: `%s`", jstr(art, "path"))
				append(&it.text, ..transmute([]u8)s)
			}
			append(&items, it)
		case "tool_use", "tool_running":
			id := jstr(a, "id")
			if chat_tool(&items, id) != nil {
				continue
			}
			it := Chat_Item{kind = .Tool, who = strings.clone(jstr(a, "name")), id = strings.clone(id), time = strings.clone(jstr(a, "time"))}
			append(&it.text, ..transmute([]u8)tool_input_head(jstr(a, "name"), jget(a, "input")))
			append(&items, it)
		case "tool_result":
			it := chat_tool(&items, jstr(a, "tool_use_id"))
			if it == nil {
				continue
			}
			it.mark = .Ok if jbool(a, "ok") else .Failed
			if h := tool_head_text(jget(jget(a, "view"), "head")); len(h) > 0 {
				clear(&it.text)
				append(&it.text, ..transmute([]u8)h)
			}
		case "notice":
			chat_note(&items, .Notice, jstr(a, "message"))
		case "interrupted":
			chat_note(&items, .Notice, "interrupted")
		}
	}
	return
}

// The engine's view head of a tool call (zdx: transcript.HeadText).
tool_head_text :: proc(h: json.Value) -> string {
	if h == nil {
		return ""
	}
	switch jstr(h, "kind") {
	case "shell":
		if l := jstr(h, "label"); len(l) > 0 {
			return fmt.tprintf("$ %s", l)
		}
		return fmt.tprintf("$ %s", jstr(h, "command"))
	case "path":
		return jstr(h, "path")
	case "search":
		if s := jstr(h, "scope"); len(s) > 0 {
			return fmt.tprintf("%s in %s", jstr(h, "pattern"), s)
		}
		return jstr(h, "pattern")
	case "prompt":
		if a := jstr(h, "agent"); len(a) > 0 {
			return fmt.tprintf("%s: %s", a, jstr(h, "prompt"))
		}
		return jstr(h, "prompt")
	}
	return jstr(h, "text")
}

// What a tool call works on, from its input (before its result names it).
tool_input_head :: proc(name: string, input: json.Value) -> string {
	if name == "bash" {
		if d := jstr(input, "description"); len(d) > 0 {
			return fmt.tprintf("$ %s", d)
		}
		if cmd := jstr(input, "command"); len(cmd) > 0 {
			return fmt.tprintf("$ %s", cmd)
		}
	}
	for key in ([]string{"file_path", "path", "pattern", "query", "url", "prompt", "action", "command"}) {
		if s := json_brief(jget(input, key)); len(s) > 0 {
			return s
		}
	}
	return ""
}

// ---------------------------------------------------------------- the transcript

// Builds the transcript document from the items, keeping the colors of the text
// before the change while the new version is highlighted.
@(private)
chat_build_doc :: proc(app: ^App) {
	c := &app.chat
	c.dirty = false
	b := strings.builder_make()
	clear(&c.kinds)
	clear(&c.sel_rows)
	sel_links := make([dynamic]Chat_Link, context.temp_allocator)
	line :: proc(c: ^Chat, b: ^strings.Builder, kind: Chat_Line, s: string) -> int {
		if len(c.kinds) > 0 {
			strings.write_byte(b, '\n')
		}
		at := len(b.buf)
		strings.write_string(b, s)
		append(&c.kinds, kind)
		return at
	}
	prev := -1 // side of the last item: 0 user, 1 agent
	prev_kind := Chat_Item_Kind.User
	for &it, i in c.items {
		side := 0 if it.kind == .User else 1
		if side != prev {
			if prev >= 0 {
				line(c, &b, .Blank, "")
			}
			// An agent turn is named by its first message (as the TUI does).
			who, at := it.who, it.time
			if side == 1 {
				who, at = "ZDX", it.time
				for j := i; j < len(c.items) && c.items[j].kind != .User; j += 1 {
					if c.items[j].kind == .Agent {
						who, at = c.items[j].who, c.items[j].time
						break
					}
				}
			}
			if len(who) == 0 {
				who = "ZDX"
			}
			head := fmt.tprintf("▌ %s  %s", who, at) if len(at) > 0 else fmt.tprintf("▌ %s", who)
			line(c, &b, .User_Head if side == 0 else .Agent_Head, strings.trim_right_space(head))
		} else if it.kind != prev_kind || it.kind != .Tool {
			line(c, &b, .Blank, "")
		}
		prev, prev_kind = side, it.kind
		switch it.kind {
		case .User, .Agent:
			kind := Chat_Line.User if it.kind == .User else .Agent
			text := strings.trim_right_space(string(it.text[:]))
			if len(text) == 0 {
				text = "…" if it.open else ""
			}
			next := 0 // the next chip
			for l in strings.split_lines_iterator(&text) {
				if strings.index(l, SEL_CHIP) < 0 || len(it.sels) == 0 {
					line(c, &b, kind, l)
					continue
				}
				// Each chip as ▸name:lines (▾ when its text shows): ▸ shows or hides the
				// text, the name opens the file there.
				Span :: struct {
					lo, name, hi, k: int,
				}
				spans := make([dynamic]Span, context.temp_allocator)
				lb := strings.builder_make(context.temp_allocator)
				for r in l {
					if r != SEL_CHIP_RUNE || next >= len(it.sels) {
						if r != SEL_CHIP_RUNE {
							strings.write_rune(&lb, r)
						}
						continue
					}
					lo := len(lb.buf)
					strings.write_string(&lb, "▾" if c.expanded[{i, next}] else "▸")
					name := len(lb.buf)
					strings.write_string(&lb, code_sel_chip(it.sels[next]))
					append(&spans, Span{lo, name, len(lb.buf), next})
					next += 1
				}
				at := line(c, &b, kind, strings.to_string(lb))
				for sp in spans {
					sel := it.sels[sp.k]
					append(&c.sel_rows, Chat_Sel_Row{at + sp.lo, at + sp.hi, i, sp.k, true})
					append(&sel_links, Chat_Link{start = at + sp.name, end = at + sp.hi, path = sel.path, line = sel.start_line, col = sel.start_col})
				}
			}
			// Shown code: under the message, its head line (the whole reference) and its
			// saved text as a code block.
			for sel, k in it.sels {
				open := c.expanded[{i, k}]
				if !open {
					continue
				}
				ref := code_sel_ref(sel)
				at := line(c, &b, .Sel_Head, fmt.tprintf("▾ %s", ref))
				head_end := len(b.buf)
				ref_at := head_end - len(ref)
				append(&c.sel_rows, Chat_Sel_Row{at, head_end, i, k, false})
				append(&sel_links, Chat_Link{start = ref_at, end = head_end, path = sel.path, line = sel.start_line, col = sel.start_col})
				{
					fence := sel_fence(sel.text)
					line(c, &b, .Excerpt, fmt.tprintf("%s%s", fence, sel_fence_lang(sel.path)))
					excerpt := strings.trim_suffix(sel.text, "\n")
					for l in strings.split_lines_iterator(&excerpt) {
						line(c, &b, .Excerpt, l)
					}
					line(c, &b, .Excerpt, fence)
				}
			}
		case .Tool:
			mark := "·" if it.mark == .Pending else ("✓" if it.mark == .Ok else "✗")
			head := string(it.text[:])
			if nl := strings.index_byte(head, '\n'); nl >= 0 {
				head = head[:nl]
			}
			line(c, &b, .Tool, strings.trim_right_space(fmt.tprintf("%s %s %s", mark, it.who, head)))
		case .Notice, .Error:
			text := string(it.text[:])
			for l in strings.split_lines_iterator(&text) {
				line(c, &b, .Notice if it.kind == .Notice else .Error, l)
			}
		}
	}
	if c.working && c.thinking {
		if prev != 1 {
			if prev >= 0 {
				line(c, &b, .Blank, "")
			}
			line(c, &b, .Agent_Head, "▌ ZDX")
		}
		line(c, &b, .Notice, "thinking…")
	}
	text := b.buf[:]
	old := c.doc
	if len(c.kinds) == 0 {
		strings.builder_destroy(&b)
		c.doc = nil
		c.tpos, c.tanchor, c.tvis = 0, 0, .None
	} else {
		d := doc_from_bytes(strings.clone("chat.md"), text[:])
		highlight_request(&app.hl, d)
		if old != nil {
			// The transcript's cursor and selection stay on the same text.
			df := text_diff(old.text, d.text)
			doc_carry_spans(old, d, df)
			c.tpos = map_offset(old, d, df, c.tpos)
			c.tanchor = map_offset(old, d, df, c.tanchor)
			chat_search_remap(c, old, d, df)
		}
		c.doc = d
	}
	if old != nil {
		highlight_retire(&app.hl, old)
	}
	chat_find_links(c)
	// The attached selections' references, which need no check on disk: in order.
	for l in sel_links {
		append(&c.links, Chat_Link{l.start, l.end, strings.clone(l.path), l.line, l.col})
	}
	slice.sort_by(c.links[:], proc(a, b: Chat_Link) -> bool {return a.start < b.start})
}

// Wraps the document's lines at `cols` cells: at a space when the line has one, else
// inside the word. A pipe table in a message is laid out in cells instead (md_table.odin;
// as text when it cannot be). Cached until the document or the width changes.
chat_wrap :: proc(c: ^Chat, cols: int) -> [][2]int {
	if c.rows_doc == c.doc && c.rows_cols == cols && c.doc != nil {
		return c.rows[:]
	}
	clear(&c.rows)
	clear(&c.row_table)
	chat_tables_clear(c)
	c.rows_doc, c.rows_cols = c.doc, cols
	d := c.doc
	if d == nil {
		return nil
	}
	w := max(cols, 1)
	// The tables: in each message on its own (a code fence does not run into the next).
	found := make([dynamic][2]int, context.temp_allocator)
	for ln := 0; ln < line_count(d); {
		kind := c.kinds[ln] if ln < len(c.kinds) else .Blank
		end := ln
		for end + 1 < line_count(d) && end + 1 < len(c.kinds) && c.kinds[end + 1] == kind {
			end += 1
		}
		if kind == .Agent || kind == .User {
			md_tables_find(d, ln, end, &found)
		}
		ln = end + 1
	}
	next := 0 // the next table found
	for ln := 0; ln < line_count(d); ln += 1 {
		if next < len(found) && found[next][0] == ln {
			r := found[next]
			next += 1
			if t, ok := md_table_layout(d, r[0], r[1], w); ok {
				ti := len(c.tables)
				append(&c.tables, t)
				for row, k in t.rows {
					lr := t.lines[row.line - t.first]
					append(&c.rows, lr)
					append(&c.row_table, [2]int{ti, k})
				}
				ln = r[1]
				continue
			}
		}
		ls, le := line_start(d, ln), line_end(d, ln)
		if ls >= le {
			append(&c.rows, [2]int{ls, ls})
			append(&c.row_table, [2]int{-1, 0})
			continue
		}
		p := ls
		for p < le {
			q, col, space := p, 0, -1
			for q < le && col < w {
				r, n := utf8.decode_rune(d.text[q:le])
				if r == ' ' && q > p {
					space = q
				}
				col += TAB_WIDTH - col % TAB_WIDTH if r == '\t' else 1
				q += max(n, 1)
			}
			if q >= le {
				append(&c.rows, [2]int{p, le})
				append(&c.row_table, [2]int{-1, 0})
				break
			}
			if space > p {
				append(&c.rows, [2]int{p, space})
				p = space + 1
			} else {
				append(&c.rows, [2]int{p, q})
				p = q
			}
			append(&c.row_table, [2]int{-1, 0})
		}
	}
	return c.rows[:]
}

@(private)
chat_tables_clear :: proc(c: ^Chat) {
	for &t in c.tables {
		md_table_destroy(&t)
	}
	clear(&c.tables)
}

// The table row that transcript row `row` is (from the last wrap), if it is one.
chat_row_table :: proc(c: ^Chat, row: int) -> (t: ^Md_Table, trow: int, ok: bool) {
	if row < 0 || row >= len(c.row_table) || c.row_table[row][0] < 0 {
		return nil, 0, false
	}
	rt := c.row_table[row]
	return &c.tables[rt[0]], rt[1], true
}

// The table that shows byte `pos` of the transcript, if one does, and the transcript
// row of its first row.
chat_table_at :: proc(c: ^Chat, pos: int) -> (t: ^Md_Table, base: int, ok: bool) {
	if c.doc == nil || len(c.tables) == 0 || c.rows_doc != c.doc {
		return nil, 0, false
	}
	row := chat_row_by_byte(c, pos)
	if tb, k, is := chat_row_table(c, row); is {
		return tb, row - k, true
	}
	return nil, 0, false
}

// The last row that starts at or before byte `pos` (rows of a table share their line's
// start: then its last row).
@(private)
chat_row_by_byte :: proc(c: ^Chat, pos: int) -> int {
	lo, hi := 0, len(c.rows)
	for lo < hi {
		mid := (lo + hi) / 2
		if c.rows[mid][0] <= pos {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return max(lo - 1, 0)
}

// The byte the transcript shows for `pos`: itself, or in a table, the nearest byte the
// table shows on its line (dir < 0: before it first). A table hides its pipes, blanks,
// and link targets; the cursor stays on what is drawn.
chat_shown :: proc(c: ^Chat, pos, dir: int) -> int {
	if t, _, ok := chat_table_at(c, pos); ok {
		return md_table_show(t, pos, dir)
	}
	return pos
}

// The Markdown link of a table at byte `pos` (label or hidden target), with its target.
chat_md_link_at :: proc(c: ^Chat, pos: int) -> (l: Md_Link, dest: string, ok: bool) {
	t, _, in_table := chat_table_at(c, pos)
	if !in_table {
		return
	}
	k := md_table_link_at(t, pos)
	if k < 0 {
		return
	}
	l = t.links[k]
	return l, string(c.doc.text[l.dest[0]:l.dest[1]]), true
}

// The kind of the document line that holds byte `pos`.
chat_line_kind :: proc(c: ^Chat, pos: int) -> Chat_Line {
	if c.doc == nil {
		return .Blank
	}
	ln := line_of(c.doc, pos)
	return c.kinds[ln] if ln < len(c.kinds) else .Blank
}

// The outcome mark and the tool's name of the tool line that holds byte `pos`, as byte
// ranges of the document ("✓ grep pattern in path": ✓ and grep). They come from the
// whole line, so a row that wrapping starts later in the line gets neither.
chat_tool_head :: proc(c: ^Chat, pos: int) -> (mark, name: [2]int) {
	d := c.doc
	if d == nil {
		return
	}
	ln := line_of(d, pos)
	ls, le := line_start(d, ln), line_end(d, ln)
	_, n := utf8.decode_rune(d.text[ls:le])
	mark = {ls, ls + n}
	start := min(mark[1] + 1, le)
	end := start
	for end < le && d.text[end] != ' ' {
		end += 1
	}
	name = {start, end}
	return
}

// The file reference at byte `pos`, if any.
chat_link_at :: proc(c: ^Chat, pos: int) -> (Chat_Link, bool) {
	for l in c.links {
		if pos >= l.start && pos < l.end {
			return l, true
		}
	}
	return {}, false
}

// Finds the file references in the messages and tool lines: tokens such as
// `navcore/app.odin:12`, `/abs/path/in/project.odin:3-9`, or `a.md#L4` that name a
// file of the project.
@(private)
chat_find_links :: proc(c: ^Chat) {
	chat_links_clear(c)
	d := c.doc
	if d == nil {
		return
	}
	text := string(d.text)
	is_sep :: proc(b: u8) -> bool {
		switch b {
		case ' ', '\t', '\n', '\r', '`', '"', '\'', '(', ')', '[', ']', '{', '}', '<', '>', ',', ';', '|', '*':
			return true
		}
		return false
	}
	i := 0
	for i < len(text) {
		for i < len(text) && is_sep(text[i]) {
			i += 1
		}
		start := i
		for i < len(text) && !is_sep(text[i]) {
			i += 1
		}
		if i - start < 3 {
			continue
		}
		kind := chat_line_kind(c, start)
		if kind != .Agent && kind != .User && kind != .Tool && kind != .Notice {
			continue
		}
		tok := text[start:i]
		end := i
		for len(tok) > 0 && strings.contains_rune(".:", rune(tok[len(tok) - 1])) {
			tok = tok[:len(tok) - 1]
			end -= 1
		}
		path, line, ok := parse_file_ref(tok)
		if !ok {
			continue
		}
		rel, found := chat_resolve(c, path)
		if !found {
			continue
		}
		append(&c.links, Chat_Link{start = start, end = end, path = strings.clone(rel), line = line})
	}
}

// Splits a reference into its path and line: `p`, `p:12`, `p:12:3`, `p:12-20`,
// `p#L12`, `p#L12-L20`. ok is false for text that cannot be a path.
parse_file_ref :: proc(tok: string) -> (path: string, line: int, ok: bool) {
	path = tok
	if strings.has_prefix(path, "file://") {
		path = path[len("file://"):]
	}
	if h := strings.index(path, "#L"); h >= 0 {
		n, _ := strconv.parse_int(take_digits(path[h + 2:]))
		path, line = path[:h], n
	} else if colon := strings.index_byte(path, ':'); colon >= 0 {
		digits := take_digits(path[colon + 1:])
		if len(digits) == 0 {
			return "", 0, false // "http://…", "key:value"
		}
		line, _ = strconv.parse_int(digits)
		path = path[:colon]
	}
	if len(path) == 0 || strings.index_byte(path, '.') < 0 && strings.index_byte(path, '/') < 0 {
		return "", 0, false
	}
	return path, line, true
}

@(private = "file")
take_digits :: proc(s: string) -> string {
	i := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		i += 1
	}
	return s[:i]
}

// The project path of `path` when it names a file of the project: relative, or
// absolute under the root; `a/` and `b/` diff prefixes and `./` are dropped.
@(private = "file")
chat_resolve :: proc(c: ^Chat, path: string) -> (rel: string, ok: bool) {
	p := path
	if strings.has_prefix(p, "/") {
		if !strings.has_prefix(p, c.root) || len(p) <= len(c.root) + 1 || p[len(c.root)] != '/' {
			return "", false
		}
		p = p[len(c.root) + 1:]
	}
	for _ in 0 ..< 2 {
		if strings.has_prefix(p, "./") {
			p = p[2:]
		}
	}
	if chat_exists(c, p) {
		return p, true
	}
	if (strings.has_prefix(p, "a/") || strings.has_prefix(p, "b/")) && chat_exists(c, p[2:]) {
		return p[2:], true
	}
	return "", false
}

@(private = "file")
chat_exists :: proc(c: ^Chat, rel: string) -> bool {
	if len(rel) == 0 || strings.contains(rel, "..") {
		return false
	}
	if v, seen := c.exists[rel]; seen {
		return v
	}
	full := join_path(c.root, rel)
	defer delete(full)
	v := os.is_file(full)
	c.exists[strings.clone(rel)] = v
	return v
}

// Opens a table link's target (Enter or a click on it): a project file in the code (a
// path relative to the project), an http or https address with the system; anything
// else is not opened. The status says what happened.
chat_open_md_link :: proc(app: ^App, dest: string) {
	c := &app.chat
	if md_link_kind(dest) == .Path {
		if rel, line, ok := md_link_file(c.root, "", dest); ok {
			chat_open_link(app, {path = rel, line = line})
		} else {
			chat_set_status(c, fmt.tprintf("not a file of this project: %s", dest), true)
		}
		return
	}
	msg, bad := md_link_open_web(app, dest)
	chat_set_status(c, msg, bad)
}

// The transcript cursor's link target and what Enter does, while the cursor is on a
// table link (its label, or a byte of its hidden target); "" otherwise.
chat_link_hint :: proc(c: ^Chat) -> string {
	if !c.keys || c.vim != .Normal || c.focus != .Transcript || c.tab != .Chat {
		return ""
	}
	if _, dest, ok := chat_md_link_at(c, c.tpos); ok {
		return md_link_hint(dest)
	}
	return ""
}

// Opens a file reference in the code: the file, at its line, as a jump (Ctrl-O comes
// back). The keyboard goes to the code.
chat_open_link :: proc(app: ^App, l: Chat_Link) -> bool {
	if app.doc != nil && app.doc.path == l.path {
		push_jump(app)
	} else if !open_path(app, l.path) {
		return false
	}
	d := app.doc
	if l.line > 0 && !d.binary {
		ln := clamp(l.line - 1, 0, line_count(d) - 1)
		app.view.cursor = first_non_blank(d, ln) if l.col <= 0 else char_offset(d, ln, l.col - 1)
		app.view.want_col = visual_col(d, app.view.cursor)
		ensure_visible(app, true)
	}
	close_panel(app)
	app.mode = .Normal
	app.chat.keys = false
	if l.line > 0 {
		set_message(app, "%s:%d", l.path, l.line)
	} else {
		set_message(app, "%s", l.path)
	}
	return true
}

// ---------------------------------------------------------------- the input

// Inserts typed or pasted text at the cursor. A chip's character in it is dropped:
// only Cmd-L makes chips.
chat_input_insert :: proc(c: ^Chat, s: string) {
	clean, _ := strings.remove_all(s, SEL_CHIP, context.temp_allocator)
	c.dvis = .None // the message changes: a selection in it ends
	inject_at(&c.input, c.cur, ..transmute([]u8)clean)
	c.cur += len(clean)
	c.peek = 0
}

// Inserts a chip for `sel` (heap strings, now the draft's) at the cursor; the cursor
// goes after it.
chat_input_insert_chip :: proc(c: ^Chat, sel: Code_Sel) {
	k := chat_chips_before(c, c.cur)
	c.dvis = .None
	inject_at(&c.draft, k, sel)
	inject_at(&c.input, c.cur, ..transmute([]u8)string(SEL_CHIP))
	c.cur += len(SEL_CHIP)
	c.peek = 0
}

// How many chips the input holds before byte `pos`.
chat_chips_before :: proc(c: ^Chat, pos: int) -> int {
	return strings.count(string(c.input[:min(pos, len(c.input))]), SEL_CHIP)
}

// Removes input bytes [lo, hi) and the chips in them.
chat_input_remove :: proc(c: ^Chat, from, to: int) {
	lo, hi := clamp(from, 0, len(c.input)), clamp(to, 0, len(c.input))
	if lo >= hi {
		return
	}
	c.dvis = .None
	k := chat_chips_before(c, lo)
	n := strings.count(string(c.input[lo:hi]), SEL_CHIP)
	for i in k ..< k + n {
		code_sel_free(c.draft[i])
	}
	remove_range(&c.draft, k, k + n)
	remove_range(&c.input, lo, hi)
	if c.cur >= hi {
		c.cur -= hi - lo
	} else if c.cur > lo {
		c.cur = lo
	}
	c.peek = 0
}

// Backspace: the character (or chip) before the cursor; with `word`, the word before it.
chat_input_backspace :: proc(c: ^Chat, word: bool) {
	if c.cur == 0 {
		return
	}
	chat_input_remove(c, chat_word_left(c) if word else prev_cp(c.input[:], c.cur), c.cur)
}

// Delete (fn-Backspace): the character (or chip) after the cursor; with `word`, the
// word after it.
chat_input_delete :: proc(c: ^Chat, word: bool) {
	if c.cur >= len(c.input) {
		return
	}
	chat_input_remove(c, c.cur, chat_word_right(c) if word else next_cp(c.input[:], c.cur))
}

// Moves the cursor a character (a chip is one) or, with `word`, a word (a chip is one).
chat_input_move :: proc(c: ^Chat, delta: int, word: bool) {
	switch {
	case word && delta < 0:
		c.cur = chat_word_left(c)
	case word:
		c.cur = chat_word_right(c)
	case delta < 0:
		c.cur = prev_cp(c.input[:], c.cur)
	case:
		c.cur = next_cp(c.input[:], c.cur)
	}
}

@(private = "file")
chat_is_space :: proc(b: u8) -> bool {
	return b == ' ' || b == '\n'
}

@(private = "file")
chat_chip_at :: proc(c: ^Chat, p: int) -> bool {
	return p >= 0 && strings.has_prefix(string(c.input[p:]), SEL_CHIP)
}

@(private = "file")
chat_word_left :: proc(c: ^Chat) -> int {
	p := c.cur
	for p > 0 && chat_is_space(c.input[p - 1]) {
		p -= 1
	}
	if chat_chip_at(c, p - len(SEL_CHIP)) {
		return p - len(SEL_CHIP)
	}
	for p > 0 && !chat_is_space(c.input[p - 1]) && !chat_chip_at(c, p - len(SEL_CHIP)) {
		p = prev_cp(c.input[:], p)
	}
	return p
}

@(private = "file")
chat_word_right :: proc(c: ^Chat) -> int {
	p := c.cur
	for p < len(c.input) && chat_is_space(c.input[p]) {
		p += 1
	}
	if chat_chip_at(c, p) {
		return p + len(SEL_CHIP)
	}
	for p < len(c.input) && !chat_is_space(c.input[p]) && !chat_chip_at(c, p) {
		p = next_cp(c.input[:], p)
	}
	return p
}

// The draft chip the cursor is on: just before it, else just after it; -1 when none.
chat_chip_at_cursor :: proc(c: ^Chat) -> int {
	switch {
	case c.vim == .Normal && chat_chip_at(c, c.cur):
		return chat_chips_before(c, c.cur) // Normal mode: the chip under the cursor
	case chat_chip_at(c, c.cur - len(SEL_CHIP)):
		return chat_chips_before(c, c.cur) - 1
	case chat_chip_at(c, c.cur):
		return chat_chips_before(c, c.cur)
	}
	return -1
}

// Ctrl-E in the input: on a chip, shows its saved text in place of the transcript
// (again, or any other key: back); elsewhere, shows or hides the code of the thread.
chat_peek_toggle :: proc(c: ^Chat) {
	switch k := chat_chip_at_cursor(c); {
	case c.peek > 0:
		c.peek = 0
	case k >= 0:
		c.peek = k + 1
	case:
		chat_sel_toggle_all(c)
	}
}

// Ctrl-G in the input: opens the chip the cursor is on in the code, at its place (the
// keyboard goes to the code; Cmd-L comes back to the draft, the cursor where it was).
chat_open_chip :: proc(app: ^App) -> bool {
	c := &app.chat
	k := c.peek - 1 if c.peek > 0 else chat_chip_at_cursor(c)
	if k < 0 || k >= len(c.draft) {
		chat_set_status(c, "no code chip at the cursor (Cmd-L in the code adds one)", false)
		return false
	}
	sel := c.draft[k]
	c.peek = 0
	return chat_open_link(app, {path = sel.path, line = sel.start_line, col = sel.start_col})
}

// Scrolls the transcript by `n` rows (of `total`); at the end it follows new text.
chat_scroll :: proc(c: ^Chat, n, total: int) {
	last := max(total - max(c.view_rows, 1), 0)
	c.scroll = clamp(c.scroll + n, 0, last)
	c.follow = c.scroll >= last
}

// Threads tab: moves the selection (the first row is "New conversation").
chat_threads_move :: proc(c: ^Chat, n: int) {
	c.threads_sel = clamp(c.threads_sel + n, 0, len(c.threads))
}

// Threads tab: the status line, the selected thread's exact last change first (the
// list says only how many days ago), then the keys when the pane has them.
chat_threads_status :: proc(c: ^Chat) -> string {
	keys := "Enter opens · n new · r reload · Tab chat" if c.keys else ""
	if c.threads_sel < 1 || c.threads_sel > len(c.threads) || len(c.threads[c.threads_sel - 1].modified) == 0 {
		return keys
	}
	when_ := fmt.tprintf("updated %s", date_exact(c.threads[c.threads_sel - 1].modified))
	return fmt.tprintf("%s · %s", when_, keys) if len(keys) > 0 else when_
}

// Threads tab: opens the selected row.
chat_threads_open :: proc(app: ^App) {
	c := &app.chat
	if c.threads_sel == 0 {
		chat_new(app)
		c.tab = .Chat
		return
	}
	if c.threads_sel - 1 >= len(c.threads) {
		return
	}
	t := c.threads[c.threads_sel - 1]
	chat_open_thread(app, t.id, t.title)
}

// ---------------------------------------------------------------- width

CHAT_PANE_MIN :: 30
CHAT_PANE_MAX :: 72 // the automatic width's limit
CHAT_CODE_MIN :: 30 // cells of code the automatic width leaves
CHAT_CODE_SLIVER :: 8 // cells of code a dragged width leaves: the line numbers, a few columns, the edge to drag back

// The pane's width in cells, as the Git sidebar's (changes_pane_cols): a third of the
// window (40 to CHAT_PANE_MAX) that leaves CHAT_CODE_MIN cells of code; overlay when the
// window is too narrow to keep the code beside it. `user_cols` (dragged, or Ctrl-B H / L):
// that width, up to what leaves CHAT_CODE_SLIVER cells of code next to the tree.
chat_pane_cols :: proc(window_cols, tree_cols: int, user_cols := 0) -> (cols: int, overlay: bool) {
	want := clamp(window_cols / 3, 40, CHAT_PANE_MAX)
	code := CHAT_CODE_MIN
	if user_cols > 0 {
		want = max(user_cols, CHAT_PANE_MIN)
		code = CHAT_CODE_SLIVER
	}
	room := window_cols - tree_cols - code
	switch {
	case room >= want:
		return want, false
	case room >= CHAT_PANE_MIN:
		return room, false
	}
	return clamp(window_cols - 4, 1, want), true
}

// The width a drag of the pane's left edge (or Ctrl-B H / L) asks for: at least
// CHAT_PANE_MIN, at most what leaves CHAT_CODE_SLIVER cells of code next to the tree. A
// window too narrow for that (the pane covers the code) allows up to 4 cells less than
// the window.
chat_drag_cols :: proc(window_cols, tree_cols, cols: int) -> int {
	room := window_cols - tree_cols - CHAT_CODE_SLIVER
	if room < CHAT_PANE_MIN {
		room = window_cols - 4
	}
	return clamp(cols, CHAT_PANE_MIN, max(room, CHAT_PANE_MIN))
}

// ---------------------------------------------------------------- model and thinking

Chat_Pick :: enum u8 {
	None,
	Model, // Ctrl-L: the default, the modes, the models
	Thinking, // Ctrl-T: the thinking levels of the current model
}

Chat_Model :: struct {
	id:     string, // owned: "provider:model"
	levels: [dynamic][2]string, // owned: thinking level name and its spec, in display order
}

// The engine's model picker for the shown thread (catalog picker, scope topic): what it
// runs and what it may run. A pick is stored on the thread (update_thread): it applies
// from the next turn on, to this thread only; the config's default does not change.
// Before a new thread's first message the pick waits in `pending` and is stored with
// the first submit.
Chat_Models :: struct {
	loaded:        bool,
	error:         string, // owned: why the picker could not be read
	label:         string, // owned: what the thread runs ("mode:smart → provider:model@high")
	default_label: string, // owned: the chat's default
	model:         string, // owned: the current spec
	thinking:      string, // owned: the current thinking level
	override:      string, // owned: the thread's stored selection ("" none)
	modes:         [dynamic][2]string, // owned: name and ref ("mode:fast")
	list:          [dynamic]Chat_Model,
	pending:       string, // owned: a pick for a thread with no message yet ("" none)
}

Pick_Kind :: enum u8 {
	Default,
	Mode,
	Model,
	Level,
}

// One row of the open picker (strings point into the picker data or the temp allocator).
Pick_Row :: struct {
	kind:    Pick_Kind,
	label:   string,
	detail:  string,
	value:   string, // the selection to store; "" for the default
	current: bool,
}

@(private)
chat_load_models :: proc(app: ^App) {
	c := &app.chat
	chat_job(app, .Picker, engine_request("catalog", {"kind", jq("picker")}, {"root", jq(c.root)}, {"scope", jq("topic")}, {"thread_id", jq(c.thread_id)}))
}

@(private)
chat_models_clear :: proc(m: ^Chat_Models) {
	for s in ([]string{m.error, m.label, m.default_label, m.model, m.thinking, m.override, m.pending}) {
		delete(s)
	}
	for md in m.modes {
		delete(md[0])
		delete(md[1])
	}
	clear(&m.modes)
	for &md in m.list {
		delete(md.id)
		for l in md.levels {
			delete(l[0])
			delete(l[1])
		}
		delete(md.levels)
	}
	clear(&m.list)
	modes, list := m.modes, m.list
	m^ = {modes = modes, list = list}
}

@(private = "file")
chat_models_take :: proc(c: ^Chat, body: json.Value) {
	m := &c.models
	pending := m.pending
	m.pending = ""
	chat_models_clear(m)
	m.pending = pending
	models_take(m, body)
}

// The engine's model picker body (catalog picker) into `m` (cleared first by the caller):
// what runs, the default, the modes, and the models with their thinking levels. The
// chat's thread and the inline assistant (assist.odin) read it.
@(private)
models_take :: proc(m: ^Chat_Models, body: json.Value) {
	m.loaded = true
	if e := jstr(body, "config_error"); len(e) > 0 {
		m.error = strings.clone(e)
	}
	m.label = strings.clone(jstr(body, "label"))
	m.default_label = strings.clone(jstr(body, "default_label"))
	m.model = strings.clone(jstr(body, "model"))
	m.thinking = strings.clone(jstr(body, "thinking"))
	m.override = strings.clone(jstr(body, "override"))
	for md in jarr(body, "modes") {
		append(&m.modes, [2]string{strings.clone(jstr(md, "name")), strings.clone(jstr(md, "ref"))})
	}
	for md in jarr(body, "models") {
		cm := Chat_Model{id = strings.clone(jstr(md, "id"))}
		if specs, ok := jget(md, "specs").(json.Object); ok {
			for name, spec in specs {
				s, _ := spec.(json.String)
				append(&cm.levels, [2]string{strings.clone(name), strings.clone(s)})
			}
		}
		slice_sort_levels(cm.levels[:])
		append(&m.list, cm)
	}
}

@(private = "file")
slice_sort_levels :: proc(levels: [][2]string) {
	rank :: proc(name: string) -> int {
		switch strings.to_lower(name, context.temp_allocator) {
		case "off":
			return 0
		case "minimal":
			return 1
		case "low":
			return 2
		case "medium":
			return 3
		case "high":
			return 4
		case "xhigh":
			return 5
		case "max":
			return 6
		}
		return 100
	}
	for i in 1 ..< len(levels) {
		for j := i; j > 0; j -= 1 {
			a, b := levels[j - 1], levels[j]
			if rank(a[0]) < rank(b[0]) || rank(a[0]) == rank(b[0]) && a[0] <= b[0] {
				break
			}
			levels[j - 1], levels[j] = b, a
		}
	}
}

// What the shown thread runs, for the pane: the pick waiting for the first message,
// else the engine's label.
chat_model_label :: proc(c: ^Chat) -> string {
	m := &c.models
	switch {
	case len(m.pending) > 0:
		return m.pending
	case len(m.label) > 0:
		return m.label
	case len(m.error) > 0:
		return "model unknown"
	}
	return ""
}

// The model the selection runs: the pending pick's, else the current spec's.
@(private = "file")
chat_current_model :: proc(c: ^Chat) -> ^Chat_Model {
	m := &c.models
	spec := m.pending if len(m.pending) > 0 else m.model
	for &md in m.list {
		if md.id == spec {
			return &md
		}
		for l in md.levels {
			if l[1] == spec {
				return &md
			}
		}
	}
	return nil
}

// The current thinking level (of the pending pick or the engine's).
@(private = "file")
chat_current_level :: proc(c: ^Chat) -> string {
	if len(c.models.pending) > 0 {
		if md := chat_current_model(c); md != nil {
			for l in md.levels {
				if l[1] == c.models.pending {
					return l[0]
				}
			}
		}
		return ""
	}
	return c.models.thinking
}

// Opens the model (Ctrl-L) or thinking (Ctrl-T) list. False when there is nothing to
// pick (the status says why).
chat_pick_open :: proc(app: ^App, kind: Chat_Pick) -> bool {
	c := &app.chat
	m := &c.models
	switch {
	case len(m.error) > 0:
		chat_set_status(c, fmt.tprintf("model: %s", m.error), true)
		return false
	case !m.loaded:
		chat_set_status(c, "reading the models…", false)
		c.pick_wanted = kind // chat_load_models runs on each thread switch: it opens then
		return false
	case kind == .Thinking:
		if md := chat_current_model(c); md == nil || len(md.levels) <= 1 {
			chat_set_status(c, fmt.tprintf("%s has no thinking levels to pick", chat_model_label(c)), true)
			return false
		}
	}
	c.pick = kind
	c.tab = .Chat
	clear(&c.pick_query)
	c.pick_sel, c.pick_scroll = 0, 0
	for row, i in chat_pick_rows(c) {
		if row.current {
			c.pick_sel = i
			break
		}
	}
	return true
}

chat_pick_close :: proc(c: ^Chat) {
	c.pick = .None
	clear(&c.pick_query)
}

// The open list's rows whose name has the typed text (temp allocator).
chat_pick_rows :: proc(c: ^Chat) -> []Pick_Row {
	m := &c.models
	rows := make([dynamic]Pick_Row, context.temp_allocator)
	query := strings.to_lower(string(c.pick_query[:]), context.temp_allocator)
	add :: proc(rows: ^[dynamic]Pick_Row, query: string, row: Pick_Row) {
		if len(query) == 0 || strings.contains(strings.to_lower(row.label, context.temp_allocator), query) {
			append(rows, row)
		}
	}
	sel := m.pending if len(m.pending) > 0 else m.override
	switch c.pick {
	case .None:
	case .Model:
		add(&rows, query, {kind = .Default, label = "Default", detail = m.default_label, current = len(sel) == 0})
		for md in m.modes {
			add(&rows, query, {kind = .Mode, label = fmt.tprintf("mode %s", md[0]), value = md[1], current = sel == md[1]})
		}
		cur := chat_current_model(c)
		for &md in m.list {
			names := make([dynamic]string, context.temp_allocator)
			for l in md.levels {
				append(&names, l[0])
			}
			detail := strings.join(names[:], " ", context.temp_allocator) if len(md.levels) > 1 else ""
			add(&rows, query, {kind = .Model, label = md.id, detail = detail, value = md.id, current = !strings.has_prefix(sel, "mode:") && len(sel) > 0 && cur == &md})
		}
	case .Thinking:
		md := chat_current_model(c)
		if md == nil {
			break
		}
		level := chat_current_level(c)
		for l in md.levels {
			add(&rows, query, {kind = .Level, label = l[0], detail = md.id, value = l[1], current = strings.equal_fold(l[0], level)})
		}
	}
	return rows[:]
}

chat_pick_move :: proc(c: ^Chat, n: int) {
	rows := chat_pick_rows(c)
	c.pick_sel = clamp(c.pick_sel + n, 0, max(len(rows) - 1, 0))
}

// Typing in the open list filters it.
chat_pick_type :: proc(c: ^Chat, s: string) {
	append(&c.pick_query, ..transmute([]u8)s)
	c.pick_sel, c.pick_scroll = 0, 0
}

chat_pick_backspace :: proc(c: ^Chat) {
	if len(c.pick_query) > 0 {
		resize(&c.pick_query, prev_cp(c.pick_query[:], len(c.pick_query)))
		c.pick_sel, c.pick_scroll = 0, 0
	}
}

// Enter: stores the selected row for this thread. A model keeps the thinking level
// shown now when it has it (Ctrl-T picks another).
chat_pick_accept :: proc(app: ^App) {
	c := &app.chat
	rows := chat_pick_rows(c)
	if c.pick_sel >= len(rows) {
		return
	}
	row := rows[c.pick_sel]
	spec := row.value
	if row.kind == .Model {
		level := chat_current_level(c)
		for &md in c.models.list {
			if md.id != row.value {
				continue
			}
			// Its one spec; else the level shown now; else the model with its own default.
			if len(md.levels) == 1 {
				spec = md.levels[0][1]
			}
			for l in md.levels {
				if len(md.levels) > 1 && strings.equal_fold(l[0], level) {
					spec = l[1]
				}
			}
		}
	}
	chat_pick_close(c)
	chat_set_model(app, spec)
}

// Stores `spec` ("" the default) as the shown thread's model.
chat_set_model :: proc(app: ^App, spec: string) {
	c := &app.chat
	m := &c.models
	if !c.saved {
		delete(m.pending)
		m.pending = strings.clone(spec)
		if len(spec) == 0 {
			chat_set_status(c, "model: the default", false)
		} else {
			chat_set_status(c, fmt.tprintf("model %s from the first message", spec), false)
		}
		return
	}
	if len(c.refused) > 0 {
		chat_set_status(c, "this thread cannot be continued here, so its model stays", true)
		return
	}
	line := engine_request("update_thread", {"thread_id", jq(c.thread_id)}, {"config_root", jq(c.root)}, {"model", jq(spec)})
	if len(spec) == 0 {
		// The default: no model and no thinking level of its own.
		line = engine_request("update_thread", {"thread_id", jq(c.thread_id)}, {"config_root", jq(c.root)}, {"model", "null"}, {"thinking", "null"})
	}
	chat_job(app, .Model_Set, line)
	chat_set_status(c, "changing the model…", false)
}

// ---------------------------------------------------------------- attached code

// Whether the code has a selection Cmd-L can attach: a file of the project (not a
// commit's diff), with the code view's keyboard.
chat_selection_ready :: proc(app: ^App) -> bool {
	_, _, ok := visual_range(app)
	return ok && app.has_files && app.doc != nil && !app.doc.git_view && app.mode == .Normal && !app.chat.keys
}

// Cmd-L with a selection: the pane opens with the keyboard and the selection is
// attached to the message being typed (nothing is sent); the selection in the code
// ends. Returns false when there is no selection to attach.
chat_attach_selection :: proc(app: ^App) -> bool {
	if _, _, sel := visual_range(app); sel && app.lone && app.mode == .Normal && !app.chat.keys {
		project_activate(app) // the chat is the project's
	}
	if !chat_selection_ready(app) {
		return false
	}
	lo, hi, _ := visual_range(app)
	d := app.doc
	sel := code_sel_from(d, lo, hi)
	visual_cancel(app)
	c := &app.chat
	c.shown, c.keys = true, true
	c.tab = .Chat
	chat_pick_close(c)
	chat_start(app)
	chat_resume_insert(c) // the chip where typing stopped
	c.cur = clamp(c.cur, 0, len(c.input))
	chat_snap(c)
	chat_input_insert_chip(c, sel)
	chat_set_status(c, fmt.tprintf("added %s · Ctrl-E shows it · Ctrl-G opens it", code_sel_ref(sel)), false)
	return true
}

// The selection [lo, hi) of `d` as a snapshot (heap strings).
code_sel_from :: proc(d: ^Document, lo, hi: int) -> Code_Sel {
	sel := Code_Sel {
		path = strings.clone(d.path, runtime.heap_allocator()),
		text = strings.clone(string(d.text[lo:hi]), runtime.heap_allocator()),
	}
	sel.start_line, sel.start_col = char_pos(d, lo)
	if hi > 0 && d.text[hi - 1] == '\n' {
		// Through a line break: the end is the start of the next line.
		sel.end_line, sel.end_col = line_of(d, hi - 1) + 2, 1
	} else {
		sel.end_line, sel.end_col = char_pos(d, hi)
	}
	return sel
}

// Line and column of byte `pos` (both from 1, the column in characters).
@(private = "file")
char_pos :: proc(d: ^Document, pos: int) -> (line, col: int) {
	ln := line_of(d, pos)
	return ln + 1, utf8.rune_count(d.text[line_start(d, ln):pos]) + 1
}

// The byte at character `col` (from 0) of `line`, never past its end.
@(private = "file")
char_offset :: proc(d: ^Document, line, col: int) -> int {
	p, le := line_start(d, line), line_end(d, line)
	for _ in 0 ..< col {
		if p >= le {
			break
		}
		p = next_cp(d.text, p)
	}
	return valid_cursor(d, p)
}

// "path:12:5-14:9", "path:12:5-9" on one line (temp allocator).
code_sel_ref :: proc(sel: Code_Sel) -> string {
	if sel.end_line == sel.start_line {
		return fmt.tprintf("%s:%d:%d-%d", sel.path, sel.start_line, sel.start_col, sel.end_col)
	}
	return fmt.tprintf("%s:%d:%d-%d:%d", sel.path, sel.start_line, sel.start_col, sel.end_line, sel.end_col)
}

code_sel_clone :: proc(sel: Code_Sel) -> Code_Sel {
	out := sel
	out.path = strings.clone(sel.path, runtime.heap_allocator())
	out.text = strings.clone(sel.text, runtime.heap_allocator())
	return out
}

code_sel_free :: proc(sel: Code_Sel) {
	delete(sel.path, runtime.heap_allocator())
	delete(sel.text, runtime.heap_allocator())
}

code_sels_free :: proc(sels: ^[dynamic]Code_Sel) {
	for sel in sels {
		code_sel_free(sel)
	}
	clear(sels)
}

// Shows or hides the saved text of selection `sel` of item `item`.
chat_sel_toggle :: proc(c: ^Chat, item, sel: int) {
	k := [2]int{item, sel}
	if c.expanded[k] {
		delete_key(&c.expanded, k)
	} else {
		c.expanded[k] = true
	}
	c.dirty = true
}

// Ctrl-E: shows the saved text of every attached selection of the thread, or hides
// it all when all of it shows.
chat_sel_toggle_all :: proc(c: ^Chat) {
	all := true
	any_sel := false
	for it, i in c.items {
		for _, k in it.sels {
			any_sel = true
			all = all && c.expanded[{i, k}]
		}
	}
	if !any_sel {
		chat_set_status(c, "no code is attached in this thread", false)
		return
	}
	clear(&c.expanded)
	if !all {
		for it, i in c.items {
			for _, k in it.sels {
				c.expanded[{i, k}] = true
			}
		}
	}
	c.dirty = true
}

// The attached selection a transcript byte belongs to (its head line).
chat_sel_row_at :: proc(c: ^Chat, pos: int) -> (Chat_Sel_Row, bool) {
	for r in c.sel_rows {
		if pos >= r.start && pos < r.end {
			return r, true
		}
	}
	return {}, false
}
