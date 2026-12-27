// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that closing a BLE adapter works when there isn't any memory left.
*/

import ble
import crypto.adler32
import crypto.sha256
import expect show *

import .test

main:
  run-test: test

test:
  10.repeat:
    adapter := ble.Adapter
    adapter.central
    ballast := List 2000
    used := 0
    [4000, 1000].do: | block-size/int |
      while used < ballast.size:
        exception := catch: ballast[used] = create-off-heap-byte-array block-size
        if exception: break
        used++
    // Byte arrays leave some memory for native code. Objects of native code also use that.
    // The second kind is small enough for all holes.
    2.repeat: | kind/int |
      while used < ballast.size:
        exception := catch: ballast[used] = kind == 0 ? sha256.Sha256 : adler32.Adler32
        if exception: break
        used++
    expect used > 0
    adapter.close
    ballast = []
