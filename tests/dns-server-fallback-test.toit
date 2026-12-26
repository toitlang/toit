// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.dns
import net.udp
import system

/**
Checks that DNS clients use the next server when one can't be reached.
*/

LOCALHOST ::= net.IpAddress.parse "127.0.0.1"
IP ::= net.IpAddress.parse "1.2.3.4"

main:
  network := net.open
  test-refused network
  test-all-refused network
  test-parallel network
  network.close

/// Returns an address on which nobody listens.
closed-address network/net.Client -> net.SocketAddress:
  socket := network.udp-open
  port := socket.local-address.port
  socket.close
  return net.SocketAddress LOCALHOST port

/// Starts a server that answers all queries.
start-server network/net.Client -> udp.Socket:
  server := network.udp-open
  task::
    catch --unwind=(: it != "NOT_CONNECTED" and it != "ALREADY_CLOSED"):
      while true:
        message/udp.Datagram? := server.receive
        if not message: break
        query := dns.decode-packet message.data
        name := query.questions[0].name
        response := dns.create-dns-packet query.questions [dns.AResource name 120 IP]
            --id=query.id
            --is-response
        server.send (udp.Datagram response message.address)
  return server

address-of socket/udp.Socket -> net.SocketAddress:
  return net.SocketAddress LOCALHOST socket.local-address.port

lookup client/dns.DnsClient name/string network/net.Client --timeout-ms/int=10_000 -> List:
  return client.get name
      --record-types=[dns.RECORD-A]
      --network=network
      --timeout=(Duration --ms=timeout-ms)

test-refused network/net.Client:
  server := start-server network
  client := dns.DnsClient [closed-address network, closed-address network, address-of server]
  expect-equals [IP] (lookup client "a.test" network)
  // The client remembers the server that worked.
  expect-equals [IP] (lookup client "b.test" network)
  server.close

test-all-refused network/net.Client:
  // Windows doesn't report that nobody listens.
  if system.platform == system.PLATFORM-WINDOWS: return
  client := dns.DnsClient [closed-address network, closed-address network]
  error := null
  duration := Duration.of:
    error = catch: lookup client "a.test" network
  // It isn't necessary to wait for a timeout.
  expect-not-null error
  expect-not-equals DEADLINE-EXCEEDED-ERROR error
  expect duration < (Duration --s=5)

// Two lookups that both find out that a server doesn't answer must not switch
// twice, as they would end up at the server that doesn't answer.
test-parallel network/net.Client:
  silent := network.udp-open
  server := start-server network
  client := dns.DnsClient [address-of silent, address-of server]
  results := Task.group [
    :: lookup client "a.test" network --timeout-ms=1_200,
    :: lookup client "b.test" network --timeout-ms=1_200,
  ]
  expect-equals [IP] results[0]
  expect-equals [IP] results[1]
  silent.close
  server.close
