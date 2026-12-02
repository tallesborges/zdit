; Rule targets are functions, as in the Neovim and Zed Make themes; the special targets
; (.PHONY, .SUFFIXES, ...) keep the upstream color.
((targets (word) @function)
  (#not-match? @function "^\\."))
