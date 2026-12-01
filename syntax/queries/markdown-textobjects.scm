; Markdown sections for vic / vac (syntax/select.odin), as Zed does: @class.outer is a
; section with its heading, @class.inner what follows the heading (its subsections too).
(section (atx_heading) (_)+ @class.inner) @class.outer
(section (setext_heading) (_)+ @class.inner) @class.outer
(section) @class.outer
