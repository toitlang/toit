// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that waits in a monitor stays in the monitor's list when it handles a
  message, and the handler fails in the same monitor.

A suspending task is already in the list when it processes the messages. The
  handler of an RPC reply enters the monitor in which the callers wait, so
  a caller often enters the monitor it waits in. An error there (OUT_OF_MEMORY
  or, here, a timeout) must not end the wait of the task: it would never be
  resumed again. (With OUT_OF_MEMORY, rpc-reply-oom-tasks-test showed this.)
*/

import expect show *
import monitor

/** Polls the $semaphore. */
class PollingHandler implements SystemMessageHandler_:
  semaphore/monitor.Semaphore
  exception := null

  constructor .semaphore:

  on-message type/int gid/int pid/int message/any -> none:
    // The deadline has passed before the wait starts.
    exception = catch: with-timeout --us=0: semaphore.down

main:
  semaphore := monitor.Semaphore
  handler := PollingHandler semaphore
  // Replies are handled by the task that processes the messages.
  set-system-message-handler_ SYSTEM-RPC-REPLY_ handler

  is-done := false
  task::
    process-send_ Process.current.id SYSTEM-RPC-REPLY_ [0]
    // Handles the message when it is in the list of the semaphore.
    semaphore.down
    is-done = true
  while not handler.exception: yield
  expect-equals DEADLINE-EXCEEDED-ERROR handler.exception
  expect-not is-done

  semaphore.up
  10.repeat: yield
  expect is-done
