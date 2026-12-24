// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests $int.parse for numbers that are close to the limits of integers.
*/

main:
  for radix := 2; radix <= 36; radix++:
    test-limits radix
    test-invalid-character radix
  expect-equals "INTEGER_PARSING_ERROR" (parse "0b$("1" * 62)!" null)

/** Returns the parsed number, or the error that was given to the block. */
parse str/string radix/int? -> any:
  return int.parse str --radix=radix --if-error=: | error | return error

/** Adds 1 to the digits in $str. */
increment str/string radix/int -> string:
  // The leading 0 catches the last carry.
  digits := "0$str".to-byte-array
  for i := digits.size - 1; true; i--:
    digit := (int.parse digits[i..i + 1] --radix=radix) + 1
    digits[i] = ((digit % radix).to-string --radix=radix)[0]
    if digit != radix: return digits.to-string

test-limits radix/int:
  max := int.MAX.to-string --radix=radix
  expect-equals int.MAX (parse max radix)
  expect-equals -int.MAX (parse "-$max" radix)

  too-big := increment max radix
  expect-equals int.MIN (parse "-$too-big" radix)
  // Go far enough to change the second to last digit.
  (2 * radix).repeat:
    expect-equals "OUT_OF_RANGE" (parse too-big radix)
    too-big = (increment too-big radix).trim --left "0"
    expect-equals "OUT_OF_RANGE" (parse "-$too-big" radix)

test-invalid-character radix/int:
  digits := int.MAX.to-string --radix=radix
  // Replace the characters one by one.
  digits.size.repeat: | i/int |
    ["!", "/", ":", "@", "[", "`", "{"].do: | invalid/string |
      str := "$digits[..i]$invalid$digits[i + 1..]"
      expect-error (parse str radix)
      expect-error (parse "-$str" radix)

expect-error result:
  // A number can be too big and have an invalid character at the same time.
  expect (result == "INTEGER_PARSING_ERROR" or result == "OUT_OF_RANGE")
