// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.udp

LOCALHOST ::= net.IpAddress.parse "127.0.0.1"

/**
Checks that empty UDP datagrams are delivered like any other datagram.

They used to be reported as null, which is the value for a closed socket. Any
  peer could thus crash a server that used the received message.
*/
main:
  network := net.open
  test-receive network
  test-read network
  network.close

test-receive network/net.Client:
  server := network.udp-open
  client := network.udp-open
  address := net.SocketAddress LOCALHOST server.local-address.port

  client.send (udp.Datagram #[] address)
  client.send (udp.Datagram #[1, 2, 3] address)
  client.send (udp.Datagram #[] address)

  [#[], #[1, 2, 3], #[]].do: | expected/ByteArray |
    message := with-timeout --ms=10_000: server.receive
    expect-not-null message
    expect-equals expected message.data
    expect-equals client.local-address.port message.address.port

  // There is nothing left.
  expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=50: server.receive

  client.close
  server.close

test-read network/net.Client:
  server := network.udp-open
  client := network.udp-open
  client.connect (net.SocketAddress LOCALHOST server.local-address.port)

  client.write #[]
  client.write #[4]

  expect-equals #[] (with-timeout --ms=10_000: server.read)
  expect-equals #[4] (with-timeout --ms=10_000: server.read)

  client.close
  server.close
