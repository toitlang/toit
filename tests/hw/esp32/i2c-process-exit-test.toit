// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a process can end while one of its I2C operations is in flight.

No external wiring is needed. Without pull-ups the bus is stuck, so that the
  operations are still in flight when the process ends.
*/

import expect show *
import i2c
import system

import .test
import .variants

SDA-PIN ::= Variant.CURRENT.unconnected-pin1
SCL-PIN ::= Variant.CURRENT.unconnected-pin2

ITERATIONS ::= 20
TRANSFER-SIZE ::= 2000

main:
  run-test: test

test:
  [true, false].do: | pull-up/bool |
    test-exit --probe --pull-up=pull-up
    test-exit --no-probe --pull-up=pull-up

test-exit --probe/bool --pull-up/bool:
  before := 0
  ITERATIONS.repeat: | i/int |
    // The first iterations allocate long-lived structures.
    if i == 2: before = free-memory
    spawn::
      bus := i2c.Bus --sda=SDA-PIN --scl=SCL-PIN --pull-up=pull-up
      task --background::
        while true:
          catch:
            if probe:
              bus.test 0x33
            else:
              device := bus.device 0x33 --frequency=10_000
              try:
                device.write (ByteArray TRANSFER-SIZE)
              finally:
                device.close
      sleep --ms=(20 + i)
      // The process ends here, although the background task isn't done.
    sleep --ms=150
  lost := before - free-memory
  print "probe=$probe pull-up=$pull-up lost=$lost"
  expect lost < TRANSFER-SIZE

  // The pins and all controllers are available again.
  bus := i2c.Bus --sda=SDA-PIN --scl=SCL-PIN --pull-up
  bus2 := i2c.Bus --sda=Variant.CURRENT.connected1-pin1 --scl=Variant.CURRENT.connected1-pin2 --pull-up
  expect-not (bus.test 0x33)
  bus2.close
  bus.close

free-memory -> int:
  return (system.process-stats --gc)[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
