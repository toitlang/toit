// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the Wi-Fi driver doesn't lose memory or crash if it initializes while
  other processes take the memory.

If the driver ran out of memory in the middle of its initialization, it kept up
  to 13 KB until the next restart. After a few times, the Wi-Fi never
  started again.

No setup is needed. The device creates an access point for short moments.
*/

import expect show *
import net.wifi
import system

import .test

SECONDS ::= 60

main:
  run-test: test

free-memory -> int:
  stats/List := []
  3.repeat: stats = system.process-stats --gc
  return stats[system.STATS-INDEX-SYSTEM-FREE-MEMORY]

open-and-close -> none:
  network := wifi.establish --ssid="toit-low-memory-test" --password="" --no-broadcast
  network.close

test:
  // The first use allocates memory that stays allocated.
  open-and-close
  sleep --ms=2_000
  before := free-memory

  2.repeat: spawn:: take-memory

  successful := 0
  refused := 0
  end := Time.monotonic-us + SECONDS * 1_000_000
  while Time.monotonic-us < end:
    if (catch: open-and-close): refused++
    else: successful++
    sleep --ms=(random 60)
  print "The Wi-Fi started $successful times and refused $refused times"

  // The other processes have ended, and the driver is closed.
  sleep --ms=5_000
  open-and-close
  sleep --ms=2_000
  after := free-memory
  print "Free memory: $before before, $after after"
  expect successful > 0
  // One page of difference is normal.
  expect after > before - 5_000

class Cell:
  next/Cell?
  data/ByteArray
  constructor .next .data:

/** Takes and releases memory, so that there is about as much left as the driver needs. */
take-memory:
  end := Time.monotonic-us + SECONDS * 1_000_000
  while Time.monotonic-us < end:
    catch:
      base/Cell? := null
      limit := 32_000 + (random 16_000)
      catch: while system-free > limit: base = Cell base (ByteArray 3_000)
      round-end := min end (Time.monotonic-us + 1_000_000 + (random 1_000_000))
      while Time.monotonic-us < round-end:
        top/Cell? := null
        catch: (1 + (random 4)).repeat: top = Cell top (ByteArray 1_000 + (random 3_000))
        sleep --ms=(random 4)
        top = null
        if (random 8) == 0: sleep --ms=(random 20)

system-free -> int:
  return system.process-stats[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
