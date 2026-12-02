; Make for vif / vaf (syntax/select.odin): a rule is a function, its recipe the inside;
; a define block too, its text the inside.
(rule (recipe) @function.inner) @function.outer
(rule) @function.outer
(define_directive value: (_) @function.inner) @function.outer
