// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Compares the native convolution with a simple one in Toit.

import expect show *
import io

conv2d destination/ByteArray source/ByteArray -> none
    --scratch/ByteArray=#[]
    --width/int
    --height/int
    --weights/ByteArray
    --channel-entries/ByteArray
    --kernel/int
    --stride/int
    --padding/int
    --depthwise/bool
    --zero-point/int
    --from/int
    --to/int:
  conv2d_ destination source scratch width height weights channel-entries kernel stride padding \
      depthwise zero-point from to

conv2d_ destination source scratch width height weights channel-entries kernel stride padding \
    depthwise zero-point from to -> none:
  #primitive.tensor.conv2d

main:
  test-random
  test-arguments

random-bytes size/int -> ByteArray: return ByteArray size: random 256

reference source/ByteArray --width --channels --weights --entries --kernel --stride --padding
    --depthwise --zero-point -> ByteArray:
  height := source.size / width / channels
  ow := (width + 2 * padding - kernel) / stride + 1
  oh := (height + 2 * padding - kernel) / stride + 1
  oc := entries.size / 12
  result := ByteArray ow * oh * oc
  oh.repeat: | y | ow.repeat: | x | oc.repeat: | o |
    sum := io.LITTLE-ENDIAN.int32 entries (o * 12)
    kernel.repeat: | ky | kernel.repeat: | kx |
      sy := y * stride - padding + ky
      sx := x * stride - padding + kx
      if 0 <= sy < height and 0 <= sx < width:
        if depthwise:
          w := io.LITTLE-ENDIAN.int8 weights ((o * kernel + ky) * kernel + kx)
          sum += w * source[(sy * width + sx) * channels + o]
        else:
          channels.repeat: | c |
            w := io.LITTLE-ENDIAN.int8 weights (((o * kernel + ky) * kernel + kx) * channels + c)
            sum += w * source[(sy * width + sx) * channels + c]
    multiplier := io.LITTLE-ENDIAN.int32 entries (o * 12 + 4)
    shift := io.LITTLE-ENDIAN.int32 entries (o * 12 + 8)
    value := ((sum * multiplier + (1 << (shift - 1))) >> shift) + zero-point
    result[(y * ow + x) * oc + o] = max 0 (min 255 value)
  return result

test-random:
  200.repeat:
    depthwise := (random 2) == 0
    kernel := 1 + (random 4)
    stride := 1 + (random 3)
    padding := random kernel
    channels := 1 + (random 9)
    oc := depthwise ? channels : 1 + (random 9)
    width := kernel + (random 8)
    height := kernel + (random 8)
    source := random-bytes width * height * channels
    weights := random-bytes oc * kernel * kernel * (depthwise ? 1 : channels)
    entries := ByteArray oc * 12
    oc.repeat:
      io.LITTLE-ENDIAN.put-int32 entries (it * 12) ((random 20000) - 10000)
      io.LITTLE-ENDIAN.put-int32 entries (it * 12 + 4) ((1 << 30) + (random (1 << 30)))
      io.LITTLE-ENDIAN.put-int32 entries (it * 12 + 8) (36 + (random 6))
    zero-point := random 200
    expected := reference source --width=width --channels=channels --weights=weights --entries=entries
        --kernel=kernel
        --stride=stride
        --padding=padding
        --depthwise=depthwise
        --zero-point=zero-point
    rows := (height + 2 * padding - kernel) / stride + 1
    out-line := expected.size / rows
    in-line := width * channels
    scratch := ByteArray (random 3) * 2000
    // All at once.
    actual := ByteArray expected.size
    conv2d actual source --scratch=scratch --width=width --height=height --weights=weights
        --channel-entries=entries
        --kernel=kernel
        --stride=stride
        --padding=padding
        --depthwise=depthwise
        --zero-point=zero-point
        --from=0
        --to=rows
    expect-bytes-equal expected actual
    // In pieces, with ring buffers that only have room for some lines.
    actual = ByteArray expected.size
    from := 0
    while from < rows:
      to := from + 1 + (random (rows - from))
      first := max 0 (from * stride - padding)
      last := min (height - 1) ((to - 1) * stride - padding + kernel - 1)
      // Pieces that are only padding need no lines at all.
      needed := max 0 (last - first + 1)
      in-lines := needed + (random (height - needed + 1))
      ring := ByteArray in-lines * in-line
      for y := first; y <= last; y++:
        ring.replace (y % in-lines) * in-line source y * in-line (y + 1) * in-line
      out-lines := to - from + (random (rows - (to - from) + 1))
      out-ring := ByteArray out-lines * out-line
      arguments := : | a/ByteArray b/ByteArray |
        conv2d a b --scratch=scratch --width=width --height=height --weights=weights
            --channel-entries=entries
            --kernel=kernel
            --stride=stride
            --padding=padding
            --depthwise=depthwise
            --zero-point=zero-point
            --from=from
            --to=to
      arguments.call out-ring ring
      for y := from; y < to; y++:
        actual.replace y * out-line out-ring (y % out-lines) * out-line (y % out-lines + 1) * out-line
      // Too small.
      if needed > 0:
        expect-throw "OUT_OF_BOUNDS": arguments.call out-ring ring[in-line * (in-lines - needed + 1)..]
      expect-throw "OUT_OF_BOUNDS": arguments.call out-ring[out-line * (out-lines - (to - from) + 1)..] ring
      from = to
    expect-bytes-equal expected actual

test-arguments:
  entries := ByteArray 12
  // A source of 3x3 with a kernel of 2 has an output of 2x2.
  run := : | destination source width height weights kernel from to shift |
    io.LITTLE-ENDIAN.put-int32 entries 8 shift
    conv2d (ByteArray destination) (ByteArray source) --width=width --height=height
        --weights=(ByteArray weights)
        --channel-entries=entries
        --kernel=kernel
        --stride=1
        --padding=0
        --depthwise=false
        --zero-point=0
        --from=from
        --to=to
  run.call 4 9 3 3 4 2 0 2 1
  run.call 2 6 3 3 4 2 1 2 1
  run.call 0 0 3 3 4 2 2 2 1
  expect-throw "INVALID_ARGUMENT": run.call 5 9 3 3 4 2 0 2 1
  expect-throw "INVALID_ARGUMENT": run.call 4 10 3 3 4 2 0 2 1
  expect-throw "INVALID_ARGUMENT": run.call 4 9 0 3 4 2 0 2 1
  expect-throw "INVALID_ARGUMENT": run.call 4 9 3 3 0 2 0 2 1
  expect-throw "INVALID_ARGUMENT": run.call 4 9 3 3 4 0 0 2 1
  expect-throw "INVALID_ARGUMENT": run.call 4 9 3 3 4 2 0 2 63
  expect-throw "INVALID_ARGUMENT": run.call 4 9 3 3 4 2 0 2 0
  expect-throw "INVALID_ARGUMENT": run.call 6 9 3 3 4 2 0 2 1
  expect-throw "INVALID_ARGUMENT": run.call 4 12 3 3 4 2 0 2 1
  expect-throw "OUT_OF_BOUNDS": run.call 4 9 3 3 4 2 0 3 1
  expect-throw "OUT_OF_BOUNDS": run.call 4 9 3 3 4 2 2 1 1
  expect-throw "OUT_OF_BOUNDS": run.call 4 9 3 3 4 2 -1 1 1
  expect-throw "OUT_OF_BOUNDS": run.call 2 9 3 3 4 2 0 2 1
  expect-throw "OUT_OF_BOUNDS": run.call 4 6 3 3 4 2 0 2 1
