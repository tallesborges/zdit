package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import NS "core:sys/darwin/Foundation"
import MTL "vendor:darwin/Metal"

import nav "../navcore"

// An Open Documents (or Open Application) Apple Event as Launch Services sends it, with
// these files as its direct object.
@(private = "file")
apple_event :: proc(id: u32, paths: []string) -> ^NS.Object {
	cls :: proc(name: cstring) -> ^NS.Object {return (^NS.Object)(NS.objc_lookUpClass(name))}
	target := msgSend(^NS.Object, cls("NSAppleEventDescriptor"), "currentProcessDescriptor")
	ev := msgSend(^NS.Object, cls("NSAppleEventDescriptor"), "appleEventWithEventClass:eventID:targetDescriptor:returnID:transactionID:", u32(AE_CORE), id, target, i16(-1), i32(0))
	if len(paths) > 0 {
		list := msgSend(^NS.Object, cls("NSAppleEventDescriptor"), "listDescriptor")
		for p, i in paths {
			s := NS.String.alloc()->initWithOdinString(p)
			url := msgSend(^NS.Object, cls("NSURL"), "fileURLWithPath:", s)
			d := msgSend(^NS.Object, cls("NSAppleEventDescriptor"), "descriptorWithFileURL:", url)
			msgSend(nil, list, "insertDescriptor:atIndex:", d, NS.Integer(i + 1))
		}
		msgSend(nil, ev, "setParamDescriptor:forKeyword:", list, u32(AE_DIRECT_OBJECT))
	}
	return ev
}

@(private = "file", thread_local)
spawned: ^[dynamic][]string

// Files from Finder, through the app delegate's Apple Event handler: their exact paths
// (spaces, Unicode), each file's project (its Git work tree, else its folder); at launch
// the first file is this window's (no README, no recent project) and each other file a
// new window, a missing one skipped; after the launch, each file a new window, nothing
// here changed (an unsaved edit stays); Open Application changes nothing.
@(test)
test_finder_open_documents :: proc(t: ^testing.T) {
	NS.scoped_autoreleasepool()
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zfinder-*", context.allocator)
	testing.expect(t, err == nil)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	real, _ := os.get_absolute_path(dir, context.temp_allocator) // /var is /private/var
	proj := fmt.tprintf("%s/My Project", real)
	_ = os.make_directory_all(fmt.tprintf("%s/.git", proj))
	_ = os.make_directory_all(fmt.tprintf("%s/src/módulo", proj))
	_ = os.make_directory_all(fmt.tprintf("%s/loose", real))
	_ = os.write_entire_file(fmt.tprintf("%s/README.md", proj), "# readme\n")
	a := fmt.tprintf("%s/src/módulo/çà 🙂.rs", proj)
	b := fmt.tprintf("%s/loose/notes.txt", real)
	_ = os.write_entire_file(a, "fn main() {}\n")
	_ = os.write_entire_file(b, "notes\n")
	missing := fmt.tprintf("%s/gone.rs", real)

	// The paths, as the event carries them.
	ev := apple_event(AE_OPEN_DOCUMENTS, {a, missing, b})
	paths := finder_event_paths(ev, context.temp_allocator)
	// A file URL's path has its accents decomposed (NFD); zdit uses the name on disk.
	testing.expectf(t, len(paths) == 3 && paths[0] != a && disk_path(paths[0]) == a && paths[1] == missing && paths[2] == b, "%q", paths)
	root, rel, ok := finder_project(paths[0], context.temp_allocator)
	testing.expectf(t, ok && root == proj && rel == "src/módulo/çà 🙂.rs", "%q %q", root, rel)
	root, rel, ok = finder_project(b, context.temp_allocator)
	testing.expectf(t, ok && root == fmt.tprintf("%s/loose", real) && rel == "notes.txt", "%q %q", root, rel)
	_, _, ok = finder_project(missing, context.temp_allocator)
	testing.expect(t, !ok)

	runs := make([dynamic][]string, context.temp_allocator)
	spawned = &runs
	finder_spawn = proc(argv: []string) -> string {
		cp := make([]string, len(argv), context.temp_allocator)
		for s, i in argv {
			cp[i] = strings.clone(s, context.temp_allocator)
		}
		append(spawned, cp)
		return ""
	}
	defer {
		finder_spawn = nil
		finder_launch, finder_started = .Waiting, false
	}
	exe, _ := os.get_executable_path(context.temp_allocator)
	// The delegate installs the handlers (as AppKit's finishLaunching has it do); the
	// events go through NSAppleEventManager's handler table, as Launch Services' do.
	msgSend(nil, finder_delegate(), "applicationWillFinishLaunching:", (^NS.Object)(nil))
	dispatch :: proc(ev: ^NS.Object) -> i16 {
		mgr := msgSend(^NS.Object, (^NS.Object)(NS.objc_lookUpClass("NSAppleEventManager")), "sharedAppleEventManager")
		reply: [2]u64 // an AEDesc: type and data handle
		return msgSend(i16, mgr, "dispatchRawAppleEvent:withRawReply:handlerRefCon:", msgSend(rawptr, ev, "aeDesc"), &reply, rawptr(nil))
	}

	// Open Application at launch: nothing changes.
	finder_launch, finder_started = .Waiting, false
	testing.expect_value(t, dispatch(apple_event(AE_OPEN_APPLICATION, nil)), 0)
	testing.expect_value(t, finder_launch, Finder_Launch.App)
	opt := Options{dir = "/recent"}
	finder_launch_apply(&opt)
	testing.expect(t, opt.dir == "/recent" && opt.file == "" && len(runs) == 0)

	// Open Documents at launch: this window is the first file's; the other a new one.
	finder_launch, finder_started = .Waiting, false
	testing.expect_value(t, dispatch(ev), 0)
	testing.expect_value(t, finder_launch, Finder_Launch.Documents)
	testing.expect_value(t, len(runs), 0) // nothing before the launch decides
	opt = Options{dir = "/recent"}
	finder_launch_apply(&opt)
	testing.expectf(t, opt.lone && opt.dir == proj && opt.file == "src/módulo/çà 🙂.rs", "%q %q", opt.dir, opt.file)
	testing.expectf(t, len(runs) == 1 && len(runs[0]) == 3 && runs[0][0] == exe && runs[0][1] == "--" && runs[0][2] == b, "%q", runs[:])
	// This window opens that file file-first: no README, no tree, no file list; frames
	// and ticks do not open the project.
	st := state_new()
	defer state_free(st)
	app := &st.app
	nav.app_init_lone(app, opt.dir)
	defer nav.app_destroy(app)
	testing.expect(t, launch_open(app, opt, true))
	testing.expect(t, app.doc != nil && app.doc.path == "src/módulo/çà 🙂.rs" && app.mode == .Normal)
	if device := MTL.CreateSystemDefaultDevice(); device != nil && renderer_init(&st.r, device) {
		defer delete(st.r.insts)
		glyph_cache_init(&st.r.gc, device, DEFAULT_FONT_SIZE, 2)
		for _ in 0 ..< 5 {
			nav.app_tick(app)
			st.layout = layout(app, &st.r.gc, 1600, 900)
			build_frame(&st.r, app, st.layout)
			time.sleep(5 * time.Millisecond)
		}
		_, _, bw, _ := sidebar_button(app, &st.r.gc, st.layout)
		testing.expect(t, bw > 0) // the tree button is there: a press opens the project
	}
	testing.expect(t, app.lone && !app.has_files && app.files.worker == nil && !app.tree_shown)
	// The other window's argv: `zdit -- <file>`, file-first on its folder (no Git there).
	o2, res, _ := parse_args(runs[0][1:])
	lone_resolve(&o2)
	testing.expectf(t, res == .Run && o2.lone && o2.dir == fmt.tprintf("%s/loose", real) && o2.file == "notes.txt", "%v", o2)
	// A folder, or a folder and a file, as before: not file-first; a folder shows its
	// README.
	o3 := Options{dir = proj}
	lone_resolve(&o3)
	testing.expect(t, !o3.lone && o3.file == "")
	o4 := Options{dir = proj, file = "src/módulo/çà 🙂.rs"}
	lone_resolve(&o4)
	testing.expect(t, !o4.lone)
	folder: nav.App
	nav.app_init(&folder, proj)
	defer nav.app_destroy(&folder)
	testing.expect(t, launch_open(&folder, o3, true) && folder.doc != nil && folder.doc.path == "README.md" && folder.has_files)

	// After the launch: each file a new window, also one shown here; this window's
	// unsaved edit and its file stay.
	app.mode = .Normal
	handle_key(st, key_event("x", "x", 7, {}))
	testing.expect(t, nav.doc_dirty(app, app.doc))
	clear(&runs)
	testing.expect_value(t, dispatch(apple_event(AE_OPEN_DOCUMENTS, {a, b})), 0)
	testing.expect_value(t, len(runs), 2)
	if len(runs) == 2 {
		testing.expectf(t, runs[0][2] == a && runs[1][2] == b, "%q", runs[:])
	}
	testing.expect(t, app.doc.path == "src/módulo/çà 🙂.rs" && nav.doc_dirty(app, app.doc) && app.lone)
}

// zdit.app declares every file type now handled by the zmux app (36: 27 content types,
// 9 extensions), as an Alternate handler (it takes none of them by itself), and no
// folder or URL scheme.
@(test)
test_info_plist_types :: proc(t: ^testing.T) {
	data, err := os.read_entire_file("app/Info.plist", context.temp_allocator)
	testing.expect(t, err == nil)
	s := string(data)
	TYPES :: []string{"net.daringfireball.markdown", "com.microsoft.typescript", "com.netscape.javascript-source", "com.sun.java-source", "public.python-script", "public.ruby-script", "public.c-plus-plus-source", "public.c-source", "public.c-header", "public.swift-source", "public.php-script", "public.yaml", "public.xml", "public.shell-script", "public.toml", "public.script", "public.source-code", "public.text", "public.plain-text", "public.json", "com.microsoft.ini", "public.objective-c-plus-plus-source", "public.objective-c-source", "public.zsh-script", "public.bash-script", "public.c-plus-plus-header", "public.comma-separated-values-text"}
	EXTENSIONS :: []string{"jsx", "go", "rs", "graphql", "lua", "kt", "conf", "cjs", "jsonl"}
	testing.expect_value(t, len(TYPES) + len(EXTENSIONS), 36)
	for ty in TYPES {
		testing.expectf(t, strings.contains(s, fmt.tprintf("<string>%s</string>", ty)), "no %s", ty)
	}
	for e in EXTENSIONS {
		testing.expectf(t, strings.contains(s, fmt.tprintf("<string>%s</string>", e)), "no .%s", e)
	}
	testing.expect_value(t, strings.count(s, "<string>Alternate</string>"), 2)
	testing.expect(t, !strings.contains(s, "public.folder") && !strings.contains(s, "CFBundleURLTypes") && !strings.contains(s, "public.data"))
	testing.expect(t, strings.contains(s, "<string>dev.talles.zdit</string>"))
}
