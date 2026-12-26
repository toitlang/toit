// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A lack of memory while a task starts or ends doesn't end the process, and a finalizer
  that runs out of memory is called again.
*/

import expect show *

HEAP ::= 200_000

ballast/Cell? := null

class Cell:
  next/any
  data/any
  constructor .next .data=null:

fill-memory -> none:
  [10_000, 1_000, 100].do: | size/int |
    catch: while true: ballast = Cell ballast (ByteArray size)
  catch: while true: ballast = Cell ballast

main:
  test-finalizer
  test-tasks

test-finalizer:
  attempts := 0
  make-garbage::
    attempts++
    if attempts < 3: throw "OUT_OF_MEMORY"
  with-timeout --ms=10_000:
    while attempts < 3:
      ByteArray 20_000  // For the garbage collector.
      sleep --ms=1

make-garbage finalizer/Lambda -> none:
  add-finalizer (List 1) finalizer

test-tasks:
  set-max-heap-size_ HEAP
  ended := 0
  100.repeat:
    // There is enough memory for the new task, but there isn't any when it runs.
    task:: ended++
    fill-memory
    // This task might get an exception, too.
    catch: yield
    ballast = null
    yield
  sleep --ms=10
  expect-equals 100 ended
