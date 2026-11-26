; Python symbols for Cmd-R: classes, and functions (def and async def, decorated or
; not, at any depth). A function directly in a class body is listed as a method (see
; collect_symbols). Functions capture their type parameters, parameters, and return
; type as @signature. Variables are not listed.
(class_definition name: (identifier) @name) @definition.class
(function_definition
  name: (identifier) @name
  type_parameters: (_)? @signature
  parameters: (_) @signature
  return_type: (_)? @signature) @definition.function
