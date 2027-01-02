// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the methods that $Deque inherits from $List by running random operations
  on both.
*/

import expect show *

main:
  test-remove
  test-replace-beyond-end
  20.repeat: test-random

test-remove:
  deque := Deque.from [1, 3, 2, 3, 4]
  deque.remove --all 3
  expect-equals [1, 2, 4] deque
  expect-equals 3 deque.size

  deque = Deque.from [1, 3, 2, 3, 4]
  deque.remove --last 3
  expect-equals [1, 3, 2, 4] deque

  deque = Deque.from [1, 3, 2, 3, 4]
  expect-identical deque (deque.filter --in-place: it < 3)
  expect-equals [1, 2] deque

  // There is still room for new elements.
  deque.reserve 10
  deque.remove --all 1
  deque.add 5
  deque.add-first 6
  expect-equals [6, 2, 5] deque

test-replace-beyond-end:
  source := []
  3.repeat: source.add it  // The backing array has room for more elements.
  target := List 5: 7
  expect-throw "OUT_OF_BOUNDS": target.replace 0 source 0 4
  expect-equals [7, 7, 7, 7, 7] target
  target.replace 0 source 0 3
  expect-equals [0, 1, 2, 7, 7] target

test-random:
  list := []
  deque := Deque
  500.repeat:
    value := random 10
    index := random (list.size + 1)
    operation := random 14
    if operation <= 3:
      list.add value
      deque.add value
    else if operation <= 5:
      list.insert --at=0 value
      deque.add-first value
    else if operation == 6:
      list.insert --at=index value
      deque.insert --at=index value
    else if operation == 7:
      list.remove value
      deque.remove value
    else if operation == 8:
      list.remove --last value
      deque.remove --last value
    else if operation == 9 and value < 3:
      list.remove --all value
      deque.remove --all value
    else if operation == 10 and value < 2:
      list.filter --in-place: it % 3 != value
      deque.filter --in-place: it % 3 != value
    else if operation == 11:
      deque.reserve value
    else if index < list.size:
      if operation == 12:
        expect-equals (list.remove --at=index) (deque.remove --at=index)
      else if index == 0:
        list.remove --at=0
        deque.remove-first
      else:
        expect-equals list.remove-last deque.remove-last
    expect-equals list.size deque.size
    expect-equals list deque
