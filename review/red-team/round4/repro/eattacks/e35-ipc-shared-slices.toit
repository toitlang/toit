// Copyright (C) 2026 Toit contributors.

// A small object graph with a huge encoding (a shared list is encoded once
// per reference): the size pass stops at the quota; shared blocks beyond
// the table's limit. Slices of strings and byte arrays above the inline
// limit (128): copied into blocks; empty slices.

send_ pid/int type/int msg -> bool: #primitive.core.process_send
sys_ -> int: #primitive.core.process_system_id
try_ name/string [fn]:
  e := catch: fn.call
  print "attack $name: $(e ? "threw $e" : "no-throw")"

main:
  x/any := List 100: it
  6.repeat: x = [x, x, x, x]
  try_ "shared-dag": send_ sys_ 100 x
  y := List 4: (ByteArray 400)
  try_ "shared-blocks": send_ sys_ 100 [y, y, y]
  s := "abcdefghij" * 50
  try_ "string-slices": send_ sys_ 100 [s[1..400], s[0..129], s[3..131]]
  ba := ByteArray 5000: it & 0xff
  try_ "bytes-slices": send_ sys_ 100 [ba[1..300], ba[0..129], ba[4000..5000]]
  try_ "empty-slices": send_ sys_ 100 [s[5..5], ba[7..7]]
  print "E-DONE"
