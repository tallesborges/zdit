; Swift symbols for Cmd-R: classes, actors, structs, enums, extensions (as impl),
; protocols, type aliases, functions, and init. A function directly in a type is listed
; as a method (see collect_symbols). Functions capture from ( to the return type as
; @signature (the grammar has no parameters field). Properties are not listed.
(class_declaration declaration_kind: ["class" "actor"] name: (type_identifier) @name) @definition.class
(class_declaration declaration_kind: "struct" name: (type_identifier) @name) @definition.struct
(class_declaration declaration_kind: "enum" name: (type_identifier) @name) @definition.enum
(class_declaration declaration_kind: "extension" name: (_) @name) @definition.impl
(protocol_declaration name: (type_identifier) @name) @definition.interface
(typealias_declaration name: (type_identifier) @name) @definition.type
(function_declaration
  name: (simple_identifier) @name
  (type_parameters)? @signature
  "(" @signature
  ")" @signature
  ("->" . (_) @signature)?) @definition.function
(protocol_function_declaration
  name: (simple_identifier) @name
  (type_parameters)? @signature
  "(" @signature
  ")" @signature
  ("->" . (_) @signature)?) @definition.method
(init_declaration
  "init" @name
  "(" @signature
  ")" @signature) @definition.method
