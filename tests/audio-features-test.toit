// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Compares the native functions for the input of keyword models with simple
// ones in Toit.

import expect show *
import io
import math

LE ::= io.LITTLE-ENDIAN

pcm-amplify_ source destination format bits -> int:
  #primitive.audio.pcm-amplify

filterbank_ spectrum first-bin weights ends destination -> none:
  #primitive.audio.filterbank

normalize-bands_ bands noise gains parameters destination -> none:
  #primitive.audio.normalize-bands

PCM-U8 ::= 0
PCM-S16 ::= 2
PCM-S24 ::= 3
PCM-S32 ::= 4

int16s values/List -> ByteArray:
  result := ByteArray values.size * 2
  values.size.repeat: LE.put-uint16 result (it * 2) (values[it] & 0xffff)
  return result

test-amplify:
  [[PCM-S16, 2], [PCM-S24, 3], [PCM-S32, 4]].do: | pair/List |
    format/int := pair[0]
    size/int := pair[1]
    limit := 1 << (size * 8 - 1)
    values := [0, 1, -1, 100, -100, limit / 2, -limit / 2, limit - 1, -limit]
    40.repeat: values.add (random limit) - limit / 2
    source := ByteArray values.size * size
    values.size.repeat: LE.put-uint source size (it * size) values[it]
    [0, 1, 7, 15, 31].do: | bits/int |
      destination := ByteArray source.size
      expect-equals values.size (pcm-amplify_ source destination format bits)
      values.size.repeat:
        expected := max -limit (min (limit - 1) (values[it] << bits))
        expect-equals expected (LE.read-int destination size (it * size))
      // The destination can be the source.
      in-place := source.copy
      pcm-amplify_ in-place in-place format bits
      expect-equals destination in-place

  // Only as many samples as fit.
  short := ByteArray 5
  expect-equals 2 (pcm-amplify_ (int16s [1, 2, 3]) short PCM-S16 1)
  expect-equals #[2, 0, 4, 0, 0] short
  expect-throw "INVALID_ARGUMENT": pcm-amplify_ #[] #[] 99 1
  expect-throw "INVALID_ARGUMENT": pcm-amplify_ #[] #[] PCM-S16 -1
  expect-throw "INVALID_ARGUMENT": pcm-amplify_ #[] #[] PCM-S16 32

filterbank spectrum/List first-bin/int weights/List ends/List -> List:
  sums := List ends.size + 1: 0
  weights.size.repeat: | i/int |
    band := 0
    while ends[band] <= i: band++
    real/int := spectrum[(first-bin + i) * 2]
    imaginary/int := spectrum[(first-bin + i) * 2 + 1]
    energy := real * real + imaginary * imaginary
    sums[band] += energy * weights[i]
    sums[band + 1] += energy * (4096 - weights[i])
  return List ends.size - 1: (math.sqrt sums[it + 1].to-float).round

test-filterbank:
  BINS ::= 65
  20.repeat: | round/int |
    amplitude := 1 << (1 + round % 16)
    spectrum := List BINS * 2: (random amplitude) - amplitude / 2
    // The largest values must not overflow.
    if round == 15: spectrum = List BINS * 2: -32768
    first-bin := random 5
    weights := List 60: random 4097
    ends := [3, 3, 10, 11, 30, 60]  // One of the ranges is empty.
    destination := ByteArray (ends.size - 1) * 4
    filterbank_ (int16s spectrum) first-bin (int16s weights) (int16s ends) destination
    expected := filterbank spectrum first-bin weights ends
    expected.size.repeat: expect-equals expected[it] (LE.uint32 destination (it * 4))

  spectrum := ByteArray 40
  expect-throw "INVALID_ARGUMENT": filterbank_ spectrum -1 (int16s [1]) (int16s [0, 1]) (ByteArray 4)
  expect-throw "INVALID_ARGUMENT": filterbank_ spectrum 10 (int16s [1]) (int16s [0, 1]) (ByteArray 4)
  expect-throw "INVALID_ARGUMENT": filterbank_ spectrum 0 (int16s [1]) (int16s [0, 1]) (ByteArray 8)
  expect-throw "INVALID_ARGUMENT": filterbank_ spectrum 0 (int16s [1]) (int16s [1]) #[]
  expect-throw "OUT_OF_BOUNDS": filterbank_ spectrum 0 (int16s [1]) (int16s [0, 2]) (ByteArray 4)
  expect-throw "OUT_OF_BOUNDS": filterbank_ spectrum 0 (int16s [1, 1]) (int16s [2, 1]) (ByteArray 4)

/** The gains for the noise levels 0 and 1, and three coefficients for every other number of bits. */
compute-gains -> List:
  gain := : | noise/int |
    min 0x7fff (2097152.0 * (math.pow (noise / 128.0 + 80.0) -0.95) + 0.5).to-int
  result := [gain.call 0, gain.call 1]
  for bits := 2; bits <= 32; bits++:
    start := 1 << (bits - 1)
    y0/int := gain.call start
    y1/int := gain.call start + start / 2
    y2/int := gain.call (min 0xffff_ffff (2 * start))
    a1 := 4 * (y1 - y0) - (y2 - y0)
    result.add-all [y0, a1, y2 - y0 - a1]
  return result

/** Updates the $noise, and returns the features. */
normalize bands/List noise/List gains/List parameters/List -> List:
  return List bands.size: | i/int |
    signal/int := bands[i] >> parameters[0]
    smoothing/int := parameters[1 + i % 2]
    average := (signal * 1024 * smoothing + noise[i] * (16384 - smoothing)) >> 14
    noise[i] = average
    signal = max ((signal * parameters[3]) >> 14) ((signal * 1024 - (min average (signal * 1024))) >> 10)

    level := min average 0xffff_ffff
    gain/int := ?
    if level < 2:
      gain = gains[level]
    else:
      bits := 64 - level.count-leading-zeros
      fraction := ((level << 11) >> bits) & 0x3ff
      entry := bits * 3 - 4
      gain = (gains[entry + 2] * fraction) >> 5
      gain += gains[entry + 1] * 32
      gain = gains[entry] + ((gain * fraction + 16384) >> 15)

    ratio := (signal * gain) >> 6
    compressed := 8 * (ratio < 8192 ? (ratio * ratio) >> 20 : (ratio >> 6) - 64)
    logarithm := compressed > 1 ? ((math.log compressed) * 64.0 + 0.5).to-int : 0
    max -128 (min 127 (logarithm * 256 + parameters[4] / 2) / parameters[4] - 128)

int32s values/List -> ByteArray:
  result := ByteArray values.size * 4
  values.size.repeat: LE.put-int32 result (it * 4) values[it]
  return result

test-normalize-bands:
  BANDS ::= 40
  gains := compute-gains
  noise := List BANDS: 0
  noise-bytes := ByteArray BANDS * 8
  differences := 0
  frames := 200
  frames.repeat: | frame/int |
    // Gets louder and quieter again.
    amplitude := 1 << (2 + (frame % 60) / 2)
    bands := List BANDS: random amplitude
    if frame == 199: bands = List BANDS: 0xffff_ffff
    bands-bytes := ByteArray BANDS * 4
    BANDS.repeat: LE.put-uint32 bands-bytes (it * 4) bands[it]
    parameters := [frame % 8, 409, 983, 819, 666]
    destination := ByteArray BANDS
    normalize-bands_ bands-bytes noise-bytes (int16s gains) (int32s parameters) destination
    expected := normalize bands noise gains parameters
    BANDS.repeat:
      expect-equals noise[it] (LE.int64 noise-bytes (it * 8))
      difference := (LE.int8 destination it) - expected[it]
      // The native code has a logarithm with less precision.
      expect difference.abs <= 1
      if difference != 0: differences++
  expect differences <= frames * BANDS / 100

  parameters := [0, 409, 983, 819, 666]
  check := : | index/int value/int |
    changed := parameters.copy
    changed[index] = value
    expect-throw "OUT_OF_RANGE":
      normalize-bands_ (ByteArray 4) (ByteArray 8) (int16s gains) (int32s changed) (ByteArray 1)
  check.call 0 -1
  check.call 0 32
  check.call 1 -1
  check.call 2 16385
  check.call 4 0
  expect-throw "INVALID_ARGUMENT":
    normalize-bands_ (ByteArray 4) (ByteArray 8) (int16s gains) (int32s parameters) (ByteArray 2)
  expect-throw "INVALID_ARGUMENT":
    normalize-bands_ (ByteArray 4) (ByteArray 8) (int16s [1, 2]) (int32s parameters) (ByteArray 1)

  // Wrong tables and noise levels give wrong results, but nothing worse.
  50.repeat:
    normalize-bands_
        ByteArray 8: random 256
        ByteArray 16: random 256
        ByteArray gains.size * 2: random 256
        int32s [random 32, random 16385, random 16385, random 16385, 1 + (random 1000)]
        ByteArray 2

main:
  set-random-seed "audio-features"
  test-amplify
  test-filterbank
  test-normalize-bands
