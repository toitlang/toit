// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests type checks where the compiler knows something about the value. Native
// code only tells the classes apart that the value can have, so each function
// here is called with a different set of them.

interface Named:
  name -> string

class Base:
class First extends Base implements Named:
  name -> string: return "first"
class Second extends Base:
class Third extends Second implements Named:
  name -> string: return "third"
class Other implements Named:
  name -> string: return "other"

main:
  test-only-null
  test-integers
  test-classes
  test-interfaces
  test-interfaces-and-null
  test-as
  test-known
  test-anything

/** Calls the block with each value and returns which ones it is true for. */
select values/List [block] -> List:
  result := []
  values.size.repeat: if block.call values[it]: result.add it
  return result

test-only-null:
  values := [First, null, First]
  expect-equals [0, 2] (select values: is-first it)
  expect-equals [0, 1, 2] (select values: | x | passes: takes-first-or-null x)
  expect-equals [0, 2] (select values: is-named it)

is-first x: return x is First
takes-first-or-null x/First?: return x
is-named x: return x is Named

test-integers:
  values := [1, 1 << 62, 2.5, null, -1]
  expect-equals [0, 1, 4] (select values: is-int it)
  expect-equals [0, 1, 3, 4] (select values: | x | passes: takes-int-or-null x)
  expect-equals [2] (select values: is-float it)
  expect-equals [0, 1, 2, 4] (select values: is-num it)
  expect-equals [0, 2] (select [1, null, 2]: is-small it)

is-int x: return x is int
takes-int-or-null x/int?: return x
is-float x: return x is float
is-num x: return x is num
is-small x: return x is int

test-classes:
  values := [Base, First, Second, Third, null, Other]
  expect-equals [0, 1, 2, 3] (select values: it is Base)
  expect-equals [1] (select values: it is First)
  expect-equals [2, 3] (select values: it is Second)
  expect-equals [3, 4] (select values: | x | passes: takes-third-or-null x)
  expect-equals [0, 1, 2, 3, 4] (select values: | x | passes: takes-base-or-null x)
  expect-equals [4, 5] (select values: it is not Base)

takes-third-or-null x/Third?: return x
takes-base-or-null x/Base?: return x

test-interfaces:
  values := [First, Second, Third, Other, 5, "x"]
  expect-equals [0, 2, 3] (select values: it is Named)
  expect-equals [1, 4, 5] (select values: it is not Named)

test-interfaces-and-null:
  values := [First, null, Second, Third, 7]
  expect-equals [0, 3] (select values: it is Named)
  expect-equals [0, 1, 3] (select values: | x | passes: takes-named-or-null x)

takes-named-or-null x/Named?: return x

test-as:
  values := [First, null, Third, Second]
  expect-equals [0, 2] (select values: | x | passes: as-named x)
  expect-equals [0, 1, 2] (select values: | x | passes: as-named-or-null x)
  expect-equals [2, 3] (select values: | x | passes: as-second x)
  expect-equals [0, 2, 3] (select values: | x | passes: takes-base x)
  expect-equals "third" (as-named Third).name

passes [block] -> bool:
  exception := catch: block.call
  if not exception: return true
  expect-equals "AS_CHECK_FAILED" exception
  return false

as-named x -> Named: return x as Named
as-named-or-null x -> Named?: return x
as-second x -> Second: return x as Second

// The check of the parameter looks at a value further down in the stack.
takes-base x/Base:
  y := x
  return y

test-known:
  expect (always-first First)
  expect-not (never-first Other)
  expect-throw "AS_CHECK_FAILED": never-second First

always-first x: return x is First
never-first x: return x is First
never-second x: return x as Second

test-anything:
  values := [1, 2.0, "s", null, true, false, [], {:}, {}, First, Other, #[1], 'c', :: 1]
  expect-equals [3] (select values: it is Null_)
  expect-equals [4, 5] (select values: it is bool)
  expect-equals [6] (select values: it is List)
  expect-equals [2] (select values: it is string)
  expect-equals [0, 12] (select values: it is int)
  expect-equals [11] (select values: it is ByteArray)
  expect-equals [13] (select values: it is Lambda)
  expect-equals [6, 8] (select values: it is Collection)
