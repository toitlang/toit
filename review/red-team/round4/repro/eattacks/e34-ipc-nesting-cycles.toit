// Copyright (C) 2026 Toit contributors.

// The encoder's nesting limit (8) exactly, for lists and maps (7 nested
// lists hold their smi at depth 8: sent; 8 are refused); a map that
// contains itself; a cycle through a list and a map.

send_ pid/int type/int msg -> bool: #primitive.core.process_send
sys_ -> int: #primitive.core.process_system_id
try_ name/string [fn]:
  e := catch: fn.call
  print "attack $name: $(e ? "threw $e" : "no-throw")"

nest depth/int -> any:
  x/any := 0
  depth.repeat: x = [x]
  return x

nest-map depth/int -> any:
  x/any := 0
  depth.repeat: x = {"k": x}
  return x

main:
  try_ "nesting-7": send_ sys_ 100 (nest 7)
  try_ "nesting-8": send_ sys_ 100 (nest 8)
  try_ "nesting-9": send_ sys_ 100 (nest 9)
  try_ "map-nesting-8": send_ sys_ 100 (nest-map 8)
  try_ "map-nesting-9": send_ sys_ 100 (nest-map 9)
  m := {:}
  m["self"] = m
  try_ "cyclic-map": send_ sys_ 100 m
  l := [null]
  n := {"l": l}
  l[0] = n
  try_ "cyclic-list-map": send_ sys_ 100 l
  print "E-DONE"
