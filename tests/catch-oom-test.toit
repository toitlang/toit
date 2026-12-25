// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that runs out of memory again and again must let the tasks run that could
  release the memory.

It catches the exception and tries again. If it runs out of memory before it gets to
  its $sleep, then it never waits. The other tasks waited forever, even if they only
  needed a timer.
*/

import expect show *

HEAP ::= 200_000
STACK-DEPTHS ::= 12

ballast/Cell? := null

class Cell:
  next/any
  data/any
  constructor .next .data:

/** Fills the heap, and then releases a little bit. */
fill-memory -> none:
  catch: while true: ballast = Cell ballast (ByteArray 80)
  40.repeat: ballast = ballast.next

main:
  set-max-heap-size_ HEAP
  test: | needs-memory/Lambda | catch: needs-memory.call
  // The variant with blocks.
  test: | needs-memory/Lambda | catch --unwind=(: false): needs-memory.call

  // How much stack is left when the memory is full depends on the depth of the stacks.
  // Handling the exception must work with any.
  STACK-DEPTHS.repeat: | depth/int |
    10.repeat: | main-depth/int | call-at-depth main-depth: test-depth depth

test [try-to] -> none:
  is-released := false
  task::
    while not is-released:
      // Afterwards this task has a timer, and a stack that is big enough to sleep.
      sleep --ms=10
      fill-memory
      // Can still fail. Then try again.
      if not (catch: sleep --ms=100): is-released = true
      ballast = null

  // Created only once, as that needs memory outside of the 'catch'.
  needs-memory := ::
    ByteArray 20_000
    sleep --ms=1
  attempts := 0
  with-timeout --ms=20_000:
    while not is-released:
      exception := try-to.call needs-memory
      if exception: attempts++
  // Otherwise this test doesn't test anything.
  expect attempts > 0

call-at-depth depth/int [block] -> none:
  if depth > 0: call-at-depth (depth - 1) block
  else: block.call

test-depth depth/int -> none:
  is-released := false
  is-done := false
  task::
    // A new task, so that its stack is small.
    catch: retry depth (:: is-released)
    is-done = true

  task::
    sleep --ms=2
    // Without releasing anything afterwards.
    catch: while true: ballast = Cell ballast (ByteArray 2000)
    catch: while true: ballast = Cell ballast (ByteArray 80)
    catch: while true: ballast = Cell ballast null
    // Sleeping can fail, too. Don't try it forever, as nobody else releases the memory.
    for i := 0; i < 3; i++:
      if not (catch: sleep --ms=30): break
    ballast = null
    is-released = true

  // Doesn't end if a task was lost.
  while not is-done: catch: sleep --ms=20
  ballast = null
  while not is-released: catch: sleep --ms=5
  sleep --ms=5

retry depth/int is-released/Lambda -> none:
  if depth > 0:
    retry (depth - 1) is-released
    return
  while not is-released.call: catch: use-memory

use-memory -> none:
  ByteArray 20_000
  sleep --ms=1
