; Python functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Lambdas count; a decorated function or class is the one with its decorators.
(function_definition body: (_)? @function.inner) @function.outer
(lambda body: (_)? @function.inner) @function.outer
(decorated_definition (function_definition body: (_)? @function.inner)) @function.outer
(class_definition body: (_)? @class.inner) @class.outer
(decorated_definition (class_definition body: (_)? @class.inner)) @class.outer
