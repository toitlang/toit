// Copyright (C) 2026 Toit contributors.

// Messages at the sandbox's message size quota (the encoding and the
// out-of-line data; the message's header and table of blocks are not
// counted): the largest byte array that is sent is found by bisection,
// then the sizes around it are sent, as one out-of-line block and split
// into eight blocks; many inline strings of the inline limit.

send_ pid/int type/int msg -> bool: #primitive.core.process_send
sys_ -> int: #primitive.core.process_system_id
try_ name/string [fn]:
  e := catch: fn.call
  print "attack $name: $(e ? "threw $e" : "no-throw")"

fits size/int -> bool:
  e := catch: send_ sys_ 100 (ByteArray size)
  return e == null

main:
  low := 1
  high := 4_000_000
  while low + 1 < high:
    mid := (low + high) / 2
    if fits mid: low = mid else: high = mid
  results := []
  for size := low - 2; size <= low + 2; size++:
    e := catch: send_ sys_ 100 (ByteArray size)
    results.add "$size:$(e ? e : "ok")"
  print "attack size-edge: largest $low: $(results.join " ")"
  part := low / 8
  try_ "size-edge-8-blocks": send_ sys_ 100 (List 8: ByteArray part - 8)
  try_ "size-edge-8-blocks-over": send_ sys_ 100 (List 8: ByteArray part + 8)
  try_ "size-edge-strings": send_ sys_ 100 (List 63: "y" * 127)
  print "E-DONE"
