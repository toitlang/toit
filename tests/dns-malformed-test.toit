// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests that malformed and unrelated DNS packets do no harm.

import expect show *
import net
import net.modules.dns show *
import net.udp

HEADER ::= #[0, 1, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0]
TYPE-CLASS ::= #[0, 1, 0, 1]

main:
  test-pointers
  test-long-name
  test-lookup --no-mdns
  test-lookup --mdns

expect-protocol-error packet/ByteArray:
  exception := catch: decode-packet packet
  expect exception is DnsException

test-pointers:
  // A pointer to itself.
  expect-protocol-error HEADER + #[0xc0, 12] + TYPE-CLASS
  // A label, followed by a pointer to that label.
  expect-protocol-error HEADER + #[1, 'a', 0xc0, 12] + TYPE-CLASS
  // A pointer to after the end.
  expect-protocol-error HEADER + #[0xff, 0xff] + TYPE-CLASS

  // Chains of pointers are fine, if they go backwards.
  packet := #[0, 1, 0x81, 0x80, 0, 3, 0, 0, 0, 0, 0, 0]
      + #[1, 'c', 0] + TYPE-CLASS
      + #[1, 'b', 0xc0, 12] + TYPE-CLASS
      + #[1, 'a', 0xc0, 19] + TYPE-CLASS
  decoded := decode-packet packet
  expect-structural-equals ["c", "b.c", "a.b.c"] (decoded.questions.map: it.name)

test-long-name:
  label := #[63] + (ByteArray 63: 'a')
  // The longest allowed name has 255 bytes, including the 0 at the end.
  longest := label + label + label + #[61] + (ByteArray 61: 'a') + #[0]
  expect-equals 255 longest.size
  decoded := decode-packet HEADER + longest + TYPE-CLASS
  expect-equals 253 decoded.questions[0].name.size
  too-long := label + label + label + #[62] + (ByteArray 62: 'a') + #[0]
  expect-protocol-error HEADER + too-long + TYPE-CLASS

test-lookup --mdns/bool:
  network := net.open
  server := network.udp-open --port=0
  name := "device.example"
  address := net.IpAddress.parse "10.1.2.3"
  answering := task::
    request := server.receive
    id := (request.data[0] << 8) | request.data[1]
    respond := : | data/ByteArray | server.send (udp.Datagram data request.address)
    other-id := id ^ 0x5500
    // Another server failure and garbage. Neither belongs to the request.
    respond.call #[other-id >> 8, other-id & 0xff, 0x81, 0x82, 0, 0, 0, 0, 0, 0, 0, 0]
    respond.call #[other-id >> 8, other-id & 0xff, 0x81]
    respond.call #[1]
    respond.call
        create-dns-packet [Question name RECORD-A] [AResource name 60 address]
            --id=id
            --is-response
  server-address := net.SocketAddress (net.IpAddress.parse "127.0.0.1") server.local-address.port
  client := mdns
      ? MdnsDnsClient --address=server-address.ip --port=server-address.port
      : DnsClient [server-address]
  result := client.get name --record-types=[RECORD-A] --network=network
  expect-equals [address] result
  answering.cancel
  server.close
  network.close
