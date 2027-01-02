// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import rmt

main:
  // There is no RMT peripheral on the host. The default idle level must lead to the
  // same error as an explicit one, and not fail earlier.
  with-level := catch: rmt.Channel 5 --output --idle-level=0  // @no-warn
  without-level := catch: rmt.Channel 5 --output  // @no-warn
  expect-not-null with-level
  expect-equals with-level without-level
