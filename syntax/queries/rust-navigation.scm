; Rust names for gd / gr (current file). See syntax/navigation.odin for the captures.
; Declarations in the Cmd-R list (rust-symbols.scm) are used too; this file adds what
; it leaves out: locals, parameters, pattern bindings, fields, and enum variants.

; Bindings, visible in their @scope from where they are declared. A capitalized name in
; a pattern is a constant or a variant (None, LIMIT), not a binding.
((let_declaration pattern: (identifier) @local) @after)
(parameter pattern: (identifier) @local)
(closure_parameters (identifier) @local)
(closure_parameters (parameter pattern: (identifier) @local))
(for_expression pattern: (identifier) @local)
(let_condition pattern: (identifier) @local)
((match_pattern . (identifier) @local) (#match? @local "^[a-z_]"))
((tuple_pattern (identifier) @local) (#match? @local "^[a-z_]"))
((tuple_struct_pattern type: (_) (identifier) @local) (#match? @local "^[a-z_]"))
((slice_pattern (identifier) @local) (#match? @local "^[a-z_]"))
((ref_pattern (identifier) @local) (#match? @local "^[a-z_]"))
((mut_pattern (identifier) @local) (#match? @local "^[a-z_]"))
((captured_pattern (identifier) @local) (#match? @local "^[a-z_]"))
((or_pattern (identifier) @local) (#match? @local "^[a-z_]"))
((reference_pattern (identifier) @local) (#match? @local "^[a-z_]"))
(field_pattern name: (shorthand_field_identifier) @local)
((field_pattern pattern: (identifier) @local) (#match? @local "^[a-z_]"))
(type_parameter name: (type_identifier) @local)
; Items inside a function body are local to that block (Cmd-R lists them too).
(block (function_item name: (identifier) @local))
(block (const_item name: (identifier) @local))
(block (static_item name: (identifier) @local))

; Fields and variants: reached as p.x, Shape::Circle, or Point { x: .. }.
(field_declaration name: (field_identifier) @member)
(enum_variant name: (identifier) @member)

[
  (block)
  (function_item)
  (closure_expression)
  (match_arm)
  (for_expression)
  (if_expression)
  (while_expression)
  (impl_item)
  (trait_item)
  (struct_item)
  (enum_item)
] @scope

; Uses. Comments and strings have no identifier nodes; macro arguments do.
[(identifier) (type_identifier)] @reference
(field_identifier) @reference.member
; Path segments (std::path::Path, Shape::Circle): modules, types, and items, never locals.
(scoped_identifier path: (identifier) @reference.member)
(scoped_identifier name: (identifier) @reference.member)
(scoped_type_identifier path: (identifier) @reference.member)
(scoped_use_list path: (identifier) @reference.member)
; Imports name modules and items, never locals.
(use_declaration argument: (scoped_identifier name: (identifier) @reference.member))
(scoped_use_list path: (scoped_identifier name: (identifier) @reference.member))
(use_list (identifier) @reference.member)
(use_list (scoped_identifier name: (identifier) @reference.member))
; Macro arguments are tokens: a name right after `.` is a field or method.
(token_tree "." . (identifier) @reference.member)
