// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io

main:
  test-put
  test-resize
  test-swap

test-put:
  buffer := io.Buffer
  buffer.grow-by 8
  buffer.big-endian.put-uint16 --at=2 0x0304
  expect-equals #[0, 0, 3, 4, 0, 0, 0, 0] buffer.bytes
  buffer.big-endian.put-uint24 --at=5 0x010203
  expect-equals #[0, 0, 3, 4, 0, 1, 2, 3] buffer.bytes
  buffer.little-endian.put-uint32 --at=1 0x01020304
  expect-equals #[0, 4, 3, 2, 1, 1, 2, 3] buffer.bytes
  expect-throw "INVALID_ARGUMENT": buffer.big-endian.put-uint16 --at=7 1

test-resize:
  // Buffers that can't grow use all of their space.
  buffer := io.Buffer (ByteArray 10 --initial=9)
  buffer.write #[1, 2, 3, 4, 5, 6]
  buffer.resize 8
  expect-equals #[1, 2, 3, 4, 5, 6, 0, 0] buffer.bytes
  buffer.resize 10
  expect-equals 10 buffer.size
  expect-throw "BUFFER_FULL": buffer.resize 11
  buffer.resize 5
  expect-equals #[1, 2, 3, 4, 5] buffer.bytes
  buffer.resize 0
  expect-equals #[] buffer.bytes
  expect-throw "INVALID_ARGUMENT": buffer.resize -1

  // Old data doesn't reappear.
  buffer = io.Buffer
  buffer.write #[1, 2, 3, 4, 5, 6]
  buffer.clear
  buffer.resize 4
  expect-equals #[0, 0, 0, 0] buffer.bytes
  buffer.resize 1000
  expect-equals (ByteArray 1000) buffer.bytes

test-swap:
  [2, 8, 10, 64, 510, 512, 514, 1500, 4096].do: | size/int |
    data := ByteArray size: it * 7
    expected := ByteArray size: data[it ^ 1]
    swapped := data.copy
    io.ByteOrder.swap-16 swapped
    expect-equals expected swapped
  [4, 8, 12, 64, 508, 512, 516, 1500, 4096].do: | size/int |
    data := ByteArray size: it * 7
    expected := ByteArray size: data[it ^ 3]
    swapped := data.copy
    io.ByteOrder.swap-32 swapped
    expect-equals expected swapped
