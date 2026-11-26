; Appended to the C and C++ queries (precedence last: these win). Namespace names get
; the namespace color (upstream: only names that start with a capital, as types);
; calls through nested scopes (a::b::f()) and destructors are functions; C has no
; patterns for escapes and booleans.
(namespace_identifier) @namespace
(namespace_definition name: (nested_namespace_specifier (namespace_identifier) @namespace))
(call_expression function: (qualified_identifier name: (qualified_identifier name: (identifier) @function)))
(call_expression function: (qualified_identifier name: (qualified_identifier name: (qualified_identifier name: (identifier) @function))))
(destructor_name (identifier) @function)
(escape_sequence) @string.escape
[(true) (false)] @constant.builtin
