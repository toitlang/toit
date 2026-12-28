// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Uses the elements of byte arrays and arrays that are too big for one object.
// Native code has fast paths for them in loops.

// Arrays with more elements than this consist of several parts.
ARRAYLET-SIZE ::= 500

main:
  test-byte-arrays
  test-byte-array-errors
  test-arrays
  test-array-errors
  test-array-of-new-objects
  test-maps

test-byte-arrays:
  // The bigger ones are in external memory.
  [1, 100, 1000, 5000, 70_000].do: | size/int |
    bytes := ByteArray size
    size.repeat: expect-equals 0 bytes[it]
    // Only the low 8 bits are stored, and they are the result.
    result := null
    size.repeat:
      result = bytes[it] = it * 7
      expect-equals ((it * 7) & 0xff) result
    size.repeat: expect-equals ((it * 7) & 0xff) bytes[it]
    size.repeat: bytes[it] = -it
    size.repeat: expect-equals (-it & 0xff) bytes[it]
    expect-equals 0 bytes[0]
    expect-equals ((1 - size) & 0xff) bytes[size - 1]

test-byte-array-errors:
  [1, 1000, 70_000].do: | size/int |
    bytes := ByteArray size
    [-1, size, size + 1, -size, int.MAX, int.MIN, 1 << 32].do: | index/int |
      3.repeat:
        expect-invalid-index: bytes[index]
        expect-invalid-index: bytes[index] = 1
    3.repeat:
      expect-throw "AS_CHECK_FAILED": bytes[0] = (confuse "x")
      expect-throw "AS_CHECK_FAILED": bytes[0] = (confuse null)
      expect-equals 0 bytes[0]

SIZES ::= [
  1,
  ARRAYLET-SIZE - 1,
  ARRAYLET-SIZE,
  ARRAYLET-SIZE + 1,
  ARRAYLET-SIZE * 2,
  ARRAYLET-SIZE * 2 + 1,
  // These have parts that consist of several parts.
  ARRAYLET-SIZE * ARRAYLET-SIZE,
  ARRAYLET-SIZE * ARRAYLET-SIZE + 1,
]

test-arrays:
  SIZES.do: | size/int |
    array := Array_ size
    size.repeat: expect-null array[it]
    result := null
    size.repeat:
      result = array[it] = it
      expect-equals it result
    size.repeat: expect-equals it array[it]
    list := List size
    size.repeat: list[it] = it
    size.repeat: expect-equals it list[it]

test-array-errors:
  SIZES.do: | size/int |
    array := Array_ size 0
    [-1, size, size + 1, -size, int.MAX, int.MIN, 1 << 32].do: | index/int |
      3.repeat:
        expect-invalid-index: array[index]
        expect-invalid-index: array[index] = 1

class Box:
  value/int
  constructor .value:

// The garbage collector has to find new objects that are only in old arrays.
test-array-of-new-objects:
  size := ARRAYLET-SIZE * 5 + 3
  array := Array_ size
  20.repeat: | round/int |
    size.repeat: array[it] = Box it + round
    // Garbage, so that the boxes move.
    1000.repeat: ByteArray 100
    size.repeat: expect-equals (it + round) array[it].value

test-maps:
  // Big maps and sets have an array as their index.
  map := {:}
  set := {}
  20_000.repeat:
    map[it * 3] = it
    set.add it * 3
  20_000.repeat:
    expect-equals it map[it * 3]
    expect (set.contains it * 3)
    expect-not (set.contains it * 3 + 1)
  10_000.repeat: map.remove it * 6
  20_000.repeat: expect-equals (it % 2 == 0 ? null : it) (map.get it * 3)

// Indexes that aren't small integers have a different exception for some
// receivers.
expect-invalid-index [block]:
  exception := catch block
  expect (exception == "OUT_OF_BOUNDS" or exception == "OUT_OF_RANGE")

confuse x -> any: return x
