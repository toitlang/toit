// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the interaction between an SPI bus and the flash chips that are mounted on it.

No external wiring is needed. There is no SD-card, so mounting always fails.
*/

import expect show *
import flash
import spi

import .test
import .variants

CLOCK ::= Variant.CURRENT.unconnected-pin1
MOSI ::= Variant.CURRENT.unconnected-pin2
MISO ::= Variant.CURRENT.connected1-pin1
CS ::= Variant.CURRENT.connected1-pin2

main:
  run-test: test

test:
  // A failed mount doesn't keep the bus or the pins.
  3.repeat:
    bus := spi.Bus --clock=CLOCK --mosi=MOSI --miso=MISO
    2.repeat:
      expect-not-null (catch: mount bus)
      expect-not-null (catch: flash.Mount.nor-unformatted --mount-point="/nor" --spi-bus=bus --cs=CS)
    device := bus.device --cs=CS --frequency=1_000_000
    device.with-reserved-bus:
      expect-throw "INVALID_STATE": mount bus
      expect-throw "INVALID_STATE": bus.close
    bus.close
    bus.close
    expect-throw "CLOSED": mount bus

mount bus/spi.Bus:
  flash.Mount.sdcard-unformatted --mount-point="/sd" --spi-bus=bus --cs=CS
