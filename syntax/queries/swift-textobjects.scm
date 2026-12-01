; Swift functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Initializers and closures count. Classes: classes, structs, enums, extensions,
; actors (one node type in this grammar), and protocols.
(function_declaration body: (_)? @function.inner) @function.outer
(init_declaration body: (_)? @function.inner) @function.outer
(deinit_declaration body: (_)? @function.inner) @function.outer
(lambda_literal (statements)? @function.inner) @function.outer
(class_declaration body: (_)? @class.inner) @class.outer
(protocol_declaration body: (_)? @class.inner) @class.outer
