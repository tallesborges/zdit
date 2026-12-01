; Go functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Function literals count. Classes: type declarations (the body of a struct or an
; interface; other types have none).
(function_declaration body: (_)? @function.inner) @function.outer
(method_declaration body: (_)? @function.inner) @function.outer
(func_literal body: (_)? @function.inner) @function.outer
(type_declaration (type_spec type: (struct_type (field_declaration_list) @class.inner))) @class.outer
(type_declaration (type_spec type: (interface_type) @class.inner)) @class.outer
(type_declaration) @class.outer
