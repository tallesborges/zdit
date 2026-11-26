; Appended to the upstream Kotlin query (precedence last: these win). Upstream colors a
; function name only when it is the first child, so `suspend fun f` and `fun T.f` lose
; it; it colors the whole package line as a namespace, and the whole primary
; constructor as a type. `companion` is a keyword.
(function_declaration (simple_identifier) @function)
(package_header "package" @keyword)
(primary_constructor) @none
(companion_object "companion" @keyword)
