// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
A notification that arrives after its resource was closed, but before its
  state was disposed, must not end the process.

Closing a resource sends a last notification to its state
  (`EventSource::unregister_resource` wakes the waiters). If the state isn't
  disposed before the message processing handles that notification, reading
  the state of the closed resource (a cleared proxy) fails with
  ALREADY_CLOSED. That exception escaped the message processing into
  whatever task yielded and ended the process: on a classic ESP32 (whose
  sockets are proxies), the sandbox network provider, a trusted container,
  ended with "Uncaught exception: ALREADY_CLOSED" in `read-state_` during a
  TLS test. Now the state is treated as disposed: its waiters get 0.

The test closes a timer's resource behind the back of a state for it and
  delivers the notification the way the message processing does
  (`notify_`), with a task waiting on the state.
*/
main:
  timer := Timer_
  state := monitor.ResourceState_ timer-resource-group_ timer.timer_
  waiter-result := null
  task::
    waiter-result = state.wait-for-state 0xff
  // Let the waiter wait.
  sleep --ms=10
  timer.close  // Closes the resource; the state isn't disposed.
  state.notify_  // Threw ALREADY_CLOSED.
  expect-null state.resource
  with-timeout --ms=5_000:
    while waiter-result == null: sleep --ms=1
  expect-equals 0 waiter-result
  state.dispose  // Nothing left to dispose.
  print "OK"
