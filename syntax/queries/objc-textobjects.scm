; Objective-C functions for vif / vaf (syntax/select.odin): @function.outer is the
; function, @function.inner its body (select.odin drops its braces). Methods and blocks
; count.
(function_definition body: (_)? @function.inner) @function.outer
(method_definition (compound_statement)? @function.inner) @function.outer
(block_literal (compound_statement)? @function.inner) @function.outer
