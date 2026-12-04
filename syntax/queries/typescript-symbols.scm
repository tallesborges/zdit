; TypeScript and TSX symbols for Cmd-R (both grammars name these nodes alike): classes,
; interfaces, enums, type aliases, namespaces, functions (with overload and `declare`
; signatures), methods (also in interfaces and object literals), and file-level
; variables. A file-level variable whose value is an arrow function or a function
; expression is listed as a function. Functions and methods capture their type
; parameters, parameters, and return type as @signature. Fields are not listed.
(class_declaration name: (type_identifier) @name) @definition.class
(abstract_class_declaration name: (type_identifier) @name) @definition.class
(interface_declaration name: (type_identifier) @name) @definition.interface
(enum_declaration name: (identifier) @name) @definition.enum
(type_alias_declaration name: (type_identifier) @name) @definition.type
(internal_module name: (identifier) @name) @definition.module
(module name: (identifier) @name) @definition.module
(function_declaration
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.function
(generator_function_declaration
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.function
(function_signature
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.function
(method_definition
  name: (_) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.method
(method_signature
  name: (_) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.method
(abstract_method_signature
  name: (_) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.method

; File-level variables (`_` is the const, let, or var declaration), exported or not.
; A declarator that a function pattern matches too is a function (collect_symbols).
(program (_ (variable_declarator
  name: (identifier) @name
  value: [
    (arrow_function type_parameters: (_)? @signature parameters: (_) @signature return_type: (_)? @signature)
    (arrow_function parameter: (_) @signature)
    (function_expression type_parameters: (_)? @signature parameters: (_) @signature return_type: (_)? @signature)
  ]) @definition.function))
(program (export_statement declaration: (_ (variable_declarator
  name: (identifier) @name
  value: [
    (arrow_function type_parameters: (_)? @signature parameters: (_) @signature return_type: (_)? @signature)
    (arrow_function parameter: (_) @signature)
    (function_expression type_parameters: (_)? @signature parameters: (_) @signature return_type: (_)? @signature)
  ]) @definition.function)))
(program (_ (variable_declarator name: (identifier) @name) @definition.variable))
(program (export_statement declaration: (_ (variable_declarator name: (identifier) @name) @definition.variable)))
(program (ambient_declaration (_ (variable_declarator name: (identifier) @name) @definition.variable)))
(program (export_statement declaration: (ambient_declaration (_ (variable_declarator name: (identifier) @name) @definition.variable))))
