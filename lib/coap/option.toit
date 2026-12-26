// Copyright (C) 2019 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

OPTION-OBSERVE ::= 6
OPTION-URI-PATH ::= 11
OPTION-BLOCK-2 ::= 23
OPTION-SIZE-2 ::= 28

class Option:
  number/int ::= ?
  value/ByteArray ::= ?

  constructor.bytes .number .value:

  constructor.string .number str/string:
    value = str.to-byte-array

  /**
  Constructs an option with the unsigned integer $u.

  The value is encoded with as few bytes as possible, as RFC 7252 recommends.
  */
  constructor.uint .number u/int:
    if u < 0: throw "OUT_OF_RANGE"
    size := (64 - u.count-leading-zeros + 7) / 8
    value = ByteArray size: (u >> (8 * (size - 1 - it))) & 0xff

  as-string: return value.to-string

  as-uint:
    n := 0
    value.do: n = (n << 8) | it
    return n
