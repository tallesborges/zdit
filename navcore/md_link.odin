package navcore

import "core:os"
import "core:strings"

// What a Markdown link does when the user asks for it (Enter, a click): the parts both
// hosts of rendered Markdown share (the chat's tables, Markdown files in the code; later prose).
// Focus never opens a link: the hosts only show its target while the cursor is on it.
// A file of the project opens in the code; an http or https address opens with the
// system (app.open_url); any other target (another scheme, an anchor) is not opened.

// The project file a link's target names: `path`, `path:12`, `path#L12`, relative to
// `base_dir` (project-relative; "" for the root) or absolute under `root`. Temp memory.
md_link_file :: proc(root, base_dir, dest: string) -> (rel: string, line: int, ok: bool) {
	p, ln, parsed := parse_file_ref(dest)
	if !parsed || md_link_kind(dest) != .Path {
		return
	}
	if strings.has_prefix(p, "/") {
		if !strings.has_prefix(p, root) || len(p) <= len(root) + 1 || p[len(root)] != '/' {
			return
		}
		p = p[len(root) + 1:]
	} else if len(base_dir) > 0 {
		p = strings.concatenate({base_dir, "/", p}, context.temp_allocator)
	}
	// Clean . and .. segments; a path that leaves the project is not one of its files.
	parts := make([dynamic]string, context.temp_allocator)
	for seg in strings.split(p, "/", context.temp_allocator) {
		switch seg {
		case "", ".":
		case "..":
			if len(parts) == 0 {
				return
			}
			pop(&parts)
		case:
			append(&parts, seg)
		}
	}
	if len(parts) == 0 {
		return
	}
	rel = strings.join(parts[:], "/", context.temp_allocator)
	full := join_path(root, rel)
	defer delete(full)
	if !os.is_file(full) {
		return "", 0, false
	}
	return rel, ln, true
}

// Opens an http or https target with the system. Any other target is refused here, so a
// link can never run another scheme. The message says what happened.
md_link_open_web :: proc(app: ^App, dest: string) -> (message: string, bad: bool) {
	if md_link_kind(dest) != .Web {
		return "not opened: only http and https links and files of this project open", false
	}
	if app.open_url == nil || !app.open_url(dest) {
		return strings.concatenate({"cannot open ", dest}, context.temp_allocator), true
	}
	return strings.concatenate({"opened ", dest}, context.temp_allocator), false
}

// The hint for a link under the cursor: its target and what Enter does.
md_link_hint :: proc(dest: string) -> string {
	switch md_link_kind(dest) {
	case .Web, .Path:
		return strings.concatenate({"→ ", dest, "  ·  Enter opens"}, context.temp_allocator)
	case .Other:
	}
	return strings.concatenate({"→ ", dest, "  ·  not opened here"}, context.temp_allocator)
}
