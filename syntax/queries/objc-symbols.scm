; Objective-C symbols for Cmd-R: @interface (class), @implementation and categories
; (impl), @protocol (interface), methods, and C functions. A method's name is the first
; part of its selector (initWithX in initWithX:y:); the parameters, with the rest of
; the selector, are its @signature (":(double)x y:(double)y"). Properties are not
; listed.
(class_interface . (identifier) @name !category) @definition.class
(class_interface . (identifier) @name category: (_)) @definition.impl
(class_implementation . (identifier) @name) @definition.impl
(protocol_declaration . (identifier) @name) @definition.interface
(method_declaration
  (method_type)? . (identifier) @name
  . ((method_parameter) @signature . ([(identifier) (method_parameter)] @signature)*)?) @definition.method
(method_definition
  (method_type)? . (identifier) @name
  . ((method_parameter) @signature . ([(identifier) (method_parameter)] @signature)*)?) @definition.method
(function_definition
  declarator: (function_declarator declarator: (identifier) @name parameters: (_) @signature)) @definition.function
(function_definition
  declarator: (pointer_declarator declarator: (function_declarator declarator: (identifier) @name parameters: (_) @signature))) @definition.function
