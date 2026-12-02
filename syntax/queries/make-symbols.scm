; Make for g s (the symbols of this file): each target of a rule (not the special .PHONY-style ones), the
; variables, and define blocks. A rule spans its recipe, so it folds.
((rule (targets (word) @name)) @definition.function
  (#not-match? @name "^\\."))
(variable_assignment name: (word) @name) @definition.variable
(define_directive name: (word) @name) @definition.macro
