package navcore

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// Cmd-R on a Go file: functions and methods carry their declared signatures, the
// filter matches names only, and Enter still jumps to the name.
@(test)
test_symbols_signatures :: proc(t: ^testing.T) {
	tmp, _ := os.temp_directory(context.temp_allocator)
	dir, _ := os.make_directory_temp(tmp, "zdit-sig-*", context.allocator)
	defer {
		_ = os.remove_all(dir)
		delete(dir)
	}
	src := "package demo\n\ntype Point struct{ X int }\n\nfunc (p *Point) Move(\n\tdx int,\n\tdy int,\n) error {\n\treturn nil\n}\n\nfunc Area(w, h float64) float64 { return w * h }\n"
	_ = os.write_entire_file(fmt.tprintf("%s/demo.go", dir), src)
	app: App
	app_init(&app, dir)
	defer app_destroy(&app)
	set_viewport(&app, 20, 100, 30)
	start := time.tick_now()
	for !app.files_done && time.duration_seconds(time.tick_since(start)) < 5 {
		app_tick(&app)
		time.sleep(time.Millisecond)
	}
	testing.expect(t, open_path(&app, "demo.go"))
	app.mode = .Normal
	handle_event(&app, Key.Symbols)
	start = time.tick_now()
	for !(symbols_ready(&app) && app.symbols.job == nil) && time.duration_seconds(time.tick_since(start)) < 30 {
		app_tick(&app)
		time.sleep(2 * time.Millisecond)
	}
	testing.expect(t, symbols_ready(&app))
	rows :: proc(app: ^App) -> string {
		b := strings.builder_make(context.temp_allocator)
		for m in app.symbols.matches {
			e := app.symbols.result.entries[m.index]
			fmt.sbprintf(&b, "%s|%s\n", e.label, e.sig)
		}
		return strings.to_string(b)
	}
	testing.expect_value(t, rows(&app), "Point|\nPoint.Move|(dx int, dy int) error\nArea|(w, h float64) float64\n")
	// Signature text is not matched: "float" is in Area's signature only.
	for r in "float" {
		handle_event(&app, r)
	}
	testing.expect_value(t, rows(&app), "")
	for _ in 0 ..< 5 {
		handle_event(&app, Key.Backspace)
	}
	for r in "move" {
		handle_event(&app, r)
	}
	testing.expect_value(t, rows(&app), "Point.Move|(dx int, dy int) error\n")
	handle_event(&app, Key.Enter)
	testing.expect_value(t, app.mode, Mode.Normal)
	testing.expect(t, strings.has_prefix(string(app.doc.text[app.view.cursor:]), "Move("))
}
