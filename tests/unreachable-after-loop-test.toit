// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests code that can't be reached because of an endless loop.
// The functions that are only called there don't exist in the optimized
// program.

unused x: return x + 1
unused2 x: return x + 2
unused-global := unused 499

run [block]: return block.call
run-lambda lambda/Lambda: return lambda.call 1

main:
  test-block
  test-lambda
  test-nested-block
  test-conditional-value
  test-conditional-argument
  test-if

test-block:
  count := 0
  result := run:
    offset := 20
    while true:
      count++
      if count > 5: continue.run offset + count
    unused count
  expect-equals 26 result

  result = run:
    while true:
      count++
      if count > 10: continue.run count
    unused-global
  expect-equals 11 result

test-lambda:
  result := run-lambda:: | x |
    while true:
      x++
      if x > 5: continue.run-lambda x
    unused x
  expect-equals 6 result

test-nested-block:
  expect-equals 53 (nested-block 3)

nested-block x:
  y := 1
  run:
    while true:
      y++
      if y == 50: return x + y
    unused (unused y)
  return 0

test-conditional-value:
  expect-equals 5 conditional-value

conditional-value:
  n := 0
  while true:
    n++
    if n == 5: return n
  x := n > 3 ? unused n : unused2 n
  return x

test-conditional-argument:
  expect-equals 5 conditional-argument

conditional-argument:
  n := 0
  while true:
    n++
    if n == 5: return n
  return run: [n > 3 ? unused n : unused2 n]

test-if:
  expect-equals 5 conditional-statement

conditional-statement:
  n := 0
  while true:
    n++
    if n == 5: return n
  if n > 3: unused n
  else: unused2 n
  return unused-global
