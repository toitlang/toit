// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests that arguments are evaluated from left to right, even if a later
// argument changes a variable that is used as an earlier argument.

foo a b=null --x=null --y=null: return [a, b, x, y]

run a --x=null [block]: return [a, x, block.call]

class A:
  field := 0
  foo a --x=null: return [field, a, x]

counter := 1
next-counter: return ++counter

class Super:
  a ::= ?
  b ::= ?
  c ::= ?
  constructor .a .b --.c=null:

mixin Mixin:
  constructor:

class Sub extends Super with Mixin:
  constructor x:
    super x x++ --c=x

  constructor.lambda x:
    increment := :: x += 10
    super x increment.call

main:
  test-static
  test-virtual
  test-slice
  test-block
  test-global
  test-super

test-static:
  x := 1
  expect-equals [1, null, 1, null] (foo x --x=x++)
  expect-equals [2, 3, 2, null] (foo x --x=x++ x)
  expect-equals [4, 4, 3, null] (foo --x=x++ x x)
  expect-equals [4, null, 4, 5] (foo --x=x++ --y=x x - 1)

test-virtual:
  a := A
  old := a
  a.field = 1
  change := ::
    a = A
    5
  // The receiver is evaluated first.
  expect-equals [1, 2, 5] (a.foo 2 --x=change.call)
  expect-not-identical old a

test-slice:
  list := [0, 1, 2, 3, 4]
  position := 1
  advance := :: position += 2
  expect-equals [1, 2] list[position..advance.call]
  expect-equals 3 position

test-block:
  x := 1
  expect-equals [1, 1, 2] (run x --x=x++: x)

test-global:
  expect-equals [1, null, 2, null] (foo counter --x=next-counter)

test-super:
  sub := Sub 1
  expect-equals 1 sub.a
  expect-equals 1 sub.b
  expect-equals 2 sub.c

  sub = Sub.lambda 1
  expect-equals 1 sub.a
  expect-equals 11 sub.b
