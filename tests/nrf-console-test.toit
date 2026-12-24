// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io

import ..tools.firmware.host-serial show read-console-line

main:
  test ["first", "", "second"] "first\r\n\nsecond\n".to-byte-array
  test ["first", "rest"] "first\nrest".to-byte-array
  test [] #[]
  test ["æøå"] "æøå\n".to-byte-array

  // Garbage from a reset in the middle of the output.
  test ["\u{fffd}", "Toit"] (#[0xff, '\n'] + "Toit\n".to-byte-array)
  test ["cut \u{fffd}", "Toit"] ("cut ".to-byte-array + #[0xc3, '\n'] + "Toit\n".to-byte-array)
  test ["\u{fffd}"] #[0x80]

test expected/List bytes/ByteArray:
  // Deliver the data at once, and byte by byte.
  [bytes.size, 1].do: | chunk-size/int |
    reader := TestReader bytes (max 1 chunk-size)
    lines := []
    while line := read-console-line reader: lines.add line
    expect-list-equals expected lines

class TestReader extends io.Reader:
  data_/ByteArray := ?
  chunk-size_/int

  constructor .data_ .chunk-size_:

  read_ -> ByteArray?:
    if data_.is-empty: return null
    n := min chunk-size_ data_.size
    result := data_[..n]
    data_ = data_[n..]
    return result
