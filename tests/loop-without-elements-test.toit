// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests that the code after a loop is reached, if the block of the loop never
// returns normally, but isn't called.

main:
  test-repeat
  test-catch
  expect-equals 1 (first-byte #[1, 2])
  expect-equals "empty" (first-byte #[])
  expect-equals 1 (first-in-array (Array_ 2 1))
  expect-equals "empty" (first-in-array (Array_ 0 1))
  expect-equals 1 (first [1, 2])
  expect-equals "empty" (first [])
  expect-equals 1 (first {1, 2})
  expect-equals "empty" (first {})

test-repeat:
  reached := false
  0.repeat: throw "not reached"
  reached = true
  expect reached

test-catch:
  reached := false
  exception := catch:
    0.repeat: (null as any) as string
    reached = true
  expect-null exception
  expect reached

first-byte bytes/ByteArray:
  bytes.do: return it
  return "empty"

first-in-array array/Array_:
  array.do: return it
  return "empty"

first collection/Collection:
  collection.do: return it
  return "empty"
