; Appended to the upstream TOML query (precedence last: these win). Upstream colors
; every bare key as a type; keys of key = value pairs are properties here, so table
; headers ([package], [[bin]]) stay types.
(pair (bare_key) @property)
(pair (quoted_key) @property)
(pair (dotted_key (bare_key) @property))
(pair (dotted_key (quoted_key) @property))
