; Appended to the upstream Python query (precedence last: these win). Upstream colors
; the attribute of every `a.b` as a property, after its method call pattern, so method
; calls are repeated here. Upstream colors a whole decorator, arguments included, as a
; function; here only the @ and the decorator's name are colored, as attributes (like
; Rust #[...]), also when it is dotted (@app.route) or called (@cache(size=8)). Class
; names in definitions are types, whatever their case.
((identifier) @variable.builtin
 (#any-of? @variable.builtin "self" "cls"))

(call
  function: (attribute attribute: (identifier) @function.method))

(decorator) @none
(decorator "@" @attribute)
(decorator (identifier) @attribute)
(decorator (attribute attribute: (identifier) @attribute))
(decorator (call function: (identifier) @attribute))
(decorator (call function: (attribute attribute: (identifier) @attribute)))

(class_definition name: (identifier) @type)
