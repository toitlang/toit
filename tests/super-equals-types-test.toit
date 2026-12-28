// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests programs for which the type propagation (`-O2`) missed types, and thus removed code
  that was needed.
*/

class A:
  id -> string: return "A"
  value := 1
  foo x: return "A.foo $x $id"
  only-super x: return "A.only-super $x"
class B extends A:
  id -> string: return "B"
  foo x: return (:: super x).call
  only-super x: return (:: super x).call

// In a lambda the type of 'this' isn't known, and there are virtual calls of the
//   same method.
test-super-in-lambda:
  [A, B].do: | x/any |
    expect-equals "A.foo 1 $x.id" (x.foo 1)
  // Only the overriding method is called directly.
  [B, "str"].do: | x/any |
    if x is B: expect-equals "A.only-super 2" (x.only-super 2)
    else: expect-throw "LOOKUP_FAILED": x.only-super 2

class Link:
  value := 1
  link := null
  operator == other: return other != null and value == other.value
class SubLink extends Link:
  operator == other: return super other.link

// A call of 'super' doesn't check for null, contrary to 'x == null'.
test-super-equals:
  a := SubLink
  b := SubLink
  expect-not a == b
  b.link = SubLink
  expect a == b

class NeverEqual:
  operator == other -> bool: return false

// An object is always equal to itself.
test-identical:
  x/any := NeverEqual
  y/any := A
  if x == x: y = B
  expect-equals "B" y.id
  if x == NeverEqual: y = A
  expect-equals "B" y.id
  expect (x == x)
  expect-not (x != x)
  expect-not x == null
  expect-not null == x
  nan/any := float.NAN
  expect-not nan == nan

mixin EqMixin:
  same-as x/any -> bool: return this == x

class MixinEq extends Object with EqMixin:
  operator == other -> bool: return false

test-mixin-equals:
  x := MixinEq
  y/any := A
  if x.same-as x: y = B
  expect-equals "B" y.id
  expect (x.same-as x)
  expect-not (x.same-as MixinEq)
  expect-not (x.same-as null)

test-null-equals:
  values := [null, 1, "x", A]
  values.do: | a |
    values.do: | b |
      expect-equals (identical a b) (a == b)

main:
  test-super-in-lambda
  test-super-equals
  test-identical
  test-mixin-equals
  test-null-equals
