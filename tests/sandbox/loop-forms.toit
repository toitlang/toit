// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The loop forms of the language and the core library, with their results.

The verifier rule `loop_calls` (docs/sandbox-guarantee.md, section 7,
  item 12) requires the target of a loop step (LOOP_REPEAT, LOOP_ARRAY) to be
  an INVOKE_BLOCK. The compiler emits a loop step only in the library's
  `SmallInteger_.repeat` and `Array_.do_`, where the step's target is the
  call of the block parameter; a block is always its own method, never
  inlined. So every form here is accepted for untrusted programs, and each
  iteration has a checked point: the block call, or the backward branch of
  a `while` or `for` loop.

Used by loop-forms-test (an untrusted container, the default optimization
  level) and loop-forms-opt-test (compiled at -O1 and -O2, run untrusted).
*/

import expect show *

foo x/int -> int: return x + 1

repeat-with-return -> int:
  sum := 0
  10.repeat:
    if it == 5: return sum
    sum += it
  return -1

array-do -> int:
  a := Array_ 10 1
  sum := 0
  a.do: sum += it
  return sum

check-loop-forms -> none:
  sum := 0
  10.repeat: sum += it
  expect-equals 45 sum

  n := 10
  sum = 0
  n.repeat: sum += foo it
  expect-equals 55 sum

  sum = 0
  10.repeat: | i | sum += i
  expect-equals 45 sum

  // A block in a variable is still a block (blocks are not values).
  sum = 0
  b := : | i | sum += i
  10.repeat b
  expect-equals 45 sum

  sum = 0
  10.repeat: | i | 10.repeat: | j | sum += i * j
  expect-equals 2025 sum

  10.repeat: null

  sum = 0
  10.repeat:
    if it % 2 == 0: continue.repeat
    sum += it
  expect-equals 25 sum

  // Non-local exits: a return from the block, and an exception.
  expect-equals 10 repeat-with-return
  count := 0
  exception := catch:
    10.repeat:
      if it == 3: throw "STOP"
      count++
  expect-equals "STOP" exception
  expect-equals 3 count

  expect-equals 10 array-do

  sum = 0
  [1, 2, 3].do: sum += it
  expect-equals 6 sum

  sum = 0
  (List 10 1).do: sum += it
  expect-equals 10 sum

  // A list above the arraylet size (LargeArray_.do_: a repeat over the
  // arraylets, each an Array_.do_).
  sum = 0
  (List 1234 1).do: sum += it
  expect-equals 1234 sum

  reversed := []
  [1, 2, 3].do --reversed: reversed.add it
  expect-equals [3, 2, 1] reversed

  sum = 0
  #[1, 2, 3].do: sum += it
  expect-equals 6 sum

  sum = 0
  (ByteArray 10 --initial=2).do: sum += it
  expect-equals 20 sum

  sum = 0
  "abc".do: sum += it
  expect-equals 294 sum

  sum = 0
  {1: 2, 3: 4}.do: | k v | sum += k + v
  expect-equals 10 sum

  sum = 0
  {1, 2, 3}.do: sum += it
  expect-equals 6 sum

  deque := Deque
  deque.add 1
  deque.add 2
  sum = 0
  deque.do: sum += it
  expect-equals 3 sum

  sum = 0
  for i := 0; i < 10; i++:
    if i == 2: continue
    if i == 8: break
    sum += i
  expect-equals 26 sum

  sum = 0
  i := 0
  while true:
    i++
    if i % 2 == 0: continue
    if i > 9: break
    sum += i
  expect-equals 25 sum

  // Library loops built on the above.
  expect-equals 6 ([1, 2, 3].reduce: | a b | a + b)
  expect-equals [2, 4] ([1, 2].map: it * 2)
  expect ([1, 2, 3].any: it == 2)
  expect ([1, 2, 3].every: it > 0)

main:
  check-loop-forms
  print "LOOP-FORMS-OK"
