// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that a mixin can be applied by a class and by its superclass.

The object then has two copies of the fields of the mixin. The code of the mixin must
  use the right one, also when it accesses the fields directly.
*/

mixin Counter:
  count := 13
  constructor:
    // The super call is inserted before this statement.
    2.repeat: count = count + (id 1)
  id x: return x

class CounterA extends Object with Counter:
class CounterB extends CounterA with Counter:
class CounterC extends CounterB:
  count: return super
class CounterD extends CounterC with Counter:

test-constructor:
  expect-equals 15 (CounterA).count
  expect-equals 15 (CounterB).count
  expect-equals 15 (CounterC).count
  expect-equals 15 (CounterD).count

mixin Lambdas:
  value := 1
  get/Lambda? := null
  set/Lambda? := null
  constructor:
    get = :: value
    set = :: value = it

class LambdasA extends Object with Lambdas:
class LambdasB extends LambdasA with Lambdas:

test-lambdas:
  a := LambdasA
  expect-equals 1 a.get.call
  a.set.call 2
  expect-equals 2 a.get.call
  expect-equals 2 a.value

  b := LambdasB
  b.set.call 3
  expect-equals 3 b.get.call
  expect-equals 3 b.value

mixin Captured:
  next/Lambda? := null
  constructor:
    // The variable is stored in a box, which has a field, too.
    local := 0
    next = :: local++
    super

class CapturedA extends Object with Captured:
class CapturedB extends CapturedA with Captured:

test-captured:
  [CapturedA, CapturedB].do: | object |
    expect-equals 0 object.next.call
    expect-equals 1 object.next.call

mixin Field:
  field/int := 1

class FieldA extends Object with Field:
  // Another shape than the accessors, so a subclass doesn't hide it.
  field x y: return super
class FieldB extends FieldA with Field:
  field: return super
  field= x: super = x is int ? x + 100 : x

test-super:
  a := FieldA
  a.field = 5
  expect-equals 5 (a.field 0 0)

  b := FieldB
  b.field = 9
  expect-equals 109 b.field
  // The copy of the superclass still has its old value.
  expect-equals 1 (b.field 0 0)
  // The type of the field is still checked.
  not-an-int/any := "string"
  expect-throw "AS_CHECK_FAILED": b.field = not-an-int

mixin SuperField extends Field:
  field: return super + 1000
  field= x: super = x
  field x: return super

mixin SuperSuperField extends SuperField:
  // Not a field, but the method of the parent needs one.
  field: return super + 10000
  field x: return super x

class SuperA extends Object with SuperSuperField:
  lower x: return field x
class SuperB extends SuperA with SuperSuperField:
class SuperC extends SuperB with SuperSuperField:
  field: return super + 100000
  field x: return super x

test-mixin-super:
  [SuperA, SuperB].do: | object |
    object.field = 5
    expect-equals 11005 object.field
    expect-equals 5 (object.field 0)
  c := SuperC
  c.field = 6
  expect-equals 111006 c.field
  expect-equals 6 (c.field 0)

mixin SuperInConstructor extends Field:
  initial := 0
  constructor:
    super
    initial = super-field + 1
  super-field: return field
  // Blocks, loops and try statements in a method that is copied.
  field:
    result := 0
    for i := 0; i < 3; i++:
      try:
        [1, 2].do: | x |
          if x == 2: continue.do
          result += super
      finally: | is-exception exception |
        if not is-exception: result += 10
    lambda := :: result + super
    return lambda.call

class ConstructorA extends Object with SuperInConstructor:
class ConstructorB extends ConstructorA with SuperInConstructor:

test-copied-code:
  [ConstructorA, ConstructorB].do: | object |
    expect-equals 34 object.field
    expect-equals 35 object.initial
    object.field = 2
    expect-equals 38 object.field

main:
  test-constructor
  test-lambdas
  test-captured
  test-super
  test-mixin-super
  test-copied-code
