; Java functions for vif / vaf (syntax/select.odin): @function.outer is the method,
; @function.inner its body (select.odin drops its braces). Constructors and lambdas
; count.
(method_declaration body: (_)? @function.inner) @function.outer
(constructor_declaration body: (_)? @function.inner) @function.outer
(compact_constructor_declaration body: (_)? @function.inner) @function.outer
(lambda_expression body: (_)? @function.inner) @function.outer
