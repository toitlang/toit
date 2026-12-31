// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import font show *
import system
import system show process-stats

FONT-COUNT ::= 50

// A font block with the characters 'A' and 'B'.
make-block -> ByteArray:
  return #[
    0x97, 0xf0, 0x17, 0x70,  // Magic.
    145, 0, 0, 0,            // Size.
    // No checksum.
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // A comment, so that the block is big enough to be measured.
    0x9d,
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 0,
    'f', 0x40, 0, 0,         // From.
    't', 0x7f, 0, 0,         // To.
    0,
    // Two characters without pixels, that are 5 and 7 pixels wide.
    5, 0, 0, 0, 0, 65, 0,
    7, 0, 0, 0, 0, 66, 0,
    0xff,
  ]

// The same font block literal surrounded by 4 bytes of prefix and suffix padding.
make-padded-block -> ByteArray:
  return #[
    1, 2, 3, 4,              // Prefix padding.
    0x97, 0xf0, 0x17, 0x70,  // Magic.
    145, 0, 0, 0,            // Size.
    // No checksum.
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    // A comment, so that the block is big enough to be measured.
    0x9d,
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x',
    'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 'x', 0,
    'f', 0x40, 0, 0,         // From.
    't', 0x7f, 0, 0,         // To.
    0,
    // Two characters without pixels, that are 5 and 7 pixels wide.
    5, 0, 0, 0, 0, 65, 0,
    7, 0, 0, 0, 0, 66, 0,
    0xff,
    5, 6, 7, 8,              // Suffix padding.
  ]

main:
  error := catch: Font [make-block]
  // Some builds of the VM don't have font support.
  if error == "UNIMPLEMENTED":
    print "No font support"
    return
  else if error:
    throw error

  test-memory
  test-modified
  test-sliced-modified

allocated -> int:
  return (process-stats --gc)[system.STATS-INDEX-BYTES-ALLOCATED-IN-OBJECT-HEAP]

/**
Measures how much memory the fonts need that $create returns.

A single measurement can be too big: it can include one-time allocations, and the
  stack can grow while we measure. Therefore returns the smallest of a few.
*/
measure [create] -> int:
  result := int.MAX
  5.repeat: result = min result (measure-once create)
  return result

measure-once [create] -> int:
  fonts := List FONT-COUNT
  before := allocated
  FONT-COUNT.repeat: fonts[it] = create.call
  result := allocated - before
  fonts.do: | font/Font |
    expect-equals (5 + 7) (font.pixel-width "AB")
    font.close
  return result

test-memory:
  copy := make-block.copy
  with-copy := measure: Font [copy]
  // The data of a literal is in the program. The fonts must use it directly.
  with-literal := measure: Font [make-block]
  expect with-literal + FONT-COUNT * 100 < with-copy
  with-page := measure: Font.from-page_ make-block
  expect with-page + FONT-COUNT * 100 < with-copy
  // A slice of a literal also points into the program image and must not be copied.
  slice := make-padded-block[4..4 + make-block.size]
  with-slice := measure: Font [slice]
  expect with-slice + FONT-COUNT * 100 < with-copy
  with-slice-page := measure: Font.from-page_ slice
  expect with-slice-page + FONT-COUNT * 100 < with-copy

test-modified:
  // The literal is copied when it is modified.
  block := make-block
  font-1 := Font [block]
  block[block.size - 15] = 6
  font-2 := Font [block]
  expect-equals (5 + 7) (font-1.pixel-width "AB")
  expect-equals (6 + 7) (font-2.pixel-width "AB")
  // The font has its own copy of data that can be modified.
  block[block.size - 15] = 8
  expect-equals (6 + 7) (font-2.pixel-width "AB")
  font-1.close
  font-2.close

test-sliced-modified:
  // A slice of a CowByteArray_ literal must stay unaffected if the original
  // CowByteArray_ is mutated later, and fonts created after mutation must
  // copy the mutated heap buffer.
  padded := make-padded-block
  slice := padded[4..4 + make-block.size]
  font-1 := Font [slice]
  padded[4 + slice.size - 15] = 6
  font-2 := Font [slice]
  expect-equals (5 + 7) (font-1.pixel-width "AB")
  expect-equals (6 + 7) (font-2.pixel-width "AB")
  // Mutating the original literal or slice again must not affect font-2.
  padded[4 + slice.size - 15] = 8
  expect-equals (6 + 7) (font-2.pixel-width "AB")
  slice[slice.size - 15] = 9
  expect-equals (6 + 7) (font-2.pixel-width "AB")
  font-1.close
  font-2.close
