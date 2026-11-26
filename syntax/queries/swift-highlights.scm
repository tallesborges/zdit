; Appended to the upstream Swift query (precedence last: these win). `init` is a keyword
; here (upstream marks it @constructor, which zdit colors as a type), `actor` is a
; keyword like `class`, and the `_` pattern stays plain.
(init_declaration "init" @keyword)
(class_declaration declaration_kind: "actor" @keyword)
(wildcard_pattern) @none
