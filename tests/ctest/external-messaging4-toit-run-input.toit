// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import rpc
import system.external

// Test that requests that the C side can't handle get an error as reply.
main:
  no-callbacks := external.Client.open "toit.io/external-test-no-callbacks"
  echo := external.Client.open "toit.io/external-test-echo"

  with-timeout --ms=5_000:
    expect-throw "UNIMPLEMENTED": no-callbacks.request 0 #[1, 2, 3]
    expect-throw "UNIMPLEMENTED": no-callbacks.request 0 (ByteArray 10_000)
    no-callbacks.notify #[1, 2, 3]

    // C code only gets bytes and strings.
    expect-throw "INVALID_ARGUMENT": rpc.invoke echo.pid 0 [1, 2]
    expect-equals #[1, 2, 3] (echo.request 0 #[1, 2, 3])
