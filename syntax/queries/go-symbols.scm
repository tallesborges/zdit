; Go symbols for Cmd-R. Methods capture their receiver type as @scope. Functions and
; methods capture their type parameters, parameters, and result as @signature.
; Constants and variables only at file level.
(function_declaration
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  result: (_)? @signature) @definition.function
(method_declaration
  receiver: (parameter_list (parameter_declaration type: [
    (type_identifier) @scope
    (pointer_type (type_identifier) @scope)
    (generic_type type: (type_identifier) @scope)
    (pointer_type (generic_type type: (type_identifier) @scope))]))
  name: (field_identifier) @name
  parameters: (_) @signature
  result: (_)? @signature) @definition.method
(type_spec name: (type_identifier) @name type: (struct_type)) @definition.struct
(type_spec name: (type_identifier) @name type: (interface_type)) @definition.interface
(type_spec name: (type_identifier) @name type: [(type_identifier) (qualified_type) (pointer_type) (function_type) (map_type) (slice_type) (array_type) (channel_type) (generic_type)]) @definition.type
(type_alias name: (type_identifier) @name) @definition.type
(method_elem
  name: (field_identifier) @name
  parameters: (_) @signature
  result: (_)? @signature) @definition.method
(source_file (const_declaration (const_spec name: (identifier) @name) @definition.constant))
(source_file (var_declaration (var_spec name: (identifier) @name) @definition.variable))
(source_file (var_declaration (var_spec_list (var_spec name: (identifier) @name) @definition.variable)))
