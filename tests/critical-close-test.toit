// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Tests $critical-close-do_, which the peripheral libraries use for their `close` methods.
*/

main:
  test-after-timeout
  test-canceled
  test-far-deadline
  test-stuck

/** Starts a task that keeps the mutex for the given time. */
hold mutex/monitor.Mutex --ms/int -> none:
  task --background:: mutex.do: sleep --ms=ms
  yield

test-after-timeout:
  mutex := monitor.Mutex
  hold mutex --ms=200
  is-closed := false
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=20:
      try:
        sleep --ms=10_000
      finally:
        critical-close-do_: mutex.do: is-closed = true
  expect is-closed

test-canceled:
  mutex := monitor.Mutex
  hold mutex --ms=200
  is-closed := false
  done := monitor.Latch
  closer := task::
    try:
      sleep --ms=10_000
    finally:
      critical-close-do_: mutex.do: is-closed = true
      critical-do: done.set true
  sleep --ms=20
  closer.cancel
  with-timeout --ms=5_000: done.get
  expect is-closed

/** The time that is left doesn't get shorter. The deadline can be very far away. */
test-far-deadline:
  mutex := monitor.Mutex
  hold mutex --ms=100
  is-closed := false
  with-timeout (Duration --h=1_000_000):
    critical-close-do_: mutex.do: is-closed = true
  expect is-closed

/** The other task never finishes. */
test-stuck:
  mutex := monitor.Mutex
  hold mutex --ms=1_000_000
  start := Time.monotonic-us
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=20:
      critical-close-do_: mutex.do: unreachable
  duration := Duration --us=(Time.monotonic-us - start)
  expect (Duration --s=4) < duration < (Duration --s=8)
