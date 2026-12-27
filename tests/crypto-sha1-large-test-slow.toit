// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.sha1
import encoding.hex
import expect show *

/**
Tests the SHA-1 of more than 256 MB.

The length in bits doesn't fit into 31 bits anymore, which used to give
  wrong results on 32-bit platforms.
*/

CHUNK-SIZE ::= 64 * 1024

main:
  chunk := ByteArray CHUNK-SIZE
  summer := sha1.Sha1

  4095.repeat: summer.add chunk
  // One chunk less than 256 MB.
  expect-equals "86d9d6bf56286f0012bbe48dca7043810f6ef5ba"
      hex.encode summer.clone.get

  summer.add chunk
  // Exactly 256 MB.
  expect-equals "7b91dbdc56c5781edf6c8847b4aa6965566c5c75"
      hex.encode summer.clone.get

  summer.add chunk
  // One chunk more than 256 MB.
  expect-equals "feeacacb5fae7f31e35250d1374c51083e60d8aa"
      hex.encode summer.get
