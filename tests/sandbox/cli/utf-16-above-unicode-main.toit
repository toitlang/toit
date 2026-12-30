// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Compiled against a copy of the SDK's library whose StringSlice_ does not
// check that its boundaries are character boundaries (run-cut-slice.cmake),
// and run as an untrusted container, like cut-slice-main.toit. The
// concatenations join a cut lead byte F4 with continuation bytes that may
// not follow it in well-formed UTF-8, so the result decodes to a code point
// above U+10FFFF. string_to_utf_16 must write what the C++ primitive
// (Utils::utf_8_to_16) writes: it subtracts 0x10000 and writes the units
// 0xd800 + (c >> 10) and 0xdc00 + (c & 0x3ff), the high one not masked.
// For 0x110000 that is DC00 DC00 (bytes 00 dc 00 dc); the verified core's
// port masked the high unit with 0x3ff and wrote D800 DC00 (00 d8 00 dc).
// The largest code point such a join reaches is 0x13ffff (F4 BF BF BF; F4
// is the largest lead byte of a valid string): DCBF DFFF (the port wrote
// D8BF DFFF).

to-utf-16 s:
  #primitive.core.string-to-utf-16

concat-strings array:
  #primitive.core.concat-strings

main:
  lead := StringSlice_ ("\u{10ffff}" as String_) 0 1  // F4 (of F4 8F BF BF).
  tail := StringSlice_ ("\u{10000}" as String_) 1 4  // 90 80 80 (of F0 90 80 80).
  rest := StringSlice_ ("\u{fffff}" as String_) 1 4  // BF BF BF (of F3 BF BF BF).

  above := lead + tail  // F4 90 80 80: 0x110000.
  print "110000 add: $(hex above.to-byte-array) -> $(hex (to-utf-16 above))"
  parts := Array_ 2 lead
  parts[1] = tail
  joined := concat-strings parts
  print "110000 concat: $(hex joined.to-byte-array) -> $(hex (to-utf-16 joined))"
  top := lead + rest  // F4 BF BF BF: 0x13ffff.
  print "13ffff add: $(hex top.to-byte-array) -> $(hex (to-utf-16 top))"
  // A well-formed code point for comparison.
  print "10ffff: $(hex (to-utf-16 "\u{10ffff}"))"
  print "done"

hex bytes/ByteArray -> string:
  result := ""
  bytes.do: | b |
    if result != "": result += " "
    result += "$(%02x b)"
  return result
