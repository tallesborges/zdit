package navcore

import "core:os"

// A folder opened with no file named shows its own README first (README.md, else
// readme.md). Folders below it are not searched, and nothing is written when there is
// none: the folder opens as before, with the tree.
README_NAMES :: [?]string{"README.md", "readme.md"}

// The folder's README as named on disk, or "" when it has none that is a file (a link
// to a file counts). Names match exactly, also on a disk that ignores case, so the tab
// shows the real name.
default_file :: proc(root: string) -> string {
	infos, err := os.read_all_directory_by_path(root, context.allocator)
	defer os.file_info_slice_delete(infos, context.allocator)
	if err != nil {
		return ""
	}
	for want in README_NAMES {
		for info in infos {
			if info.name != want {
				continue
			}
			s, serr := os.stat(info.fullpath, context.temp_allocator)
			if serr == nil && s.type == .Regular {
				return want
			}
		}
	}
	return ""
}

// Opens the folder's README (default_file) in the code, as a launch with that file
// named does. Returns false and leaves the app as it was when there is none or it
// cannot be read.
open_default_file :: proc(app: ^App) -> bool {
	rel := default_file(app.root)
	if len(rel) == 0 {
		return false
	}
	if !open_path(app, rel) {
		app.message = ""
		return false
	}
	app.mode = .Normal
	return true
}
