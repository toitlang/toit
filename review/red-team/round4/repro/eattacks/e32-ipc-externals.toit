// Copyright (C) 2026 Toit contributors.

// The message format of branch ipc/prove-assumptions: every out-of-line
// string or byte array is a block of the message's table (at most 8). Eight
// copied strings fit, a ninth is refused (TOO_MANY_EXTERNALS). A large
// (external) byte array twice in one message: the first reference is
// transferred (the array is neutered by the send), the others are copied,
// so no block is in the table twice.

send_ pid/int type/int msg -> bool: #primitive.core.process_send
sys_ -> int: #primitive.core.process_system_id
try_ name/string [fn]:
  e := catch: fn.call
  print "attack $name: $(e ? "threw $e" : "no-throw")"

main:
  big := "x" * 200
  try_ "externals-8": send_ sys_ 100 (List 8: "$big$it")
  try_ "externals-9": send_ sys_ 100 (List 9: "$big$it")
  try_ "externals-8-bytes": send_ sys_ 100 (List 8: ByteArray 300: it)
  [20_000, 30_000, 60_000].do: | size |
    ba := ByteArray size: it & 0xff
    try_ "transfer-twice-$size": send_ sys_ 100 [ba, ba, [ba]]
    print "attack transfer-twice-$(size)-after: size $ba.size"
    try_ "neutered-again-$size": send_ sys_ 100 [ba]
  print "E-DONE"
