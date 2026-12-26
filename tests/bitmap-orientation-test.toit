// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import bitmap show *
import expect show *

WIDTH ::= 40
HEIGHT ::= 48

/**
Tests that drawing a bitmap on a bit-oriented frame buffer sets the same pixels
  as drawing it on a byte-oriented one.
*/
main:
  if not primitives-present: return
  set-random-seed "bitmap-orientation"
  [ORIENTATION-0, ORIENTATION-90, ORIENTATION-180, ORIENTATION-270].do: | orientation/int |
    test-width orientation
    for width := 1; width <= 17; width++:
      // With a stride that is too big, the rest of the line belongs to other
      // parts of a bigger image.
      [(width + 7) / 8, 4].do: | stride/int |
        [[20, 24], [21, 27], [-2, 20], [20, -3], [38, 24], [20, 46]].do: | position/List |
          source := ByteArray stride * 5: random 0x100
          test-same source position[0] position[1]
              --orientation=orientation
              --width=width
              --stride=stride

/** The bits after the source width must not be drawn. */
test-width orientation/int:
  frame := ByteArray WIDTH * HEIGHT / 8
  bitmap-draw-bitmap 20 24
      --color=1
      --orientation=orientation
      --source=#[0xff, 0xff]
      --source-width=3
      --destination=frame
      --destination-width=WIDTH
  count := 0
  frame.do: count += it.population-count
  expect-equals 6 count

test-same source/ByteArray x/int y/int --orientation/int --width/int --stride/int:
  bits := ByteArray WIDTH * HEIGHT / 8
  bytes := ByteArray WIDTH * HEIGHT
  [1, 0].do: | color/int |
    background := 1 - color
    bitmap-zap bits background
    bytemap-zap bytes background
    [false, true].do: | bytewise/bool |
      bitmap-draw-bitmap x y
          --color=color
          --orientation=orientation
          --source=source
          --source-width=width
          --source-line-stride=stride
          --destination=(bytewise ? bytes : bits)
          --destination-width=WIDTH
          --bytewise=bytewise
    HEIGHT.repeat: | py/int |
      WIDTH.repeat: | px/int |
        // Each byte is a column of 8 pixels, with the lowest bit at the top.
        bit := (bits[px + (py >> 3) * WIDTH] >> (py & 7)) & 1
        expect-equals bytes[px + py * WIDTH] bit

/** Whether both kinds of frame buffers are supported. */
primitives-present -> bool:
  catch --unwind=(: it != "UNIMPLEMENTED"):
    bitmap-rectangle 0 0 0 1 1 (ByteArray 16) 16
    bytemap-rectangle 0 0 0 1 1 (ByteArray 16) 16
    return true
  return false
