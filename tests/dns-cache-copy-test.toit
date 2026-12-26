// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.dns
import net.udp

/**
Checks that modifying the result of a lookup doesn't change the DNS cache.
*/
main:
  network := net.open
  server := network.udp-open
  ips := [net.IpAddress.parse "1.2.3.1", net.IpAddress.parse "1.2.3.2"]
  task::
    // Only answers once. All other results come from the cache.
    message := server.receive
    query := dns.decode-packet message.data
    records := ips.map: dns.AResource "a.test" 120 it
    response := dns.create-dns-packet query.questions records --id=query.id --is-response
    server.send (udp.Datagram response message.address)

  address := net.SocketAddress (net.IpAddress.parse "127.0.0.1") server.local-address.port
  client := dns.DnsClient [address]
  3.repeat:
    result := client.get "a.test" --record-types=[dns.RECORD-A] --network=network
    expect-equals ips result
    // For example, to try one address after the other.
    result.remove-last

  server.close
  network.close
