; Swift names for gd / gr (current file). See syntax/navigation.odin for the captures.
; Declarations in the Cmd-R list (swift-symbols.scm) are used too; this file adds
; locals, parameters, bindings, properties, and enum cases. Names match by text: no
; type checking, so p.x lists every member x of the file. Labels (f(scale: 2), the
; `by` in `func f(by factor:)`) count as member uses. `$0` and `error` in a catch
; have no declaration.

; Bindings, visible in their @scope from where they are declared; `let x = x + 1`
; uses the outer x on the right (@after).
(statements ((property_declaration name: (pattern bound_identifier: (simple_identifier) @local)) @after))
(statements ((property_declaration name: (pattern (pattern (simple_identifier) @local))) @after))
(parameter name: (simple_identifier) @local)
(lambda_parameter name: (simple_identifier) @local)
(for_statement item: (pattern bound_identifier: (simple_identifier) @local))
(for_statement item: (pattern (pattern bound_identifier: (simple_identifier) @local)))
(for_statement item: (pattern (pattern (simple_identifier) @local)))
; if let x = x, while let x = ...: visible in the statement from the end of the value.
(if_statement bound_identifier: (simple_identifier) @local . "=" . (_) @after)
(if_statement bound_identifier: (simple_identifier) @local)
(while_statement bound_identifier: (simple_identifier) @local . "=" . (_) @after)
(while_statement bound_identifier: (simple_identifier) @local)
; guard let x = ...: visible after the guard, in the enclosing block.
((guard_statement bound_identifier: (simple_identifier) @local) @after)
; case let x, case .some(let x), case (let a, _).
(switch_pattern (pattern bound_identifier: (simple_identifier) @local))
(switch_pattern (pattern (pattern bound_identifier: (simple_identifier) @local)))
(switch_pattern (pattern (pattern (pattern bound_identifier: (simple_identifier) @local))))
(catch_block (pattern bound_identifier: (simple_identifier) @local))
(type_parameter (type_identifier) @local)

; File-level variables, and the properties of types: methods use those as plain names
; (x for self.x), so they are implicit members.
(source_file (property_declaration name: (pattern bound_identifier: (simple_identifier) @definition)))
(class_body (property_declaration name: (pattern bound_identifier: (simple_identifier) @member.implicit)))
(enum_class_body (property_declaration name: (pattern bound_identifier: (simple_identifier) @member.implicit)))
(protocol_body (protocol_property_declaration name: (pattern bound_identifier: (simple_identifier) @member.implicit)))
(enum_entry name: (simple_identifier) @member)

[
  (statements)
  (function_declaration)
  (init_declaration)
  (subscript_declaration)
  (lambda_literal)
  (for_statement)
  (if_statement)
  (while_statement)
  (switch_entry)
  (catch_block)
  (computed_property)
  (class_declaration)
  (protocol_declaration)
] @scope

; Uses. Comments and strings have no identifier nodes; \( ) interpolations do.
[(simple_identifier) (type_identifier)] @reference
(navigation_suffix suffix: (simple_identifier) @reference.member)
; .north, case .north, case .some(let x): the case is a member.
(prefix_expression "." target: (simple_identifier) @reference.member)
(pattern "." . (simple_identifier) @reference.member)
(value_argument_label (simple_identifier) @reference.member)
(parameter external_name: (simple_identifier) @reference.member)
(import_declaration (identifier (simple_identifier) @reference.member))
