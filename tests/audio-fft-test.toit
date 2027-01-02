// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Compares the native Q15 Fourier transform with an exact one in Toit.

import expect show *
import io
import math

PCM-S16 ::= 2

real-fft-q15_ source twiddles window scratch destination format size power -> int:
  #primitive.audio.real-fft-q15

to-q15 value/float -> int:
  return max -32768 (min 32767 (value * 32768.0).round)

compute-twiddles size/int -> ByteArray:
  result := ByteArray size * 2
  (size / 2).repeat:
    angle := -2.0 * math.PI * it / size
    io.LITTLE-ENDIAN.put-int16 result (it * 4) (to-q15 (math.cos angle))
    io.LITTLE-ENDIAN.put-int16 result (it * 4 + 2) (to-q15 (math.sin angle))
  return result

/** Returns the real and the imaginary parts of all bins, without rounding. */
exact samples/List -> List:
  size := samples.size
  result := []
  (size / 2 + 1).repeat: | bin/int |
    real := 0.0
    imaginary := 0.0
    size.repeat: | i/int |
      angle := -2.0 * math.PI * ((bin * i) % size) / size
      real += samples[i] * (math.cos angle)
      imaginary += samples[i] * (math.sin angle)
    result.add real / size
    result.add imaginary / size
  return result

/** Calls the $block with the average and the largest error, in units of the last bit. */
compare samples/List [block] -> none:
  size := samples.size
  source := ByteArray size * 2
  size.repeat: io.LITTLE-ENDIAN.put-int16 source (it * 2) samples[it]
  destination := ByteArray (size / 2 + 1) * 4
  bins := real-fft-q15_ source (compute-twiddles size) #[] (ByteArray size * 4) destination PCM-S16 size false
  expect-equals (size / 2 + 1) bins
  expected := exact samples
  sum := 0.0
  largest := 0.0
  expected.size.repeat: | i/int |
    error := (io.LITTLE-ENDIAN.int16 destination (i * 2)) - expected[i]
    sum += error
    largest = max largest error.abs
  block.call (sum / expected.size) largest

test-size size/int -> none:
  set-random-seed "audio-fft"
  inputs := {
    "silence": List size: 0,
    "quiet noise": List size: (random 200) - 100,
    "loud noise": List size: (random 0x1_0000) - 0x8000,
    "quiet tone": List size: (100.0 * (math.sin 2.0 * math.PI * 5 * it / size)).round,
    "loud tone": List size: (32767.0 * (math.sin 2.0 * math.PI * 5 * it / size)).round,
  }
  inputs.do: | name/string samples/List |
    compare samples: | average/float largest/float |
      message := "$name, $size samples: average error $(%.3f average), largest error $(%.3f largest)"
      print message
      // If the steps don't round to the nearest value, then the average is about -1.
      expect average.abs < 0.2 --message=message
      expect largest < 4.0 --message=message

/** The products of the largest values must not overflow. */
test-extremes -> none:
  size := 64
  [-32768, 32767].do: | value/int |
    source := ByteArray size * 2
    size.repeat: io.LITTLE-ENDIAN.put-int16 source (it * 2) value
    destination := ByteArray (size / 2 + 1) * 4
    real-fft-q15_ source (compute-twiddles size) #[] (ByteArray size * 4) destination PCM-S16 size false
    expect ((io.LITTLE-ENDIAN.int16 destination 0) - value).abs <= 6
    (size / 2).repeat:
      expect (io.LITTLE-ENDIAN.int16 destination (it * 4 + 4)).abs <= 4

main:
  test-size 64
  test-size 512
  test-extremes
