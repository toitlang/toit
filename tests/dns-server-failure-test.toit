// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.dns
import net.udp

/**
Checks that DNS clients ask the next server when one isn't able to answer.
*/

LOCALHOST ::= net.IpAddress.parse "127.0.0.1"
IP ::= net.IpAddress.parse "1.2.3.4"
IP6 ::= net.IpAddress (ByteArray 16: it)

main:
  network := net.open
  [dns.ERROR-SERVER-FAILURE, dns.ERROR-NOT-IMPLEMENTED, dns.ERROR-REFUSED].do:
    test-next-server network --error=it
  test-all-fail network
  test-one-server network
  test-no-such-domain network
  test-no-such-domain-after-failure network
  test-two-types network
  test-silent-server network
  test-unreachable-server network
  network.close

/// A server that responds to all queries with the $error (or an address if it is $dns.ERROR-NONE).
class Server:
  socket_/udp.Socket
  error/int?
  count/int := 0

  /// If the $error is null, then the server doesn't respond.
  constructor network/net.Client --.error:
    socket_ = network.udp-open
    task::
      catch --unwind=(: it != "NOT_CONNECTED" and it != "ALREADY_CLOSED"):
        while true:
          message/udp.Datagram? := socket_.receive
          if not message: break
          count++
          if error: socket_.send (udp.Datagram (respond_ message.data) message.address)

  respond_ data/ByteArray -> ByteArray:
    query := dns.decode-packet data
    question/dns.Question := query.questions[0]
    ip := question.type == dns.RECORD-AAAA ? IP6 : IP
    answers := error == dns.ERROR-NONE ? [dns.AResource question.name 120 ip] : []
    response := dns.create-dns-packet query.questions answers --id=query.id --is-response
    response[3] |= error
    return response

  address -> net.SocketAddress:
    return net.SocketAddress LOCALHOST socket_.local-address.port

  close: socket_.close

/// Calls the $block with a client and a list of servers with the given $errors.
with-servers network/net.Client errors/List [block]:
  servers := errors.map: Server network --error=it
  try:
    block.call (dns.DnsClient (servers.map: it.address)) servers
  finally:
    servers.do: it.close

lookup client/dns.DnsClient name/string network/net.Client --types/List=[dns.RECORD-A] -> List:
  return client.get name --record-types=types --network=network --timeout=(Duration --s=10)

expect-failure text/string [block]:
  error := catch block
  expect error is dns.DnsException
  expect-equals "Server responded: $text" (error as dns.DnsException).text

test-next-server network/net.Client --error/int:
  with-servers network [error, error, dns.ERROR-NONE]: | client servers |
    expect-equals [IP] (lookup client "a.test" network)
    expect-equals [1, 1, 1] (servers.map: it.count)
    // The failure might only affect one name. The client still prefers the
    // first server.
    expect-equals [IP] (lookup client "b.test" network)
    expect-equals [2, 2, 2] (servers.map: it.count)

test-all-fail network/net.Client:
  with-servers network [dns.ERROR-REFUSED, dns.ERROR-SERVER-FAILURE]: | client servers |
    expect-failure "SERVER_FAILURE": lookup client "a.test" network
    // Every server is asked once.
    expect-equals [1, 1] (servers.map: it.count)

test-one-server network/net.Client:
  with-servers network [dns.ERROR-SERVER-FAILURE]: | client servers |
    expect-failure "SERVER_FAILURE": lookup client "a.test" network
    expect-equals 1 servers[0].count

test-no-such-domain network/net.Client:
  with-servers network [dns.ERROR-NAME, dns.ERROR-NONE]: | client servers |
    expect-failure "NO_SUCH_DOMAIN": lookup client "a.test" network
    expect-equals [1, 0] (servers.map: it.count)

test-no-such-domain-after-failure network/net.Client:
  errors := [dns.ERROR-SERVER-FAILURE, dns.ERROR-NAME, dns.ERROR-NONE]
  with-servers network errors: | client servers |
    expect-failure "NO_SUCH_DOMAIN": lookup client "a.test" network
    expect-equals [1, 1, 0] (servers.map: it.count)

// There are two queries, and so the failing server sends two responses. The
// second one must not count as a response of the next server.
test-two-types network/net.Client:
  types := [dns.RECORD-A, dns.RECORD-AAAA]
  with-servers network [dns.ERROR-SERVER-FAILURE, dns.ERROR-NONE]: | client _ |
    20.repeat:
      result := lookup client "a$(it).test" network --types=types
      expect (result == [IP] or result == [IP6])

test-silent-server network/net.Client:
  with-servers network [null, dns.ERROR-SERVER-FAILURE, dns.ERROR-NONE]: | client _ |
    expect-equals [IP] (lookup client "a.test" network)
  with-servers network [dns.ERROR-SERVER-FAILURE, null, dns.ERROR-NONE]: | client _ |
    expect-equals [IP] (lookup client "a.test" network)
  // The client asks the silent server several times, but it doesn't use the whole
  // timeout for that. In the end it reports what the other server said.
  with-servers network [dns.ERROR-SERVER-FAILURE, null]: | client servers |
    expect-failure "SERVER_FAILURE": lookup client "a.test" network
    expect-equals 1 servers[0].count
    expect servers[1].count > 1

test-unreachable-server network/net.Client:
  closed := Server network --error=null
  closed-address := closed.address
  closed.close
  failing := Server network --error=dns.ERROR-SERVER-FAILURE
  working := Server network --error=dns.ERROR-NONE
  [[closed-address, failing.address], [failing.address, closed-address]].do: | addresses/List |
    expect-failure "SERVER_FAILURE": lookup (dns.DnsClient addresses) "a.test" network
    client := dns.DnsClient (addresses + [working.address])
    expect-equals [IP] (lookup client "a.test" network)
  failing.close
  working.close
