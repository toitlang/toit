// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The tasks of the SDK that run finalizers and message handlers don't end the
  process if there isn't enough memory for a message that arrives while they
  wait for more work. Nobody could catch an exception from that.

The same is true for a task that has ended: it handles messages until another
  task can do that.

A handler that fails for other reasons isn't called again.
*/

import core.message_ show *
import expect show *
import monitor

/** Runs out of memory once, like a handler that can't grow its stack. */
class FailingHandler implements SystemMessageHandler_:
  fail := false
  handled := 0

  on-message type/int gid/int pid/int message/any -> none:
    if type == SYSTEM-EXTERNAL-NOTIFICATION_:
      // Runs in the task for message handlers. Let the main task finish its round of
      // message processing first.
      sleep --ms=10
      send-failing-message this
      return
    if fail:
      fail = false
      throw "OUT_OF_MEMORY"
    handled++

/** Sends a message whose handler fails as soon as the current task waits or ends. */
send-failing-message handler/FailingHandler -> none:
  handler.fail = true
  process-send_ Process.current.id SYSTEM-RPC-REPLY_ [0, false, 0]

class Garbage:

make-garbage handler/FailingHandler -> none:
  add-finalizer Garbage:: send-failing-message handler

CASES ::= 3

main:
  // If one of the processes ends because of an exception, then this program ends with
  // an error, too.
  CASES.repeat: | case/int | spawn:: run case
  test-other-exception

run case/int -> none:
  handler := FailingHandler
  set-system-message-handler_ SYSTEM-RPC-REPLY_ handler
  set-system-message-handler_ SYSTEM-EXTERNAL-NOTIFICATION_ handler
  if case == 0:
    make-garbage handler
  else if case == 1:
    process-send_ Process.current.id SYSTEM-EXTERNAL-NOTIFICATION_ []
  else:
    task:: send-failing-message handler
  with-timeout --ms=20_000:
    while handler.handled == 0:
      ByteArray 10_000  // For the garbage collector.
      // This task might get the exception instead.
      catch --unwind=(: it != "OUT_OF_MEMORY"): sleep --ms=1
  // The message was handled, although that failed at first.
  expect-equals 1 handler.handled

/** A handler that ends the task that runs it. */
class CancelingHandler implements SystemMessageHandler_:
  calls := 0

  on-message type/int gid/int pid/int message/any -> none:
    calls++
    Task.current.cancel
    throw CANCELED-ERROR

test-other-exception -> none:
  handler := CancelingHandler
  set-system-message-handler_ SYSTEM-EXTERNAL-NOTIFICATION_ handler
  process-send_ Process.current.id SYSTEM-EXTERNAL-NOTIFICATION_ []
  3.repeat: sleep --ms=5
  expect-equals 1 handler.calls
