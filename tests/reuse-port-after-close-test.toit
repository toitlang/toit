// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net

ITERATIONS ::= 2_000

main:
  network := net.open
  test-tcp network
  test-udp network
  network.close

// A port must be free as soon as the call to `close` returns.
test-tcp network/net.Client:
  server := network.tcp-listen 0
  port := server.local-address.port
  server.close
  ITERATIONS.repeat:
    server = network.tcp-listen port
    expect-equals port server.local-address.port
    server.close

test-udp network/net.Client:
  socket := network.udp-open
  port := socket.local-address.port
  socket.close
  ITERATIONS.repeat:
    socket = network.udp-open --port=port
    expect-equals port socket.local-address.port
    socket.close
