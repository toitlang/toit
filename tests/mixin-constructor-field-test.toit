// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that the constructor of a mixin can use fields and 'this' in the same
  expression.

If there is no explicit 'super' call, it is inserted before the first expression
  that needs 'this'.
*/

mixin StoreMixin:
  field := 1
  typed/int := 2
  constructor:
    field = method
  method: return 42

mixin CompoundMixin:
  compound := 1
  constructor:
    compound += forty-one
  forty-one: return 41

mixin BlockMixin:
  sum := 0
  count := 0
  sums := []
  constructor:
    3.repeat:
      count++
      sum += it
      add-sum
      sums.add sum
  // Changes the field that is accessed directly by the constructor.
  add-sum: sum += 100

mixin TypedMixin:
  typed/int := 1
  final ::= "final"
  loaded := null
  constructor:
    [1].do:
      typed = (method final)
    loaded = typed
  method x: return x.size

class Base:
  base := "base"

class A extends Base with StoreMixin:
  a := "a"
  // Overriding the setter doesn't affect the constructor of the mixin.
  field= x: unreachable
class B extends Base with StoreMixin CompoundMixin BlockMixin:
  b := "b"
class C extends B with TypedMixin:
  c := "c"

main:
  a := A
  expect-equals ["base", 42, 2, "a"] [a.base, a.field, a.typed, a.a]

  b := B
  expect-equals ["base", 42, 2, "b"] [b.base, b.field, b.typed, b.b]
  expect-equals 42 b.compound
  expect-equals 3 b.count
  expect-equals 303 b.sum
  expect-equals [100, 201, 303] b.sums

  c := C
  expect-equals 42 c.compound
  expect-equals 5 c.typed
  expect-equals 5 c.loaded
  expect-equals "final" c.final
  expect-equals "c" c.c
