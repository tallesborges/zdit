package main

import "base:intrinsics"
import "core:os"
import NS "core:sys/darwin/Foundation"

// macOS clipboard for copying the reader selection. ZDIT_PASTEBOARD=<name> uses a
// private named pasteboard instead of the system clipboard (used by --selftest-visual,
// so tests do not replace what the user copied).

@(objc_class = "NSPasteboard")
NSPasteboard :: struct {
	using _: NS.Object,
}

// The UTI behind NSPasteboardTypeString.
PASTEBOARD_TEXT :: "public.utf8-plain-text"

pasteboard :: proc() -> ^NSPasteboard {
	if name, ok := os.lookup_env("ZDIT_PASTEBOARD", context.temp_allocator); ok && len(name) > 0 {
		ns := NS.String.alloc()->initWithOdinString(name)
		defer ns->release()
		return intrinsics.objc_send(^NSPasteboard, NSPasteboard, "pasteboardWithName:", ns)
	}
	return intrinsics.objc_send(^NSPasteboard, NSPasteboard, "generalPasteboard")
}

clipboard_copy :: proc(text: string) -> bool {
	NS.scoped_autoreleasepool()
	pb := pasteboard()
	if pb == nil {
		return false
	}
	intrinsics.objc_send(NS.Integer, pb, "clearContents")
	s := NS.String.alloc()->initWithOdinString(text)
	defer s->release()
	return intrinsics.objc_send(NS.BOOL, pb, "setString:forType:", s, NS.AT(PASTEBOARD_TEXT))
}

// The pasteboard's text (cloned with `allocator`), for tests.
clipboard_read :: proc(allocator := context.allocator) -> (text: string, ok: bool) {
	NS.scoped_autoreleasepool()
	pb := pasteboard()
	if pb == nil {
		return "", false
	}
	s := intrinsics.objc_send(^NS.String, pb, "stringForType:", NS.AT(PASTEBOARD_TEXT))
	if s == nil {
		return "", false
	}
	return clone_string(s->odinString(), allocator), true
}

clipboard_change_count :: proc(general: bool) -> int {
	NS.scoped_autoreleasepool()
	pb := intrinsics.objc_send(^NSPasteboard, NSPasteboard, "generalPasteboard") if general else pasteboard()
	return int(intrinsics.objc_send(NS.Integer, pb, "changeCount"))
}

@(private = "file")
clone_string :: proc(s: string, allocator := context.allocator) -> string {
	b := make([]u8, len(s), allocator)
	copy(b, s)
	return string(b)
}
