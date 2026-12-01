; Odin functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; A declared procedure stands for the procedure literal in it. Classes: struct,
; enum, and union declarations (their braces are their own children).
(procedure_declaration (procedure (block)? @function.inner)) @function.outer
(procedure (block)? @function.inner) @function.outer
(struct_declaration) @class.outer @class.inner
(enum_declaration) @class.outer @class.inner
(union_declaration) @class.outer @class.inner
