package navcore

import "core:os"
import "core:strings"

// User preferences: one `key=value` per line in a small text file (main.odin picks the
// path; tests and selftests set none, so they never read or write the user's file).
// Unknown keys and bad lines are ignored, so an older or newer zdit can share it.
// Only the Preview switch of each result list is kept for now.

@(private)
PREVIEW_KEYS :: [Preview_List]string {
	.Files           = "preview.files",
	.Text            = "preview.text",
	.Symbols         = "preview.symbols",
	.Project_Symbols = "preview.project_symbols",
	.Names           = "preview.names",
	.Project_Uses    = "preview.project_uses",
}

// Uses `path` for the preferences and reads it ("" keeps the defaults and saves nothing).
prefs_load :: proc(app: ^App, path: string) {
	delete(app.prefs_path)
	app.prefs_path = strings.clone(path)
	if len(path) == 0 {
		return
	}
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return
	}
	keys := PREVIEW_KEYS
	for line in strings.split_lines(string(data), context.temp_allocator) {
		eq := strings.index_byte(line, '=')
		if eq < 0 {
			continue
		}
		k, v := strings.trim_space(line[:eq]), strings.trim_space(line[eq + 1:])
		for key, l in keys {
			if k == key && (v == "on" || v == "off") {
				app.preview_on[l] = v == "on"
			}
		}
	}
}

// Writes the preferences: a temporary file renamed over the old one.
prefs_save :: proc(app: ^App) {
	if len(app.prefs_path) == 0 {
		return
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "# zdit preferences (written by zdit)\n")
	keys := PREVIEW_KEYS
	for key, l in keys {
		strings.write_string(&b, key)
		strings.write_string(&b, "=on\n" if app.preview_on[l] else "=off\n")
	}
	if i := strings.last_index_byte(app.prefs_path, '/'); i > 0 {
		_ = os.make_directory_all(app.prefs_path[:i])
	}
	tmp := strings.concatenate({app.prefs_path, ".tmp"}, context.temp_allocator)
	if os.write_entire_file(tmp, strings.to_string(b)) != nil || os.rename(tmp, app.prefs_path) != nil {
		set_message(app, "cannot save the preferences to %s", app.prefs_path)
	}
}
