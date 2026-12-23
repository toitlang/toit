// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests that variables can be initialized after code paths that don't continue.

main:
  expect-equals 1 (after-return true)
  expect-equals 2 (after-return false)
  expect-throw "x": after-throw true
  expect-equals 2 (after-throw false)
  expect-equals [1, 3] (after-continue 4)
  expect-equals [0, 1] (after-break 2)
  expect-equals 7 (in-loop 7)
  expect-equals 5 (in-block: true)
  expect-equals 6 (in-block: false)

  expect-equals 3 (A 3).field
  expect-throw "negative": A -1

after-return condition:
  x ::= ?
  if condition: return 1
  x = 2
  return x

after-throw condition:
  x/int ::= ?
  if condition: throw "x"
  x = 2
  return x

after-continue count:
  result := []
  for i := 0; i < count; i++:
    x := ?
    if i % 2 == 0: continue
    else: x = i
    result.add x
  return result

after-break count:
  result := []
  i := 0
  while true:
    x ::= ?
    if i == count:
      break
    else if i < 0:
      return null
    x = i++
    result.add x
  return result

in-loop y:
  while true:
    x := ?
    try:
      if y == 7: x = y
      else: throw "bad"
      return x
    finally:
      y++

in-block [block]:
  x ::= ?
  if block.call: return 5
  x = 6
  return x

class A:
  field ::= ?
  constructor x:
    if x < 0: throw "negative"
    field = x
