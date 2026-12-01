; Rust functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces). Closures count.
(function_item body: (_)? @function.inner) @function.outer
(closure_expression body: (_)? @function.inner) @function.outer
