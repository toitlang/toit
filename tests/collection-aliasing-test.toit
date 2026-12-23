// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests operations where a collection is also the argument, or where it shares
  its elements with the argument.
*/

main:
  test-add-all-self
  test-add-all-kinds
  test-remove-all-self
  test-deque-add-all-set
  test-replace-with-own-slice
  test-sort-slice
  test-map-slice

test-add-all-self:
  [0, 1, 5, 100, 2000].do: | size/int |
    list := []
    size.repeat: list.add it
    list.add-all list
    expect-equals 2 * size list.size
    list.size.repeat: expect-equals (it % size) list[it]

  list := [1, 2, 3]
  list.add-all list[1..]
  expect-equals [1, 2, 3, 2, 3] list

  deque := Deque.from [1, 2, 3]
  deque.add-all deque
  deque.reserve 10
  deque.add-all deque
  expect-equals [1, 2, 3, 1, 2, 3, 1, 2, 3, 1, 2, 3] (List.from deque)

test-add-all-kinds:
  [
    [1, 2, 3],
    [0, 1, 2, 3, 4][1..4],
    Deque.from [1, 2, 3],
    {1, 2, 3},
  ].do: | collection/Collection |
    list := [0]
    list.add-all collection
    expect-equals [0, 1, 2, 3] list

test-remove-all-self:
  [0, 1, 3, 10, 1000].do: | size/int |
    set := {}
    size.repeat: set.add it
    set.remove-all set
    expect set.is-empty
    set.add 499
    expect-equals {499} set

test-deque-add-all-set:
  deque := Deque
  deque.add 1
  // Makes the backing store bigger than the used part.
  deque.reserve 10
  deque.add-all {2, 3}
  expect-equals [1, 2, 3] (List.from deque)
  // More elements than there is space for.
  set := {}
  20.repeat: set.add it
  deque.add-all set
  expect-equals 23 deque.size
  expect-equals 19 deque.last

test-replace-with-own-slice:
  // Try all copies within a small deque.
  size := 7
  for from := 0; from < size; from++:
    for to := from; to <= size; to++:
      for index := 0; index <= size - (to - from); index++:
        deque := Deque.from (List size: it)
        deque.replace index deque[from..to]
        size.repeat:
          expected := index <= it < index + (to - from) ? it - index + from : it
          expect-equals expected deque[it]
  deque := Deque.from [1, 2, 3]
  expect-throw "OUT_OF_BOUNDS": deque.replace 0 deque[0..1] 0 2
  expect-equals [1, 2, 3] (List.from deque)

test-sort-slice:
  set-random-seed "sort-slice"
  [3, 10, 60, 700].do: | size/int |
    3.repeat: | round/int |
      deque := Deque
      size.repeat:
        // Also try reversed input, which is a special case when merging.
        deque.add (round == 0 ? size - it : random 1000)
      from := size / 4
      expected := (List.from deque)[from..].sort
      slice := deque[from..]
      slice.sort --in-place
      expect-equals expected (List.from slice)

test-map-slice:
  list := [1, 2, 3, 4]
  slice := list[1..3]
  result := slice.map --in-place: it * 10
  expect-identical slice result
  expect-equals [1, 20, 30, 4] list
  expect-equals [200, 300] (slice.map: it * 10)
  expect-equals [1, 20, 30, 4] list
