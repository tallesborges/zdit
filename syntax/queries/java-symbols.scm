; Java symbols for Cmd-R: classes, records, interfaces, annotation types, enums,
; methods, and constructors. Methods capture their parameters as @signature (type
; parameters and the result come before the name in Java). Fields are not listed.
(class_declaration name: (identifier) @name) @definition.class
(record_declaration name: (identifier) @name parameters: (_) @signature) @definition.class
(interface_declaration name: (identifier) @name) @definition.interface
(annotation_type_declaration name: (identifier) @name) @definition.interface
(enum_declaration name: (identifier) @name) @definition.enum
(method_declaration name: (identifier) @name parameters: (_) @signature) @definition.method
(constructor_declaration name: (identifier) @name parameters: (_) @signature) @definition.method
