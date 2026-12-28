// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests the allocation of instances. Native code does it without going to the
// runtime, unless new space is full.

import expect show *

class Empty:

class Node:
  value/int
  next/Node?
  unset := null

  constructor .value .next:

class Large:
  f0 := null
  f1 := null
  f2 := null
  f3 := null
  f4 := null
  f5 := null
  f6 := null
  f7 := null
  f8 := null
  f9 := null
  f10 := null
  f11 := null
  f12 := null
  f13 := null
  f14 := null
  f15 := null
  f16 := null
  f17 := null

  constructor .f0 .f17:

  check i/int:
    expect-equals i f0
    [f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12, f13, f14, f15, f16].do: expect-null it
    expect-equals "$i" f17

class Closeable:
  is-finalized := false

main:
  test-empty
  test-stack
  test-lists
  test-large
  test-tree
  test-finalizers

test-empty:
  previous := Empty
  1000.repeat:
    current := Empty
    expect-not (identical previous current)
    previous = current

// The values around the new objects must stay as they are.
test-stack:
  for i := 0; i < 1000; i++:
    a := i + 1
    list := [a, Node i null, a + 1, Node a (Node i null), a + 2]
    expect-equals a list[0]
    expect-equals i list[1].value
    expect-equals (a + 1) list[2]
    expect-equals a list[3].value
    expect-equals i list[3].next.value
    expect-null list[3].next.next
    expect-null list[3].unset
    expect-equals (a + 2) list[4]

// Long lists stay alive while new space fills up, so they are moved.
test-lists:
  10.repeat:
    head/Node? := null
    20_000.repeat: | i/int | head = Node i head
    count := 0
    for node := head; node; node = node.next:
      count++
      expect-equals (20_000 - count) node.value
      expect-null node.unset
    expect-equals 20_000 count

test-large:
  all := List 100
  10_000.repeat: | i/int |
    all[i % 100] = Large i "$i"
  100.repeat: all[it].check 9900 + it

build depth/int -> Node:
  if depth == 0: return Node 1 null
  result := Node depth (build depth - 1)
  result.unset = build depth - 1
  return result

count node/Node? -> int:
  if not node: return 0
  return 1 + (count node.next) + (count node.unset)

test-tree:
  20.repeat: expect-equals 8191 (count (build 12))

// Objects with finalizers have a bit in their header.
test-finalizers:
  100.repeat:
    object := Closeable
    add-finalizer object:: object
    expect-not object.is-finalized
    remove-finalizer object
