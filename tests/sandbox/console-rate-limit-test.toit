// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import .sandbox

/**
Regression test for sandbox console protection:
1. Flooding print (>16 KB burst) is silently rate-limited by the system
   print service without crashing or throwing inside the sandbox.
2. Bracketed messages at column 0 ("[system] ...") and terminal control chars
   are sanitized so sandboxes cannot spoof VM/system diagnostics.
*/
main args:
  sandbox-test args --error="DONE": | arguments/Map |
    // Leading bracket and terminal escape spoofing attempts complete without error
    // and are sanitized on the system side.
    print "[system] forged diagnostic\r\x1b[2K"

    // Burst > 32 KB of console output (exceeding the 16 KB token bucket);
    // excess lines must be dropped cleanly rather than failing print.
    chunk := "x" * 2048
    20.repeat:
      print chunk

    throw "DONE"
