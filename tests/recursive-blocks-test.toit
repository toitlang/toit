// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Recursive methods that take a block, and that call themselves from within
// other blocks. All activations of such a method can use the same block.

main:
  test-nested
  test-try
  test-finally

/** Calls itself with a block from inside another block. */
nested depth/int [block]:
  2.repeat: block.call depth + it
  if depth == 0: return
  nested depth - 1: | x |
    nested depth - 1: | y |
      block.call x + y

test-nested:
  calls := 0
  sum := 0
  nested 2: | x |
    calls++
    sum += x
  expect-equals 38 calls
  expect-equals 89 sum

/** The recursive call is inside of 'try' blocks. */
recursive value/any depth/int [block]:
  2.repeat: block.call it
  if depth == 0: return value
  try:
    try:
      null
    finally:
      recursive value depth - 1: | x |
        recursive x depth - 1: | y |
          value = "changed"
  finally:
    depth = 0
  return value

test-try:
  count := 0
  expect-equals "changed" (recursive 499 1: count++)
  expect-equals 2 count

/** Finally code that calls the block from inside a nested 'try'. */
in-finally depth/int [block]:
  try:
    block.call depth
  finally:
    try:
      if depth > 0:
        in-finally depth - 1: | x |
          block.call x + 10
    finally: | is-exception exception |
      try:
        null
      finally:
        null

test-finally:
  values := []
  in-finally 2: values.add it
  expect-equals [2, 11, 20] values
