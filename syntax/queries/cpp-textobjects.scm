; C++ functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Lambdas count; a template function or class is the one with its template line.
; Classes: classes, structs, unions, and enums with a body.
(function_definition body: (_)? @function.inner) @function.outer
(lambda_expression body: (_)? @function.inner) @function.outer
(template_declaration (function_definition body: (_)? @function.inner)) @function.outer
(class_specifier body: (_) @class.inner) @class.outer
(struct_specifier body: (_) @class.inner) @class.outer
(union_specifier body: (_) @class.inner) @class.outer
(enum_specifier body: (_) @class.inner) @class.outer
(template_declaration (class_specifier body: (_) @class.inner)) @class.outer
(template_declaration (struct_specifier body: (_) @class.inner)) @class.outer
