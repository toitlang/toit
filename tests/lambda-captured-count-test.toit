// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests that calling a lambda whose captured arguments don't match the
// number of values its method captures throws instead of corrupting the
// stack of the caller.

// Creates a lambda for the $method with the given captured $arguments.
// The arguments are not wrapped (`lambda__` only wraps an array when it is
// told that the lambda captures one value).
create-lambda method arguments -> Lambda:
  return lambda__ method arguments 0

main:
  test-one-captured
  test-two-captured

test-one-captured:
  x := [1, 2]
  lambda := :: x
  expect-list-equals [1, 2] lambda.call
  method := lambda.method_
  // The method captures one value. Pass three or none.
  expect-throw "INVALID_PROGRAM": (create-lambda method (Array_ 3: it)).call
  expect-throw "INVALID_PROGRAM": (create-lambda method (Array_ 0)).call
  // One captured value in an array is fine.
  expect-equals 42 (create-lambda method (Array_ 1: 42)).call
  // So is one value that isn't an array.
  expect-equals "foo" (create-lambda method "foo").call
  // The stack of the caller is intact.
  expect-list-equals [1, 2] x
  expect-list-equals [1, 2] lambda.call

test-two-captured:
  x := 1
  y := 2
  lambda := :: | z | x + y + z
  expect-equals 6 (lambda.call 3)
  method := lambda.method_
  expect-throw "INVALID_PROGRAM": (create-lambda method (Array_ 3: it)).call 3
  expect-throw "INVALID_PROGRAM": (create-lambda method (Array_ 1: 0)).call 3
  expect-throw "INVALID_PROGRAM": (create-lambda method 5).call 3
  expect-equals 13 ((create-lambda method (Array_ 2: 5)).call 3)
  expect-equals 6 (lambda.call 3)
