package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../syntax"

// Cmd-R on an extensionless Bash script (found by its #! line): lists its functions,
// and Enter jumps to one.
@(test)
test_symbols_bash_script :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-bash-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	src := "#!/bin/bash\nsetup() {\n  mkdir -p out\n}\n\nfunction cleanup {\n  rm -rf out\n}\nsetup\n"
	_ = os.write_entire_file(fmt.tprintf("%s/run", dir), src)
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 20, 100, 30)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, open_path(&app, "run"))
	testing.expect_value(t, app.doc.lang, syntax.Language.Bash)
	app.mode = .Normal
	handle_event(&app, Key.Symbols)
	testing.expect_value(t, app.mode, Mode.Symbols)
	start = time.tick_now()
	for !(symbols_ready(&app) && app.symbols.job == nil) && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, symbols_ready(&app))
	labels: [dynamic]string
	labels.allocator = context.temp_allocator
	for m in app.symbols.matches {
		append(&labels, app.symbols.result.entries[m.index].label)
	}
	testing.expect_value(t, strings.join(labels[:], " ", context.temp_allocator), "setup cleanup")
	for r in "clean" {
		handle_event(&app, r)
	}
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, strings.has_prefix(string(app.doc.text[app.view.cursor:]), "cleanup"))
	handle_event(&app, Key.Ctrl_O)
	testing.expect_value(t, app.view.cursor, 0)
}
