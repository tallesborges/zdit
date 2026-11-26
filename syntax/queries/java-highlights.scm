; Appended to the upstream Java query (precedence last: these win). Upstream has no
; operator patterns, colors the @ of an annotation as an operator, and leaves record
; names plain.
(annotation "@" @attribute)
(marker_annotation "@" @attribute)
(record_declaration name: (identifier) @type)
(binary_expression operator: _ @operator)
(assignment_expression operator: _ @operator)
(unary_expression operator: _ @operator)
(update_expression ["++" "--"] @operator)
(variable_declarator "=" @operator)
(ternary_expression ["?" ":"] @operator)
(lambda_expression "->" @operator)
(method_reference "::" @operator)
