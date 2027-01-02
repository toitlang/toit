// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import esp32.ulp
import expect show *

// Libraries find out what the platform supports by catching the lookup
// failures of its primitives, so native code must throw the same exception
// as bytecodes for the primitives that the platform doesn't have.

main:
  expect-throw "PRIMITIVE_LOOKUP_FAILED": ulp-target
  expect-equals 0 ulp.available-memory

ulp-target -> int:
  #primitive.ulp.target:
    // The primitive is never called, so its failure code doesn't run either.
    unreachable
