; Rust symbols for Cmd-R. Constants and statics only at file level and in modules,
; impls, and traits; locals inside bodies are not symbols. Functions capture their
; generics, parameters, and return type as @signature (not the where clause).
(mod_item name: (identifier) @name) @definition.module
(struct_item name: (type_identifier) @name) @definition.struct
(enum_item name: (type_identifier) @name) @definition.enum
(union_item name: (type_identifier) @name) @definition.union
(type_item name: (type_identifier) @name) @definition.type
(associated_type name: (type_identifier) @name) @definition.type
(trait_item name: (type_identifier) @name) @definition.trait
(impl_item trait: (_) @scope type: (_) @name) @definition.impl
(impl_item !trait type: (_) @name) @definition.impl
(function_item
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.function
(function_signature_item
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.function
(source_file (const_item name: (identifier) @name) @definition.constant)
(declaration_list (const_item name: (identifier) @name) @definition.constant)
(source_file (static_item name: (identifier) @name) @definition.variable)
(declaration_list (static_item name: (identifier) @name) @definition.variable)
(macro_definition name: (identifier) @name) @definition.macro
