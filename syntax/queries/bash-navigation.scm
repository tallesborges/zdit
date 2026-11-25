; Bash names for gd / gr (current file). See syntax/navigation.odin for the captures.
; Functions come from the Cmd-R list (bash-symbols.scm); commands that call them are
; uses. Variables are a separate namespace (.var): an assignment is a declaration,
; $name and ${name} are uses (also inside double quotes). Limits: Bash resolves names
; at run time, so every assignment of a name counts as a declaration; `local` limits a
; variable to its function body. Words in other places (arguments, read targets,
; eval strings) are not names.

(variable_assignment name: (variable_name) @definition.var)
(for_statement variable: (variable_name) @definition.var)
(declaration_command "local" (variable_assignment name: (variable_name) @local.var))
(declaration_command "local" (variable_name) @local.var)

(function_definition) @scope

(command name: (command_name (word) @reference))
(simple_expansion (variable_name) @reference.var)
(expansion (variable_name) @reference.var)
