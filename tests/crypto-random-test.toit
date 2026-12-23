// Copyright (C) 2024 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import crypto

main:
  bytes := crypto.random --size=0
  expect-equals 0 bytes.size

  bytes = crypto.random --size=1
  expect-equals 1 bytes.size

  bytes = crypto.random --size=10
  expect-equals 10 bytes.size

  // Verify requests larger than MBEDTLS_ENTROPY_BLOCK_SIZE (64 bytes).
  large-a := crypto.random --size=256
  large-b := crypto.random --size=256
  expect-equals 256 large-a.size
  expect-equals 256 large-b.size
  expect-not-equals large-a large-b
  expect-not-equals (ByteArray 64) large-a[192..256]

  expect-equals "INVALID_ARGUMENT" (catch: crypto.random --size=-1)
