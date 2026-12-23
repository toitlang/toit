// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Compares $string.index-of with a simple search.
*/

main:
  set-random-seed "string-search"
  test-random
  test-slices
  test-long

simple-index-of str/string needle/string from/int to/int -> int:
  for i := from; i <= to - needle.size; i++:
    if str.matches needle --at=i: return i
  return -1

random-string size/int -> string:
  result := ""
  // Few different characters, so that there are many partial matches. The
  // characters 'é' and 'è' start with the same byte.
  size.repeat: result += ["a", "b", "é", "è"][random 4]
  return result

check str/string needle/string from/int to/int:
  expected := simple-index-of str needle from to
  expect-equals expected (str.index-of needle from to)
  expect-equals (expected >= 0) (str.contains needle from to)
  if expected < 0:
    expect-identical str (str.index-of needle from to --if-absent=: it)

test-random:
  500.repeat:
    str := random-string (random 20)
    needle := random-string (random 4)
    from := random (str.size + 1)
    to := from + (random (str.size - from + 1))
    check str needle from to

test-slices:
  str := random-string 60
  50.repeat:
    from := random str.size
    to := from + (random (str.size - from + 1))
    while from > 0 and not str[from]: from--
    while to < str.size and not str[to]: to++
    slice := str[from..to]
    needle := random-string 1 + (random 2)
    check slice needle 0 slice.size

  digits := "0123456789" * 10
  // The needle is in the string, but not in the slice.
  expect-equals -1 (digits[..45].index-of "56" 40)
  expect-equals 40 (digits[5..50].index-of "5" 31)

test-long:
  str := "abc" * 3000 + "abd"
  expect-equals 9000 (str.index-of "abd")
  expect-equals 9002 (str.index-of "d")
  expect-equals -1 (str.index-of "d" 0 9002)
  expect-equals -1 (str.index-of "e")
  expect-equals 3001 (str.split "ab").size - 1
