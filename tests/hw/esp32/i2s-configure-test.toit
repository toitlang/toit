// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests failing configurations of the I2S bus.

No external wiring is needed.
*/

import expect show *
import i2s
import system

import .test
import .variants

TX ::= Variant.CURRENT.i2s-data1
RX ::= Variant.CURRENT.i2s-data2
CLK ::= Variant.CURRENT.i2s-clk1
WS ::= Variant.CURRENT.i2s-ws1

main:
  run-test: test

test:
  [true, false].do: | master/bool |
    test-bad-rates --master=master
    test-good-rates --master=master
  test-low-memory

create-bus --master/bool -> i2s.Bus:
  return i2s.Bus --master=master --tx=TX --rx=RX --sck=CLK --ws=WS

test-bad-rates --master/bool:
  // For some of these rates the 32-bit clock computations overflow to 0.
  [0, 0x80_0000, 0x100_0000, 0x400_0000, 0x800_0000, 0xffff_ffff].do: | rate/int |
    [16, 32].do: | bits/int |
      bus := create-bus --master=master
      expect-throw "INVALID_ARGUMENT":
        bus.configure --sample-rate=rate --bits-per-sample=bits
      // The bus is still usable.
      bus.configure --sample-rate=44100 --bits-per-sample=bits
      bus.start
      bus.close

test-good-rates --master/bool:
  [16, 24, 32].do: | bits/int |
    bus := create-bus --master=master
    [8000, 16000, 44100, 48000, 96000].do: | rate/int |
      bus.configure --sample-rate=rate --bits-per-sample=bits
      bus.start
      bus.stop
    bus.close

/**
In duplex mode the memory may only suffice for one of the two directions.

It must be possible to configure the bus once there is enough memory again.
*/
test-low-memory:
  if (system.process-stats)[system.STATS-INDEX-SYSTEM-FREE-MEMORY] > 1_000_000:
    // The driver needs internal memory, but the ballast is in PSRAM.
    print "Skipping the test with little memory, as the heap is in PSRAM."
    return

  bus := create-bus --master
  ballast := []
  // Native memory, as the drivers use it, too. A full Toit heap can still leave enough of it.
  [1_000, 100].do: | size/int |
    while not (catch: ballast.add (create-off-heap-byte-array size)): null
  failures := 0
  while true:
    error := catch: bus.configure --sample-rate=16000 --bits-per-sample=16
    if not error: break
    failures++
    // Release a bit of memory, until the configuration succeeds.
    ballast.remove-last
    system.process-stats --gc
  ballast = []
  print "failed configurations: $failures"
  expect failures > 0
  bus.start
  bus.close
