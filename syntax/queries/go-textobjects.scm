; Go functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces). Function literals count.
(function_declaration body: (_)? @function.inner) @function.outer
(method_declaration body: (_)? @function.inner) @function.outer
(func_literal body: (_)? @function.inner) @function.outer
