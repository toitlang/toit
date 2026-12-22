// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.hex
import expect show *
import io
import uuid show Uuid

main:
  test-flat-map
  test-glob
  test-replace
  test-format
  test-hex
  test-int-parse
  test-duration
  test-uuid

test-flat-map:
  // The replacement is longer than the whole string.
  expect-equals "😀" ("a".flat-map: 0x1f600)
  expect-equals "😀😀" ("ab".flat-map: 0x1f600)
  expect-equals "éé" ("a".flat-map: ['é', 'é'])
  expect-equals "😀long€" ("a".flat-map: ['😀', "long", '€'])

test-glob:
  // Escaped characters.
  expect ("a*b".glob "a\\*b")
  expect-not ("axb".glob "a\\*b")
  expect ("a\\b".glob "a\\\\b")
  expect ("aéb".glob "a\\éb")
  expect ("a?".glob "*\\?")
  expect-not ("ab".glob "a\\")
  expect-not ("a".glob "a\\")
  expect-not ("a\\".glob "a\\")

  // Compare with a simple implementation.
  alphabet := ["a", "b", "é"]
  pattern-alphabet := ["a", "b", "é", "?", "*", "*"]
  5000.repeat:
    str := (List (random 7): alphabet[random 3]).join ""
    pattern := (List (random 6): pattern-alphabet[random 6]).join ""
    expected := simple-glob str pattern
    if (str.glob pattern) != expected: throw "'$str' '$pattern' $expected"

  // The time must not be exponential in the number of stars.
  with-timeout --ms=5_000:
    expect-not (("a" * 200).glob ("*a" * 20) + "*b")

simple-glob str/string pattern/string -> bool:
  if pattern == "": return str == ""
  runes := []
  str.do --runes: runes.add it
  pattern-runes := []
  pattern.do --runes: pattern-runes.add it
  return simple-glob-runes runes pattern-runes

simple-glob-runes str/List pattern/List -> bool:
  if pattern.is-empty: return str.is-empty
  if pattern[0] == '*':
    (str.size + 1).repeat:
      if simple-glob-runes str[it..] pattern[1..]: return true
    return false
  if str.is-empty: return false
  if pattern[0] != '?' and pattern[0] != str[0]: return false
  return simple-glob-runes str[1..] pattern[1..]

test-replace:
  expect-throw "INVALID_ARGUMENT": "abc".replace --all "" "x"
  expect-equals "xabc" ("abc".replace "" "x")
  expect-equals "bc" ("aabac".replace --all "a" "")

test-format:
  expect-equals "-0005" "$(%05d -5)"
  expect-equals "00005" "$(%05d 5)"
  expect-equals "-02.5" "$(%05.1f -2.5)"
  expect-equals "-123456" "$(%05d -123456)"
  expect-equals "   -5" "$(%5d -5)"
  expect-equals "000-a" "$(%05s "-a")"
  expect-equals "-9223372036854775808" "$(%05d int.MIN)"
  expect-equals "-09223372036854775808" "$(%021d int.MIN)"

test-hex:
  expect-equals #[0x1] (hex.decode "1")
  expect-equals #[0xaB] (hex.decode "aB")
  ["-1", "+1", "1_", "g", "é"].do: | str/string |
    expect-throw "INTEGER_PARSING_ERROR": hex.decode str

test-int-parse:
  // Characters that take more than one byte.
  expect-equals -1 (int.parse "é" --radix=16 --if-error=: -1)
  expect-equals -1 (int.parse "1é" --radix=3 --if-error=: -1)
  // Data that is neither a string nor a byte array.
  data/io.Data := "xff10x".byte-slice 1 5
  expect-equals 0xff10 (int.parse data --radix=16)
  expect-equals 0b10 (int.parse ("10".byte-slice 0 2) --radix=2)

test-duration:
  ["5", "5s3", "5s 3", "-7"].do: | str/string |
    expect-throw "MISSING_UNIT": Duration.parse str
  expect-equals Duration.ZERO (Duration.parse "0")
  expect-throw "INVALID_CHARACTER": Duration.parse "5é"
  expect-throw "MISSING_VALUE": Duration.parse "5éms"

test-uuid:
  expect-null (Uuid.parse "é1234567-1234-1234-1234-123456789012" --if-error=: null)
  expect-null (Uuid.parse "123é4567-1234-1234-1234-12345678901" --if-error=: null)
