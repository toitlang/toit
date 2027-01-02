// Copyright (C) 2023 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

main:
  test-nested
  test-long-sleep
  test-huge
  test-periodic-zero

test-nested:
  latch := monitor.Latch
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=100:
      catch:
        with-timeout --ms=1000: latch.get
    unreachable

test-long-sleep:
  unit := 30
  10.repeat:
    timeout-ms := unit
    sleep-ms := unit * 2
    unit *= 2
    duration := Duration.of:
      e := catch:
        with-timeout --ms=timeout-ms: sleep --ms=sleep-ms
      expect-equals DEADLINE-EXCEEDED-ERROR e
    duration-ms := duration.in-ms
    if duration-ms >= timeout-ms and duration-ms < sleep-ms:
      // Test succeeded.
      return

  throw "Test failed"

/** Timeouts and sleeps that are so long that the deadline doesn't fit into an integer. */
test-huge:
  [ int.MAX, int.MAX / 1000, int.MAX / 1000 + 1, int.MAX / 1000 - 1 ].do: | huge/int |
    with-timeout --ms=huge: sleep --ms=1
    with-timeout --us=huge: sleep --ms=1
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=20: sleep --ms=huge
  with-timeout (Duration --ns=int.MAX): sleep --ms=1
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=20: sleep (Duration --ns=int.MAX)

  // Negative values are in the past.
  [ -1, int.MIN / 1000, int.MIN / 1000 - 1, int.MIN ].do: | negative/int |
    sleep --ms=negative
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=negative: sleep --ms=20
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --us=negative: sleep --ms=20

test-periodic-zero:
  other-calls := 0
  done := false
  task::
    while not done:
      other-calls++
      yield
  calls := 0
  (Duration.ZERO.periodic:
    calls++
    if calls == 10:
      expect other-calls >= 9
      done = true
      return)
