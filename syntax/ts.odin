// Minimal bindings to the Tree-sitter C runtime (the grammars are in languages_gen.odin),
// linked from build/libzdit_ts.a (built by build.sh from tools/deps.sh pins).
package syntax

foreign import ts "../build/libzdit_ts.a"

TS_Language :: struct {}
TS_Parser :: struct {}
TS_Tree :: struct {}
TS_Query :: struct {}
TS_Query_Cursor :: struct {}

TS_Query_Cursor_State :: struct {
	payload:             rawptr,
	current_byte_offset: u32,
}

// progress_callback returns true to stop the query.
TS_Query_Cursor_Options :: struct {
	payload:           rawptr,
	progress_callback: proc "c" (state: ^TS_Query_Cursor_State) -> bool,
}

TS_Point :: struct {
	row, column: u32,
}

TS_Range :: struct {
	start_point, end_point: TS_Point,
	start_byte, end_byte:   u32,
}

TS_Node :: struct {
	ctx:  [4]u32,
	id:   rawptr,
	tree: rawptr,
}

TS_Query_Capture :: struct {
	node:  TS_Node,
	index: u32,
}

TS_Query_Match :: struct {
	id:            u32,
	pattern_index: u16,
	capture_count: u16,
	captures:      [^]TS_Query_Capture,
}

TS_Predicate_Step_Type :: enum u32 {
	Done    = 0,
	Capture = 1,
	String  = 2,
}

TS_Query_Predicate_Step :: struct {
	type:     TS_Predicate_Step_Type,
	value_id: u32,
}

TS_Query_Error :: enum u32 {
	None = 0,
	Syntax,
	Node_Type,
	Field,
	Capture,
	Structure,
	Language,
}

TS_MIN_COMPATIBLE_LANGUAGE_VERSION :: 13
TS_LANGUAGE_VERSION :: 15

@(default_calling_convention = "c")
foreign ts {
	ts_language_abi_version :: proc(self: ^TS_Language) -> u32 ---

	ts_parser_new :: proc() -> ^TS_Parser ---
	ts_parser_delete :: proc(self: ^TS_Parser) ---
	ts_parser_set_language :: proc(self: ^TS_Parser, language: ^TS_Language) -> bool ---
	ts_parser_set_included_ranges :: proc(self: ^TS_Parser, ranges: [^]TS_Range, count: u32) -> bool ---
	ts_parser_parse_string :: proc(self: ^TS_Parser, old_tree: ^TS_Tree, str: [^]u8, length: u32) -> ^TS_Tree ---

	ts_tree_delete :: proc(self: ^TS_Tree) ---
	ts_tree_root_node :: proc(self: ^TS_Tree) -> TS_Node ---

	ts_node_type :: proc(self: TS_Node) -> cstring ---
	ts_node_start_byte :: proc(self: TS_Node) -> u32 ---
	ts_node_end_byte :: proc(self: TS_Node) -> u32 ---
	ts_node_start_point :: proc(self: TS_Node) -> TS_Point ---
	ts_node_end_point :: proc(self: TS_Node) -> TS_Point ---
	ts_node_is_null :: proc(self: TS_Node) -> bool ---
	ts_node_parent :: proc(self: TS_Node) -> TS_Node ---
	ts_node_named_child :: proc(self: TS_Node, child_index: u32) -> TS_Node ---
	ts_node_named_child_count :: proc(self: TS_Node) -> u32 ---
	ts_node_child :: proc(self: TS_Node, child_index: u32) -> TS_Node ---
	ts_node_child_count :: proc(self: TS_Node) -> u32 ---
	ts_node_named_descendant_for_byte_range :: proc(self: TS_Node, start, end: u32) -> TS_Node ---
	ts_node_descendant_for_byte_range :: proc(self: TS_Node, start, end: u32) -> TS_Node ---
	ts_node_is_named :: proc(self: TS_Node) -> bool ---
	ts_node_is_error :: proc(self: TS_Node) -> bool ---

	ts_query_new :: proc(language: ^TS_Language, source: [^]u8, source_len: u32, error_offset: ^u32, error_type: ^TS_Query_Error) -> ^TS_Query ---
	ts_query_delete :: proc(self: ^TS_Query) ---
	ts_query_pattern_count :: proc(self: ^TS_Query) -> u32 ---
	ts_query_capture_count :: proc(self: ^TS_Query) -> u32 ---
	ts_query_predicates_for_pattern :: proc(self: ^TS_Query, pattern_index: u32, step_count: ^u32) -> [^]TS_Query_Predicate_Step ---
	ts_query_capture_name_for_id :: proc(self: ^TS_Query, index: u32, length: ^u32) -> [^]u8 ---
	ts_query_string_value_for_id :: proc(self: ^TS_Query, index: u32, length: ^u32) -> [^]u8 ---

	ts_query_cursor_new :: proc() -> ^TS_Query_Cursor ---
	ts_query_cursor_delete :: proc(self: ^TS_Query_Cursor) ---
	ts_query_cursor_exec :: proc(self: ^TS_Query_Cursor, query: ^TS_Query, node: TS_Node) ---
	ts_query_cursor_exec_with_options :: proc(self: ^TS_Query_Cursor, query: ^TS_Query, node: TS_Node, options: ^TS_Query_Cursor_Options) ---
	ts_query_cursor_set_byte_range :: proc(self: ^TS_Query_Cursor, start_byte, end_byte: u32) -> bool ---
	ts_query_cursor_set_max_start_depth :: proc(self: ^TS_Query_Cursor, max_start_depth: u32) ---
	ts_query_cursor_next_match :: proc(self: ^TS_Query_Cursor, match: ^TS_Query_Match) -> bool ---
}
