// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests variables of blocks and lambdas that are captured by another lambda and
// that are modified.

main:
  test-block-parameter
  test-block-it
  test-block-typed
  test-block-locals-afterwards
  test-lambda-parameter
  test-lambda-it
  test-nested
  test-every-call-has-its-own

test-block-parameter:
  results := []
  [1, 2].do: | x |
    x += 10
    increment := :: x++
    results.add x
    increment.call
    results.add x
  expect-equals [11, 12, 12, 13] results

test-block-it:
  results := []
  [1, 2].do:
    it += 10
    // The inner lambda has an explicit parameter, so it captures the enclosing block's 'it'.
    inc := :: | d | it += d
    results.add it
    inc.call 100
    results.add it
  expect-equals [11, 111, 12, 112] results

  results = []
  [1, 2].do: | x |
    x++
    x++
    results.add x
    results.add (:: x)
  expect-equals 3 results[0]
  expect-equals 3 results[1].call
  expect-equals 4 results[2]
  expect-equals 4 results[3].call

test-block-typed:
  results := []
  foo 5 "str": | x/int y/string |
    x += 10
    change := ::
      x *= 2
      y = "$y-$x"
    change.call
    change.call
    results.add x
    results.add y
  expect-equals [60, "str-30-60"] results

foo x y [block]:
  block.call x y

// The boxes for the variables of the block must not have an impact on
// variables of the surrounding method.
test-block-locals-afterwards:
  2.repeat: | x |
    x = 0
    :: x
  y := 1
  increment := :: y++
  increment.call
  expect-equals 2 y

test-lambda-parameter:
  lambda := :: | x y |
    x += 10
    increment := :: x++; y = x
    increment.call
    [x, y]
  expect-equals [12, 12] (lambda.call 1 2)

test-lambda-it:
  lambda := ::
    it += 10
    x := it
    (:: | y | it += y).call x
    it
  // The inner lambda has a named parameter. It thus uses the outer 'it'.
  expect-equals 22 (lambda.call 1)

test-nested:
  results := []
  3.repeat: | x |
    2.repeat: | y |
      x += y
      add := ::
        more := :: x += 100; y++
        more.call
        more.call
      add.call
      results.add [x, y]
  expect-equals
      [[200, 2], [401, 3], [201, 2], [402, 3], [202, 2], [403, 3]]
      results

test-every-call-has-its-own:
  lambdas := []
  3.repeat: | x |
    x *= 10
    lambdas.add (:: x++)
  expect-equals [0, 10, 20] (lambdas.map: it.call)
  expect-equals [1, 11, 21] (lambdas.map: it.call)
