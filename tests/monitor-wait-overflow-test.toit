// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task whose wait ends with an error is no longer in the list of the tasks
  that wait, wherever in the wait the error comes from.

Waits with the stack almost full, at every depth and word offset of a window
  that covers all calls of a wait. So the stack overflows in each of them,
  also in the calls right after the task was linked into the list. (When the
  heap is full, a stack that can't grow gives OUT_OF_MEMORY at the same
  places.)
*/

import expect show *
import monitor

/**
Recurses $n levels, the first $wide of them in frames that are one word
  larger, and calls the $block at the bottom.
*/
descend n/int wide/int [block] -> none:
  if n == 0: block.call
  else if wide > 0: descend-wide n - 1 wide - 1 null block
  else: descend n - 1 0 block

descend-wide n/int wide/int extra [block] -> none:
  if n == 0: block.call
  else if wide > 0: descend-wide n - 1 wide - 1 extra block
  else: descend n - 1 0 block

/** Whether calling $target below $n levels overflows the stack. */
overflows n/int wide/int target/Lambda -> bool:
  exception := catch: descend n wide: target.call
  if exception == "STACK_OVERFLOW": return true
  if exception: expect-equals DEADLINE-EXCEEDED-ERROR exception
  return false

// The levels between the first overflow, in the deepest call of a wait, and
// the last one, before the wait starts. A generous guess: the frames of
// $descend are smaller than those of a wait.
LEVELS ::= 25
// More words than a frame of $descend takes.
WIDTHS ::= 12

main:
  semaphore := monitor.Semaphore
  mutex := monitor.Mutex
  signal := monitor.Semaphore
  task:: mutex.do: signal.down
  // Lets the task take the mutex.
  yield
  owner := mutex.owner_
  expect-not-null owner

  check := ::
    self := Task_.current
    expect-null semaphore.owner_
    expect-identical owner mutex.owner_
    [semaphore, mutex, sleeper_].do: | monitor/__Monitor__ |
      expect-null monitor.await-head_
      expect-null monitor.await-tail_
      expect-null monitor.waiters-head_
      expect-null monitor.waiters-tail_
    expect-null self.next-blocked_
    expect-null self.monitor_
    expect-null self.deadline_

  // Waits for a condition, for the monitor, and for the time.
  sweep check:: with-timeout --us=10: semaphore.down
  sweep check:: with-timeout --us=10: mutex.do: unreachable
  sweep check:: sleep (Duration --us=10)

  signal.up
  mutex.do: null
  semaphore.up
  semaphore.down

sweep check/Lambda target/Lambda -> none:
  // The shallowest depth at which the target overflows.
  low := 0
  high := 1
  while not (overflows high 0 target):
    low = high
    high *= 2
  while high - low > 1:
    middle := (low + high) / 2
    if overflows middle 0 target: high = middle
    else: low = middle
  check.call
  count := 0
  for n := high - 1; n < high + LEVELS; n++:
    WIDTHS.repeat: | wide |
      if overflows n wide target: count++
      check.call
  expect count >= (LEVELS - 1) * WIDTHS
