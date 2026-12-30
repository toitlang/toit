// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that an I2C bus can be closed while another task uses it.

Without pull-ups the bus is stuck, and an operation doesn't end by itself.

Setup:
The unconnected pins 1 and 2 must not be connected.
*/

import expect show *
import i2c
import monitor

import .test
import .variants

SDA-PIN := Variant.CURRENT.unconnected-pin1
SCL-PIN := Variant.CURRENT.unconnected-pin2

main:
  run-test: test

test:
  2.repeat: | i |
    pull-up := i == 1
    test-close --pull-up=pull-up --after-timeout=false: | device/i2c.Device | device.write (ByteArray 100)
    test-close --pull-up=pull-up --after-timeout=false: | device/i2c.Device | device.read 100
    test-close --pull-up=pull-up --after-timeout=true: | device/i2c.Device | device.write (ByteArray 100)

test-close --pull-up/bool --after-timeout/bool [operation]:
  // If the pins weren't released, then the constructor throws.
  bus := i2c.Bus --sda=SDA-PIN --scl=SCL-PIN --frequency=10_000 --pull-up=pull-up
  device := bus.device 0x42
  started := monitor.Latch
  // Blocks can't be used in another task. This task runs the operation, and the other one closes.
  closed := monitor.Latch
  task::
    started.get
    sleep --ms=50
    start := Time.monotonic-us
    error := catch:
      if after-timeout:
        with-timeout --ms=1:
          try:
            sleep --ms=100
          finally:
            bus.close
      else:
        bus.close
    closed.set [error, Time.monotonic-us - start]
  started.set true
  error := null
  with-timeout --ms=3_000:
    while not error:
      error = catch --unwind=(: it == DEADLINE-EXCEEDED-ERROR): operation.call device
      // Without a target every operation fails if the bus works.
      if error != "CLOSED": error = null
  result := closed.get
  expect-equals (after-timeout ? DEADLINE-EXCEEDED-ERROR : null) result[0]
  expect result[1] < 1_000_000
  expect-throw "CLOSED": bus.device 0x43
  expect-throw "CLOSED": device.read 1
  // Closing it again does nothing.
  bus.close
