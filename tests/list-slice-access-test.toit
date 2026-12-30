// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

main:
  test-elements
  test-errors
  test-slice-of-slice
  test-changed-size
  test-other-lists
  test-new-objects

test-elements:
  // Lists with more than 500 elements consist of several parts.
  [1, 10, 499, 500, 501, 1003].do: | size/int |
    list := List size + 5: it
    slice := list[2..size + 2]
    expect-equals size slice.size
    size.repeat: expect-equals it + 2 slice[it]
    result := null
    size.repeat:
      result = slice[it] = -it
      expect-equals -it result
    size.repeat: expect-equals -it list[it + 2]
    // The elements around the slice didn't change.
    expect-equals 0 list[0]
    expect-equals 1 list[1]
    3.repeat: expect-equals (size + 2 + it) list[size + 2 + it]
    sum := 0
    slice.do: sum += it
    expect-equals -(size * (size - 1) / 2) sum

test-errors:
  [10, 1000].do: | size/int |
    list := List size: it
    slice := list[2..size - 2]
    [-1, -2, -3, slice.size, slice.size + 1, slice.size + 2, size, int.MAX, int.MIN, 1 << 40].do: | index/int |
      expect-throw "OUT_OF_BOUNDS": slice[index]
      expect-throw "OUT_OF_BOUNDS": slice[index] = 0
    empty := list[3..3]
    expect-equals 0 empty.size
    expect empty.is-empty
    expect-throw "OUT_OF_BOUNDS": empty[0]
    expect-throw "OUT_OF_BOUNDS": empty[0] = 0
    size.repeat: expect-equals it list[it]

test-slice-of-slice:
  list := List 1000: it
  slice := list[100..900][100..700][1..]
  expect-equals 599 slice.size
  slice.size.repeat: expect-equals it + 201 slice[it]
  slice[0] = "first"
  expect-equals "first" list[201]
  expect-throw "OUT_OF_BOUNDS": slice[599]

// The slice doesn't know if the underlying list changes its size.
test-changed-size:
  [10, 1000].do: | size/int |
    list := List size: it
    slice := list[2..]
    list.resize size - 1
    expect-equals size - 2 slice.size
    expect-equals size - 2 slice[size - 4]
    expect-throw "OUT_OF_BOUNDS": slice[size - 3]
    expect-throw "OUT_OF_BOUNDS": slice[size - 3] = 0
    list.resize size * 3
    slice[0] = "still there"
    expect-equals "still there" list[2]
    expect-throw "OUT_OF_BOUNDS": slice[size - 2]

/** A list that isn't implemented by the core library. */
class DoublingList extends List:
  list_/List ::= [1, 2, 3, 4]
  constructor: super.from-subclass
  size -> int: return list_.size
  operator [] index/int: return list_[index] * 2
  operator []= index/int value: return list_[index] = value * 10
  operator [..] --from/int=0 --to/int=size -> List: return ListSlice_ this from to
  copy from/int=0 to/int=size -> List: return list_.copy from to
  resize new-size/int -> none: list_.resize new-size

test-other-lists:
  list := DoublingList
  slice := list[1..3]
  expect-equals 2 slice.size
  expect-equals 4 slice[0]
  expect-equals 6 slice[1]
  slice[0] = 5
  expect-equals 100 slice[0]

class Box:
  value/int
  constructor .value:

// The garbage collector has to find new objects that are only in old lists.
test-new-objects:
  [100, 1200].do: | size/int |
    slice := (List size + 1)[1..]
    20.repeat: | round/int |
      size.repeat: slice[it] = Box it + round
      1000.repeat: ByteArray 100
      size.repeat: expect-equals (it + round) slice[it].value
