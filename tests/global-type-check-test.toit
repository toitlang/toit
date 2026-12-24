// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that the initializers of typed globals and static fields are checked.

This test is also run with -O2 (see tests/toit).
The optimizations rely on the types: without the check they access fields that
  the object doesn't have.
*/

class Small:
  a := 1

class Big:
  a := 1
  b := 2
  c := 3

interface Named:
  name -> string

class WithName implements Named:
  name -> string: return "x"

make-small: return Small
make-int: return 8080
make-null: return null
make-named: return WithName

big/Big := make-small
big-or-null/Big? := make-int
small/Small ::= make-null
text/string := make-int
named/Named := make-small

ok-named/Named := make-named
ok-null/Big? := make-null
ok-any/any := make-null
ok-num/num := make-int

class Statics:
  static BIG/Big ::= make-small
  static text/string? := make-int
  static ok/int := make-int

attempts := 0
second-attempt/int := next-attempt
next-attempt:
  return attempts++ == 0 ? "not an int" : 499

FOLDED/int ::= 5 * 60
NULL/Big? ::= null
NUM/num ::= FOLDED + 1

main:
  test-locals
  test-direct
  test-correct
  // A failed initializer runs again the next time.
  expect-as-check-failure: second-attempt
  expect-equals 499 second-attempt
  expect-equals 499 second-attempt
  expect-equals 2 attempts

test-locals:
  expect-as-check-failure:
    local := big
    local.c = "outside of the object"
  expect-as-check-failure:
    local := big
    local.b
  expect-as-check-failure:
    local := Statics.BIG
    local.c

test-direct:
  expect-as-check-failure: big
  expect-as-check-failure: big-or-null
  expect-as-check-failure: small
  expect-as-check-failure: text
  expect-as-check-failure: named
  expect-as-check-failure: Statics.BIG
  expect-as-check-failure: Statics.text

test-correct:
  expect-equals "x" ok-named.name
  expect-null ok-null
  expect-null ok-any
  expect-equals 8080 ok-num
  expect-equals 8080 Statics.ok
  expect-equals 300 FOLDED
  expect-null NULL
  expect-equals 301 NUM

expect-as-check-failure [block]:
  expect-throw "AS_CHECK_FAILED" block
