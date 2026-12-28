// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import bitmap show *
import expect show *
import font show *

import .io-utils

/**
Tests that drawing on a small canvas gives the same result as drawing on a
  large canvas and cutting out the small part.
*/

WIDTH ::= 24
HEIGHT ::= 16
MARGIN ::= 64

LARGE-WIDTH ::= WIDTH + 2 * MARGIN
LARGE-HEIGHT ::= HEIGHT + 2 * MARGIN

POSITIONS ::= [-1000, -40, -17, -8, -1, 0, 1, 7, 13, 23, 24, 25, 40, 1000]

main:
  sans10 := Font.get "sans10"
  bitmap := ByteArray 20: it * 73
  bytemap := ByteArray 100: it * 31

  4.repeat: | orientation/int |
    test-bytes: | x y canvas width |
      bytemap-draw-text x y 0xff orientation "Wij" sans10 canvas width
    test-bits: | x y canvas width |
      bitmap-draw-text x y 1 orientation "Wij" sans10 canvas width
    test-bytes: | x y canvas width |
      bitmap-draw-bitmap x y --color=0xff --orientation=orientation --source=bitmap --source-width=16 --destination=canvas --destination-width=width --bytewise
    test-bits: | x y canvas width |
      bitmap-draw-bitmap x y --color=1 --orientation=orientation --source=bitmap --source-width=16 --destination=canvas --destination-width=width
    test-bytes: | x y canvas width |
      bitmap-draw-bytemap x y --orientation=orientation --source=bytemap --source-width=10 --destination=canvas --destination-width=width

  test-line-stride bitmap bytemap
  test-rectangles
  test-bad-arguments bitmap

test-bytes [draw]:
  POSITIONS.do: | x/int |
    POSITIONS.do: | y/int |
      small := ByteArray WIDTH * HEIGHT
      draw.call x y small WIDTH
      large := ByteArray LARGE-WIDTH * LARGE-HEIGHT
      draw.call x + MARGIN y + MARGIN large LARGE-WIDTH
      HEIGHT.repeat: | line/int |
        from := (line + MARGIN) * LARGE-WIDTH + MARGIN
        expect-equals large[from..from + WIDTH] small[line * WIDTH..(line + 1) * WIDTH]

test-bits [draw]:
  POSITIONS.do: | x/int |
    POSITIONS.do: | y/int |
      small := ByteArray WIDTH * HEIGHT / 8
      draw.call x y small WIDTH
      large := ByteArray LARGE-WIDTH * LARGE-HEIGHT / 8
      draw.call x + MARGIN y + MARGIN large LARGE-WIDTH
      (HEIGHT / 8).repeat: | page/int |
        from := (page + MARGIN / 8) * LARGE-WIDTH + MARGIN
        expect-equals large[from..from + WIDTH] small[page * WIDTH..(page + 1) * WIDTH]

/** The stride must also be used if the source is neither a string nor a byte array. */
test-line-stride bitmap/ByteArray bytemap/ByteArray:
  results := [bitmap, FakeData bitmap].map: | source |
    canvas := ByteArray WIDTH * HEIGHT
    bitmap-draw-bitmap 0 0 --color=1 --source=source --source-width=8 --source-line-stride=3 --destination=canvas --destination-width=WIDTH --bytewise
    canvas
  expect-equals results[0] results[1]

  results = [bytemap, FakeData bytemap].map: | source |
    canvas := ByteArray WIDTH * HEIGHT
    bitmap-draw-bytemap 0 0 --source=source --source-width=8 --source-line-stride=11 --destination=canvas --destination-width=WIDTH
    canvas
  expect-equals results[0] results[1]

test-rectangles:
  bits := ByteArray WIDTH * HEIGHT / 8
  expect (bitmap-rectangle 1 1 1 20 10 bits WIDTH)
  expect (bitmap-rectangle 1 1 1 20 3 bits WIDTH)
  expect-not (bitmap-rectangle WIDTH 1 1 20 10 bits WIDTH)
  bytes := ByteArray WIDTH * HEIGHT
  expect (bytemap-rectangle 1 1 1 20 10 bytes WIDTH)
  expect-not (bytemap-rectangle WIDTH 1 1 20 10 bytes WIDTH)

test-bad-arguments bitmap/ByteArray:
  canvas := ByteArray WIDTH * HEIGHT
  expect-throw "OUT_OF_BOUNDS":
    bitmap-draw-bitmap 0 0 --color=1 --source=bitmap --source-width=0x3fff_ffff --destination=canvas --destination-width=WIDTH --bytewise
  // An opacity map needs a frame.
  expect-throw "WRONG_OBJECT_TYPE":
    composit-bytes canvas (ByteArray canvas.size --initial=1) null #[0] canvas false
