; Kotlin names for gd / gr (current file). See syntax/navigation.odin for the captures.
; Declarations in the Cmd-R list (kotlin-symbols.scm) are used too; this file adds
; locals, parameters, properties, and enum entries. Names match by text: no type
; checking, so p.x lists every member x of the file. Named arguments (f(count = 3))
; count as member uses. `it` and `field` have no declaration.

; Bindings, visible in their @scope from where they are declared; `val x = x + 1` uses
; the outer x on the right (@after).
(statements ((property_declaration (variable_declaration (simple_identifier) @local)) @after))
(statements ((property_declaration (multi_variable_declaration (variable_declaration (simple_identifier) @local))) @after))
(parameter (simple_identifier) @local)
(parameter_with_optional_type (simple_identifier) @local)
(lambda_parameters (variable_declaration (simple_identifier) @local))
(lambda_parameters (multi_variable_declaration (variable_declaration (simple_identifier) @local)))
(for_statement (variable_declaration (simple_identifier) @local))
(for_statement (multi_variable_declaration (variable_declaration (simple_identifier) @local)))
(catch_block (simple_identifier) @local)
(when_subject (variable_declaration (simple_identifier) @local))
(type_parameter (type_identifier) @local)

; File-level properties, and the properties of classes and objects: methods use those
; as plain names (x for this.x), so they are implicit members. So are the primary
; constructor's parameters (val or not: init blocks and initializers use them).
(source_file (property_declaration (variable_declaration (simple_identifier) @definition)))
(source_file (property_declaration (multi_variable_declaration (variable_declaration (simple_identifier) @definition))))
(class_body (property_declaration (variable_declaration (simple_identifier) @member.implicit)))
(enum_class_body (property_declaration (variable_declaration (simple_identifier) @member.implicit)))
(class_parameter (simple_identifier) @member.implicit)
(enum_entry (simple_identifier) @member)

[
  (statements)
  (function_declaration)
  (secondary_constructor)
  (anonymous_initializer)
  (getter)
  (setter)
  (lambda_literal)
  (for_statement)
  (while_statement)
  (do_while_statement)
  (catch_block)
  (when_expression)
  (control_structure_body)
  (class_declaration)
  (object_declaration)
  (companion_object)
] @scope

; Uses. Comments and strings have no identifier nodes; $name and ${ } templates do.
[(simple_identifier) (type_identifier) (interpolated_identifier)] @reference
(navigation_suffix (simple_identifier) @reference.member)
(value_argument . (simple_identifier) @reference.member . "=")
(import_header (identifier (simple_identifier) @reference.member))
(package_header (identifier (simple_identifier) @reference.member))
