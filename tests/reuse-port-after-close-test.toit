// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net

ITERATIONS ::= 2_000
// Another program, like a test that runs at the same time, can take the port
// while it is free. This happens rarely.
MAX-FAILURES ::= 10

main:
  network := net.open
  test-tcp network
  test-udp network
  network.close

/**
Calls $open with a port, again and again.
The port must be free as soon as $open has closed its socket.

Calls $open with port 0 to find a free port. The $open block must return the
  port that it used.
*/
test name/string [open]:
  port := open.call 0
  failures := 0
  ITERATIONS.repeat:
    error := catch: expect-equals port (open.call port)
    if error:
      failures++
      port = open.call 0
  expect failures <= MAX-FAILURES --message="$name: port still in use $failures times"

test-tcp network/net.Client:
  test "TCP": | port/int |
    server := network.tcp-listen port
    used := server.local-address.port
    server.close
    used

test-udp network/net.Client:
  test "UDP": | port/int |
    socket := network.udp-open --port=port
    used := socket.local-address.port
    socket.close
    used
