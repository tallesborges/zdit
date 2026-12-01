; JavaScript, TypeScript, and TSX functions for vif / vaf (syntax/select.odin; the three
; grammars name these nodes alike): @function.outer is the function, @function.inner its
; body (select.odin drops its braces). Arrow functions and methods count; an exported
; function is the function with its `export`.
(function_declaration body: (_)? @function.inner) @function.outer
(generator_function_declaration body: (_)? @function.inner) @function.outer
(function_expression body: (_)? @function.inner) @function.outer
(generator_function body: (_)? @function.inner) @function.outer
(arrow_function body: (_)? @function.inner) @function.outer
(method_definition body: (_)? @function.inner) @function.outer
(export_statement (function_declaration body: (_)? @function.inner)) @function.outer
(export_statement (generator_function_declaration body: (_)? @function.inner)) @function.outer
