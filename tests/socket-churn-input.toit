// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Several processes that open and close sockets as fast as they can.
// See socket-churn-test-compiler.toit.

import net

PROCESSES ::= 12
DURATION-MS ::= 5_000

main:
  PROCESSES.repeat:
    spawn::
      network := net.open
      end := Time.monotonic-us + DURATION-MS * 1000
      while Time.monotonic-us < end:
        50.repeat:
          socket := network.udp-open
          socket.close
