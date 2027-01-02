// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

main:
  test-booleans
  test-floats
  test-mixed-numbers
  test-durations
  test-times
  test-distribution

test-booleans:
  set := {true, false, true}
  expect-equals 2 set.size
  expect (set.contains true)
  set.remove true
  expect-not (set.contains true)
  expect (set.contains false)

  map := {true: "yes", false: "no"}
  expect-equals "yes" map[true]
  expect-equals "no" map[false]
  map[1 < 2] = "still yes"
  expect-equals 2 map.size
  expect-equals "still yes" map[true]
  expect-equals [true, false] map.keys

  // Booleans are different from the numbers that share their hash code.
  mixed := {0: "zero", 1: "one"}
  expect-not (mixed.contains true)
  expect-not (mixed.contains false)
  mixed[false] = "false"
  mixed[true] = "true"
  expect-equals 4 mixed.size
  expect-equals "one" mixed[1]
  expect-equals "false" mixed[false]

  // A collection that is big enough to rebuild its index.
  100.repeat: mixed[it] = it
  expect-equals 102 mixed.size
  expect-equals "true" mixed[true]
  expect-equals 1 mixed[1]

  // The static type 'bool' has the method, too.
  typed/bool := map.is-empty
  expect-equals false.hash-code typed.hash-code
  expect-not-equals true.hash-code typed.hash-code

  identities := IdentitySet
  identities.add-all [true, false, true]
  expect-equals 2 identities.size

FLOATS ::= [
  0.5, -0.5, 1.5, 0.1, 1e-300, 1e300, -1e300, 1e19, -1e19, 5e-324,
  float.INFINITY, -float.INFINITY, 9223372036854775808.0, -9223372036854777856.0,
]

test-floats:
  set := {}
  set.add-all FLOATS
  expect-equals FLOATS.size set.size
  FLOATS.do: expect (set.contains it)
  expect-not (set.contains 0.25)

  map := {:}
  FLOATS.do: map[it] = "$it"
  FLOATS.do: expect-equals "$it" map[it]
  map.remove 0.1
  expect-not (map.contains 0.1)

  expect-equals 0.0.hash-code (-0.0).hash-code
  // Not equal to itself, but it must have a hash code.
  expect-not ({float.NAN}.contains float.NAN)

test-mixed-numbers:
  // Integers and floats that are equal are the same key.
  [0, 1, -1, 1000, 0x7fff_ffff, 1 << 40, 1 << 62, int.MIN].do: | i/int |
    f := i.to-float
    expect i == f
    expect-equals i.hash-code f.hash-code
    expect ({i, "other"}.contains f)
    expect ({f, "other"}.contains i)

test-durations:
  map := {:}
  100.repeat: map[Duration --ms=it * 100] = it
  map[Duration --s=-1] = -1
  expect-equals 101 map.size
  100.repeat: expect-equals it map[Duration --us=it * 100_000]
  expect-equals -1 map[Duration --ms=-1000]
  expect-equals 0 map[Duration.ZERO]

test-times:
  map := {(Time.epoch --s=1): "a", (Time.epoch --s=2): "b"}
  expect-equals "b" map[Time.epoch --ms=2000]

/** The lower bits are the ones that are used by maps and sets. */
test-distribution:
  check-distribution: it / 8.0
  check-distribution: it / 10.0
  check-distribution: Duration --s=it
  check-distribution: Duration --ms=it
  check-distribution: Duration --m=it
  check-distribution: Duration --h=it

check-distribution [create]:
  buckets := {}
  256.repeat: buckets.add ((create.call it).hash-code & 0xff)
  expect buckets.size > 128
