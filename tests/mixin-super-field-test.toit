// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that 'super' can access fields that come from a mixin.
*/

mixin Mixin1:
  first := "first"
  value := 42
  typed/int := 1
  final ::= "final"

mixin Mixin2 extends Mixin1:
  second := "second"
  value: return "Mixin2-$super"
  value= x: super = "$(x)-Mixin2"

class A extends Object with Mixin1:
  a := "a"
  value: return "A-$super"
  value= x: super = "$(x)-A"
  typed: return super + 100
  typed= x: super = x
  final: return "A-$super"

class B extends Object with Mixin2:
  b1 := "b1"
  b2 := "b2"
  value: return "B-$super"
  value= x: super = "$(x)-B"

class Base:
  base := "base"
  value: return "Base"
  value= x: unreachable

class C extends Base with Mixin2:
  c := "c"
  // Access the field from a block and a lambda.
  value:
    [1].do: return "C-$super"
    unreachable
  value= x: (:: super = "$(x)-C").call

// The mixin is applied to a superclass.
class D extends A:
  d := "d"
  value: return "D-$super"
class E0 extends Object with Mixin1:
  e0 := "e0"
class E extends E0:
  e := "e"
  value: return "E-$super"
  value= x: super = "$(x)-E"

main:
  // Allocate more than one object, so that a wrong store hits another one.
  objects := List 10:
    [A, B, C, D, E]
  objects.do: | list/List |
    test-a list[0]
    test-b list[1]
    test-c list[2]
    test-d list[3]
    test-e list[4]

test-a a/A:
  expect-equals "A-42" a.value
  a.value = "x"
  expect-equals "A-x-A" a.value
  expect-equals 101 a.typed
  a.typed = 2
  expect-equals 102 a.typed
  not-int/any := "str"
  expect-throw "AS_CHECK_FAILED": a.typed = not-int
  expect-equals 102 a.typed
  expect-equals "A-final" a.final
  expect-equals "first" a.first
  expect-equals "a" a.a

test-b b/B:
  expect-equals "B-Mixin2-42" b.value
  b.value = "x"
  expect-equals "B-Mixin2-x-B-Mixin2" b.value
  expect-equals ["first", "second", "b1", "b2", 1] [b.first, b.second, b.b1, b.b2, b.typed]

test-c c/C:
  expect-equals "C-Mixin2-42" c.value
  c.value = "x"
  expect-equals "C-Mixin2-x-C-Mixin2" c.value
  expect-equals ["base", "first", "second", "c", 1] [c.base, c.first, c.second, c.c, c.typed]

test-d d/D:
  expect-equals "D-A-42" d.value
  d.value = "x"
  expect-equals "D-A-x-A" d.value
  expect-equals ["first", "a", "d"] [d.first, d.a, d.d]

test-e e/E:
  expect-equals "E-42" e.value
  e.value = "x"
  expect-equals "E-x-E" e.value
  expect-equals ["first", "e0", "e", 1] [e.first, e.e0, e.e, e.typed]
