// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import font show Font
import font-x11-adobe.sans-08

/**
Checks that the memory of a font isn't charged to the process anymore after
  the font has been closed.
*/
main:
  block := sans-08.ASCII.copy  // Not in the program image, so the font copies it.
  limit := 200_000
  set-max-heap-size_ limit
  rounds := 3 * limit / block.size
  rounds.repeat:
    font := Font [block]
    expect (font.contains 'a')
    font.close

    // The first block is fine, the second one isn't.
    expect-throw "INVALID_ARGUMENT": Font [block, ByteArray 100]
  print "$rounds rounds with $block.size bytes"
