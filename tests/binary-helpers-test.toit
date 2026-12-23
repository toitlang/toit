// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import binary
import expect show *
import io
import reader show BufferedReader Reader

main:
  test-constants
  test-swap
  test-read-line

test-constants:
  expect-equals int.MIN-24 binary.INT24-MIN
  expect-equals int.MAX-24 binary.INT24-MAX
  expect-equals int.MAX-U24 binary.UINT24-MAX

test-swap:
  [0, 2, 8, 10, 510, 512, 514, 1030].do: | size/int |
    check-swap size 2: io.ByteOrder.swap-16 it
  [0, 4, 8, 12, 508, 512, 516, 1028].do: | size/int |
    check-swap size 4: io.ByteOrder.swap-32 it

  // Must not change the bytes that don't form a complete integer.
  [1, 7, 9, 513].do: | size/int |
    check-bad-size size: io.ByteOrder.swap-16 it
  [1, 2, 3, 6, 11, 514].do: | size/int |
    check-bad-size size: io.ByteOrder.swap-32 it

check-swap size/int width/int [swap]:
  bytes := ByteArray size: it * 7
  swap.call bytes
  size.repeat:
    original := (round-down it width) + width - 1 - it % width
    expect-equals ((original * 7) & 0xff) bytes[it]

check-bad-size size/int [swap]:
  bytes := ByteArray size: it
  expect-throw "INVALID_ARGUMENT": swap.call bytes
  expect-equals (ByteArray size: it) bytes

class TestReader implements Reader:
  chunks_/Deque
  constructor chunks/List:
    chunks_ = Deque.from chunks
  read -> ByteArray?:
    if chunks_.is-empty: return null
    return chunks_.remove-first.to-byte-array

test-read-line:
  chunks := ["ab\nc", "d\r", "\n\ne"]
  buffered := BufferedReader (TestReader chunks)
  ["ab\n", "cd\r\n", "\n", "e", null].do:
    expect-equals it (buffered.read-line true)
  buffered = BufferedReader (TestReader chunks)
  ["ab", "cd", "", "e", null].do:
    expect-equals it buffered.read-line
