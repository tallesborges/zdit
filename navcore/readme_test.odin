package navcore

import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// A folder opened with no file named shows its own README.md, else readme.md, by the
// name on disk; a README in a folder below, or a folder named README.md, is not used,
// and nothing is created when there is none.

@(private = "file")
readme_dir :: proc(t: ^testing.T, files: []string) -> string {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, err := os.make_directory_temp(tmp, "zdit-readme-*", context.allocator)
	testing.expect(t, err == nil)
	for i := 0; i + 1 < len(files); i += 2 {
		path := fmt.tprintf("%s/%s", dir, files[i])
		if files[i + 1] == "/" {
			_ = os.make_directory_all(path)
		} else {
			_ = os.write_entire_file(path, files[i + 1])
		}
	}
	return dir
}

@(test)
test_default_file :: proc(t: ^testing.T) {
	Case :: struct {
		files: []string,
		want:  string,
	}
	cases := []Case {
		{{"docs", "/", "docs/README.md", "docs\n", "README.md", "# Top\n", "a.txt", "a\n"}, "README.md"},
		{{"readme.md", "# lower\n"}, "readme.md"}, // the name on disk, also when case is ignored
		{{"README.md", "# upper\n", "readme.md", "# lower\n"}, "README.md"}, // both (or one, overwritten)
		{{"README.md", "/", "README.md/x.md", "x\n"}, ""}, // a folder
		{{"sub", "/", "sub/README.md", "below\n", "Readme.txt", "x\n"}, ""},
		{{}, ""},
	}
	for c in cases {
		dir := readme_dir(t, c.files)
		testing.expectf(t, default_file(dir) == c.want, "%v: %q", c.files, default_file(dir))
		_ = os.remove_all(dir)
		delete(dir)
	}
	// A link to a file counts.
	dir := readme_dir(t, {"docs", "/", "docs/intro.md", "# Intro\n"})
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	testing.expect(t, os.symlink("docs/intro.md", fmt.tprintf("%s/README.md", dir)) == nil)
	testing.expect_value(t, default_file(dir), "README.md")
}

@(private = "file")
readme_app :: proc(app: ^App, dir: string) {
	app_init(app, dir)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 10 {
		app_tick(app)
		time.sleep(time.Millisecond)
	}
}

@(test)
test_open_default_file :: proc(t: ^testing.T) {
	// With a README: shown in the code, one tab, no message.
	dir := readme_dir(t, {"README.md", "# Title\n\nText.\n", "a.txt", "a\n"})
	app: App
	readme_app(&app, dir)
	testing.expect(t, open_default_file(&app))
	testing.expect(t, app.doc != nil && app.doc.path == "README.md")
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect_value(t, len(app.tabs), 1)
	testing.expect_value(t, app.message, "")
	testing.expect(t, app.tree_shown)
	app_destroy(&app)
	_ = os.remove_all(dir)
	delete(dir)

	// Without one: the tree as before, no file read or written.
	dir = readme_dir(t, {"sub", "/", "sub/README.md", "below\n", "a.txt", "a\n"})
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	app = {}
	readme_app(&app, dir)
	defer app_destroy(&app)
	testing.expect(t, !open_default_file(&app))
	testing.expect(t, app.doc == nil && len(app.tabs) == 0)
	testing.expect_value(t, app.mode, Mode.Tree)
	testing.expect_value(t, app.message, "")
	testing.expect(t, !os.exists(fmt.tprintf("%s/README.md", dir)) && !os.exists(fmt.tprintf("%s/readme.md", dir)))
}
