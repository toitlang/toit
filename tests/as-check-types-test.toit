// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// The types of an outer local at a failing 'as' check must reach the code after
// the 'catch', even if the check could also succeed.

class A:
  foo -> int: return 499

main args:
  test-catch args
  test-finally args

test-catch value/any:
  x/any := null
  a := A
  catch:
    x = a
    value as string
    x = null
  expect-not-null x
  result := null
  if x: result = x.foo
  expect-equals 499 result

test-finally value/any:
  x/any := null
  a := A
  result := null
  catch:
    try:
      x = a
      value as string
      x = null
    finally:
      if x: result = x.foo
  expect-equals 499 result
