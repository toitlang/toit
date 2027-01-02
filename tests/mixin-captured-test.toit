// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests captured variables in the constructor of a mixin.

mixin Mixin:
  field/int := 1
  lambda/Lambda ::= ?

  constructor:
    x := 1
    increment := :: x++
    increment.call
    field = x
    y := 10
    lambda = :: y += x
    super
    expect-equals 2 field
    z := 100
    decrement := :: z--; field = z
    decrement.call

  constructor-is-done -> bool: return field == 99

class Base:
  value := ?
  constructor .value:

class A extends Base with Mixin:
  constructor value:
    increment := :: value++
    increment.call
    super value

  constructor.named value:
    super value

log := []

mixin DeferMixin:
  counter/int := 0
  lambda/Lambda ::= ?

  constructor:
    x := 1
    defer: log.add "mixin $x"
    x++
    counter = x
    y := 10
    lambda = :: y += x
    defer: x += 100
    super
    x += 1000
    increment := :: counter += x
    increment.call

class B extends Base with DeferMixin:
  constructor value:
    defer: log.add "class $value"
    increment := :: value++
    increment.call
    defer: value += 10
    super value
    increment.call

main:
  b := B 1
  expect-equals 2 b.value
  // The increment runs before the cleanup, but after the update of 'x'.
  expect-equals 1004 b.counter
  expect-list-equals ["mixin 1102", "class 13"] log
  expect-equals 1112 b.lambda.call

  [A 1, A.named 2].do: | a/A |
    expect a.constructor-is-done
    expect-equals 2 a.value
    expect-equals 12 a.lambda.call
    expect-equals 14 a.lambda.call
