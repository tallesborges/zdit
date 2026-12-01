; Java functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Constructors and lambdas count. Classes: classes, interfaces, enums, records,
; and annotation types.
(method_declaration body: (_)? @function.inner) @function.outer
(constructor_declaration body: (_)? @function.inner) @function.outer
(compact_constructor_declaration body: (_)? @function.inner) @function.outer
(lambda_expression body: (_)? @function.inner) @function.outer
(class_declaration body: (_)? @class.inner) @class.outer
(interface_declaration body: (_)? @class.inner) @class.outer
(enum_declaration body: (_)? @class.inner) @class.outer
(record_declaration body: (_)? @class.inner) @class.outer
(annotation_type_declaration body: (_)? @class.inner) @class.outer
