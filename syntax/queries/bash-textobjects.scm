; Bash functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces).
(function_definition body: (_)? @function.inner) @function.outer
