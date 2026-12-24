// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that can't suspend because its stack overflows must not leave the ring
  of running tasks: it would run on alone, and the others never again.

A message handler suspends while the messages are being processed. The message
  processing of the suspending task then returns at once, so the call that
  transfers to the next task can be the first one for which the stack has no
  room.
*/

import expect show *
import monitor

TYPE ::= RESERVED-MESSAGE-TYPES_ + 1

/** Calls the $block with $n frames below it, $wide of them one word larger. */
descend n/int wide/int [block] -> none:
  if n == 0: block.call
  else if wide > 0: descend-wide n - 1 wide - 1 null block
  else: descend n - 1 0 block

descend-wide n/int wide/int extra [block] -> none:
  if n == 0: block.call
  else if wide > 0: descend-wide n - 1 wide - 1 extra block
  else: descend n - 1 0 block

class Handler implements SystemMessageHandler_:
  semaphore ::= monitor.Semaphore
  handled := 0
  overflows := 0
  lost := 0

  on-message type/int gid/int pid/int message/any -> none:
    self := Task_.current
    next := self.next-running_
    exception := catch: descend message[0] message[1]: semaphore.down
    if exception:
      expect-equals "STACK_OVERFLOW" exception
      overflows++
      if identical self self.next-running_:
        lost++
        // Links the rings again, so that the test can report it.
        self.previous-running_ = next.previous-running_
        self.next-running_ = next
        next.previous-running_.next-running_ = self
        next.previous-running_ = self
    handled++

main:
  handler := Handler
  set-system-message-handler_ TYPE handler
  attempt := : | n wide |
    before := handler.overflows
    count := handler.handled
    process-send_ Process.current.id TYPE [n, wide]
    yield
    if handler.handled == count: handler.semaphore.up
    while handler.handled == count: yield
    handler.overflows != before

  // Finds the depth at which the stack overflows.
  low := 0
  high := 1
  while not (attempt.call high 0):
    low = high
    high *= 2
  while high - low > 1:
    middle := (low + high) / 2
    if attempt.call middle 0: high = middle
    else: low = middle
  // Every alignment of the frames, from no overflow to one far from the end.
  for n := high - 3; n < high + 12; n++:
    12.repeat: attempt.call n it
  expect handler.overflows > 0
  expect-equals 0 handler.lost
