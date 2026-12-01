; TypeScript and TSX functions and classes for vif / vaf and vic / vac
; (syntax/select.odin; both grammars name these nodes alike): the JavaScript patterns
; (javascript-textobjects.scm), then interfaces, enums, abstract classes, and type
; aliases as classes. @*.inner is the body (select.odin drops its braces).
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
(abstract_class_declaration body: (_)? @class.inner) @class.outer
(interface_declaration body: (_)? @class.inner) @class.outer
(enum_declaration body: (_)? @class.inner) @class.outer
(type_alias_declaration value: (object_type) @class.inner) @class.outer
(type_alias_declaration) @class.outer
(export_statement (abstract_class_declaration body: (_)? @class.inner)) @class.outer
(export_statement (interface_declaration body: (_)? @class.inner)) @class.outer
(export_statement (enum_declaration body: (_)? @class.inner)) @class.outer
