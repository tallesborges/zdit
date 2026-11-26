; Appended to the C and Objective-C queries (precedence last: these win). The
; Objective-C query colors every < and > as brackets (for protocol lists), so
; comparisons get the operator color back; @optional and @required are keywords; a
; [x init] message is a method call (upstream: @constructor, a type color here); C has
; no patterns for escapes and booleans.
(binary_expression operator: ["<" ">" "<=" ">=" "<<" ">>"] @operator)
["@optional" "@required"] @keyword
((message_expression method: (identifier) @method.call)
 (#eq? @method.call "init"))
(escape_sequence) @string.escape
[(true) (false)] @constant.builtin
