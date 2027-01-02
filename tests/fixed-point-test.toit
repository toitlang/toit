// Copyright (C) 2020 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import fixed-point show FixedPoint

main:
  x := FixedPoint "3.142"
  y := FixedPoint "2.717"

  // When parsing we default to the number of digits in the string.
  expect-equals "3.142" "$x"
  expect-equals "2.717" "$y"
  // Test addition
  expect-equals "5.859" "$(x + y)"
  // Use the max precision of the two inputs to plus.
  plus-0-1 := x + (FixedPoint.parse "0.1")
  expect-equals "3.242" "$plus-0-1"
  // Use the max precision of the two inputs to plus.
  plus-0-1 = x + (FixedPoint 0.1)
  expect-equals "3.242" "$plus-0-1"
  // Reverse order addition.
  plus-0-1 = (FixedPoint 0.1) + x
  expect-equals "3.242" "$plus-0-1"
  // Larger precision results in larger precision.
  plus-0-1 = x + (FixedPoint.parse --decimals=4 "0.1")
  expect-equals "3.2420" "$plus-0-1"
  // Multiplication with an integer.
  expect-equals "6.284" "$(x * 2)"
  // Division by an integer.
  expect-equals "1.571" "$(x / 2)"
  // Division rounds towards zero.
  expect-equals "1.047" "$(x / 3)"
  // Negative, division by an integer, also rounds to zero.
  expect-equals "-1.047" "$((-x) / 3)"
  // Modulus gives the remainder with a fractional part.
  expect-equals "1.142" "$(x % 2)"
  expect-equals "0.717" "$(y % 2)"
  // Modulus of a negative number gives a negative fractional part.
  expect-equals "-1.142" "$((-x) % 2)"
  expect-equals "-0.717" "$((-y) % 2)"
  // Division that is the counterpart of modulus
  expect-equals "-1" "$(((-x) / 2).to-int)"
  expect-equals "-1" "$(((-y) / 2).to-int)"
  // Verify that they combine.
  check-div-mod x 2
  check-div-mod -x 2
  check-div-mod y 2
  check-div-mod -y 2
  // to_int rounds towards zero.
  expect-equals 3 x.to-int
  // to_int rounds towards zero.
  expect-equals -3 (-x).to-int
  // Which is also what it does for floats.
  expect-equals -3 (-3.14).to-int
  expect-equals 3.142 x.to-float

  // We can set the precision when constructing from a floating point value.
  expect-equals "0.100" "$(FixedPoint --decimals=3 0.1)"
  // Precision defaults to 2 for use with currency.
  expect-equals "0.10" "$(FixedPoint 0.1)"

  // Round to nearest when limiting the precision.
  expect-equals "3.14" "$(FixedPoint --decimals=2 3.141592653)"
  expect-equals "3.142" "$(FixedPoint --decimals=3 3.141592653)"
  expect-equals "3.1416" "$(FixedPoint --decimals=4 3.141592653)"

  sum := 0.0
  10.repeat: sum += 0.1
  expect 1.0 != sum  // Fails because of floating point rounding.

  sum-fp := FixedPoint "0.0"
  10.repeat: sum-fp += FixedPoint "0.1"
  expect-equals "1.0" "$sum-fp"

  expect-equals "-123.12355" "$(FixedPoint "-123.12355")"
  expect-equals "-123" "$(FixedPoint "-123")"
  expect-equals "-123" "$(FixedPoint "-123.")"
  expect-equals "-123.4" "$(FixedPoint "-123.4")"
  expect-equals "-123.40" "$(FixedPoint --decimals=2 "-123.4")"
  expect-equals "-123.400" "$(FixedPoint --decimals=3 "-123.4")"

  expect-equals "256" "$(FixedPoint.parse --radix=16 "100")"
  expect-equals "256.00" "$(FixedPoint.parse --decimals=2 --radix=16 "100")"
  expect-equals "256.00" "$(FixedPoint.parse --decimals=2 --radix=16 "xx100xx" 2 5)"

  // Subtraction.
  expect-equals "0.425" "$(x - y)"

  expect x > y
  expect x >= y
  expect y < x
  expect y <= x
  expect y != x
  expect x != y
  expect x == x
  expect y == y

  expect-equals x 3.142
  expect-equals y 2.717

  expect-equals (x - x % 2) 2
  expect-equals (y - y % 2) 2

  expect-equals
    5.compare-to 7
    (FixedPoint "5.5").compare-to (FixedPoint "7.7")

  expect-equals
    7.compare-to 5
    (FixedPoint "7.7").compare-to (FixedPoint "5.5")

  expect-equals
    5.compare-to 5
    (FixedPoint "5.5").compare-to (FixedPoint "5.5")

  expect-equals
    (FixedPoint 5).compare-to 5
    5.compare-to 5

  expect-equals
    (FixedPoint 5).compare-to 7
    5.compare-to 7

  expect-equals
    (FixedPoint 5).compare-to 3
    5.compare-to 3

  expect-equals
    (FixedPoint 5).compare-to 0.0/0.0
    5.compare-to 0.0/0.0

  expect-equals
    (FixedPoint 5).compare-to 7.0
    5.compare-to 7.0

  expect-equals
    (FixedPoint 5).compare-to 3.0
    5.compare-to 3.0

  expect-equals
      1
      (FixedPoint 5).compare-to 5 --if-equal=: 1

  expect-equals
      0
      (FixedPoint 5).compare-to 5 --if-equal=: 0

  expect-equals
      1
      (FixedPoint 5).compare-to (FixedPoint 5) --if-equal=: 1

  expect-equals
      0
      (FixedPoint 5).compare-to (FixedPoint 5) --if-equal=: 0

  x = FixedPoint "3.14159"

  expect-equals "3.1" "$(x.with --decimals=1)"
  expect-equals "3.14" "$(x.with --decimals=2)"
  expect-equals "3.142" "$(x.with --decimals=3)"
  expect-equals "3.1416" "$(x.with --decimals=4)"
  expect-equals "3.14159" "$(x.with --decimals=5)"
  expect-equals "3.141590" "$(x.with --decimals=6)"
  expect-equals "3.1415900" "$(x.with --decimals=7)"

  x = -x

  expect-equals "-3.1" "$(x.with --decimals=1)"
  expect-equals "-3.14" "$(x.with --decimals=2)"
  expect-equals "-3.142" "$(x.with --decimals=3)"
  expect-equals "-3.1416" "$(x.with --decimals=4)"
  expect-equals "-3.14159" "$(x.with --decimals=5)"
  expect-equals "-3.141590" "$(x.with --decimals=6)"
  expect-equals "-3.1415900" "$(x.with --decimals=7)"

  // Test that we can call hash_code on FixedPoint objects.
  h := (FixedPoint 5.5).hash-code
  // Two FixedPoint objects that are equal should have the same hash code.
  expect-equals h ((FixedPoint 2.2) + (FixedPoint 3.3)).hash-code
  // Two FixedPoint Objects that are not equal should not generally have the
  // same hash code
  expect h != (FixedPoint 5.51).hash-code
  // The number of decimals doesn't matter for equality.
  ["5.5", "5.50", "5.5000"].do: expect-equals h (FixedPoint it).hash-code
  ["-30", "-30.0", "-30.00"].do: expect-equals (FixedPoint "-30").hash-code (FixedPoint it).hash-code
  expect-equals 0 (FixedPoint "0.000").hash-code
  expect-equals "x" { (FixedPoint "1.50"): "x" }[FixedPoint "1.5"]

  test-float-comparison
  test-parse-all-digits
  test-overflow

test-float-comparison:
  // Multiplying these floats by 10000 or 100 doesn't give an integer.
  [["-71.4934", -71.4934], ["1.1", 1.1], ["4.35", 4.35], ["0.29", 0.29], ["1.15", 1.15]].do:
    fixed := FixedPoint it[0]
    number/float := it[1]
    expect fixed == number
    expect fixed <= number
    expect fixed >= number
    expect-not fixed < number
    expect-not fixed > number
    expect-equals 0 (fixed.compare-to number)
  expect (FixedPoint "4.35") < 4.350001
  expect (FixedPoint "4.35") > 4.349999

test-parse-all-digits:
  // A float can't represent these numbers.
  expect-equals 9007199254740993 (FixedPoint "90071992547409.93").value
  expect-equals "90071992547409.93" "$(FixedPoint "90071992547409.93")"
  expect-equals "-0.123456789012345678" "$(FixedPoint "-0.123456789012345678")"
  expect-equals "-0.05" "$(FixedPoint "-0.05")"
  expect-equals "-0.0500" "$(FixedPoint --decimals=4 "-0.05")"
  expect-equals "-3.25" "$(FixedPoint.parse "ab-3.25cd" 2 7)"
  // Superfluous digits are still rounded, and exponents are still accepted.
  expect-equals "3.142" "$(FixedPoint --decimals=3 "3.14159")"
  expect-equals "1500.00" "$(FixedPoint --decimals=2 "1.5e3")"
  expect-throw "FLOAT_PARSING_ERROR": FixedPoint "1.x"

test-overflow:
  max := "92233720368547758.07"
  expect-equals max "$(FixedPoint max)"
  expect-equals "-$max" "$(FixedPoint "-$max")"
  expect-equals "9.223372036854775807" "$(FixedPoint "9.223372036854775807")"
  expect-equals "$int.MAX" "$(FixedPoint "$int.MAX")"
  expect-equals int.MIN (FixedPoint "$int.MIN").value
  [
    "92233720368547758.08",
    "-92233720368547758.09",
    "92233720368547759.00",
    "9.223372036854775808",
    "$(int.MAX).5",
    "$(int.MIN).5",
  ].do: | str/string |
    expect-throw "OUT_OF_RANGE": FixedPoint str
  expect-throw "OUT_OF_RANGE": FixedPoint --decimals=2 "$int.MAX"

  expect-equals "92233720368547758.00" "$(FixedPoint 92233720368547758)"
  expect-throw "OUT_OF_RANGE": FixedPoint 92233720368547759
  expect-throw "OUT_OF_RANGE": FixedPoint int.MIN
  expect-equals int.MIN (FixedPoint --decimals=0 int.MIN).value

  expect-equals "9.000000000000000000" "$((FixedPoint "9.0").with --decimals=18)"
  expect-throw "OUT_OF_RANGE": (FixedPoint "10.0").with --decimals=18

check-div-mod value/FixedPoint divisor/int:
  dividend := (value / divisor).to-int
  remainder := value % divisor
  expect-equals
    value
    (FixedPoint dividend * divisor) + remainder
