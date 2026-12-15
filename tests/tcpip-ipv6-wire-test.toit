// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import io show BIG-ENDIAN
import net.tcpip.packet show PacketView
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv6 as ipv6

SOURCE ::= #[0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
DESTINATION ::= #[0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]

main:
  test-base-header
  test-extension-chain
  test-fragments
  test-invalid-packets
  test-invalid-writes
  print "OK"

test-base-header:
  payload := #[4, 5, 6]
  data := ipv6.build SOURCE DESTINATION ipv6.PROTOCOL-UDP (PacketView payload)
      --hop-limit=255
      --headroom=14
  expect-equals (ByteArray 14) data[..14]
  expect-equals #[0x60, 0, 0, 0, 0, 3, 17, 255] data[14..22]
  ethernet.write-header data #[2, 0, 0, 0, 0, 2] #[2, 0, 0, 0, 0, 1] ethernet.ETHERTYPE-IPV6
  padded := ByteArray 64 --initial=0xff
  padded.replace 0 data
  frame := ethernet.parse (PacketView padded)
  expect-equals 0x86dd frame.ether-type
  packet := ipv6.parse frame.payload
  expect-not-null packet
  expect-equals SOURCE packet.source
  expect-equals DESTINATION packet.destination
  expect (packet.source-equals SOURCE)
  expect-not (packet.destination-equals SOURCE)
  expect-not (packet.source-equals #[0])
  expect-equals 255 packet.hop-limit
  expect-equals ipv6.PROTOCOL-UDP packet.protocol
  expect-equals 40 packet.header-length
  expect-equals 43 packet.total-length
  expect-not packet.fragmented
  expect-null packet.identification
  expect-equals payload packet.payload.copy
  expect-equals data[14..54] packet.header.copy
  padded[54] = 7
  expect-equals #[7, 5, 6] packet.payload.copy

  empty := ipv6.build SOURCE DESTINATION ipv6.PROTOCOL-NO-NEXT-HEADER (PacketView #[]) --hop-limit=0
  empty-packet := ipv6.parse (PacketView empty)
  expect-equals 0 empty-packet.hop-limit
  expect-equals 0 empty-packet.payload.size
  expect-equals 40 empty-packet.total-length

  untouched := ByteArray 50 --initial=0x5a
  ipv6.write-header untouched SOURCE DESTINATION 17 --at=5 --payload-size=5
  expect-equals (ByteArray 5 --initial=0x5a) untouched[..5]
  expect-equals (ByteArray 5 --initial=0x5a) untouched[45..]
  expect-equals 64 untouched[12]

  maximum := ByteArray 65_535
  full := build-packet 17 maximum
  expect-equals 65_575 full.total-length
  expect-equals maximum.size full.payload.size

test-extension-chain:
  packet := build-packet ipv6.PROTOCOL-HOP-BY-HOP #[
    43, 0, 0, 1, 2, 0, 0, 0,
    60, 0, 0xff, 0, 0, 0, 0, 0,
    17, 1, 0x1e, 12, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12,
    0xde, 0xad,
  ]
  expect-not-null packet
  expect-equals ipv6.PROTOCOL-UDP packet.protocol
  expect-equals 72 packet.header-length
  expect-equals 74 packet.total-length
  expect-equals #[0xde, 0xad] packet.payload.copy

  no-next := build-packet ipv6.PROTOCOL-DESTINATION-OPTIONS #[59, 0, 0, 0, 0, 0, 0, 0, 9, 9]
  expect-equals ipv6.PROTOCOL-NO-NEXT-HEADER no-next.protocol
  expect-equals 48 no-next.header-length
  expect-equals 50 no-next.total-length
  expect-equals 0 no-next.payload.size

test-fragments:
  fragment-data := #[17, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 2, 0, 8, 0, 0]
  first := build-fragment fragment-data --next=60 --more
  expect first.fragmented
  expect first.more-fragments
  expect-equals 0 first.fragment-offset
  expect-equals 0xfedc_ba98 first.identification
  expect-equals 60 first.protocol
  expect-equals 48 first.header-length
  expect-equals fragment-data first.payload.copy

  // A later fragment starts within the data even when Next Header names an extension.
  last := build-fragment #[0xff, 0xff, 0xff] --next=60 --offset=16
  expect last.fragmented
  expect-not last.more-fragments
  expect-equals 16 last.fragment-offset
  expect-equals 60 last.protocol
  expect-equals #[0xff, 0xff, 0xff] last.payload.copy

  atomic := build-fragment fragment-data --next=60
  expect-not atomic.fragmented
  expect-equals 0xfedc_ba98 atomic.identification
  expect-equals 17 atomic.protocol
  expect-equals 56 atomic.header-length
  expect-equals fragment-data[8..] atomic.payload.copy

  // Reserved fields are ignored on reception.
  reserved := build-packet ipv6.PROTOCOL-FRAGMENT #[17, 255, 0, 0b1111, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]
  expect-equals 8 reserved.fragment-offset
  expect reserved.more-fragments
  expect-equals 0 reserved.identification
  maximum-end := build-fragment (ByteArray 7) --offset=65_528
  expect-equals 65_528 maximum-end.fragment-offset
  expect-null (build-fragment (ByteArray 8) --offset=65_528)

test-invalid-packets:
  expect-null (ipv6.parse (PacketView (ByteArray 39)))
  base := ipv6.build SOURCE DESTINATION 17 (PacketView #[0, 1, 2])
  expect-null (ipv6.parse (PacketView base --to=42))
  base[0] = 0x45
  expect-null (ipv6.parse (PacketView base))
  expect-null (build-packet ipv6.PROTOCOL-HOP-BY-HOP #[])
  expect-null (build-packet 0 #[17, 1, 0, 0, 0, 0, 0, 0])
  expect-null (build-packet 60 #[0, 0, 0, 0, 0, 0, 0, 0, 17, 0, 0, 0, 0, 0, 0, 0])
  expect-null (build-packet 0 #[17, 0, 0, 0, 0, 0, 0, 1])
  expect-null (build-packet 0 #[17, 0, 1, 5, 0, 0, 0, 0])
  [0x40, 0x80, 0xc0, 0xc2].do: | type/int |
    expect-null (build-packet 0 #[17, 0, type, 4, 0, 0, 0, 0])
  expect-null (build-packet 43 #[17, 0, 0xff, 1, 0, 0, 0, 0])
  expect-null (build-packet 50 (ByteArray 8))
  expect-null (build-packet 51 (ByteArray 12))

  expect-null (build-packet 44 (ByteArray 7))
  expect-null (build-fragment (ByteArray 7) --more)
  expect-null (build-fragment #[] --more)
  expect-null (build-fragment #[] --offset=8)
  expect-null (build-fragment #[17, 1, 0, 0, 0, 0, 0, 0] --next=60 --more)
  expect-null (build-fragment #[17, 0, 0, 0, 0, 0, 0, 0] --next=44)
  expect-null (build-fragment (ByteArray 16) --next=6 --more)
  tcp := ByteArray 24
  tcp[12] = 0x70
  expect-null (build-fragment tcp --next=6 --more)
  tcp[12] = 0x60
  expect-not-null (build-fragment tcp --next=6 --more)

test-invalid-writes:
  data := ByteArray 40
  expect-throw "INVALID_ARGUMENT": ipv6.write-header data #[] DESTINATION 17 --payload-size=0
  expect-throw "INVALID_ARGUMENT": ipv6.write-header data SOURCE DESTINATION 256 --payload-size=0
  expect-throw "INVALID_ARGUMENT": ipv6.write-header data SOURCE DESTINATION 17 --payload-size=1
  expect-throw "INVALID_ARGUMENT": ipv6.write-header data SOURCE DESTINATION 17 --payload-size=-1
  expect-throw "INVALID_ARGUMENT": ipv6.write-header data SOURCE DESTINATION 17 --payload-size=0 --at=int.MAX
  expect-throw "INVALID_ARGUMENT": ipv6.write-header data SOURCE DESTINATION 17 --payload-size=0 --hop-limit=256
  expect-throw "INVALID_ARGUMENT": ipv6.build SOURCE DESTINATION 17 (PacketView #[]) --headroom=-1
  expect-throw "INVALID_ARGUMENT": ipv6.build SOURCE DESTINATION 17 (PacketView (ByteArray 65_536))

build-packet protocol/int payload/ByteArray -> ipv6.Packet?:
  data := ipv6.build SOURCE DESTINATION protocol (PacketView payload)
  return ipv6.parse (PacketView data)

build-fragment data/ByteArray --next/int=17 --offset/int=0 --more/bool=false -> ipv6.Packet?:
  payload := ByteArray (8 + data.size)
  payload[0] = next
  BIG-ENDIAN.put-uint16 payload 2 (offset | (more ? 1 : 0))
  BIG-ENDIAN.put-uint32 payload 4 0xfedc_ba98
  payload.replace 8 data
  return build-packet ipv6.PROTOCOL-FRAGMENT payload
