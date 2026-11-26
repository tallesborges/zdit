; Odin symbols for Cmd-R. A name is the identifier before the declaration's `::`,
; `:=`, or `:` token, so values on the right are never names. Constants and variables
; only at file level. Procedures capture their parameters and result as @signature
; (not the calling convention, tags, or where clause); groups (proc{a, b}) have none.
(procedure_declaration
  (identifier) @name
  (procedure (parameters) @signature [(type) (named_type)]? @signature)) @definition.function
; Groups, structs, enums, unions, and bit fields: the name is the first named child (or
; the one after the attributes). Anchored, because their members are identifiers too:
; an unanchored (identifier) @name would try every member, and the query cursor slows
; down with the square of the member count (an enum of 1,800 members took minutes).
(overloaded_procedure_declaration . (identifier) @name) @definition.function
(overloaded_procedure_declaration (attributes) . (identifier) @name) @definition.function
(struct_declaration . (identifier) @name) @definition.struct
(struct_declaration (attributes) . (identifier) @name) @definition.struct
(enum_declaration . (identifier) @name) @definition.enum
(enum_declaration (attributes) . (identifier) @name) @definition.enum
(union_declaration . (identifier) @name) @definition.union
(union_declaration (attributes) . (identifier) @name) @definition.union
(bit_field_declaration . (identifier) @name) @definition.struct
(bit_field_declaration (attributes) . (identifier) @name) @definition.struct
(source_file (const_declaration (identifier) @name "::") @definition.constant)
(source_file (const_type_declaration . (identifier) @name) @definition.constant)
(source_file (const_type_declaration (attributes) . (identifier) @name) @definition.constant)
(source_file (variable_declaration (identifier) @name ":=") @definition.variable)
(source_file (var_declaration (identifier) @name ":") @definition.variable)
