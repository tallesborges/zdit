; JavaScript functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Arrow functions and methods count; an
; exported function or class is the one with its `export`.
(function_declaration body: (_)? @function.inner) @function.outer
(generator_function_declaration body: (_)? @function.inner) @function.outer
(function_expression body: (_)? @function.inner) @function.outer
(generator_function body: (_)? @function.inner) @function.outer
(arrow_function body: (_)? @function.inner) @function.outer
(method_definition body: (_)? @function.inner) @function.outer
(export_statement (function_declaration body: (_)? @function.inner)) @function.outer
(export_statement (generator_function_declaration body: (_)? @function.inner)) @function.outer
(class_declaration body: (_)? @class.inner) @class.outer
(class body: (_)? @class.inner) @class.outer
(export_statement (class_declaration body: (_)? @class.inner)) @class.outer
