; C++ functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body (select.odin drops its braces). Lambdas count; a template
; function is the function with its template line.
(function_definition body: (_)? @function.inner) @function.outer
(lambda_expression body: (_)? @function.inner) @function.outer
(template_declaration (function_definition body: (_)? @function.inner)) @function.outer
