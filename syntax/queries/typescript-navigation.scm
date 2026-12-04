; TypeScript and TSX names for gd / gr (current file; both grammars name these nodes
; alike). See syntax/navigation.odin for the captures. Declarations in the Cmd-R list
; (typescript-symbols.scm) are used too: file-level functions and classes count for the
; whole file, as hoisting makes them. This file adds locals (a function declared in a
; block is one, for all of that block), parameters, imports, fields, interface
; properties, and enum members. Names match by text: no type checking, so p.x lists
; every member x of the file. Object literal keys ({ x: 1 }) count as member uses.

; Variables in a block, visible in their @scope from where they are declared. File-level
; ones are in the Cmd-R list. Destructured names ({ a, b: c }, [d, ...e]) are locals at
; any level, one pattern deep.
(statement_block (_ (variable_declarator name: (identifier) @local) @after))
(switch_case (_ (variable_declarator name: (identifier) @local) @after))
(switch_default (_ (variable_declarator name: (identifier) @local) @after))
(for_statement initializer: (_ (variable_declarator name: (identifier) @local)))
((variable_declarator name: (object_pattern (shorthand_property_identifier_pattern) @local)) @after)
((variable_declarator name: (object_pattern (pair_pattern value: (identifier) @local))) @after)
((variable_declarator name: (object_pattern (object_assignment_pattern left: (shorthand_property_identifier_pattern) @local))) @after)
((variable_declarator name: (object_pattern (rest_pattern (identifier) @local))) @after)
((variable_declarator name: (array_pattern (identifier) @local)) @after)
((variable_declarator name: (array_pattern (assignment_pattern left: (identifier) @local))) @after)
((variable_declarator name: (array_pattern (rest_pattern (identifier) @local))) @after)

; Declarations in a block or a switch clause belong to it (Cmd-R lists them too). Those
; whose own node is a @scope are @local.hoisted: visible in all of the block. Enums are
; plain locals.
(statement_block [
  (function_declaration name: (identifier) @local.hoisted)
  (generator_function_declaration name: (identifier) @local.hoisted)
  (function_signature name: (identifier) @local.hoisted)
  (class_declaration name: (type_identifier) @local.hoisted)
  (abstract_class_declaration name: (type_identifier) @local.hoisted)
  (interface_declaration name: (type_identifier) @local.hoisted)
  (type_alias_declaration name: (type_identifier) @local.hoisted)
  (enum_declaration name: (identifier) @local)
])
(switch_case [
  (function_declaration name: (identifier) @local.hoisted)
  (generator_function_declaration name: (identifier) @local.hoisted)
  (function_signature name: (identifier) @local.hoisted)
  (class_declaration name: (type_identifier) @local.hoisted)
  (abstract_class_declaration name: (type_identifier) @local.hoisted)
  (interface_declaration name: (type_identifier) @local.hoisted)
  (type_alias_declaration name: (type_identifier) @local.hoisted)
  (enum_declaration name: (identifier) @local)
])
(switch_default [
  (function_declaration name: (identifier) @local.hoisted)
  (generator_function_declaration name: (identifier) @local.hoisted)
  (function_signature name: (identifier) @local.hoisted)
  (class_declaration name: (type_identifier) @local.hoisted)
  (abstract_class_declaration name: (type_identifier) @local.hoisted)
  (interface_declaration name: (type_identifier) @local.hoisted)
  (type_alias_declaration name: (type_identifier) @local.hoisted)
  (enum_declaration name: (identifier) @local)
])

; An ambient body (`declare global`, `declare module`, `declare namespace`, and the
; namespaces in them) declares for the whole file: its declarations are visible outside
; (as globals or NS.x). A local whose scope is a @block in an @ambient node is file-level
; (see syntax/navigation.odin). In a plain namespace only exported variables are
; (functions, classes, and types are in the Cmd-R list already); the rest stay local.
; Exported variables of a `declare global` body are not locals, so @global too.
(ambient_declaration) @ambient
(statement_block) @block
(ambient_declaration (statement_block (export_statement declaration: (_ (variable_declarator name: (identifier) @global)))))
(internal_module body: (statement_block (export_statement declaration: (_ (variable_declarator name: (identifier) @global)))))
(module body: (statement_block (export_statement declaration: (_ (variable_declarator name: (identifier) @global)))))

; Parameters, also destructured, and for, catch, and type parameter bindings.
(required_parameter pattern: (identifier) @local)
(optional_parameter pattern: (identifier) @local)
(required_parameter pattern: (rest_pattern (identifier) @local))
(required_parameter pattern: (object_pattern (shorthand_property_identifier_pattern) @local))
(required_parameter pattern: (object_pattern (pair_pattern value: (identifier) @local)))
(required_parameter pattern: (object_pattern (object_assignment_pattern left: (shorthand_property_identifier_pattern) @local)))
(required_parameter pattern: (array_pattern (identifier) @local))
(arrow_function parameter: (identifier) @local)
(for_in_statement kind: _ left: (identifier) @local)
(for_in_statement kind: _ left: (object_pattern (shorthand_property_identifier_pattern) @local))
(for_in_statement kind: _ left: (object_pattern (pair_pattern value: (identifier) @local)))
(for_in_statement kind: _ left: (array_pattern (identifier) @local))
(catch_clause parameter: (identifier) @local)
(catch_clause parameter: (object_pattern (shorthand_property_identifier_pattern) @local))
(type_parameter name: (type_identifier) @local)
(infer_type . (type_identifier) @local)

; Imports: a default, namespace, or renamed import declares a name for the file. The
; imported name (x in import { x } or { x as y }) is a plain use of the other file's
; declaration, as its calls are.
(import_clause (identifier) @definition)
(namespace_import (identifier) @definition)
(import_specifier alias: (identifier) @definition)
(import_require_clause (identifier) @definition)
(export_specifier alias: (identifier) @reference.member)

; Fields, interface and object type properties, and enum members: reached as p.x.
; Constructor parameters with public, private, protected, override, or readonly are
; fields too (also @local above: the constructor's body uses them as plain names).
(public_field_definition name: (property_identifier) @member)
(public_field_definition name: (private_property_identifier) @member)
(property_signature name: (property_identifier) @member)
(enum_body name: (property_identifier) @member)
(enum_assignment name: (property_identifier) @member)
(required_parameter (accessibility_modifier) pattern: (identifier) @member)
(required_parameter (override_modifier) pattern: (identifier) @member)
(required_parameter "readonly" pattern: (identifier) @member)
(optional_parameter (accessibility_modifier) pattern: (identifier) @member)
(optional_parameter (override_modifier) pattern: (identifier) @member)
(optional_parameter "readonly" pattern: (identifier) @member)

[
  (statement_block)
  (function_declaration)
  (generator_function_declaration)
  (function_expression)
  (generator_function)
  (arrow_function)
  (method_definition)
  (function_signature)
  (method_signature)
  (abstract_method_signature)
  (function_type)
  (constructor_type)
  (call_signature)
  (construct_signature)
  (for_statement)
  (for_in_statement)
  (catch_clause)
  (switch_body)
  (class_declaration)
  (abstract_class_declaration)
  (class)
  (interface_declaration)
  (type_alias_declaration)
  (conditional_type)
] @scope

; Uses. Comments and strings have no identifier nodes; ${ } template substitutions do.
; { x } is a plain use of x. JSX tags are plain uses too (the TypeScript grammar has no
; JSX nodes, and both languages share this file).
[(identifier) (type_identifier) (shorthand_property_identifier) (shorthand_property_identifier_pattern)] @reference
[(property_identifier) (private_property_identifier)] @reference.member
(nested_type_identifier name: (type_identifier) @reference.member)
