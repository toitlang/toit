// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the receiver for PDM microphones.

A normal I2S bus sends the bits that microphones would send for a tone. It has
  exactly twice the rate of the clock, as two microphones share a data line: one
  sends while the clock is low, and one while it is high.

The bus doesn't follow the clock of the receiver, so the test doesn't know which
  of the two microphones is the left one. It can also happen that the bits change
  exactly when the receiver reads them. The test then starts again.

For the setup see the I2S pins of $Variant.
*/

import expect show *
import i2s
import io
import math
import system

import .test
import .variants

SAMPLE-RATE ::= 16_000
CLOCK-MULTIPLIER ::= 128
// So that a period of the tone has 2048 bits.
TONE ::= 1_000
AMPLITUDE ::= 0.4

/**
Converts some periods of the tone to a stream of bits, whose average is the signal.
Every bit is followed by one for the other microphone. It's the same bit if
  $both is true, and 0 otherwise.
*/
create-bits --both/bool -> ByteArray:
  PERIODS ::= 8
  bits-per-period := SAMPLE-RATE * CLOCK-MULTIPLIER / TONE
  result := ByteArray PERIODS * bits-per-period * 2 / 8
  sum1 := 0.0
  sum2 := 0.0
  word := 0
  (PERIODS * bits-per-period).repeat: | i/int |
    signal := AMPLITUDE * (math.sin 2.0 * math.PI * i / bits-per-period)
    bit := sum2 >= 0.0
    feedback := bit ? 1.0 : -1.0
    sum1 += signal - feedback
    sum2 += sum1 - feedback
    word = (word << 2) | (bit ? (both ? 3 : 2) : 0)
    // The bus sends the highest bit of a word first.
    if i % 16 == 15:
      io.LITTLE-ENDIAN.put-uint32 result (i / 16 * 4) (word & 0xffff_ffff)
      word = 0
  return result

/** Calls the $block with the amplitude of the tone, and the one of everything else. */
analyze samples/List [block] -> none:
  // A whole number of periods.
  count := samples.size
  average := (samples.reduce: | a b | a + b).to-float / count
  real := 0.0
  imaginary := 0.0
  power := 0.0
  count.repeat:
    value := (samples[it] - average) / 32768.0
    angle := 2.0 * math.PI * TONE * it / SAMPLE-RATE
    real += value * (math.cos angle)
    imaginary += value * (math.sin angle)
    power += value * value
  tone := 2.0 * (math.sqrt real * real + imaginary * imaginary) / count
  rest := math.sqrt (max 0.0 (2.0 * power / count - tone * tone))
  block.call tone rest

main:
  run-test: test

test:
  one-bits := create-bits --no-both
  both-bits := create-bits --both
  // The receiver needs the first peripheral.
  receiver := i2s.Bus.pdm --clk=Variant.CURRENT.i2s-clk2 --rx=[Variant.CURRENT.i2s-data2]
  sender := i2s.Bus --master --tx=Variant.CURRENT.i2s-data1

  // It isn't a normal bus, and a normal bus isn't a receiver for PDM.
  expect-throw "INVALID_STATE": receiver.configure --sample-rate=SAMPLE-RATE --bits-per-sample=16
  expect-throw "INVALID_STATE": sender.configure-pdm --sample-rate=SAMPLE-RATE
  expect-throw "OUT_OF_RANGE": receiver.configure-pdm --sample-rate=0
  expect-throw "INVALID_ARGUMENT": receiver.configure-pdm --sample-rate=SAMPLE-RATE --clock-multiplier=100
  expect-throw "INVALID_ARGUMENT": receiver.configure-pdm --sample-rate=SAMPLE-RATE --slots=i2s.Bus.SLOTS-STEREO-LEFT

  // Two microphones with the same signal.
  test-slots sender both-bits receiver i2s.Bus.SLOTS-STEREO-BOTH --tones=2
  // One of the two is silent. The other one must not get into its samples.
  test-slots sender one-bits receiver i2s.Bus.SLOTS-STEREO-BOTH --tones=1
  test-slots sender both-bits receiver i2s.Bus.SLOTS-MONO-LEFT --tones=1
  test-slots sender both-bits receiver i2s.Bus.SLOTS-MONO-RIGHT --tones=1

  sender.close
  receiver.close
  // The pins are free again.
  receiver = i2s.Bus.pdm --clk=Variant.CURRENT.i2s-clk2 --rx=[Variant.CURRENT.i2s-data2]
  receiver.close

/** Expects a clean tone in the given number of channels, and silence in the others. */
test-slots sender/i2s.Bus bits/ByteArray receiver/i2s.Bus slots/int --tones/int -> none:
  channels := slots == i2s.Bus.SLOTS-STEREO-BOTH ? 2 : 1
  10.repeat:
    // 64 bits per frame.
    sender.configure --sample-rate=(SAMPLE-RATE * CLOCK-MULTIPLIER * 2 / 64) --bits-per-sample=32
    receiver.configure-pdm --sample-rate=SAMPLE-RATE --clock-multiplier=CLOCK-MULTIPLIER --slots=slots
    sender.start
    sending := task --background::
      catch --unwind=(: it != "INVALID_STATE"): while true: sender.write bits
    clean-tones := 0
    silent := 0
    buffer := receive receiver --channels=channels
    sending.cancel
    sender.stop
    if channels == 1 and system.architecture == system.ARCHITECTURE-ESP32: swap-samples buffer
    channels.repeat: | channel/int |
      samples := List 800: io.LITTLE-ENDIAN.int16 buffer ((it * channels + channel) * 2)
      analyze samples: | tone/float rest/float |
        print "slots $slots, channel $channel: tone $(%.4f tone), rest $(%.4f rest)"
        if rest < 0.01 and (tone - AMPLITUDE).abs < 0.05: clean-tones++
        if rest < 0.01 and tone < 0.001: silent++
    if clean-tones == tones and silent == channels - tones: return
  expect false --message="no clean signal"

receive receiver/i2s.Bus --channels/int -> ByteArray:
  receiver.start
  buffer := ByteArray 800 * channels * 2
  start-us := 0
  start-bytes := 0
  // The filters need some time at the start.
  6.repeat: | i/int |
    filled := 0
    while filled < buffer.size: filled += receiver.read buffer[filled..]
    if i == 0: receiver.received: | bytes/int us/int |
      start-bytes = bytes
      start-us = us
  receiver.received: | bytes/int us/int |
    rate := (bytes - start-bytes) * 1_000_000 / (us - start-us) / (channels * 2)
    expect (rate - SAMPLE-RATE).abs < 100
  receiver.stop
  return buffer

swap-samples buffer/ByteArray -> none:
  (buffer.size / 4).repeat:
    sample := io.LITTLE-ENDIAN.int16 buffer (it * 4)
    io.LITTLE-ENDIAN.put-int16 buffer (it * 4) (io.LITTLE-ENDIAN.int16 buffer (it * 4 + 2))
    io.LITTLE-ENDIAN.put-int16 buffer (it * 4 + 2) sample
