// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.udp

CLIENTS ::= 5

/**
Tests that a received datagram has the address of its sender, even if the next
  datagram has already arrived.
*/
main:
  network := net.open
  localhost := net.IpAddress.parse "127.0.0.1"
  server := network.udp-open
  server-address := net.SocketAddress localhost server.local-address.port

  clients := List CLIENTS:
    client := network.udp-open
    client.connect server-address
    client

  2.repeat:
    clients.size.repeat: clients[it].write #[it]
    // Make sure that all datagrams are waiting.
    sleep --ms=100
    with-timeout --ms=10_000:
      clients.size.repeat:
        datagram := server.receive
        client/udp.Socket := clients[datagram.data[0]]
        expect-equals client.local-address.port datagram.address.port
        expect-equals localhost datagram.address.ip

  clients.do: it.close
  server.close
  network.close
