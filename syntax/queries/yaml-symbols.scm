; YAML keys for g s (the symbols of this file): every key of a block mapping, nested keys under their
; parents. A key whose value is a block mapping or a block list is a section (mod, and
; it folds); other keys are values (var). Flow mappings ({a: 1}) are left out.
(block_mapping_pair
  key: (_) @name
  value: (block_node [(block_mapping) (block_sequence)])) @definition.module
(block_mapping_pair
  key: (_) @name
  value: (block_node [(block_scalar) (anchor) (tag)])) @definition.variable
(block_mapping_pair
  key: (_) @name
  value: (flow_node)) @definition.variable
(block_mapping_pair
  key: (_) @name
  !value) @definition.variable
