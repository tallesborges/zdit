; Appended to the upstream CSS query (precedence last: these win). Upstream gives class
; and id selectors the property color; here selectors are types, so `.card { color: x }`
; shows the selector apart from the property. Custom properties (--gap) and their uses
; are constants.
(class_selector (class_name) @type)
(id_selector (id_name) @type)
((property_name) @constant (#match? @constant "^--"))
((plain_value) @constant (#match? @constant "^--"))
