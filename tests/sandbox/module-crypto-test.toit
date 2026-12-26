// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import .sandbox
import crypto.sha
import crypto.sha256

// SHA-224/256 and SHA-1 use pure-Toit fallbacks in sandboxes, while unported
// resource-backed hashes (SHA-512) hit PERMISSION_DENIED and direct C++
// MODULE_CRYPTO primitives remain absent.
main args:
  sandbox-test args --error="PRIMITIVE_LOOKUP_FAILED": | arguments/Map |
    expect-equals 32 (sha256.sha256 "data").size
    expect-throw "PERMISSION_DENIED": sha.sha512 "data"
    sha-start_ null 256

sha-start_ group bits/int:
  #primitive.crypto.sha-start
