; Appended to the upstream Markdown block query (precedence last: these win). Upstream
; has no patterns for pipe tables; these follow nvim-treesitter. Only the table's own
; pipes are matched: an escaped pipe (\|) is part of a cell, and pipes outside a table
; are plain text. highlight.odin runs the inline grammar on each cell.
(pipe_table_header
  (pipe_table_cell) @markup.heading)

(pipe_table_header
  "|" @punctuation.special)

(pipe_table_row
  "|" @punctuation.special)

(pipe_table_delimiter_row
  "|" @punctuation.special)

(pipe_table_delimiter_cell) @punctuation.special
