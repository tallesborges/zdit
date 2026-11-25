; Markdown headings for Cmd-R (@definition.h1-h6; setext1/setext2 for underlined ones).
(atx_heading (atx_h1_marker) heading_content: (_) @name) @definition.h1
(atx_heading (atx_h2_marker) heading_content: (_) @name) @definition.h2
(atx_heading (atx_h3_marker) heading_content: (_) @name) @definition.h3
(atx_heading (atx_h4_marker) heading_content: (_) @name) @definition.h4
(atx_heading (atx_h5_marker) heading_content: (_) @name) @definition.h5
(atx_heading (atx_h6_marker) heading_content: (_) @name) @definition.h6
(setext_heading heading_content: (_) @name (setext_h1_underline)) @definition.setext1
(setext_heading heading_content: (_) @name (setext_h2_underline)) @definition.setext2
