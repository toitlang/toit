// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that runs out of memory while it waits for a monitor must not stay in the
  list of the waiting tasks.

When the task later waited for something else, the list lost the tasks behind
  it. They then waited forever for a monitor that was free.

A monitor method that has done its work must not throw either, just because it handles
  a message at its end. Its result would be lost.
*/

import core.message_ show *
import expect show *
import monitor

/** Runs out of memory once, like a handler that can't grow its stack. */
class FailingHandler implements SystemMessageHandler_:
  fail := false

  on-message type/int gid/int pid/int message/any -> none:
    if not fail: return
    fail = false
    throw "OUT_OF_MEMORY"

main:
  handler := FailingHandler
  set-system-message-handler_ SYSTEM-RPC-REPLY_ handler
  test-result handler
  test-waiting handler
  // Also ends tasks that hang.
  exit 0

test-result handler/FailingHandler -> none:
  channel := monitor.Channel 1
  channel.send 42
  handler.fail = true
  process-send_ Process.current.id SYSTEM-RPC-REPLY_ [0, false, 0]
  // Handles the message when it already has the value.
  expect-equals 42 channel.receive
  expect-not handler.fail
  // The message is handled again.
  sleep --ms=1

test-waiting handler/FailingHandler -> none:
  mutex := monitor.Mutex
  release := monitor.Latch
  other := monitor.Latch
  exception := null
  is-woken := false

  task:: mutex.do: release.get
  yield

  first := task::
    // The message is handled while this task is suspended to wait for the mutex.
    handler.fail = true
    process-send_ Process.current.id SYSTEM-RPC-REPLY_ [0, false, 0]
    exception = catch: mutex.do: null
    // Waits in the list of another monitor.
    other.get
  yield

  second := task::
    mutex.do: null
    is-woken = true
  sleep --ms=20
  expect-equals "OUT_OF_MEMORY" exception

  other.set null
  sleep --ms=20
  release.set null
  sleep --ms=200
  expect is-woken
