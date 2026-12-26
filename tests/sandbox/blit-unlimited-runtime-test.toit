// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import bitmap
import expect show *
import .sandbox

// Regression test: bitmap.blit must enforce its per-call pixel budget for
// untrusted processes even when both run-time-ms and cpu-ms are 0 (unlimited),
// while trusted processes without time limits remain unrestricted.
main args:
  sandbox-test args --error="DONE" --quotas={"run-time-ms": 0, "cpu-ms": 0}: | arguments/Map |
    source := #[1]
    destination := ByteArray 1
    // Allowance is 65,536 + 4 * (1 + 1) = 65,544 pixels.
    bitmap.blit source destination 65_544
        --source-pixel-stride=0
        --destination-pixel-stride=0
        --source-line-stride=1
        --destination-line-stride=1
    expect-equals 1 destination[0]

    expect-throw "OUT_OF_RANGE":
      bitmap.blit source destination 65_545
          --source-pixel-stride=0
          --destination-pixel-stride=0
          --source-line-stride=1
          --destination-line-stride=1
    throw "DONE"
