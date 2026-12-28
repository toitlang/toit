// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests operations on a float and an integer. Native code does them without
// going to the runtime if the types are known. The results must be the same
// as if the types weren't known.

import expect show *

INTS ::= [
  0, 1, -1, 2, 3, 7, -10, 1000,
  // The limits of small integers on 32-bit and 64-bit platforms.
  0x3fff_ffff, 0x4000_0000, -1073741824, -1073741825,
  0x3fff_ffff_ffff_ffff, 0x4000_0000_0000_0000, -4611686018427387904, -4611686018427387905,
  // Integers that floats can't represent.
  0x20_0000_0000_0001, -9007199254740993, int.MAX, int.MIN,
]

FLOATS ::= [
  0.0, -0.0, 1.0, -1.0, 0.5, 1.5, -2.75, 1e300, 1e-300,
  9007199254740992.0, 9223372036854775807.0, -9223372036854775808.0,
  float.INFINITY, -float.INFINITY, float.NAN,
]

main:
  INTS.do: | i/int |
    FLOATS.do: | f/float |
      test-arithmetic i f
      test-comparisons i f
      test-branches i f
  test-exact-comparisons
  test-constants
  test-loop
  test-temporaries
  test-many

// Keeps the types of the values from being known.
hide x/any -> any:
  return [x, "", 0.0, null][0]

expect-same expected/float actual/float:
  // This also tells 0.0 from -0.0. The bits of NaNs aren't specified.
  if expected.is-nan:
    expect actual.is-nan
  else:
    expect-equals expected.bits actual.bits

test-arithmetic i/int f/float:
  x := hide i
  y := hide f
  expect-same (x.to-float + y) i + f
  expect-same (x.to-float - y) i - f
  expect-same (x.to-float * y) i * f
  expect-same (x.to-float / y) i / f
  expect-same (y + x.to-float) f + i
  expect-same (y - x.to-float) f - i
  expect-same (y * x.to-float) f * i
  expect-same (y / x.to-float) f / i
  // Division of floats by zero doesn't throw.
  expect-same (y / 0.0) f / 0

test-comparisons i/int f/float:
  // Integers aren't rounded for comparisons.
  x := hide i
  y := hide f
  expect-equals (x < y) (i < f)
  expect-equals (x <= y) (i <= f)
  expect-equals (x > y) (i > f)
  expect-equals (x >= y) (i >= f)
  expect-equals (x == y) (i == f)
  expect-equals (x != y) (i != f)
  expect-equals (y < x) (f < i)
  expect-equals (y <= x) (f <= i)
  expect-equals (y > x) (f > i)
  expect-equals (y >= x) (f >= i)
  expect-equals (y == x) (f == i)

test-branches i/int f/float:
  x := hide i
  y := hide f
  bits := 0
  if i < f: bits |= 1
  if f <= i: bits |= 2
  if i == f: bits |= 4
  if not i > f: bits |= 8
  expected := 0
  if x < y: expected |= 1
  if y <= x: expected |= 2
  if x == y: expected |= 4
  if not x > y: expected |= 8
  expect-equals expected bits

test-exact-comparisons:
  i/int := hide 9007199254740993
  f/float := hide 9007199254740992.0
  expect i > f
  expect f < i
  expect-not i == f
  expect-not i <= f
  i = hide int.MAX
  f = hide 9223372036854775807.0
  expect i < f
  expect-not f == i
  expect-not f <= i
  i = hide int.MIN
  expect i == -f

test-constants:
  f/float := hide 2.5
  expect-same 5.0 f * 2
  expect-same 5.0 2 * f
  expect-same 1.25 f / 2
  expect-same 0.4 1 / f
  expect-same -2.5 0 - f
  expect f > 2
  expect-not f < 2
  expect 3 > f

test-loop:
  sum := 0.0
  for i := 0; i < 1000; i++:
    sum += 2.0 * i / 1000 - 1
  expect (sum + 1.0).abs < 1e-9

test-temporaries:
  // The object of a temporary float can be used again for the result, but the
  // ones of variables, and integers, can't.
  a/float := hide 1.5
  b/float := hide 2.5
  i/int := hide 3
  large/int := hide 0x4000_0000_0000_0000
  5.repeat:
    result := (a + i) * (b - i) + (i - a) / (i * b) + large
    expect-same ((4.5 * -0.5) + (1.5 / 7.5) + large.to-float) result
    list := [a + i, i + b, large * a]
    expect-equals [4.5, 5.5, 1.5 * large.to-float] list
  expect-equals 1.5 a
  expect-equals 2.5 b
  expect-equals 3 i
  expect-equals 0x4000_0000_0000_0000 large

test-many:
  // Fills new space several times.
  list := []
  10_000.repeat:
    list.add it * 0.5
    if list.size == 1000: list.clear
  sum := 0.0
  100_000.repeat: | i/int | sum = sum + i * 0.5
  expect-equals 2499975000.0 sum
