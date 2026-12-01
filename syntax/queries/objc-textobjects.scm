; Objective-C functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Methods and blocks count. Classes: @implementation (its body: the
; methods), @interface and @protocol (no body), C structs and enums.
(function_definition body: (_)? @function.inner) @function.outer
(method_definition (compound_statement)? @function.inner) @function.outer
(block_literal (compound_statement)? @function.inner) @function.outer
(class_implementation (implementation_definition)+ @class.inner) @class.outer
(class_implementation) @class.outer
(class_interface) @class.outer
(protocol_declaration) @class.outer
(struct_specifier body: (_) @class.inner) @class.outer
(enum_specifier body: (_) @class.inner) @class.outer
