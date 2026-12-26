// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Measures the native convolution with layers of two real networks.

- "wake word": a model of the microWakeWord project that listens for a word. It
  computes one row at a time.
- "camera": a network that recognizes hand signs in a picture. It computes some
  rows at a time.

The values are random, since the time doesn't depend on them.

Run it on the host with `toit run`, or install it as a container on an ESP32 whose
  firmware has the option `TOIT_TENSOR`. It takes some seconds, and then prints
  for every layer the time of a call. The cycles per multiplication are for a
  clock of $MHZ MHz and have no meaning on the host.
*/

import io

import .tensor-benchmark-weights

MHZ ::= 240
SCRATCH-SIZE ::= 16_384
MIN-DURATION-US ::= 50_000

conv2d_ destination source scratch weights entries layout from to -> none:
  #primitive.tensor.conv2d

class Layer:
  name/string
  width/int
  channels/int
  out-channels/int
  kernel-width/int
  kernel-height/int
  stride/int
  depthwise/bool
  rows/int

  constructor .name
      --.width=1
      --.channels
      --.out-channels=channels
      --kernel=1
      --.kernel-width=kernel
      --.kernel-height=kernel
      --.stride=1
      --.depthwise=false
      --.rows=1:

  height -> int: return (rows - 1) * stride + kernel-height
  padding -> int: return kernel-width / 2
  out-width -> int: return (width + 2 * padding - kernel-width) / stride + 1
  source-size -> int: return width * height * channels
  destination-size -> int: return out-width * rows * out-channels
  weights-size -> int:
    return kernel-width * kernel-height * out-channels * (depthwise ? 1 : channels)

  /** The number of multiplications. The padding counts too. */
  operations -> int: return weights-size * out-width * rows

  layout -> ByteArray:
    fields := [
      width, height, out-width, rows, kernel-width, kernel-height, stride, stride,
      padding, 0, 1, 1, depthwise ? 1 : 0, -128, -128, -128, 127,
    ]
    result := ByteArray fields.size * 4
    fields.size.repeat: io.LITTLE-ENDIAN.put-int32 result (it * 4) fields[it]
    return result

  entries -> ByteArray:
    // The biases stay 0. The scale is 2^-9.
    result := ByteArray out-channels * 12
    out-channels.repeat:
      io.LITTLE-ENDIAN.put-int32 result ((out-channels + it) * 4) (1 << 30)
      io.LITTLE-ENDIAN.put-int32 result ((2 * out-channels + it) * 4) -8
    return result

WAKE-WORD ::= [
  Layer "dense 5x40 -> 32" --channels=200 --out-channels=32,
  Layer "depthwise 5x1, 32" --channels=32 --kernel-width=1 --kernel-height=5 --depthwise,
  Layer "dense 32 -> 64" --channels=32 --out-channels=64,
  Layer "depthwise 11x1, 64" --channels=64 --kernel-width=1 --kernel-height=11 --depthwise,
  Layer "dense 64 -> 64" --channels=64 --out-channels=64,
  Layer "depthwise 23x1, 64" --channels=64 --kernel-width=1 --kernel-height=23 --depthwise,
  Layer "dense 6x64 -> 1" --channels=384 --out-channels=1,
]

CAMERA ::= [
  Layer "3x3/2, 1 -> 16" --width=96 --channels=1 --out-channels=16 --kernel=3 --stride=2 --rows=4,
  Layer "depthwise 3x3, 16" --width=48 --channels=16 --kernel=3 --depthwise --rows=4,
  Layer "1x1, 16 -> 32" --width=48 --channels=16 --out-channels=32 --rows=4,
  Layer "depthwise 3x3/2, 32" --width=48 --channels=32 --kernel=3 --stride=2 --depthwise --rows=2,
  Layer "1x1, 32 -> 64" --width=24 --channels=32 --out-channels=64 --rows=4,
  Layer "1x1, 64 -> 64" --width=24 --channels=64 --out-channels=64 --rows=4,
]

main:
  print "wake word"
  WAKE-WORD.do: measure it
  print "camera"
  CAMERA.do: measure it
  print "memory, with $(WAKE-WORD[4].name)"
  measure-memory WAKE-WORD[4]
  print "done"

/** Measures the $layer with and without working memory, and tensors that aren't on the Toit heap. */
measure layer/Layer:
  destination := ByteArray.external layer.destination-size
  source := ByteArray.external layer.source-size
  weights := random-bytes layer.weights-size
  report layer "" destination source (ByteArray.external SCRATCH-SIZE) weights
  report layer ", no scratch" destination source #[] weights

/**
Measures the $layer with tensors in different places.

The Toit heap is in external memory (PSRAM), if the board has some.
*/
measure-memory layer/Layer:
  heap := :: ByteArray it
  external := :: ByteArray.external it
  [["heap", heap], ["external", external]].do: | tensors/List |
    [["heap", heap], ["external", external], ["flash", null]].do: | place/List |
      weights := WEIGHTS
      if place[1]:
        weights = place[1].call layer.weights-size
        weights.replace 0 WEIGHTS
      report layer ", tensors: $tensors[0], weights: $place[0]"
          tensors[1].call layer.destination-size
          tensors[1].call layer.source-size
          tensors[1].call SCRATCH-SIZE
          weights

random-bytes size/int -> ByteArray:
  result := ByteArray.external size
  size.repeat: result[it] = random 256
  return result

report layer/Layer suffix/string destination/ByteArray source/ByteArray scratch/ByteArray weights/ByteArray:
  source.size.repeat: source[it] = random 256
  entries := layer.entries
  layout := layer.layout
  rows := layer.rows
  // The first call has to fill the caches.
  conv2d_ destination source scratch weights entries layout 0 rows
  calls := 1
  us := 0
  while true:
    start := Time.monotonic-us
    calls.repeat: conv2d_ destination source scratch weights entries layout 0 rows
    us = Time.monotonic-us - start
    if us >= MIN-DURATION-US: break
    calls *= 2
    // Let other tasks and the watchdog have their turn.
    sleep --ms=10
  per-call := us.to-float / calls
  cycles := per-call * MHZ / layer.operations
  print "  $layer.name$suffix: $(%.1f per-call) us, $layer.operations multiplications, $(%.2f cycles) cycles each"
