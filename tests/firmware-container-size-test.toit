// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io show LITTLE-ENDIAN
import uuid show Uuid

import ..tools.firmware as firmware

/**
Tests that the size of a container, as stored in the image table of the
  firmware, is the size of its relocated image.
*/
main:
  [4, 8].do: | word-size/int |
    // Each chunk has one word of relocation information, followed by one word
    // for each of its bits.
    chunk-size := (1 + word-size * 8) * word-size
    relocatable := ByteArray 3 * chunk-size
    LITTLE-ENDIAN.put-uint32 relocatable word-size 0xdeadface

    container := firmware.ContainerEntry Uuid.NIL "test" relocatable
        --flags=0
        --assets=null
        --word-size=word-size
    image := container.relocate
        --relocation-base=0
        --attach-assets
        --system-uuid=Uuid.NIL
    expect-equals (3 * word-size * 8 * word-size) image.size
    expect-equals image.size container.relocated-size
