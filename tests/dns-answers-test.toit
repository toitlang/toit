// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.dns
import net.udp

/**
Checks which records of a DNS response are used as answer.
*/

IP-1 ::= net.IpAddress.parse "1.2.3.1"
IP-2 ::= net.IpAddress.parse "1.2.3.2"
IP-6 ::= net.IpAddress #[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]

main:
  network := net.open
  test-case network
  test-cname network
  test-duplicate-empty-answer network
  test-no-records network
  test-mdns-unrelated network
  test-mdns-ipv6-only network
  network.close

/**
Looks up a name with the given $types and returns the result.

The $reply block is called with the ID, the name, and the type of each query. It
  must return a list of response packets.
*/
lookup network/net.Client name/string types/List --mdns/bool=false reply/Lambda -> any:
  server := network.udp-open
  address := net.SocketAddress (net.IpAddress.parse "127.0.0.1") server.local-address.port
  task::
    // The client can be done before the server has sent all packets.
    catch --unwind=(: it != "NOT_CONNECTED" and it != "ALREADY_CLOSED"):
      while true:
        message/udp.Datagram? := server.receive
        if not message: break
        query := dns.decode-packet message.data --mdns=mdns
        question/dns.Question := query.questions[0]
        responses/List := reply.call query.id question.name question.type
        responses.do: server.send (udp.Datagram it message.address)

  client/dns.DnsClient := mdns
      ? dns.MdnsDnsClient --address=address.ip --port=address.port
      : dns.DnsClient [address]
  try:
    return client.get name --record-types=types --network=network --timeout=(Duration --s=3)
  finally:
    server.close

response id/int name/string type/int records/List -> ByteArray:
  return dns.create-dns-packet [dns.Question name type] records --id=id --is-response

// Names are case insensitive. The server doesn't need to repeat them as we
// wrote them.
test-case network/net.Client:
  [false, true].do: | mdns/bool |
    result := lookup network "Device.local" [dns.RECORD-A] --mdns=mdns:: | id name type |
      [response id name type [dns.AResource "device.LOCAL" 120 IP-1]]
    expect-equals [IP-1] result

test-cname network/net.Client:
  cname := : | from to | dns.StringResource from dns.RECORD-CNAME 120 false to

  alias := cname.call "www.test" "Host.test"
  second-alias := cname.call "host.test" "cdn.test"
  unrelated := cname.call "other.test" "unrelated.test"
  address := dns.AResource "cdn.test" 120 IP-1
  other-address := dns.AResource "unrelated.test" 120 IP-2

  [
    [alias, second-alias, address],
    // The order doesn't matter.
    [address, second-alias, alias],
    // An alias for a different name doesn't have any effect.
    [alias, second-alias, unrelated, other-address, address],
  ].do: | records/List |
    result := lookup network "www.test" [dns.RECORD-A]:: | id name type |
      [response id name type records]
    expect-equals [IP-1] result

  // A loop.
  loop := [cname.call "www.test" "a.test", cname.call "a.test" "www.test"]
  result := lookup network "www.test" [dns.RECORD-A]:: | id name type |
    [response id name type loop]
  expect-equals [] result

// UDP packets can be duplicated. The second copy isn't the answer to the other
// query.
test-duplicate-empty-answer network/net.Client:
  result := lookup network "dual.test" [dns.RECORD-A, dns.RECORD-AAAA]:: | id name type |
    if type == dns.RECORD-A:
      empty := response id name type []
      [empty, empty]
    else:
      [response id name type [dns.AResource name 120 IP-6]]
  expect-equals [IP-6] result

test-no-records network/net.Client:
  duration := Duration.of:
    result := lookup network "none.test" [dns.RECORD-A, dns.RECORD-AAAA]:: | id name type |
      [response id name type []]
    expect-equals [] result
  // There is no need to wait for a timeout.
  expect duration < (Duration --s=2)

// Other devices send their own packets.
test-mdns-unrelated network/net.Client:
  result := lookup network "device.local" [dns.RECORD-A] --mdns:: | id name type |
    announcement := dns.create-dns-packet [] [dns.AResource "printer.local" 120 IP-2]
        --id=0
        --is-response
    query := dns.create-dns-packet [dns.Question name type] []
        --id=0
        --is-response=false
    [announcement, query, response id name type [dns.AResource name 120 IP-1]]
  expect-equals [IP-1] result

// The answers to all queries have the same ID.
test-mdns-ipv6-only network/net.Client:
  result := lookup network "device.local" [dns.RECORD-A, dns.RECORD-AAAA] --mdns:: | id name type |
    type == dns.RECORD-A
        ? []
        : [response id name type [dns.AResource name 120 IP-6]]
  expect-equals [IP-6] result
