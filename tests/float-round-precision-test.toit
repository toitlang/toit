// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/** Tests all supported precisions. They include factors that don't fit into 32 bits. */
main:
  expected := [
    3.0, 3.1, 3.14, 3.142, 3.1416, 3.14159, 3.141593, 3.1415927, 3.14159265,
    3.141592654, 3.1415926536, 3.14159265359, 3.14159265359, 3.1415926535898,
    3.14159265358979, 3.14159265358979,
  ]
  16.repeat: | precision/int |
    expect-equals expected[precision] (3.14159265358979.round_ --precision=precision)
    expect-equals -expected[precision] (-3.14159265358979.round_ --precision=precision)
