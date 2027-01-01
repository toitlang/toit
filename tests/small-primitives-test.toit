// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests primitives that are so small that native code does them without
// going to the runtime. The interesting values are the ones it can't handle.

import expect show *

main:
  test-negate
  test-to-float
  test-to-int
  test-sqrt
  test-unboxed-floats
  test-reused-floats
  test-min-max
  test-many-floats
  test-string-size
  test-string-at
  test-string-hash
  test-list-add

// Keeps the types of the values from being known.
any x: return x

// The smis of 32-bit and 64-bit platforms end at these.
SMI-LIMITS ::= [1 << 30, 1 << 62]

// All calls are on integers, so the type of $x is known.
negate-int x/int -> int: return -x

negate-float x/float -> float: return -x

test-negate:
  [0, 1, 7, 1000, 1 << 29, 1 << 40, int.MAX].do: | x/int |
    expect-equals (0 - x) (negate-int x)
    expect-equals (0 - x) -(any x)
    expect-equals x (negate-int (negate-int x))
  SMI-LIMITS.do: | limit/int |
    [-2, -1, 0, 1, 2].do: | offset/int |
      x := limit + offset
      expect-equals (0 - x) (negate-int x)
      expect-equals (0 - x) -(any x)
      expect-equals x (negate-int 0 - x)
      expect-equals x -(any (0 - x))
  expect-equals int.MIN (negate-int int.MIN)
  expect-equals int.MIN -(any int.MIN)

  expect-equals -1.5 (negate-float 1.5)
  expect-equals 1.5 -(any -1.5)
  // Subtracting from zero would give the other zero.
  expect-equals (-0.0).bits (negate-float 0.0).bits
  expect-equals (0.0).bits (negate-float -0.0).bits
  expect-equals (-0.0).bits (-(any 0.0)).bits
  expect (negate-float float.NAN).is-nan
  expect-equals float.INFINITY (negate-float -float.INFINITY)

int-to-float x/int -> float: return x.to-float

float-to-float x/float -> float: return x.to-float

test-to-float:
  expect-equals 0.0 (int-to-float 0)
  expect-equals -17.0 (int-to-float -17)
  expect-equals 4611686018427387904.0 (int-to-float 1 << 62)
  expect-equals -9223372036854775808.0 (int-to-float int.MIN)
  expect-equals 9223372036854775807.0 (int-to-float int.MAX)
  // These need rounding.
  expect-equals 9007199254740992.0 (int-to-float 9007199254740993)
  expect-equals 9007199254740996.0 (int-to-float 9007199254740995)
  [0, -17, 1 << 30, 1 << 40, 1 << 62, int.MIN, int.MAX].do:
    expect-equals (int-to-float it) (any it).to-float
  expect-equals 1.25 (float-to-float 1.25)
  expect-equals 1.25 (any 1.25).to-float
  expect (float-to-float float.NAN).is-nan
  expect-equals (-0.0).bits (float-to-float -0.0).bits

test-to-int:
  [0, 5, -5, 1 << 30, 1 << 62, int.MIN, int.MAX].do:
    expect-equals it it.to-int
    expect-equals it (any it).to-int
  expect-equals 1 (any 1.99).to-int
  expect-equals -1 (any -1.99).to-int
  expect-equals 0 (any -0.0).to-int
  [28, 29, 30, 31, 32, 60, 61, 62].do: | bits/int |
    power := 1 << bits
    expect-equals power power.to-float.to-int
    expect-equals -power (-power).to-float.to-int
    if bits < 50:
      expect-equals (power - 1) ((power - 1).to-float + 0.5).to-int
      expect-equals -power (-power.to-float - 0.5).to-int
  expect-equals int.MIN (int.MIN.to-float).to-int
  expect-throw "OUT_OF_RANGE": 9223372036854775808.0.to-int
  expect-throw "OUT_OF_RANGE": float.INFINITY.to-int
  expect-throw "OUT_OF_RANGE": (-float.INFINITY).to-int
  expect-throw "INVALID_ARGUMENT": float.NAN.to-int

test-sqrt:
  expect-equals 3.0 9.0.sqrt
  expect-equals 1.5 (any 2.25).sqrt
  expect-equals 0.0 0.0.sqrt
  expect-equals (-0.0).bits (-0.0).sqrt.bits
  expect (-1.0).sqrt.is-nan
  expect (any -4.0).sqrt.is-nan
  expect float.NAN.sqrt.is-nan
  expect-equals float.INFINITY float.INFINITY.sqrt

// Operations that use the results of each other, with other values around.
length x/int y/int z/int -> float:
  return (x.to-float * x.to-float + y.to-float * y.to-float + -(-z).to-float * z.to-float).sqrt

mixed a/float b/int c/float -> List:
  return [a, b.to-float, -a, -b, (a * a).sqrt, c, -(-c), b]

test-unboxed-floats:
  expect-equals 7.0 (length 2 3 6)
  expect-equals 7.0 (length -2 3 -6)
  expect-list-equals [2.5, 3.0, -2.5, -3, 2.5, -1.0, -1.0, 3] (mixed 2.5 3 -1.0)
  sum := 0.0
  1000.repeat: sum += it.to-float / 2.0
  expect-equals 249750.0 sum
  smallest := 0.0
  1000.repeat: if -it.to-float < smallest: smallest = -it.to-float
  expect-equals -999.0 smallest

// The result of a float operation can go into the object of an operand that
// nobody else can see. Here, there is always somebody.
test-reused-floats:
  floats := List 10: it.to-float
  negated := floats.map: | x/float | -x
  converted := floats.map: | x/float | x.to-float
  sums := []
  floats.size.repeat:
    x/float := floats[it]
    y/float := x.to-float
    z := y + 1.0
    w := (-y) * 2.0
    sums.add z + w
    expect-equals it.to-float x
    expect-equals it.to-float y
    expect-equals it + 1.0 z
    expect-equals it * -2.0 w
  floats.size.repeat:
    expect-equals it.to-float floats[it]
    expect-equals -it.to-float negated[it]
    expect-equals it.to-float converted[it]
    expect-equals 1.0 - it sums[it]

test-min-max:
  expect-equals 1 (min 1 2)
  expect-equals 1 (min 2 1)
  expect-equals 2 (max 1 2)
  expect-equals 2 (max 2 1)
  expect-equals -5 (min -5 5)
  expect-equals int.MIN (min int.MIN 5)
  expect-equals int.MAX (max 5 int.MAX)
  expect-equals 1.5 (min 1.5 2)
  expect-equals 2 (max 1.5 2)
  expect-equals (-0.0).bits (min 0.0 -0.0).bits
  expect-equals (-0.0).bits (min -0.0 0.0).bits
  expect (min 1.0 float.NAN).is-nan
  expect (min float.NAN 1.0).is-nan
  expect-throw "AS_CHECK_FAILED": min (any "a") 1

// Allocates enough to run into the end of new space at every kind of operation.
test-many-floats:
  list := List 100: 0.0
  200_000.repeat:
    n := it % 100
    list[n] = (any it).to-float
    list[(n + 1) % 100] = -(any it.to-float)
    list[(n + 2) % 100] = (any (it * it).to-float).sqrt
    expect-equals it list[n]
    expect-equals -it list[(n + 1) % 100]
    expect-equals it list[(n + 2) % 100]

test-string-size:
  expect-equals 0 "".size
  expect-equals 3 (any "abc").size
  expect-equals 7 (any "Amélie").size
  [65534, 65535, 65536, 100_000].do: expect-equals it (any ("x" * it)).size
  expect-equals 50 (any ("x" * 100))[10..60].size

test-string-at:
  str := any "aé€😀z"
  expect-equals 'a' str[0]
  expect-equals 'é' str[1]
  expect-equals null str[2]
  expect-equals '€' str[3]
  expect-equals null str[4]
  expect-equals '😀' str[6]
  expect-equals 'z' str[10]
  [-1, 11, 1 << 29].do: | index/int |
    expect-throw "OUT_OF_BOUNDS": str[index]
  [int.MAX, int.MIN].do: | index/int |
    expect-throw "OUT_OF_RANGE": str[index]
  expect-throw "AS_CHECK_FAILED": str[any "0"]
  expect-throw "OUT_OF_BOUNDS": (any "")[0]
  long := any ("0123456789" * 10_000)
  expect-equals '7' long[99_997]
  expect-throw "OUT_OF_BOUNDS": long[100_000]
  slice := long[5..95_000]
  expect-equals '5' slice[0]
  expect-equals '9' slice[94_994]
  expect-throw "OUT_OF_BOUNDS": slice[94_995]

test-string-hash:
  // The first call computes the hash code and the others find it.
  str := "abc" * 20
  hash := str.hash-code
  3.repeat: expect-equals hash str.hash-code
  expect-equals hash ("abc" * 20).hash-code
  expect-equals hash ("x" + "abc" * 20 + "x")[1..61].hash-code
  // Some of these have the hash code that means that there is none yet.
  map := {:}
  100_000.repeat: map["$it"] = it
  100_000.repeat: expect-equals it map["$it"]

class CountingList extends List:
  added/List ::= []
  constructor: super.from-subclass
  size -> int: return added.size
  operator [] index/int: return added[index]
  operator []= index/int value: return added[index] = value
  operator [..] --from/int=0 --to/int=size -> List: return added[from..to]
  copy from/int=0 to/int=size -> List: return added.copy from to
  resize new-size/int -> none: added.resize new-size

class Box:
  value/int
  constructor .value:

test-list-add:
  // The array of a list grows a few times, and becomes a large array at the end.
  list := []
  1200.repeat:
    expect-null ((any list).add it)
    expect-equals it + 1 list.size
    expect-equals it list.last
  1200.repeat: expect-equals it list[it]

  // There is room for more elements after making it smaller.
  list = List 100: it
  list.resize 10
  20.repeat: list.add -it
  expect-equals 30 list.size
  expect-equals 9 list[9]
  expect-equals 0 list[10]
  expect-equals -19 list[29]

  list = CountingList
  3.repeat: list.add it
  expect-list-equals [0, 1, 2] (list as CountingList).added

  expect-throw "COLLECTION_CANNOT_CHANGE_SIZE": (Array_ 3).add 1
  expect-throw "SLICE_CANNOT_CHANGE_SIZE": (any [1, 2, 3][1..2]).add 1

  // Old lists with new objects must be known to the garbage collector.
  lists := List 50: []
  400.repeat: | round/int |
    lists.do: it.add (Box round)
    if round % 10 == 0: 200.repeat: ByteArray 1000
  lists.do: | list/List |
    400.repeat: expect-equals it list[it].value
