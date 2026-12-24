// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import bignum show Bignum
import expect show *
import fixed-point show FixedPoint

/** Checks that objects can be compared to objects of other types. */
main:
  objects := [
    Duration --s=5,
    Time.epoch --s=5,
    FixedPoint --decimals=2 5,
    Bignum.hex "05",
    "5",
    [5],
    {5},
    {5: 5},
    #[5],
    null,
    true,
  ]
  objects.size.repeat: | i/int |
    objects.size.repeat: | j/int |
      // Numbers of different types can be equal.
      if (is-number objects[i]) and (is-number objects[j]): continue.repeat
      expect-equals (i == j) (objects[i] == objects[j])
    expect (objects.contains objects[i])

  expect-equals objects[0] (Duration --ms=5_000)
  expect-equals objects[1] (Time.epoch --ms=5_000)
  expect-equals objects[2] 5
  expect-equals objects[3] 5
  expect-equals objects[6] {5}

is-number object -> bool:
  return object is FixedPoint or object is Bignum
