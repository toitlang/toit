// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import .sandbox

// Regression test: float.parse in an untrusted process rejects oversized
// slices (> 4096 bytes) on both Strings and ByteArrays instead of allocating
// an uncharged multi-megabyte buffer or stalling strtod.
main args:
  sandbox-test args --error="DONE": | arguments/Map |
    // Exact 4096-byte inputs (both String and ByteArray) remain allowed.
    ok-str := "1." + ("0" * 4093) + "5"
    expect-equals 4096 ok-str.size
    expect-equals 1.0 (float.parse ok-str)
    expect-equals 1.0 (float.parse ok-str.to-byte-array)

    // 4097-byte String and ByteArray inputs are rejected with OUT_OF_RANGE.
    too-long := "1." + ("0" * 4094) + "5"
    expect-equals 4097 too-long.size
    expect-throw "OUT_OF_RANGE": float.parse too-long
    expect-throw "OUT_OF_RANGE": float.parse too-long.to-byte-array
    throw "DONE"
