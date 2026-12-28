// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that `defer` can still be used as identifier.

The compiler warns about these uses, but they must continue to work.
*/

class A:
  defer := 1
  with-parameter --defer: return defer + 1

  method [block]:
    // A field with a statement of the same name.
    defer: defer++
    return block.call defer

class B:
  defer [block]:
    return block.call 42

defer --value [block]:
  return block.call value

defer x:
  return x is Lambda ? x.call : x + 1

main:
  a := A
  expect-equals 1 a.defer
  a.defer = 41
  expect-equals 42
      a.with-parameter --defer=41
  expect-equals 41
      a.method: it
  expect-equals 42 a.defer
  b := B
  expect-equals 43 (b.defer: it + 1)

  expect-equals 6
      defer 5
  result := null
  defer --value=499: result = it
  expect-equals 499 result
  defer:: result = "lambda"
  expect-equals "lambda" result
  test-local

test-local:
  defer := 3
  defer++
  if true:
    // The statement wins, even if there is a local with the same name.
    defer: defer *= 10
    defer++
  expect-equals 50 defer
  m := { defer: 1 }
  expect-equals 1 m[50]
