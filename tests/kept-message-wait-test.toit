// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A wait that was resumed by a kept message doesn't fail when that message has
  been handled meanwhile, also if the next message is kept then.

A message that can't be handled for lack of memory is kept and handled again
  (process-messages_). A task that it resumes again and again gets
  OUT_OF_MEMORY, so that some task learns about it. Here another task brings
  back the memory for the first message, but not for the second one. The next
  round decides about that one.
*/

import expect show *
import monitor

import .message-error-util

main:
  run-in-process: | main-pid | spawn:: run-test main-pid:: test it

/** Resumes the tasks that wait in the $semaphore, then runs out of memory. */
class ResumingHandler implements SystemMessageHandler_:
  semaphore/monitor.Semaphore
  // The number of messages that can be handled.
  room/int := 0
  failed/int := 0

  constructor .semaphore:

  on-message type/int gid/int pid/int message/any -> none:
    semaphore.notify_
    if room == 0:
      failed++
      throw "OUT_OF_MEMORY"
    room--

/** Lets the next task run, without processing messages. */
transfer -> none:
  task-transfer-to_ Task_.current.next-running_ false

test errors/MessageErrors -> none:
  semaphore := monitor.Semaphore
  handler := ResumingHandler semaphore
  set-system-message-handler_ SYSTEM-RPC-REPLY_ handler

  is-done := false
  exception := null
  task::
    exception = catch: semaphore.down
    is-done = true
  // Lets the task wait.
  yield

  2.repeat: errors.request
  // Both messages arrive.
  deadline := Time.monotonic-us + 5 * DELAY-MS_ * 1_000
  while Time.monotonic-us < deadline: null

  // The first message is kept. It resumes the waiting task.
  // (The task that handles it doesn't end: it would handle it again then.)
  task::
    process-messages_ --out-of-memory-error=false
    while not is-done: transfer
  while handler.failed == 0: transfer
  // The waiting task handles the message again. It is resumed by it, and lets
  // this task run.
  while handler.failed == 1: transfer
  first := deferred-message_
  handler.room = 1
  process-messages_ --out-of-memory-error=false
  expect-not (identical first deferred-message_)
  // The waiting task has to wait again, now with the second message.
  failed := handler.failed
  while handler.failed == failed and not is-done: transfer
  expect-not is-done
  handler.room = 1
  semaphore.up
  while not is-done: transfer
  expect-null exception
