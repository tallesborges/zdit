; Kotlin functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; A secondary constructor's braces are its own children, so it is its own body;
; `fun f() = x` has the body after `=`. Anonymous functions and lambdas count. Classes:
; classes, interfaces, enums, and objects.
(function_declaration (function_body)? @function.inner) @function.outer
(anonymous_function (function_body)? @function.inner) @function.outer
(secondary_constructor) @function.outer @function.inner
(lambda_literal (statements)? @function.inner) @function.outer
(class_declaration [(class_body) (enum_class_body)]? @class.inner) @class.outer
(object_declaration (class_body)? @class.inner) @class.outer
