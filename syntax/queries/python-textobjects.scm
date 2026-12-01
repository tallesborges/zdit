; Python functions for vif / vaf (syntax/select.odin): @function.outer is the function,
; @function.inner its body. Lambdas count; a decorated function is the function with
; its decorators.
(function_definition body: (_)? @function.inner) @function.outer
(lambda body: (_)? @function.inner) @function.outer
(decorated_definition (function_definition body: (_)? @function.inner)) @function.outer
