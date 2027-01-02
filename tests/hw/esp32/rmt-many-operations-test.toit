// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the bookkeeping of RMT operations: many operations, long transmissions,
  and failing constructors.

No external wiring is needed.
*/

import expect show *
import rmt
import system

import .test
import .variants

RESOLUTION ::= 1_000_000

PIN1 ::= Variant.CURRENT.unconnected-pin1
PIN2 ::= Variant.CURRENT.unconnected-pin2

main:
  run-test:
    test-failing-channel-in-out
    test-long-transmission
    test-idle-input-after-many-operations

/** Failing to create the output must release the input and the pin. */
test-failing-channel-in-out:
  2.repeat:
    error := catch:
      rmt.ChannelInOut PIN1 --resolution=RESOLUTION --out-memory-blocks=8
    expect-not-null error
    in-out := rmt.ChannelInOut PIN1 --resolution=RESOLUTION
    in-out.close

/** Transmits more than 2^18 encoded bits. */
test-long-transmission:
  // Two bits per pattern, as the encoder for single bits is a different one.
  signals := rmt.Signals.alternating --first-level=1 [1, 1]
  encoder := rmt.Encoder --msb { 0: signals, 1: signals, 2: signals, 3: signals }
  out := rmt.Out PIN1 --resolution=RESOLUTION
  try:
    [32_764, 32_768, 33_000].do: | size/int |
      // Takes 8us per byte.
      duration := Duration.of:
        with-timeout --ms=2_000: out.write (ByteArray size) --encoder=encoder
      expect duration.in-us >= size * 8
  finally:
    out.close
    encoder.close

/** An input that hasn't received anything must not claim that it has. */
test-idle-input-after-many-operations:
  signals := rmt.Signals.alternating --first-level=1 [1, 1]
  out := rmt.Out PIN1 --resolution=RESOLUTION
  in := rmt.In PIN2 --resolution=RESOLUTION --pull-up
  try:
    4.repeat:
      15_000.repeat: out.write signals
      in.start-reading --max-ns=1_000_000
      expect-throw DEADLINE-EXCEEDED-ERROR:
        with-timeout --ms=100: in.wait-for-data
      in.reset
  finally:
    in.close
    out.close
