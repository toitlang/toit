// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Checks for 'any' always succeed, but the expression must still be evaluated.

counter := 0

count -> int:
  counter++
  return counter

lazy-value := count
lazy-value2 := count

fail: throw "failed"

main:
  expect (count is any)
  expect-equals 1 counter

  expect-not (count is not any)
  expect-equals 2 counter

  count is any
  expect-equals 3 counter

  // The initializer of a global has side effects too.
  expect (lazy-value is any)
  expect-equals 4 counter
  lazy-value2 is any
  expect-equals 5 counter

  expect-throw "failed": fail is any
  expect-throw "failed": expect (fail is any)

  local := 499
  expect (local is any)
  expect (null is any)
  local is any
  expect-equals 5 counter

  if count is any: counter += 10
  expect-equals 16 counter
