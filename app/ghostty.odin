// The subset of libghostty's C API (include/ghostty.h at the commit pinned in
// tools/ghostty.sh) that the terminal pane uses. Struct layouts are checked below against
// sizes and offsets measured from that header with clang.
package main

import "core:c"

foreign import ghostty {
	"../build/ghostty/libghostty.a",
	"system:c++",
	"system:Metal.framework",
	"system:QuartzCore.framework",
	"system:CoreText.framework",
	"system:CoreGraphics.framework",
	"system:CoreVideo.framework",
	"system:IOSurface.framework",
	"system:Carbon.framework",
	"system:AppKit.framework",
	"system:UniformTypeIdentifiers.framework",
}

G_App :: distinct rawptr
G_Config :: distinct rawptr
G_Surface :: distinct rawptr

G_SUCCESS :: 0
G_PLATFORM_MACOS :: c.int(1)
G_TARGET_SURFACE :: c.int(1)

G_Mods :: distinct c.int
G_MODS_SHIFT :: G_Mods(1 << 0)
G_MODS_CTRL :: G_Mods(1 << 1)
G_MODS_ALT :: G_Mods(1 << 2)
G_MODS_SUPER :: G_Mods(1 << 3)
G_MODS_CAPS :: G_Mods(1 << 4)

G_Key_Action :: enum c.int {
	Release,
	Press,
	Repeat,
}

G_Mouse_State :: enum c.int {
	Release,
	Press,
}

G_Mouse_Button :: enum c.int {
	Unknown,
	Left,
	Right,
	Middle,
	Four,
	Five,
}

// ghostty_action_tag_e values the pane handles.
G_ACTION_SET_TITLE :: c.int(32)
G_ACTION_MOUSE_SHAPE :: c.int(36)
G_ACTION_OPEN_URL :: c.int(55)

G_Key :: struct {
	action:              G_Key_Action,
	mods:                G_Mods,
	consumed_mods:       G_Mods,
	keycode:             u32,
	text:                cstring,
	unshifted_codepoint: u32,
	composing:           bool,
}

G_Surface_Config :: struct {
	platform_tag:       c.int,
	nsview:             rawptr, // ghostty_platform_u.macos.nsview
	userdata:           rawptr,
	scale_factor:       f64,
	font_size:          f32,
	working_directory:  cstring,
	command:            cstring,
	env_vars:           rawptr,
	env_var_count:      c.size_t,
	initial_input:      cstring,
	wait_after_command: bool,
	ctx:                c.int,
}

G_Surface_Size :: struct {
	columns, rows:                 u16,
	width_px, height_px:           u32,
	cell_width_px, cell_height_px: u32,
}

G_Target :: struct {
	tag:     c.int,
	surface: G_Surface,
}

// ghostty_input_mouse_shape_e values the pane maps to an AppKit cursor.
G_MOUSE_SHAPE_POINTER :: c.int(3)
G_MOUSE_SHAPE_TEXT :: c.int(8)

// ghostty_action_s: a tag and a 24-byte union at offset 8.
G_Action :: struct {
	tag: c.int,
	u:   struct #raw_union {
		mouse_shape: c.int,
		set_title:   cstring, // ghostty_action_set_title_s
		open_url:    struct {
			kind: c.int,
			url:  [^]u8,
			len:  uintptr,
		},
		_:           [3]u64,
	},
}

G_Clipboard_Content :: struct {
	mime: cstring,
	data: cstring,
}

G_Diagnostic :: struct {
	message: cstring,
}

G_Runtime_Config :: struct {
	userdata:                     rawptr,
	supports_selection_clipboard: bool,
	wakeup_cb:                    proc "c" (userdata: rawptr),
	action_cb:                    proc "c" (app: G_App, target: G_Target, action: G_Action) -> bool,
	read_clipboard_cb:            proc "c" (userdata: rawptr, loc: c.int, state: rawptr) -> bool,
	confirm_read_clipboard_cb:    proc "c" (userdata: rawptr, text: cstring, state: rawptr, req: c.int),
	write_clipboard_cb:           proc "c" (userdata: rawptr, loc: c.int, content: [^]G_Clipboard_Content, count: c.size_t, confirm: bool),
	close_surface_cb:             proc "c" (userdata: rawptr, process_alive: bool),
}

#assert(size_of(G_Key) == 32)
#assert(size_of(G_Surface_Config) == 88)
#assert(offset_of(G_Surface_Config, ctx) == 84)
#assert(size_of(G_Target) == 16)
#assert(size_of(G_Action) == 32)
#assert(size_of(G_Runtime_Config) == 64)
#assert(size_of(G_Surface_Size) == 20)
#assert(size_of(G_Diagnostic) == 8)

@(default_calling_convention = "c")
foreign ghostty {
	ghostty_init :: proc(argc: uintptr, argv: [^]cstring) -> c.int ---
	ghostty_config_new :: proc() -> G_Config ---
	ghostty_config_free :: proc(cfg: G_Config) ---
	ghostty_config_load_default_files :: proc(cfg: G_Config) ---
	ghostty_config_load_recursive_files :: proc(cfg: G_Config) ---
	ghostty_config_load_file :: proc(cfg: G_Config, path: cstring) ---
	ghostty_config_finalize :: proc(cfg: G_Config) ---
	ghostty_config_diagnostics_count :: proc(cfg: G_Config) -> u32 ---
	ghostty_config_get_diagnostic :: proc(cfg: G_Config, i: u32) -> G_Diagnostic ---

	ghostty_app_new :: proc(runtime: ^G_Runtime_Config, cfg: G_Config) -> G_App ---
	ghostty_app_free :: proc(app: G_App) ---
	ghostty_app_tick :: proc(app: G_App) ---
	ghostty_app_userdata :: proc(app: G_App) -> rawptr ---
	ghostty_app_set_focus :: proc(app: G_App, focused: bool) ---

	ghostty_surface_config_new :: proc() -> G_Surface_Config ---
	ghostty_surface_new :: proc(app: G_App, cfg: ^G_Surface_Config) -> G_Surface ---
	ghostty_surface_free :: proc(s: G_Surface) ---
	ghostty_surface_userdata :: proc(s: G_Surface) -> rawptr ---
	ghostty_surface_set_content_scale :: proc(s: G_Surface, x, y: f64) ---
	ghostty_surface_set_focus :: proc(s: G_Surface, focused: bool) ---
	ghostty_surface_set_occlusion :: proc(s: G_Surface, visible: bool) ---
	ghostty_surface_set_size :: proc(s: G_Surface, w, h: u32) ---
	ghostty_surface_size :: proc(s: G_Surface) -> G_Surface_Size ---
	ghostty_surface_process_exited :: proc(s: G_Surface) -> bool ---
	ghostty_surface_needs_confirm_quit :: proc(s: G_Surface) -> bool ---
	ghostty_surface_key_translation_mods :: proc(s: G_Surface, mods: G_Mods) -> G_Mods ---
	ghostty_surface_key :: proc(s: G_Surface, key: G_Key) -> bool ---
	ghostty_surface_text :: proc(s: G_Surface, text: cstring, len: uintptr) ---
	ghostty_surface_mouse_button :: proc(s: G_Surface, state: G_Mouse_State, button: G_Mouse_Button, mods: G_Mods) -> bool ---
	ghostty_surface_mouse_pos :: proc(s: G_Surface, x, y: f64, mods: G_Mods) ---
	ghostty_surface_mouse_scroll :: proc(s: G_Surface, dx, dy: f64, mods: c.int) ---
	ghostty_surface_binding_action :: proc(s: G_Surface, action: cstring, len: uintptr) -> bool ---
	ghostty_surface_complete_clipboard_request :: proc(s: G_Surface, text: cstring, state: rawptr, confirmed: bool) ---
}
