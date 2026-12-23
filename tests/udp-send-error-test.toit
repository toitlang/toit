// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.udp

// A failed send must not affect later sends. On Windows the socket was never
// ready for writing again.

main:
  network := net.open
  receiver := network.udp-open
  socket := network.udp-open

  localhost := net.IpAddress.parse "127.0.0.1"
  // Fails, because the socket isn't allowed to broadcast.
  bad := udp.Datagram #[1]
      net.SocketAddress (net.IpAddress.parse "255.255.255.255") 9
  good := udp.Datagram #[2, 3]
      net.SocketAddress localhost receiver.local-address.port

  with-timeout --ms=10_000:
    3.repeat:
      expect-throw-any: socket.send bad
      socket.send good
      expect-equals #[2, 3] receiver.receive.data

  socket.close
  receiver.close
  network.close

expect-throw-any [block]:
  error := catch: block.call
  expect-not-null error
  expect-not-equals DEADLINE-EXCEEDED-ERROR error
