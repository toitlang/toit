// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests globals that have a separate setter function.

log := []

final ::= 3
final= x: log.add "final $x"

non-final := 4
non-final= x: log.add "non-final $x"

lazy := compute
lazy= x: log.add "lazy $x"

compute: return 5

// A function with the same name isn't a setter.
overloaded x: return x
overloaded := 6

class A:
  static field := 7
  static field= x: log.add "field $x"

  static final-field ::= 8
  static final-field= x: log.add "final-field $x"

  static overloaded-field := 9
  static overloaded-field x: return x

  static test-inside:
    field = 1
    field += 10
    final-field = 1
    final-field += 10

main:
  final = 1
  final += 10
  expect-equals 3 final++
  final--
  expect-equals 3 final

  non-final += 10
  non-final--

  lazy += 10
  lazy *= 2

  overloaded = 1
  overloaded += 10
  expect-equals 11 overloaded
  expect-equals 1 (overloaded 1)

  A.field = 2
  A.field += 20
  expect-equals 7 A.field
  A.final-field = 2
  A.final-field += 20
  expect-equals 8 A.final-field
  A.overloaded-field = 1
  A.overloaded-field += 10
  expect-equals 11 A.overloaded-field

  A.test-inside

  expect-equals [
    "final 1",
    "final 13",
    "final 4",
    "final 2",
    "non-final 14",
    "non-final 3",
    "lazy 15",
    "lazy 10",
    "field 2",
    "field 27",
    "final-field 2",
    "final-field 28",
    "field 1",
    "field 17",
    "final-field 1",
    "final-field 18",
  ] log
