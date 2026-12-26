// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that $i2s.Bus.received tells when the data arrived.

The bus generates its own clock, so it receives data without another device.
*/

import expect show *
import i2s

import .test
import .variants

SAMPLE-RATE ::= 16_000
BYTES-PER-FRAME ::= 8

main:
  run-test:
    bus := i2s.Bus
        --master
        --rx=Variant.CURRENT.i2s-data2
        --sck=Variant.CURRENT.i2s-clk2
        --ws=Variant.CURRENT.i2s-ws2
    bus.configure --sample-rate=SAMPLE-RATE --bits-per-sample=32 --slots=i2s.Bus.SLOTS-STEREO-BOTH
    bus.received: | bytes/int us/int |
      expect-equals 0 bytes
      expect-equals 0 us
    2.repeat:
      bus.start
      test-running bus
      bus.stop
      stopped := bus.received: | bytes/int _ | bytes
      sleep --ms=50
      expect-equals stopped (bus.received: | bytes/int _ | bytes)
    bus.close
    expect-throw "CLOSED": bus.received: unreachable

test-running bus/i2s.Bus:
  buffer := ByteArray 2048
  count := 0
  first-bytes := 0
  first-us := 0
  last-bytes := 0
  last-us := 0
  start := Time.monotonic-us --no-since-wakeup
  while count < SAMPLE-RATE * BYTES-PER-FRAME:
    count += bus.read buffer
    bus.received: | bytes/int us/int |
      // Whatever the program has read was received before.
      expect bytes >= count
      expect us >= last-us
      expect bytes >= last-bytes
      last-bytes = bytes
      last-us = us
      if first-bytes == 0:
        // After every start, the numbers start again.
        expect bytes < SAMPLE-RATE * BYTES-PER-FRAME / 2
        first-bytes = bytes
        first-us = us
  expect-equals 0 (bus.errors --overrun)

  elapsed := last-us - first-us
  expected := (last-bytes - first-bytes) * 1_000_000 / (SAMPLE-RATE * BYTES-PER-FRAME)
  print "$(last-bytes - first-bytes) bytes in $elapsed us, expected $expected us"
  expect (elapsed - expected).abs < 1_000
