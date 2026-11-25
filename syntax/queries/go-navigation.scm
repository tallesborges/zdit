; Go names for gd / gr (current file). See syntax/navigation.odin for the captures.
; Declarations in the Cmd-R list (go-symbols.scm) are used too; this file adds locals,
; parameters, and struct fields. Declarations inside a function body are locals.

((short_var_declaration left: (expression_list (identifier) @local)) @after)
(statement_list (var_declaration (var_spec name: (identifier) @local) @after))
(statement_list (var_declaration (var_spec_list (var_spec name: (identifier) @local) @after)))
(statement_list (const_declaration (const_spec name: (identifier) @local) @after))
(statement_list (type_declaration (type_spec name: (type_identifier) @local)))
(statement_list (type_declaration (type_alias name: (type_identifier) @local)))
(parameter_declaration name: (identifier) @local)
(variadic_parameter_declaration name: (identifier) @local)
(range_clause left: (expression_list (identifier) @local) ":=")
(receive_statement left: (expression_list (identifier) @local) ":=")
(type_switch_statement alias: (expression_list (identifier) @local))
(type_parameter_declaration name: (identifier) @local)

(field_declaration name: (field_identifier) @member)

[
  (block)
  (function_declaration)
  (method_declaration)
  (func_literal)
  (type_spec)
  (for_statement)
  (if_statement)
  (expression_switch_statement)
  (type_switch_statement)
  (select_statement)
  (expression_case)
  (type_case)
  (default_case)
  (communication_case)
] @scope

[(identifier) (type_identifier)] @reference
(field_identifier) @reference.member
; Keys of a struct literal (T{X: 1}); map, slice, and array literal keys are values.
(composite_literal
  type: [(type_identifier) (qualified_type) (generic_type)]
  body: (literal_value (keyed_element key: (literal_element (identifier) @reference.member))))
