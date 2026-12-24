// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Runs tests in which the message processing throws OUT_OF_MEMORY in a task
  that is suspending.
*/

import expect show *
import monitor

REQUEST-TYPE_ ::= 650
RESULT-TYPE_ ::= 651

// Time for the task that requested the error to suspend, and for the tasks
// that run then to suspend, too.
DELAY-MS_ ::= 100

/**
The handler of the RPC replies of the test's process: throws OUT_OF_MEMORY
  (as the real one does when it can't grow the stack or allocate) until it
  is told to stop. The message is then kept and handled again.
*/
class MessageErrors implements SystemMessageHandler_:
  main-pid_/int
  is-failing_/bool := true

  constructor .main-pid_:

  /**
  Requests a message that can't be handled. It arrives after a short time, so
    that the last running task has suspended and gets the error.
  */
  request -> none:
    process-send_ main-pid_ REQUEST-TYPE_ null

  /** Stops failing, and handles the message. */
  stop -> none:
    is-failing_ = false
    process-messages_

  on-message type/int gid/int pid/int message/any -> none:
    if is-failing_: throw "OUT_OF_MEMORY"

class MainHandler_ implements SystemMessageHandler_:
  result/monitor.Latch ::= monitor.Latch

  on-message type/int gid/int pid/int message/any -> none:
    if type == REQUEST-TYPE_:
      sleep --ms=DELAY-MS_
      process-send_ pid SYSTEM-RPC-REPLY_ [0]
    else:
      result.set message

/**
Calls the $spawn block with the ID of this process. The block must spawn a
  process that calls $run-test with that ID. Returns when the test has ended.
*/
run-in-process [spawn] -> none:
  handler := MainHandler_
  set-system-message-handler_ REQUEST-TYPE_ handler
  set-system-message-handler_ RESULT-TYPE_ handler
  spawn.call Process.current.id
  expect-equals "ok" (with-timeout --ms=10_000: handler.result.get)

/**
Runs the $test in this process, with a $MessageErrors object. The $test must
  not use RPCs before it has called $MessageErrors.stop (and so must not
  print).
*/
run-test main-pid/int test/Lambda -> none:
  errors := MessageErrors main-pid
  real-handler := system-message-handlers_.get SYSTEM-RPC-REPLY_
  set-system-message-handler_ SYSTEM-RPC-REPLY_ errors
  test.call errors
  if real-handler: set-system-message-handler_ SYSTEM-RPC-REPLY_ real-handler
  else: clear-system-message-handler_ SYSTEM-RPC-REPLY_
  process-send_ main-pid RESULT-TYPE_ "ok"
