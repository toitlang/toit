// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import .sandbox
import encoding.base64
import encoding.tison

// Pure-Toit base64 fallback works in sandboxes; raw C++ MODULE_ENCODING
// primitives (including tison) remain absent.
main args:
  sandbox-test args --error="PRIMITIVE_LOOKUP_FAILED": | arguments/Map |
    encoded := base64.encode #[1, 2, 3]
    expect-equals "AQID" encoded
    expect-equals #[1, 2, 3] (base64.decode encoded)
    tison.encode "denied"
