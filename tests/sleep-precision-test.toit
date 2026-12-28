// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

SLEEPS ::= 20
// A busy machine can delay a sleep, so it is enough if one round is precise.
ROUNDS ::= 20

/**
Tests that short sleeps and timeouts are not rounded up to the period of the
  system tick, which is 15.6 ms on Windows.
*/
main:
  // Must be at least 20 ms. Rounded up to the system tick it would be 312 ms.
  check --max-ms=200: sleep --ms=1
  latch := monitor.Latch
  check --max-ms=200: catch: with-timeout --ms=1: latch.get

check --max-ms/int [block]:
  best := int.MAX
  for i := 0; i < ROUNDS and best > max-ms * 1000; i++:
    duration := Duration.of:
      SLEEPS.repeat: block.call
    // Sleeps must never be too short.
    expect duration.in-us >= SLEEPS * 1000
    best = min best duration.in-us
  expect best <= max-ms * 1000 --message="$SLEEPS waits of 1 ms took $best us"
