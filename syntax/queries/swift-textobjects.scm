; Swift functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces). Initializers and closures
; count.
(function_declaration body: (_)? @function.inner) @function.outer
(init_declaration body: (_)? @function.inner) @function.outer
(deinit_declaration body: (_)? @function.inner) @function.outer
(lambda_literal (statements)? @function.inner) @function.outer
