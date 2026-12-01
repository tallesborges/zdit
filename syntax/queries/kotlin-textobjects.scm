; Kotlin functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces, or the `=` of `fun f() = x`).
; A secondary constructor's braces are its own children, so it is its own body.
; Anonymous functions and lambdas count.
(function_declaration (function_body)? @function.inner) @function.outer
(anonymous_function (function_body)? @function.inner) @function.outer
(secondary_constructor) @function.outer @function.inner
(lambda_literal (statements)? @function.inner) @function.outer
