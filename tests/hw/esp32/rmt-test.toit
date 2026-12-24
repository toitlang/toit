// Copyright (C) 2022 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests a simple pulse from the RMT peripheral.

For the setup see the comment near $Variant.rmt-pin1.
*/

import expect show *
import gpio
import io
import monitor
import pulse-counter
import rmt
import system
import uart

import .test
import .variants

RMT-PIN-1 ::= Variant.CURRENT.rmt-pin1
RMT-PIN-2 ::= Variant.CURRENT.rmt-pin2
RMT-PIN-3 ::= Variant.CURRENT.rmt-pin3

// A pool of distinct pins for the channel-resource test (see $test-resource).
RESOURCE-PINS ::= Variant.CURRENT.rmt-resource-test-pins

IN-CHANNEL-COUNT ::= Variant.CURRENT.rmt-in-channel-count
OUT-CHANNEL-COUNT ::= Variant.CURRENT.rmt-out-channel-count
TOTAL-CHANNEL-COUNT ::= Variant.CURRENT.rmt-total-channel-count

// Because of the resistors and a weak pull-up, the reading isn't fully precise.
// We allow 5us error.
SLACK ::= 5

expect-close-to --slack=SLACK expected/int actual/int:
  expect (expected - actual).abs <= slack

expect-equals-sequence expected/List actual/rmt.Signals:
  sum := expected.reduce --initial=0: | a/int b/rmt.Signals | a + b.size
  expect-equals sum actual.size
  actual-i := 0
  for i := 0; i < expected.size; i++:
    expected-signals/rmt.Signals := expected[i]
    for j := 0; j < expected-signals.size; j++:
      expected-level := expected-signals.level j
      actual-level := actual.level actual-i
      expected-period := expected-signals.period j
      actual-period := actual.period actual-i
      if actual-i == actual.size - 1:
        // The last signal is a transition with a period of 0.
        expect-equals 0 actual-level
        expect-equals 0 actual-period
        return

      expect-equals expected-level actual-level
      expect-close-to expected-period actual-period
      actual-i++

RESOLUTION ::= 1_000_000  // 1MHz.

// Test that the channel resources are correctly handed out.
//
// Every channel reserves its own pin, so we need a pool of distinct pins (at
// least $TOTAL-CHANNEL-COUNT + 1). The pins are only reserved and released, never
// driven, so they need no wiring. Each channel takes the next unused pin
// (`pins[channels.size]`); every "expect ALREADY_IN_USE" also uses a fresh, unused
// pin, so the failure comes from the exhausted RMT channel/memory pool and not
// from a pin that is already reserved. A failed channel constructor releases its
// pin again, so the same fresh pin can be reused right afterwards.
test-resource pins/List:
  expect pins.size >= TOTAL-CHANNEL-COUNT + 1
  // There are 8 channels, each having one memory block.
  // If we request a channel with more than one memory block, then the
  // next channel becomes unusable.
  channels := []
  IN-CHANNEL-COUNT.repeat: channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION)
  if IN-CHANNEL-COUNT != TOTAL-CHANNEL-COUNT:
    OUT-CHANNEL-COUNT.repeat:
      channels.add (rmt.Out pins[channels.size] --resolution=RESOLUTION)
  expect-throw "ALREADY_IN_USE": rmt.In pins[channels.size] --resolution=RESOLUTION
  channels.do: it.close
  // Now that we closed all channels we are again OK to get one.
  channel := rmt.In pins[0] --resolution=RESOLUTION
  channel.close

  channels = []
  // We should be able to allocate half of the channels with 2 memory blocks each.
  (IN-CHANNEL-COUNT / 2).repeat: channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=2)
  expect-throw "ALREADY_IN_USE": rmt.In pins[channels.size] --resolution=RESOLUTION
  channels.do: it.close
  // Now that we closed all channels we are again OK to get one.
  channel = rmt.In pins[0] --resolution=RESOLUTION
  channel.close

  channels = []
  // We should be able to allocate at least on channel with 3 memory blocks.
  // If there are more than 4 in channels, we should be able to allocate two.
  channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=3)
  if IN-CHANNEL-COUNT > 4:
    channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=3)
    channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=2)
  else:
    channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=1)
  expect-throw "ALREADY_IN_USE": rmt.In pins[channels.size] --resolution=RESOLUTION
  channels.do: it.close
  // Now that we closed all channels we are again OK to get one.
  channel = rmt.In pins[0] --resolution=RESOLUTION
  channel.close

  channels = []
  // We should be able to allocate at least one channel with 4 memory blocks.
  // If we have more than 4 in channels, we should be able to allocate two.
  channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=4)
  if IN-CHANNEL-COUNT > 4:
    channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=4)
  expect-throw "ALREADY_IN_USE": rmt.In pins[channels.size] --resolution=RESOLUTION
  channels.do: it.close
  // Now that we closed all channels we are again OK to get one.
  channel = rmt.In pins[0] --resolution=RESOLUTION
  channel.close

  // Test fragmentation.
  channels = []
  IN-CHANNEL-COUNT.repeat: channels.add (rmt.In pins[channels.size] --resolution=RESOLUTION)
  for i := 0; i < channels.size; i += 2: channels[i].close
  // A fresh pin, so this fails because the memory blocks are fragmented.
  expect-throw "ALREADY_IN_USE": rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=2
  // Close one additional one, which makes 2 adjacent memory blocks free.
  channels[IN-CHANNEL-COUNT / 2 + 1].close
  channel = rmt.In pins[channels.size] --resolution=RESOLUTION --memory-blocks=2
  channel.close
  channels.do: it.close

test-simple-pulse pin-in/int pin-out/int:
  PULSE-LENGTH ::= 50

  out := rmt.Out pin-out --resolution=RESOLUTION
  // Also exercise input-owned pull configuration. The output drives both
  // levels, so the weak pull-up does not otherwise affect this pulse test.
  in := rmt.In pin-in --resolution=RESOLUTION --pull-up
  in.start-reading --min-ns=1 --max-ns=(120 * 1000)
  out-signals := rmt.Signals 1
  out-signals.set 0 --level=1 --period=PULSE-LENGTH
  out.write out-signals --done-level=0
  in-signals := in.wait-for-data
  expect-equals 2 in-signals.size
  expect-close-to PULSE-LENGTH (in-signals.period 0)
  expect-equals 0 (in-signals.period 1)
  out.close
  in.close


test-multiple-pulses pin-in/int pin-out/int:
  PULSE-LENGTH ::= 50
  // It's important that the count is odd, as we would otherwise end
  // low. The receiving end would not be able to see the last signal.
  SIGNAL-COUNT ::= 11

  out := rmt.Out pin-out --resolution=RESOLUTION
  in := rmt.In pin-in --resolution=RESOLUTION
  in.start-reading --min-ns=1 --max-ns=(120 * 1000)
  out-signals := rmt.Signals.alternating SIGNAL-COUNT --first-level=1: PULSE-LENGTH
  out-signals.set 0 --level=1 --period=PULSE-LENGTH
  out.write out-signals --done-level=0
  in-signals := in.wait-for-data
  expect-equals (SIGNAL-COUNT + 1) in-signals.size
  SIGNAL-COUNT.repeat:
    expect-close-to PULSE-LENGTH (in-signals.period it)
  expect-equals 0 (in-signals.period (in-signals.size - 1))
  out.close
  in.close

test-long-sequence pin-in/int pin-out/int:
  PULSE-LENGTH ::= 50
  MEMORY-BLOCKS ::= IN-CHANNEL-COUNT == TOTAL-CHANNEL-COUNT
      ? IN-CHANNEL-COUNT - 1
      : IN-CHANNEL-COUNT
  SIGNAL-COUNT ::= ((rmt.BYTES-PER-MEMORY-BLOCK * MEMORY-BLOCKS) - 1) / 2

  out := rmt.Out pin-out --resolution=RESOLUTION
  in := rmt.In pin-in --memory-blocks=MEMORY-BLOCKS --resolution=RESOLUTION
  in.start-reading --min-ns=1 --max-ns=(120 * 1000)
  out-signals := rmt.Signals.alternating SIGNAL-COUNT --first-level=1: PULSE-LENGTH
  out-signals.set 0 --level=1 --period=PULSE-LENGTH
  out.write out-signals --done-level=0
  // Note that the ESP-IDF reports a "buffer too small" error. This is actually not true,
  // since the data fits. However, it uses up all the space, and the ESP-IDF doesn't seem to
  // cover that corner case.
  in-signals := in.wait-for-data
  expect in-signals.size >= SIGNAL-COUNT
  (SIGNAL-COUNT - 1).repeat:
    expect-close-to PULSE-LENGTH (in-signals.period it)
  expect-equals 0 (in-signals.period (in-signals.size - 1))
  out.close
  in.close

test-carrier pin1/int pin2/int:
  test-carrier pin1 pin2 --duty-factor=0.5 --active-low
  test-carrier pin1 pin2 --duty-factor=0.5
  test-carrier pin1 pin2 --duty-factor=0.25
  if system.architecture != system.ARCHITECTURE-ESP32:
    // The ESP32 doesn't support demodulation.
    test-carrier pin1 pin2 --duty-factor=0.5 --demodulate
    test-carrier pin1 pin2 --duty-factor=0.5 --active-low --demodulate

    test-carrier pin1 pin2 --always-on

test-carrier pin1/int pin2/int
    --duty-factor/float
    --active-low/bool=false
    --demodulate/bool=false:
  CARRIER-FREQUENCY ::= 5_000
  CARRIER-PERIOD ::= 1_000_000  / CARRIER_FREQUENCY
  SIGNAL-PERIOD ::= 1_000
  DONE-PERIOD ::= SIGNAL-PERIOD * 2
  DONE-NS ::= 1_000_000_000 * DONE-PERIOD / RESOLUTION
  UP-TICKS ::= (CARRIER-PERIOD * duty-factor).to-int
  DOWN-TICKS ::= CARRIER-PERIOD - UP-TICKS
  UP-NS ::= (1_000_000_000 / CARRIER-FREQUENCY * duty-factor).to-int
  DOWN-NS ::= (1_000_000_000 / CARRIER-FREQUENCY * (1 - duty-factor)).to-int

  out := rmt.Out pin1 --resolution=RESOLUTION
  out.apply-carrier CARRIER-FREQUENCY --duty-factor=duty-factor --active-low=active-low

  // The ESP32 applies the carrier even to the idle level.
  // Set the current idle level to the opposite of the active level, so we don't
  // have the carrier when we are not sending.
  idle-level := active-low ? 1 : 0
  no-signals := rmt.Signals 2
  no-signals.set 0 --level=idle-level --period=1
  no-signals.set 1 --level=idle-level --period=1
  out.write no-signals --done-level=idle-level

  in := rmt.In pin2 --resolution=RESOLUTION
  if demodulate:
    in-carrier-frequency := CARRIER-FREQUENCY * 2 / 3
    in.apply-carrier in-carrier-frequency --duty-factor=duty-factor --active-low=active-low

  in.start-reading --min-ns=0 --max-ns=DONE-NS
  MODULATED-SIGNALS ::= 3
  out-signals := rmt.Signals.alternating (MODULATED-SIGNALS * 2) --first-level=1: SIGNAL-PERIOD
  done-level := active-low ? 1 : 0
  out.write out-signals --done-level=done-level
  in-signals := in.wait-for-data
  out.close
  in.close

  if demodulate:
    // We don't expect to see the carrier, but only the signal.
    size := in-signals.size
    expect (size == 5 or size == 6)
    if size == 6: expect-equals 0 (in-signals.period 5)
    expected-level := active-low ? 0 : 1
    5.repeat:
      expect-equals expected-level (in-signals.level it)
      expected-level = 1 - expected-level
    for i := 0; i < 5; i++:
      period := in-signals.period i
      slack := 2 * (max UP-TICKS DOWN-TICKS) + SLACK
      expect-close-to --slack=slack SIGNAL-PERIOD period
    return

  carrier-high-count := 0  // Carrier high.
  shorter-carrier-high-count := 0  // Carrier high, but shorter than expected.
  signal-high-count := 0  // Signal high, but no carrier.

  carrier-low-count := 0
  shorter-carrier-low-count := 0
  signal-low-count := 0

  sum := 0
  in-signals.do: | level/int period/int |
    sum += period
    if period == 0:
      continue.do

    if level == 1:
      if (period - UP-TICKS).abs <= SLACK:
        carrier-high-count++
      else if period < UP-TICKS - SLACK:
        shorter-carrier-high-count++
      else if period > UP-TICKS + SLACK:
        signal-high-count++
      else:
        throw "Unexpected signal $level - $period"
    else:
      if (period - DOWN-TICKS).abs <= SLACK:
        carrier-low-count++
      else if period < DOWN-TICKS - SLACK:
        shorter-carrier-low-count++
      else if period > DOWN-TICKS + SLACK:
        signal-low-count++
      else:
        throw "Unexpected signal $level - $period"

  // At the beginning and end of signals the carrier might be cut off.
  // Shouldn't happen often.
  max-shorter := MODULATED-SIGNALS * 2
  expect shorter-carrier-low-count <= max-shorter
  expect shorter-carrier-high-count <= max-shorter
  expect sum > 5 * SIGNAL-PERIOD - SLACK - 2 * (max UP-TICKS DOWN-TICKS)
  if active-low:
    expect-equals 2 signal-high-count
    expect-equals 0 signal-low-count
    expect carrier-high-count >= MODULATED-SIGNALS * (SIGNAL-PERIOD / CARRIER-PERIOD - 1)
    expect carrier-low-count >= MODULATED-SIGNALS * (SIGNAL-PERIOD / CARRIER-PERIOD - 1)
  else:
    expect-equals 0 signal-high-count
    expect-equals 2 signal-low-count
    expect carrier-high-count >= (SIGNAL-PERIOD * 2) / CARRIER-PERIOD
    expect carrier-low-count >= SIGNAL-PERIOD / CARRIER-PERIOD - 2

test-carrier pin1/int pin2/int --always-on/True:
  CARRIER-FREQUENCY ::= 5_000
  CARRIER-PERIOD ::= 1_000_000  / CARRIER_FREQUENCY
  SIGNAL-PERIOD ::= 1_000
  DONE-PERIOD ::= SIGNAL-PERIOD * 2
  DONE-NS ::= 1_000_000_000 * DONE-PERIOD / RESOLUTION
  CARRIER-TO-SIGNAL-RATIO ::= SIGNAL-PERIOD / CARRIER-PERIOD

  out := rmt.Out pin1 --resolution=RESOLUTION
  out.apply-carrier CARRIER-FREQUENCY --duty-factor=0.5 --always-on

  in := rmt.In pin2 --resolution=RESOLUTION --memory-blocks=IN-CHANNEL-COUNT

  in.start-reading --min-ns=0 --max-ns=DONE-NS
  out-signals := rmt.Signals 2
  out-signals.set 0 --level=1 --period=SIGNAL-PERIOD
  out-signals.set 1 --level=0 --period=SIGNAL-PERIOD
  out.write out-signals --done-level=0
  in-signals := in.wait-for-data

  // Since we finished with the done-level at 0, the 'always-on' doesn't have any effect.
  expect CARRIER-TO-SIGNAL-RATIO * 2 - 2 <= in-signals.size <= CARRIER-TO-SIGNAL-RATIO * 2 + 2

  in.start-reading --min-ns=0 --max-ns=DONE-NS
  // Now do the same, but with a done-level at 1.
  no-signal := rmt.Signals 1
  no-signal.set 0 --level=0 --period=0

  out.write out-signals --done-level=1
  sleep --ms=10
  // We might get a "user buffer too small" in the reader if we are not fast enough to write
  // the 'no-signal'. But that's ok.
  out.write no-signal --done-level=0

  in-signals = in.wait-for-data

  expect in-signals.size > CARRIER-TO-SIGNAL-RATIO * 2 + 2

  out.close
  in.close

test-glitch-filter pin1/int pin2/int:
  out := rmt.Out pin1 --resolution=RESOLUTION
  in := rmt.In pin2 --resolution=RESOLUTION

  GLITCH-PERIOD ::= 1
  GLITCH-NS ::= GLITCH-PERIOD * 1_000
  SIGNAL-PERIOD ::= 80

  in.start-reading --min-ns=(2 * GLITCH-NS) --max-ns=(SIGNAL-PERIOD * 2 * 1000)

  signals := rmt.Signals 4
  signals.set 0 --level=1 --period=GLITCH-PERIOD  // Should be glitch-filtered.
  signals.set 1 --level=0 --period=SIGNAL-PERIOD  // Should be merged with the idle level.
  signals.set 2 --level=1 --period=SIGNAL-PERIOD
  signals.set 3 --level=0 --period=0
  out.write signals --done-level=0

  received := in.wait-for-data

  expect (received.size == 1 or received.size == 2)
  if received.size == 2: expect-equals 0 (received.period 1)
  level := received.level 0
  period := received.period 0
  expect-equals 1 level
  expect-close-to SIGNAL-PERIOD period

  in.close
  out.close

test-bidirectional pin1/int pin2/int:
  // Use pin3 as pull-up pin.
  pin3 := gpio.Pin RMT-PIN-3 --pull-up --input

  PULSE-LENGTH ::= 50

  // Each pin needs both an input and an output channel sharing a single pin
  // reservation, so we use $rmt.ChannelInOut instead of separate channels.
  channels1 := rmt.ChannelInOut pin1 --resolution=RESOLUTION --in-memory-blocks=1 --open-drain
  channels2 := rmt.ChannelInOut pin2 --resolution=RESOLUTION --in-memory-blocks=2 --open-drain
  in1 := channels1.in
  in2 := channels2.in
  out1 := channels1.out
  out2 := channels2.out

  // Do a lot of signals.
  out-signals1 := rmt.Signals.alternating 100 --first-level=1: 10
  for i := 5; i < 100; i += 10:
    // Let some of the signals be a bit longer, so that the receiver
    // can see at least some of our signals.
    out-signals1.set i --level=0 --period=1_300
    out-signals1.set i+1 --level=1 --period=1_300

  out-signals2 := rmt.Signals.alternating 100 --first-level=0: 1_000
  // Trigger the idle_threshold by pulling the 99th level low for more than 5_000us.
  out-signals2.set 99 --level=0 --period=6_000

  /**
  // Here is a good moment to reset the trigger on the oscilloscope.
  print "high"
  sleep --ms=2_000
  */
  in2.start-reading --min-ns=1 --max-ns=(5000 * 1000)

  out1.write out-signals1 --done-level=1 --no-flush
  out2.write out-signals2 --done-level=1 --no-flush

  in-signals2 := in2.wait-for-data

  // We expect to see the 10us pulses from the other pin.
  // At the same time we want to see 1000us pulses from our pin.
  saw-10us := false
  saw-1000us := false
  for i := 0; i < in-signals2.size; i++:
    if ((in-signals2.period i) - 10).abs < SLACK: saw-10us = true
    if ((in-signals2.period i) - 1000).abs < SLACK: saw-1000us = true
    if saw-10us and saw-1000us: break
  expect (saw-10us and saw-1000us)

  channels1.close
  channels2.close
  pin3.close

test-loop-count pin1/int pin2/int:
  out := rmt.Out pin1 --resolution=RESOLUTION
  pulse-channel := pulse-counter.Channel pin2
  pulse-unit := pulse-counter.Unit --channels=[pulse-channel]
  pulse-unit.start

  out-signals := rmt.Signals 2
  out-signals.set 0 --level=1 --period=50
  out-signals.set 1 --level=0 --period=50
  out.write out-signals --done-level=0 --loop-count=-1 --no-flush

  while pulse-unit.value < 30:
    yield

  out.reset
  pulse-unit.close

  if system.architecture == system.ARCHITECTURE-ESP32:
    // The ESP32 doesn't support finite loop counts.
    out.close
    return

  in := rmt.In pin2 --resolution=RESOLUTION
  in.start-reading --min-ns=1 --max-ns=(120 * 1000)

  LOOP-COUNT ::= 4
  out.write out-signals --done-level=0 --loop-count=LOOP-COUNT --no-flush

  in-signals := in.wait-for-data
  expect-equals (LOOP-COUNT * 2) in-signals.size

  in.close
  out.close

test-synchronized-write pin1/int pin2/int:
  if system.architecture == system.ARCHITECTURE-ESP32:
    // The ESP32 doesn't support synchronized writes.
    return

  // pin1 needs both an input and an output channel sharing a single pin
  // reservation, so we use $rmt.ChannelInOut.
  channels1 := rmt.ChannelInOut pin1 --resolution=RESOLUTION --open-drain --pull-up
  in := channels1.in
  out1 := channels1.out

  idle-signals := rmt.Signals 2
  idle-signals.set 0 --level=1 --period=1
  idle-signals.set 1 --level=1 --period=1
  out1.write idle-signals --done-level=1
  out2 := rmt.Out pin2 --resolution=RESOLUTION --open-drain
  out2.write idle-signals --done-level=1

  out-signals1 := rmt.Signals 2
  out-signals1.set 0 --level=0 --period=25
  out-signals1.set 1 --level=1 --period=(83 - 25)

  out-signals2 := rmt.Signals 2
  out-signals2.set 0 --level=1 --period=50
  out-signals2.set 1 --level=0 --period=33

  out1.write out-signals2 --done-level=1
  out2.write out-signals1 --done-level=1

  synchronizer := rmt.SynchronizationManager [out1, out2]

  2.repeat:
    if it == 1: synchronizer.reset

    in.start-reading --min-ns=1 --max-ns=(120 * 1000)
    out1.write out-signals1 --done-level=1 --no-flush
    out2.write out-signals2 --done-level=1

    in-signals := in.wait-for-data

    expect-equals 4 in-signals.size
    expect-equals 0 (in-signals.level 0)
    expect-close-to 25 (in-signals.period 0)
    expect-equals 1 (in-signals.level 1)
    expect-close-to 25 (in-signals.period 1)
    expect-equals 0 (in-signals.level 2)
    expect-close-to 33 (in-signals.period 2)
    expect-equals 1 (in-signals.level 3)
    expect-equals 0 (in-signals.period 3)

  // The manager must not access a closed channel.
  out2.close
  expect-throw "ALREADY_CLOSED": synchronizer.reset
  synchronizer.close
  channels1.close

test-encoder pin1/int pin2/int:
  test-encoder-bytes pin1 pin2
  test-encoder-patterns pin1 pin2

test-encoder-bytes pin1/int pin2/int:
  data := #[0xA3, 0x0F]
  bit-size := 15
  encoder-bytes := #[
    1,  // chunk size.
    0,  // LSB/MSB.
    14, 0, // index to start-sequence.
    18, 0, // index to between-sequence,
    22, 0, // index to end-sequence.
    26, 0, // index to 0 chunk
    30, 0, // index to 1 chunk.
    34, 0, // index to the end of the buffer.
    115, 0x80, 15, 0x00,  // start sequence.
    133, 0x80, 33, 0x00, // between sequence.
    155, 0x80, 55, 0x00, // end-sequence sequence.
    170, 0x80, 70, 0x00, // 0 chunk.
    190, 0x80, 90, 0x00, // 1 chunk.
  ]
  msb := false
  encoder-bytes[1] = 0
  expected-periods := [
    115, 15,  // Start.
    190, 90,  // 3. (lsb)
    190, 90,
    170, 70,
    170, 70,
    170, 70,  // A.
    190, 90,
    170, 70,
    190, 90,
    133, 33,  // Between.
    190, 90,  // F.
    190, 90,
    190, 90,
    190, 90,
    170, 70,  // 0. Only 3 bits.
    170, 70,
    170, 70,
    155, 55,  // End.
  ]
  test-encoder-bytes pin1 pin2
      --data=data
      --bit-size=bit-size
      --msb=msb
      --encoder-bytes=encoder-bytes
      --expected-periods=expected-periods

  msb = true
  encoder-bytes[1] = 1
  bit-size = 13
  expected-periods = [
    115, 15,  // Start.
    190, 90,  // A. (msb)
    170, 70,
    190, 90,
    170, 70,
    170, 70,  // 3.
    170, 70,
    190, 90,
    190, 90,
    133, 33,  // Between.
    170, 70,  // 0.
    170, 70,
    170, 70,
    170, 70,
    190, 90,  // F. Only 1 bit.
    155, 55,  // End.
  ]
  test-encoder-bytes pin1 pin2
      --data=data
      --bit-size=bit-size
      --msb=msb
      --encoder-bytes=encoder-bytes
      --expected-periods=expected-periods

  data = #[0xAA]
  bit-size = 8
  encoder-bytes = #[
    1,  // chunk size.
    0,  // LSB/MSB.
    14, 0, // index to start-sequence.
    14, 0, // index to between-sequence,
    14, 0, // index to end-sequence.
    14, 0, // index to 0 chunk
    18, 0, // index to 1 chunk.
    18, 0, // index to the end of the buffer.
    142, 0x80, 42, 0x00,
  ]
  msb = false
  encoder-bytes[1] = 0
  expected-periods = [
    // A pulse for each 1 bit. Nothing else.
    142, 42,
    142, 42,
    142, 42,
    142, 42,
  ]
  test-encoder-bytes pin1 pin2
      --data=data
      --bit-size=bit-size
      --msb=msb
      --encoder-bytes=encoder-bytes
      --expected-periods=expected-periods

  data = #[0x1B]
  bit-size = 8
  encoder-bytes = #[
    2,  // chunk size.
    0,  // LSB/MSB.
    18, 0, // index to start-sequence.
    18, 0, // index to between-sequence,
    18, 0, // index to end-sequence.
    18, 0, // index to 0b00 chunk
    22, 0, // index to 0b01 chunk.
    26, 0, // index to 0b10 chunk.
    30, 0, // index to 0b11 chunk.
    42, 0, // index to the end of the buffer.
    110, 0x80, 10, 0x00,  // 0b00.
    130, 0x80, 30, 0x00,  // 0b01.
    150, 0x80, 50, 0x00,  // 0b10.
    170, 0x80, 70, 0x00, 190, 0x80, 70, 0x00, 210, 0x80, 70, 0x00, // 0b11.

  ]
  msb = true
  encoder-bytes[1] = 1
  expected-periods = [
    110, 10,  // 0b00.
    130, 30,  // 0b01.
    150, 50,  // 0b10.
    170, 70, 190, 70, 210, 70, // 0b11.
  ]
  test-encoder-bytes pin1 pin2
      --data=data
      --bit-size=bit-size
      --msb=msb
      --encoder-bytes=encoder-bytes
      --expected-periods=expected-periods

  msb = false
  encoder-bytes[1] = 0
  expected-periods = [
    170, 70, 190, 70, 210, 70, // 0b11.
    150, 50,  // 0b10.
    130, 30,  // 0b01.
    110, 10,  // 0b00.
  ]
  test-encoder-bytes pin1 pin2
      --data=data
      --bit-size=bit-size
      --msb=msb
      --encoder-bytes=encoder-bytes
      --expected-periods=expected-periods


test-encoder-bytes pin1/int pin2/int
    --start-level/int=0
    --done-level/int=1
    --data/io.Data
    --bit-size/int
    --msb/bool
    --encoder-bytes/ByteArray
    --expected-periods/List:
  out-channel := rmt.Out pin2 --resolution=RESOLUTION
  // Reset to start-level.
  idle-signals := rmt.Signals 2
  idle-signals.set 0 --level=start-level --period=1
  idle-signals.set 1 --level=start-level --period=1
  out-channel.write idle-signals --done-level=start-level

  in-channel := rmt.In pin1 --resolution=RESOLUTION --memory-blocks=2

  encoder := rmt.Encoder.from-bytes_ encoder-bytes
  in-channel.start-reading --min-ns=1 --max-ns=270_000
  out-channel.write data --bit-size=bit-size --encoder=encoder --flush=true --done-level=done-level
  actual := in-channel.wait-for-data
  expected-level := 1 - start-level
  expected-periods.size.repeat: | i/int |
    expected-period := expected-periods[i]
    actual-period := actual.period i
    actual-level := actual.level i
    expect-equals expected-level actual-level
    expect-close-to expected-period actual-period
    expected-level = 1 - expected-level
  // The end-of-marker is a transition with a 0 period.
  expect-equals 0 (actual.level done-level)
  expect-equals 0 (actual.period (expected-periods.size))

  encoder.close
  out-channel.close
  in-channel.close

test-encoder-patterns pin1/int pin2/int:
  test-uart pin1 pin2
  test-individual-patterns pin1 pin2

test-uart pin1/int pin2/int:
  BAUD-RATE ::= 115200

  // Switch to 20MHz.
  // 1MHz should be enough, but I can see on the oscilloscope that the signals are
  // slightly too short; probably due to rounding.
  resolution := 20_000_000
  out-channel := rmt.Out pin1 --resolution=resolution
  // Set the output to 1.
  no-signals := rmt.Signals 2
  no-signals.set 0 --level=1 --period=1
  no-signals.set 1 --level=1 --period=1
  out-channel.write no-signals --done-level=1

  uart-period := resolution / BAUD-RATE
  half-period := uart-period >> 1

  uart-start := rmt.Signals 2
  // We need two signals, so just half the start-period and keep the same level.
  uart-start.set 0 --level=0 --period=half-period
  uart-start.set 1 --level=0 --period=(uart-period - half-period)

  // A combination of the stop and start signals.
  uart-between := rmt.Signals 2
  uart-between.set 0 --level=1 --period=uart-period  // A stop bit.
  uart-between.set 1 --level=0 --period=uart-period  // A start bit.

  uart-stop := rmt.Signals 2
  // Same as for the start sequence: we need two signals.
  uart-stop.set 0 --level=1 --period=half-period
  uart-stop.set 1 --level=1 --period=(uart-period - half-period)

  // We use chunks of 2 bits, so that we don't waste signal memory.
  // rmt.Signals of length 1 are padded to size 2.
  uart-00 := rmt.Signals 2
  uart-00.set 0 --level=0 --period=uart-period
  uart-00.set 1 --level=0 --period=uart-period
  uart-01 := rmt.Signals 2
  uart-01.set 0 --level=1 --period=uart-period
  uart-01.set 1 --level=0 --period=uart-period
  uart-10 := rmt.Signals 2
  uart-10.set 0 --level=0 --period=uart-period
  uart-10.set 1 --level=1 --period=uart-period
  uart-11 := rmt.Signals 2
  uart-11.set 0 --level=1 --period=uart-period
  uart-11.set 1 --level=1 --period=uart-period

  encoder := rmt.Encoder
      --msb=false  // UART is LSB first.
      --start=uart-start
      --between=uart-between
      --stop=uart-stop
      {
        0b00: uart-00,
        0b01: uart-01,
        0b10: uart-10,
        0b11: uart-11,
      }

  port := uart.Port
      --rx=pin2
      --tx=null
      --baud-rate=BAUD-RATE
      --data-bits=8
      --parity=uart.Port.PARITY-DISABLED
      --stop-bits=uart.Port.STOP-BITS-1

  done := monitor.Latch
  message := #['h', 'e', 'l', 'l', 'o']
  task::
    data := port.in.read
    done.set data

  out-channel.write message --encoder=encoder --done-level=1
  expect-equals message done.get

  port.close
  encoder.close
  out-channel.close

test-individual-patterns pin1/int pin2/int:
  pattern-0 := rmt.Signals.alternating 2 --first-level=1: 15
  pattern-1 := rmt.Signals.alternating 2 --first-level=1: 25
  start := rmt.Signals.alternating --first-level=1 2: 35
  between := rmt.Signals.alternating --first-level=1 2: 45
  stop := rmt.Signals.alternating --first-level=1 2: 55

  out := rmt.Out pin1 --resolution=RESOLUTION
  in := rmt.In pin2 --resolution=RESOLUTION

  encoder := rmt.Encoder --msb --start=start { 0: pattern-0, 1: pattern-1 }
  in.start-reading --min-ns=1 --max-ns=(100 * 1000)
  out.write #[0xA0] --encoder=encoder --bit-size=2 --flush=true --done-level=0
  data := in.wait-for-data
  expect-equals-sequence [start, pattern-1, pattern-0] data
  encoder.close

  encoder = rmt.Encoder --msb --between=between { 0: pattern-0, 1: pattern-1 }
  in.start-reading --min-ns=1 --max-ns=(100 * 1000)
  out.write #[0xA0] --encoder=encoder --bit-size=2 --flush=true --done-level=0
  data = in.wait-for-data
  // Between is only between bytes.
  expect-equals-sequence [pattern-1, pattern-0] data
  encoder.close

  encoder = rmt.Encoder --msb --between=between { 0: pattern-0, 1: pattern-1 }
  in.start-reading --min-ns=1 --max-ns=(100 * 1000)
  out.write #[0x00, 0xFF] --encoder=encoder --bit-size=9 --flush=true --done-level=0
  data = in.wait-for-data
  // Between is only between bytes.
  expect-equals-sequence ((List 8: pattern-0) + [between] + [pattern-1]) data
  encoder.close

  encoder = rmt.Encoder --msb --stop=stop { 0: pattern-0, 1: pattern-1 }
  in.start-reading --min-ns=1 --max-ns=(100 * 1000)
  out.write #[0x00] --encoder=encoder --bit-size=1 --flush=true --done-level=0
  data = in.wait-for-data
  expect-equals-sequence [pattern-0, stop] data
  encoder.close

  pattern-00 := rmt.Signals.alternating 2 --first-level=1: 15
  pattern-01 := rmt.Signals.alternating 2 --first-level=1: 25
  pattern-10 := rmt.Signals.alternating 2 --first-level=1: 35
  pattern-11 := rmt.Signals.alternating 2 --first-level=1: 45
  encoder = rmt.Encoder --msb {
    0b00: pattern-00,
    0b01: pattern-01,
    0b10: pattern-10,
    0b11: pattern-11,
  }
  in.start-reading --min-ns=1 --max-ns=(100 * 1000)
  out.write #[0x1B] --encoder=encoder --flush=true --done-level=0
  data = in.wait-for-data
  expect-equals-sequence [pattern-00, pattern-01, pattern-10, pattern-11] data
  encoder.close

  encoder = rmt.Encoder --msb=false {
    0b00: pattern-00,
    0b01: pattern-01,
    0b10: pattern-10,
    0b11: pattern-11,
  }
  in.start-reading --min-ns=1 --max-ns=(100 * 1000)
  out.write #[0x1B] --encoder=encoder --flush=true --done-level=0
  data = in.wait-for-data
  expect-equals-sequence [pattern-11, pattern-10, pattern-01, pattern-00] data
  encoder.close

  patterns := {
    0b0000: rmt.Signals.alternating 2 --first-level=1: 15,
    0b0001: rmt.Signals.alternating 2 --first-level=1: 25,
    0b0010: rmt.Signals.alternating 2 --first-level=1: 35,
    0b0011: rmt.Signals.alternating 2 --first-level=1: 45,
    0b0100: rmt.Signals.alternating 2 --first-level=1: 55,
    0b0101: rmt.Signals.alternating 2 --first-level=1: 65,
    0b0110: rmt.Signals.alternating 2 --first-level=1: 75,
    0b0111: rmt.Signals.alternating 2 --first-level=1: 85,
    0b1000: rmt.Signals.alternating 2 --first-level=1: 95,
    0b1001: rmt.Signals.alternating 2 --first-level=1: 105,
    0b1010: rmt.Signals.alternating 2 --first-level=1: 115,
    0b1011: rmt.Signals.alternating 2 --first-level=1: 125,
    0b1100: rmt.Signals.alternating 2 --first-level=1: 135,
    0b1101: rmt.Signals.alternating 2 --first-level=1: 145,
    0b1110: rmt.Signals.alternating 2 --first-level=1: 155,
    0b1111: rmt.Signals.alternating 2 --first-level=1: 165,
  }

  output := ByteArray (patterns.size / 2): ((2 * it) << 4) | (2 * it + 1)
  encoder = rmt.Encoder --msb patterns
  in.start-reading --min-ns=1 --max-ns=(200 * 1000)
  out.write output --encoder=encoder --flush=true --done-level=0
  data = in.wait-for-data
  expect-equals-sequence patterns.values data
  encoder.close

  output = ByteArray (patterns.size / 2): ((2 * it + 1) << 4) | (2 * it)
  encoder = rmt.Encoder --msb=false patterns
  in.start-reading --min-ns=1 --max-ns=(200 * 1000)
  out.write output --encoder=encoder --flush=true --done-level=0
  data = in.wait-for-data
  expect-equals-sequence patterns.values data
  encoder.close

  in.close
  out.close

main:
  run-test: test

test:
  print "$RMT-PIN-1 <-> $RMT-PIN-2 <-> $RMT-PIN-3"

  test-resource RESOURCE-PINS

  test-simple-pulse RMT-PIN-1 RMT-PIN-2
  test-multiple-pulses RMT-PIN-1 RMT-PIN-2
  test-long-sequence RMT-PIN-1 RMT-PIN-2
  test-carrier RMT-PIN-1 RMT-PIN-2
  test-glitch-filter RMT-PIN-1 RMT-PIN-2
  test-bidirectional RMT-PIN-1 RMT-PIN-2
  test-loop-count RMT-PIN-1 RMT-PIN-2
  test-synchronized-write RMT-PIN-1 RMT-PIN-2
  test-encoder RMT-PIN-1 RMT-PIN-2
