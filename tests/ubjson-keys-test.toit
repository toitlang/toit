// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.ubjson
import expect show *

main:
  expect-structural-equals {"a": 1, "é": 2} (ubjson.decode (ubjson.encode {"a": 1, "é": 2}))
  // The bytes of a key can also be given directly.
  expect-structural-equals {"a": 1} (ubjson.decode (ubjson.encode {#['a']: 1}))
  [1, -7].do: | key |
    expect-throw ubjson.INVALID-OBJECT-ERROR: ubjson.encode {key: 2}
    expect-throw ubjson.INVALID-OBJECT-ERROR: ubjson.encode [{"a": {key: 2}}]
