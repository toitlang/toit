// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io
import net
import net.modules.dns
import net.udp

/**
Checks that valid but less common DNS packets are accepted.
*/

IP ::= net.IpAddress.parse "1.2.3.4"

main:
  test-edns
  test-binary-txt
  test-long-txt
  network := net.open
  test-ignored-flags network
  test-truncated network
  test-trailing-dot network
  network.close

// Many clients add an OPT record to their queries. Its class is the size of
// the receive buffer.
test-edns:
  packet := io.Buffer
  packet.write (dns.create-dns-packet [dns.Question "a.local" dns.RECORD-A] [dns.AResource "a.local" 120 IP] --id=1 --is-response)
  packet.write #[
    0,           // Root name.
    0, 41,       // OPT.
    0x05, 0xa0,  // 1440 bytes.
    0, 0, 0, 0,  // Extended flags.
    0, 4,
    1, 2, 3, 4,  // Options.
  ]
  bytes := packet.bytes
  io.BIG-ENDIAN.put-uint16 bytes 10 1  // One additional record.
  [false, true].do: | mdns/bool |
    decoded := dns.decode-packet bytes --mdns=mdns
    expect-equals 1 decoded.resources.size
    expect-equals IP (decoded.resources[0] as dns.AResource).address
    expect decoded.additionals.is-empty

test-binary-txt:
  records := [
    dns.StringResource "a.local" dns.RECORD-TXT 120 false "k=??",
    dns.AResource "a.local" 120 IP,
  ]
  bytes := dns.create-dns-packet [] records --id=0 --is-response
  index := bytes.index-of '?'
  bytes[index] = 0xff
  bytes[index + 1] = 0xc0
  decoded := dns.decode-packet bytes --mdns
  expect-equals 2 decoded.resources.size
  expect ((decoded.resources[0] as dns.StringResource).value.starts-with "k=")
  expect-equals IP (decoded.resources[1] as dns.AResource).address

test-long-txt:
  // A character that is split between the two strings.
  strings := [("x" * 253) + "€", "y" * 20]
  strings = [strings[0].to-byte-array[..255], strings[0].to-byte-array[255..] + strings[1].to-byte-array]
  packet := io.Buffer
  packet.write (dns.create-dns-packet [] [dns.TxtResource "a.b" 120 false strings] --id=0 --is-response)
  packet.write (dns.create-dns-packet [] [dns.AResource "a.b" 120 IP] --id=0 --is-response)[12..]
  bytes := packet.bytes
  io.BIG-ENDIAN.put-uint16 bytes 6 2  // Two records.
  decoded := dns.decode-packet bytes
  expect-equals (("x" * 253) + "€" + ("y" * 20)) (decoded.resources[0] as dns.StringResource).value
  expect-equals IP (decoded.resources[1] as dns.AResource).address
  // For mDNS the strings are independent.
  decoded = dns.decode-packet bytes --mdns
  expect ((decoded.resources[0] as dns.StringResource).value.starts-with ("x" * 253))
  expect-not ((decoded.resources[0] as dns.StringResource).value.contains "y")
  expect-equals IP (decoded.resources[1] as dns.AResource).address

test-trailing-dot network/net.Client:
  expect-equals [IP] (lookup network 0 [dns.AResource "a.test" 120 IP] --name="a.test.")

/// Looks up a name at a server that sets additional $flags in its response.
lookup network/net.Client flags/int records/List --name/string="a.test" -> List:
  server := network.udp-open
  task::
    message := server.receive
    query := dns.decode-packet message.data
    response := dns.create-dns-packet query.questions records --id=query.id --is-response
    response[2] |= flags >> 8
    response[3] |= flags & 0xff
    server.send (udp.Datagram response message.address)
  address := net.SocketAddress (net.IpAddress.parse "127.0.0.1") server.local-address.port
  client := dns.DnsClient [address]
  try:
    return client.get name --record-types=[dns.RECORD-A] --network=network
        --timeout=(Duration --s=5)
  finally:
    server.close

test-ignored-flags network/net.Client:
  // Authentic data, checking disabled, reserved.
  [0x20, 0x10, 0x40].do: | flag/int |
    expect-equals [IP] (lookup network flag [dns.AResource "a.test" 120 IP])

test-truncated network/net.Client:
  // Servers truncate the response if the records don't fit into 512 bytes.
  expect-equals [IP] (lookup network 0x200 [dns.AResource "a.test" 120 IP])
  // Without records we don't know whether the name has any.
  error := catch: lookup network 0x200 []
  expect error is dns.DnsException
  expect-equals "Response truncated" (error as dns.DnsException).text
