; Rust functions and classes for vif / vaf and vic / vac (syntax/select.odin):
; @function.outer is the function, @function.inner its body (select.odin drops its
; braces); @class.* the same for classes.
; Closures count. Classes: structs, enums, unions, traits, impls, and modules.
(function_item body: (_)? @function.inner) @function.outer
(closure_expression body: (_)? @function.inner) @function.outer
(struct_item body: (_)? @class.inner) @class.outer
(enum_item body: (_)? @class.inner) @class.outer
(union_item body: (_)? @class.inner) @class.outer
(trait_item body: (_)? @class.inner) @class.outer
(impl_item body: (_)? @class.inner) @class.outer
(mod_item body: (_)? @class.inner) @class.outer
