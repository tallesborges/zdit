; Appended to the upstream Just query (precedence last: these win). Upstream captures
; variable names as @variable, which zdit leaves plain (it is the catch-all for
; identifiers in other languages); here they are constants, as Just variables are.
(assignment left: (identifier) @constant)
(value (identifier) @constant)
(interpolation "{{" @punctuation.special "}}" @punctuation.special)
; An alias names a recipe: `alias b := build`.
(alias left: (identifier) @function right: (identifier) @function)
