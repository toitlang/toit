// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that the compiler uses the types of the methods and fields that are really
  used at runtime.

Members of a mixin override the ones of the superclass, and an abstract
  declaration doesn't hide the implementation of the superclass.
*/

class Small:
  first := 1

class Big:
  first := 1
  second := 2
  get-second: return second

class Base:
  method -> Big: return Big
  with-optional x=0 -> Big: return Big
  number -> int: return 1
  field/Big := Big
  final-field/int ::= 1
  only-base -> int: return 2
  stringify -> string: return "Base"

mixin Mixin1:
  method -> any: return Small
  with-optional x=0 -> any: return Small
  number -> string: return "Mixin1"
  field/any := Small
  final-field := 2

/** Overrides members of another mixin. */
mixin Mixin2 extends Mixin1:
  number -> List: return [1, 2]

abstract mixin AbstractMixin:
  abstract only-base -> any

class A extends Base with Mixin1:
  set-final-field: final-field = 3

class B extends Base with Mixin2:

class C extends Base with Mixin1 Mixin2 AbstractMixin:

abstract class AbstractBase:
  abstract method -> Big

class D extends AbstractBase with Mixin1:

class ConcreteBase:
  method -> any: return Small

abstract class AbstractSub extends ConcreteBase:
  abstract method -> Big

class E extends AbstractSub:

main:
  test-as-checks
  test-static-types

/** Tests that no necessary type check is removed. */
test-as-checks:
  a := A
  a-method := a.method
  expect-throw "AS_CHECK_FAILED":
    big/Big := a-method
    big.get-second

  a-optional := a.with-optional
  expect-throw "AS_CHECK_FAILED":
    big/Big := a-optional
    big.get-second

  a-field := a.field
  expect-throw "AS_CHECK_FAILED":
    big/Big := a-field
    big.get-second

  d := D
  d-method := d.method
  expect-throw "AS_CHECK_FAILED":
    big/Big := d-method
    big.get-second

  e := E
  e-method := e.method
  expect-throw "AS_CHECK_FAILED":
    big/Big := e-method
    big.get-second

  sub/AbstractSub := e
  sub-method := sub.method
  expect-throw "AS_CHECK_FAILED":
    big/Big := sub-method
    big.get-second

/** Tests that the compiler accepts correct programs. */
test-static-types:
  a := A
  expect-equals 6 a.number.size
  a.set-final-field
  expect-equals 3 a.final-field
  a.final-field = 4
  expect-equals 4 a.final-field
  expect-equals "Base" a.stringify

  b := B
  b-number/List := b.number
  expect-equals 2 b-number.last

  c := C
  c-number := c.number
  expect-equals 1 c-number.first
  c-only-base/int := c.only-base
  expect-equals 2 c-only-base
