; Odin names for gd / gr (current file). See syntax/navigation.odin for the captures.
; Declarations in the Cmd-R list (odin-symbols.scm) are used too; this file adds locals,
; parameters, struct fields, and enum values. A name is an identifier before the
; declaration's `:=`, `:`, or `::`, so values on the right are uses.

((assignment_statement (identifier) @local ":=") @after)
(block (var_declaration (identifier) @local ":") @after)
(block (const_declaration (identifier) @local "::") @after)
; Procedures declared in a procedure body are local to it (Cmd-R lists them too).
(procedure (block (procedure_declaration (identifier) @local)))
(parameter (identifier) @local ":")
(default_parameter . (identifier) @local)
(named_type (identifier) @local ":")
(for_statement (identifier) @local "in")
(switch_statement condition: (in_expression . (identifier) @local))

(field (identifier) @member ":")
(enum_declaration "{" (identifier) @member)

[
  (block)
  (procedure)
  (for_statement)
  (if_statement)
  (switch_statement)
  (switch_case)
  (when_statement)
] @scope

(identifier) @reference
(member_expression "." (identifier) @reference.member)
(struct_field . (identifier) @reference.member "=")
