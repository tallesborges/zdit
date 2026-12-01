; Odin functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces). A declared procedure stands
; for the procedure literal in it.
(procedure_declaration (procedure (block)? @function.inner)) @function.outer
(procedure (block)? @function.inner) @function.outer
