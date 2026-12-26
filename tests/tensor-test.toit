// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Compares the native convolution with a simple one in Toit.

import expect show *
import io

conv2d destination/ByteArray source/ByteArray -> none
    --scratch/ByteArray=#[]
    --weights/ByteArray
    --entries/ByteArray
    --layout/ByteArray
    --from/int
    --to/int:
  conv2d_ destination source scratch weights entries layout from to

conv2d_ destination source scratch weights entries layout from to -> none:
  #primitive.tensor.conv2d

/** The numbers of a convolution that don't change from call to call. */
class Layout:
  width/int := 3
  height/int := 3
  out-width/int := 2
  out-height/int := 2
  kernel-width/int := 2
  kernel-height/int := 2
  stride-x/int := 1
  stride-y/int := 1
  padding-left/int := 0
  padding-top/int := 0
  dilation-x/int := 1
  dilation-y/int := 1
  depthwise/bool := false
  input-zero-point/int := 0
  output-zero-point/int := 0
  minimum/int := -128
  maximum/int := 127

  to-byte-array -> ByteArray:
    fields := [
      width, height, out-width, out-height, kernel-width, kernel-height, stride-x, stride-y,
      padding-left, padding-top, dilation-x, dilation-y, depthwise ? 1 : 0,
      input-zero-point, output-zero-point, minimum, maximum,
    ]
    result := ByteArray fields.size * 4
    fields.size.repeat: io.LITTLE-ENDIAN.put-int32 result (it * 4) fields[it]
    return result

  /** The first line of the source that the rows starting at $from need. */
  first-line from/int -> int: return max 0 (from * stride-y - padding-top)

  /** The last line of the source that the rows up to $to need. */
  last-line to/int -> int:
    return min (height - 1) ((to - 1) * stride-y - padding-top + (kernel-height - 1) * dilation-y)

main:
  test-known-values
  test-random
  test-large
  test-processes
  test-arguments

random-bytes size/int -> ByteArray: return ByteArray size: random 256

/** Like the functions of the same name in TensorFlow Lite. */
requantize sum/int multiplier/int shift/int -> int:
  if shift > 0: sum = to-int32 (sum << shift)
  high := (sum * multiplier + (1 << 30)) >> 31
  if shift >= 0: return high
  right := -shift
  mask := (1 << right) - 1
  threshold := (mask >> 1) + (high < 0 ? 1 : 0)
  return (high >> right) + ((high & mask) > threshold ? 1 : 0)

to-int32 value/int -> int:
  value &= 0xffff_ffff
  return value >= 0x8000_0000 ? value - 0x1_0000_0000 : value

reference layout/Layout source/ByteArray --channels/int --weights/ByteArray --entries/ByteArray -> ByteArray:
  oc := entries.size / 12
  result := ByteArray layout.out-width * layout.out-height * oc
  int8 := : | bytes/ByteArray index/int | io.LITTLE-ENDIAN.int8 bytes index
  layout.out-height.repeat: | y | layout.out-width.repeat: | x | oc.repeat: | o |
    sum := io.LITTLE-ENDIAN.int32 entries (o * 4)
    layout.kernel-height.repeat: | ky | layout.kernel-width.repeat: | kx |
      sy := y * layout.stride-y - layout.padding-top + ky * layout.dilation-y
      sx := x * layout.stride-x - layout.padding-left + kx * layout.dilation-x
      if 0 <= sy < layout.height and 0 <= sx < layout.width:
        pixel := (sy * layout.width + sx) * channels
        if layout.depthwise:
          w := int8.call weights ((ky * layout.kernel-width + kx) * channels + o)
          sum += w * ((int8.call source (pixel + o)) - layout.input-zero-point)
        else:
          position := ((o * layout.kernel-height + ky) * layout.kernel-width + kx) * channels
          channels.repeat: | c |
            w := int8.call weights (position + c)
            sum += w * ((int8.call source (pixel + c)) - layout.input-zero-point)
    multiplier := io.LITTLE-ENDIAN.int32 entries ((oc + o) * 4)
    shift := io.LITTLE-ENDIAN.int32 entries ((2 * oc + o) * 4)
    value := (requantize sum multiplier shift) + layout.output-zero-point
    result[(y * layout.out-width + x) * oc + o] = max layout.minimum (min layout.maximum value)
  return result

entry biases/List multipliers/List shifts/List -> ByteArray:
  values := biases + multipliers + shifts
  result := ByteArray values.size * 4
  values.size.repeat: io.LITTLE-ENDIAN.put-int32 result (it * 4) values[it]
  return result

/**
Tests the rounding with results that were computed by hand.

The first step rounds half up, and the second one half away from 0.
*/
test-known-values:
  run := : | input/int bias/int multiplier/int shift/int |
    layout := Layout
    layout.width = layout.height = layout.out-width = layout.out-height = 1
    layout.kernel-width = layout.kernel-height = 1
    result := ByteArray 1
    conv2d result #[input & 0xff]
        --weights=#[1]
        --entries=(entry [bias] [multiplier] [shift])
        --layout=layout.to-byte-array
        --from=0
        --to=1
    io.LITTLE-ENDIAN.int8 result 0
  half := 1 << 30
  expect-equals 2 (run.call 3 0 half 0)      // 1.5.
  expect-equals -1 (run.call -3 0 half 0)    // -1.5.
  expect-equals 5 (run.call 5 0 half 1)
  expect-equals 3 (run.call 10 0 half -1)    // 2.5.
  expect-equals -3 (run.call -10 0 half -1)  // -2.5.
  expect-equals 1 (run.call 5 0 half -2)     // 0.625, but the first step rounds to 3.
  expect-equals -1 (run.call -7 0 half -2)   // -0.875.
  expect-equals 127 (run.call 0 1000 half 0)
  expect-equals -128 (run.call 0 -1000 half 0)
  expect-equals 0 (run.call 0 -1000 half -31)

test-random:
  300.repeat:
    layout := Layout
    layout.depthwise = (random 2) == 0
    // The square kernels of 3 have their own implementation on some chips.
    square := (random 3) == 0
    layout.kernel-width = square ? 3 : 1 + (random 5)
    layout.kernel-height = square ? 3 : 1 + (random 5)
    layout.dilation-x = (random 3) == 0 ? 1 + (random 3) : 1
    layout.dilation-y = (random 3) == 0 ? 1 + (random 3) : 1
    layout.stride-x = 1 + (random 3)
    layout.stride-y = 1 + (random 3)
    span-x := (layout.kernel-width - 1) * layout.dilation-x
    span-y := (layout.kernel-height - 1) * layout.dilation-y
    layout.padding-left = random (span-x + 1)
    layout.padding-top = random (span-y + 1)
    layout.width = 1 + (random 10)
    layout.height = 1 + (random 10)
    // The kernel can reach over the end of the source, but has to touch it.
    layout.out-width = 1 + (random ((layout.width - 1 + layout.padding-left) / layout.stride-x + 1))
    layout.out-height = 1 + (random ((layout.height - 1 + layout.padding-top) / layout.stride-y + 1))
    layout.input-zero-point = (random 256) - 128
    layout.output-zero-point = (random 256) - 128
    if (random 2) == 0:
      layout.minimum = (random 256) - 128
      layout.maximum = layout.minimum + (random (128 - layout.minimum))

    channels := 1 + (random 9)
    oc := layout.depthwise ? channels : 1 + (random 9)
    in-line := layout.width * channels
    out-line := layout.out-width * oc
    rows := layout.out-height
    source := random-bytes layout.height * in-line
    kernel-size := layout.kernel-width * layout.kernel-height
    weights := random-bytes oc * kernel-size * (layout.depthwise ? 1 : channels)
    entries := entry
        List oc: (random 20000) - 10000
        List oc: (1 << 30) + (random (1 << 30))
        List oc: (random 12) - 10
    layout-bytes := layout.to-byte-array
    expected := reference layout source --channels=channels --weights=weights --entries=entries

    scratch := ByteArray (random 3) * 2000
    if scratch.size > 0: scratch = scratch[random 4..]
    // All at once.
    actual := ByteArray expected.size
    conv2d actual source
        --scratch=scratch
        --weights=weights
        --entries=entries
        --layout=layout-bytes
        --from=0
        --to=rows
    expect-bytes-equal expected actual

    // In pieces, with ring buffers that only have room for some lines.
    actual = ByteArray expected.size
    from := 0
    while from < rows:
      to := from + 1 + (random (rows - from))
      first := layout.first-line from
      last := layout.last-line to
      needed := max 0 (last - first + 1)
      in-lines := needed + (random (layout.height - needed + 1))
      ring := ByteArray in-lines * in-line
      for y := first; y <= last; y++:
        ring.replace (y % in-lines) * in-line source y * in-line (y + 1) * in-line
      out-lines := to - from + (random (rows - (to - from) + 1))
      out-ring := ByteArray out-lines * out-line
      run := : | a/ByteArray b/ByteArray |
        conv2d a b
            --scratch=scratch
            --weights=weights
            --entries=entries
            --layout=layout-bytes
            --from=from
            --to=to
      run.call out-ring ring
      for y := from; y < to; y++:
        actual.replace y * out-line out-ring (y % out-lines) * out-line (y % out-lines + 1) * out-line
      // Too small.
      if needed > 0:
        expect-throw "OUT_OF_BOUNDS": run.call out-ring ring[in-line * (in-lines - needed + 1)..]
      expect-throw "OUT_OF_BOUNDS": run.call out-ring[out-line * (out-lines - (to - from) + 1)..] ring
      from = to
    expect-bytes-equal expected actual

/**
Tests convolutions that are large enough for using a second core.

A single row never does that, so computing one row at a time must have the same result.
*/
test-large:
  [false, true].do: | depthwise/bool |
    [0, 100, 3_000, 8_001].do: | scratch-size/int |
      layout := Layout
      layout.depthwise = depthwise
      layout.kernel-width = layout.kernel-height = 3
      layout.padding-left = layout.padding-top = 1
      layout.width = layout.out-width = 20
      layout.height = layout.out-height = 16
      layout.input-zero-point = -100
      channels := 16
      source := random-bytes layout.width * layout.height * channels
      weights := random-bytes channels * 9 * (depthwise ? 1 : channels)
      entries := entry (List channels: 1000 * it) (List channels: 1 << 30) (List channels: -7)
      line := layout.width * channels
      run := : | destination/ByteArray from/int to/int |
        conv2d destination source
            --scratch=(ByteArray scratch-size)
            --weights=weights
            --entries=entries
            --layout=layout.to-byte-array
            --from=from
            --to=to
      expected := ByteArray source.size
      layout.height.repeat:
        run.call expected it (it + 1)
      [[0, 16], [0, 15], [3, 12]].do: | range/List |
        from := range[0]
        to := range[1]
        actual := ByteArray source.size
        run.call actual from to
        expect-bytes-equal expected[from * line..to * line] actual[from * line..to * line]
        expect (actual[..from * line].every: it == 0)
        expect (actual[to * line..].every: it == 0)

/**
Tests that several processes can compute convolutions at the same time.

If one of them fails, then the exit code of the program isn't 0.
*/
test-processes:
  3.repeat: spawn:: 5.repeat: test-large

test-arguments:
  // A source of 3x3 with a kernel of 2x2 has an output of 2x2.
  run := : | destination/int source/int weights/int from/int to/int |
    conv2d (ByteArray destination) (ByteArray source)
        --weights=(ByteArray weights)
        --entries=(entry [0] [1 << 30] [0])
        --layout=(Layout).to-byte-array
        --from=from
        --to=to
  run.call 4 9 4 0 2
  run.call 2 6 4 1 2
  run.call 0 0 4 2 2
  expect-throw "INVALID_ARGUMENT": run.call 5 9 4 0 2
  expect-throw "INVALID_ARGUMENT": run.call 6 9 4 0 2
  expect-throw "INVALID_ARGUMENT": run.call 4 10 4 0 2
  expect-throw "INVALID_ARGUMENT": run.call 4 12 4 0 2
  expect-throw "INVALID_ARGUMENT": run.call 4 9 0 0 2
  expect-throw "INVALID_ARGUMENT": run.call 4 9 3 0 2
  expect-throw "OUT_OF_BOUNDS": run.call 4 9 4 0 3
  expect-throw "OUT_OF_BOUNDS": run.call 4 9 4 2 1
  expect-throw "OUT_OF_BOUNDS": run.call 4 9 4 -1 1
  expect-throw "OUT_OF_BOUNDS": run.call 2 9 4 0 2
  expect-throw "OUT_OF_BOUNDS": run.call 4 6 4 0 2

  run-entries := : | entries/ByteArray |
    conv2d (ByteArray 4) (ByteArray 9)
        --weights=(ByteArray 4)
        --entries=entries
        --layout=(Layout).to-byte-array
        --from=0
        --to=2
  run-entries.call (entry [0] [0] [-31])
  run-entries.call (entry [0] [0] [30])
  expect-throw "INVALID_ARGUMENT": run-entries.call (entry [0] [0] [-32])
  expect-throw "INVALID_ARGUMENT": run-entries.call (entry [0] [0] [31])
  expect-throw "INVALID_ARGUMENT": run-entries.call (entry [0] [-1] [0])
  expect-throw "INVALID_ARGUMENT": run-entries.call #[]
  expect-throw "INVALID_ARGUMENT": run-entries.call (ByteArray 11)

  // The layout is valid without a change.
  run-layout := : | change/Lambda |
    layout := Layout
    change.call layout
    conv2d (ByteArray 4) (ByteArray 9)
        --weights=(ByteArray 4)
        --entries=(entry [0] [1 << 30] [0])
        --layout=layout.to-byte-array
        --from=0
        --to=2
  run-layout.call:: null
  [
    :: it.width = 0,
    :: it.height = 0,
    :: it.height = 2,  // Less than the lines of the source.
    :: it.out-width = 0,
    :: it.out-height = 0,
    :: it.out-width = 4,  // The last position of the kernel is outside.
    :: it.out-height = 4,
    :: it.kernel-width = 0,
    :: it.kernel-height = 0,
    :: it.kernel-width = 257,
    :: it.stride-x = 0,
    :: it.stride-y = 0,
    :: it.stride-x = 3,
    :: it.padding-left = -1,
    :: it.padding-top = -1,
    :: it.padding-left = 2,
    :: it.padding-top = 2,
    :: it.dilation-x = 0,
    :: it.dilation-y = 0,
    :: it.input-zero-point = 128,
    :: it.input-zero-point = -129,
    :: it.output-zero-point = 128,
    :: it.minimum = -129,
    :: it.maximum = 128,
    :: it.minimum = 1; it.maximum = 0,
  ].do: | change/Lambda |
    expect-throw "INVALID_ARGUMENT": run-layout.call change
  expect-throw "INVALID_ARGUMENT":
    conv2d (ByteArray 4) (ByteArray 9)
        --weights=(ByteArray 4)
        --entries=(entry [0] [1 << 30] [0])
        --layout=(Layout).to-byte-array[4..]
        --from=0
        --to=2
