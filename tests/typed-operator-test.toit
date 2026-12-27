// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests the operators of classes that aren't built in. When the compiler
// knows that a receiver isn't a number or a list, native code calls the
// operator directly, and it must do what the bytecodes do.

class Vector:
  x/int
  y/int
  constructor .x .y:

  operator + other/Vector -> Vector: return Vector (x + other.x) (y + other.y)
  operator - other/Vector -> Vector: return Vector (x - other.x) (y - other.y)
  operator - -> Vector: return Vector -x -y
  operator * factor/int -> Vector: return Vector (x * factor) (y * factor)
  operator / divisor/int -> Vector: return Vector (x / divisor) (y / divisor)
  operator % divisor/int -> Vector: return Vector (x % divisor) (y % divisor)
  operator << bits/int -> Vector: return Vector (x << bits) (y << bits)
  operator >> bits/int -> Vector: return Vector (x >> bits) (y >> bits)
  operator >>> bits/int -> Vector: return Vector (x >>> bits) (y >>> bits)
  operator & other/Vector -> Vector: return Vector (x & other.x) (y & other.y)
  operator | other/Vector -> Vector: return Vector (x | other.x) (y | other.y)
  operator ^ other/Vector -> Vector: return Vector (x ^ other.x) (y ^ other.y)
  operator < other/Vector -> bool: return x < other.x
  operator <= other/Vector -> bool: return x <= other.x
  operator > other/Vector -> bool: return x > other.x
  operator >= other/Vector -> bool: return x >= other.x
  operator == other -> bool: return other is Vector and x == other.x and y == other.y
  operator [] index/int -> int: return index == 0 ? x : y
  operator []= index/int value/int -> string: return "$index=$value"
  size -> int: return 2
  stringify -> string: return "$x,$y"

// Another class with the operators, so there is more than one target.
class Text:
  text/string
  constructor .text:
  operator + other -> string: return "$text+$other"
  operator < other -> bool: return true
  operator [] index -> string: return "$(text)[$index]"
  size -> int: return text.size

// The language decides what == does for null and for identical objects, so this
// operator is only called if it has to be.
class Picky:
  id/int
  calls/int := 0
  constructor .id:
  operator == other -> bool:
    calls++
    return id != 0 and id == other.id

class NoOperators:

main:
  test-operators
  test-loops
  test-many-receivers
  test-numbers-and-objects
  test-equality
  test-missing-operators
  test-null
  test-maps

value-of [block]: return block.call

check expected/string value:
  expect-equals expected value.stringify

test-operators:
  a := Vector 13 -7
  b := Vector 2 3
  check "15,-4" a + b
  check "11,-10" a - b
  check "-13,7" -a
  check "39,-21" a * 3
  check "6,-3" a / 2
  check "1,-1" a % 2
  check "52,-28" a << 2
  check "3,-2" a >> 2
  check "1,0" (Vector 4 3) >>> 2
  check "0,1" a & b
  check "15,-5" a | b
  check "15,-6" a ^ b
  expect-not a < b
  expect-not a <= b
  expect a > b
  expect a >= b
  expect a == (Vector 13 -7)
  expect a != b
  expect-not a == null
  expect-equals 13 a[0]
  expect-equals -7 a[1]
  // The value of an assignment is what the operator returns.
  expect-equals "1=5" (value-of: a[1] = 5)
  expect-equals 2 a.size

test-loops:
  sum := Vector 0 0
  1000.repeat: sum += Vector it -it
  check "499500,-499500" sum
  count := 0
  while sum > (Vector 0 0):
    sum = sum - (Vector 100_000 0)
    count++
  expect-equals 5 count

test-many-receivers:
  results := []
  [Vector 1 2, Text "t"].do: | receiver |
    results.add (receiver + (Vector 3 4)).stringify
    results.add "$receiver[1]"
    results.add receiver.size
    results.add receiver < (Vector 5 6)
  expect-equals ["4,6", "2", 2, true, "t+3,4", "t[1]", 1, true] results

test-numbers-and-objects:
  results := []
  [1, 2.5, 1 << 62, Text "t"].do: | receiver |
    results.add (receiver + 1).stringify
  expect-equals ["2", "3.5", "$((1 << 62) + 1)", "t+1"] results
  // Division of floats and by -1 have their own cases in native code.
  [[7, 2], [7, -1], [7.0, 2.0], [1.0, 0.0], [7, 2.0]].do: | pair/List |
    results.add pair[0] / pair[1]
  expect-equals [3, -7, 3.5, float.INFINITY, 3.5] results[4..]
  expect-throw "DIVISION_BY_ZERO": divide 1 0

divide a b: return a / b

test-equality:
  a := Picky 0
  others := [a, null, Picky 0, Picky 1]
  results := []
  // The first is in a loop, so it's optimized for speed. The other isn't.
  others.size.repeat: results.add a == others[it]
  expect-equals [true, false, false, false] results
  expect-equals 2 a.calls
  expect (equals a a)
  expect-not (equals a null)
  expect-not (equals null a)
  expect-equals 2 a.calls
  expect (equals (Picky 7) (Picky 7))

equals a/Picky? b/Picky? -> bool: return a == b

test-missing-operators:
  object := NoOperators
  expect-lookup-failure: (object as any) + 1
  expect-lookup-failure: (object as any) < 1
  expect-lookup-failure: (object as any)[0]
  expect-lookup-failure: (object as any)[0] = 1
  expect-lookup-failure: (object as any).size

test-null:
  vector/Vector? := null
  2.repeat:
    if it == 0:
      expect-lookup-failure: (vector as any) + (Vector 1 1)
      expect-lookup-failure: (vector as any)[0]
      vector = Vector 1 2
    else:
      check "2,3" vector + (Vector 1 1)

expect-lookup-failure [block]:
  exception := catch: block.call
  expect-equals "LOOKUP_FAILED" exception

test-maps:
  map := {"a": 1}
  map["b"] = 2
  sum := 0
  100.repeat:
    sum += map["a"] + map["b"]
    map["b"] = it
  expect-equals 4953 sum
  expect-equals 2 map.size
  expect-throw "key 'c' not found": map["c"]
