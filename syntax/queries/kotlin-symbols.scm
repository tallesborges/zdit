; Kotlin symbols for Cmd-R: classes, interfaces, enum classes, objects (and named
; companion objects), type aliases, functions, and secondary constructors. A function
; directly in a class, interface, or object is listed as a method (see collect_symbols).
; Functions capture their parameters and return type as @signature. Properties are not
; listed. An enum class matches the enum and the class pattern; the enum pattern is
; first, so its match comes first and collect_symbols keeps it.
(class_declaration "enum" (type_identifier) @name) @definition.enum
(class_declaration "class" (type_identifier) @name) @definition.class
(class_declaration "interface" (type_identifier) @name) @definition.interface
(object_declaration (type_identifier) @name) @definition.class
(companion_object (type_identifier) @name) @definition.class
(type_alias (type_identifier) @name) @definition.type
(function_declaration
  (simple_identifier) @name
  (function_value_parameters) @signature
  (":" . (_) @signature)?) @definition.function
(secondary_constructor
  "constructor" @name
  (function_value_parameters) @signature) @definition.method
