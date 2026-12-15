// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import io show BIG-ENDIAN
import net.tcpip.ipv6-reassembly show Ipv6Reassembler Ipv6ReassemblyPolicy
import net.tcpip.packet show PacketView
import net.tcpip.wire.ipv6 as ipv6

SOURCE ::= #[0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]
DESTINATION ::= #[0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2]
OTHER-SOURCE ::= #[0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3]

main:
  test-out-of-order
  test-overlap-and-expiry
  test-quotas
  test-timeout-quote
  print "OK"

test-out-of-order:
  reassembler := Ipv6Reassembler
  first := fragment #[17, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 2, 0, 12, 0, 0]
      --more
      --hop-by-hop
      --next=60
      --ecn=2
  last := fragment #[1, 2, 3, 4] --offset=16 --next=59 --ecn=3
  expect-equals "queued" (reassembler.accept (ipv6.parse (PacketView last)) 0).status
  expect-equals 4 reassembler.retained-bytes
  last.fill 0xff

  result := reassembler.accept (ipv6.parse (PacketView first)) 1
  expect-equals "complete" result.status
  expect-equals 0 reassembler.retained-bytes
  expect-null reassembler.next-deadline
  expect-equals first result.quote
  expect-equals 3 (result.packet[1] >> 4)
  expect-equals ipv6.PROTOCOL-HOP-BY-HOP result.packet[6]
  expect-equals ipv6.PROTOCOL-DESTINATION-OPTIONS result.packet[40]
  packet := ipv6.parse (PacketView result.packet)
  expect-not-null packet
  expect-not packet.fragmented
  expect-null packet.identification
  expect-equals 56 packet.header-length
  expect-equals 68 packet.total-length
  expect-equals ipv6.PROTOCOL-UDP packet.protocol
  expect-equals #[0, 1, 0, 2, 0, 12, 0, 0, 1, 2, 3, 4] packet.payload.copy

test-overlap-and-expiry:
  reassembler := Ipv6Reassembler --policy=(Ipv6ReassemblyPolicy --timeout-us=100)
  first := ipv6.parse (PacketView (fragment (ByteArray 16) --more))
  expect-equals "queued" (reassembler.accept first 10).status
  expect-equals "duplicate" (reassembler.accept first 20).status
  expect-equals 110 reassembler.next-deadline
  expect-equals 1 reassembler.fragments
  expect-equals 64 reassembler.retained-bytes

  // An atomic fragment with the same identification is processed on its own.
  atomic := ipv6.parse (PacketView (fragment (ByteArray 8)))
  expect-equals "not-fragmented" (reassembler.accept atomic 21).reason
  expect-equals 1 reassembler.fragments

  overlap := ipv6.parse (PacketView (fragment (ByteArray 16) --offset=8))
  expect-equals "overlapping-fragment" (reassembler.accept overlap 30).reason
  expect-equals 0 reassembler.retained-bytes
  expect-equals 1 reassembler.datagrams
  expect-equals "reassembly-quarantined" (reassembler.accept first 31).reason
  expect-null (reassembler.take-expired 109)
  expiry := reassembler.take-expired 110
  expect-not-null expiry
  expect-null expiry.quote
  expect-equals "queued" (reassembler.accept first 111).status
  reassembler.clear
  expect-equals 0 reassembler.datagrams
  expect-null reassembler.next-deadline

  later := ipv6.parse (PacketView (fragment #[1, 2, 3, 4] --offset=16))
  earlier := ipv6.parse (PacketView (fragment #[1, 2, 3, 4] --offset=8))
  expect-equals "queued" (reassembler.accept later 200).status
  expect-equals "inconsistent-fragment-end" (reassembler.accept earlier 201).reason

test-quotas:
  policy := Ipv6ReassemblyPolicy --max-datagrams=2 --max-source-datagrams=1
      --max-datagram-size=1500
  reassembler := Ipv6Reassembler --policy=policy
  first := ipv6.parse (PacketView (fragment (ByteArray 8) --more))
  other-id := ipv6.parse (PacketView (fragment (ByteArray 8) --more --identification=2))
  other-source := ipv6.parse (PacketView (fragment (ByteArray 8) --more --source=OTHER-SOURCE))
  expect-equals "queued" (reassembler.accept first 1).status
  expect-equals "source-datagram-limit" (reassembler.accept other-id 2).reason
  expect-equals "queued" (reassembler.accept other-source 3).status
  expect-equals "datagram-limit" (reassembler.accept other-id 4).reason
  reassembler.clear

  // A late first fragment can reveal a larger per-fragment header.
  tail := ipv6.parse (PacketView (fragment (ByteArray 4) --offset=1456))
  longer-first := ipv6.parse (PacketView (fragment (ByteArray 8) --more --hop-by-hop))
  expect-equals "queued" (reassembler.accept tail 5).status
  expect-equals "datagram-size-limit" (reassembler.accept longer-first 6).reason
  expect-equals 0 reassembler.retained-bytes

test-timeout-quote:
  reassembler := Ipv6Reassembler --policy=(Ipv6ReassemblyPolicy --timeout-us=10)
  data := fragment (ByteArray 1240 --initial=0x5a) --more
  first := ipv6.parse (PacketView data)
  expect-equals "queued" (reassembler.accept first 20).status
  expect-equals "reassembly-expired" (reassembler.accept first 30).reason
  expiry := reassembler.take-expired 30
  expect-equals data[..1232] expiry.quote
  expect-equals 0 reassembler.datagrams

  tail := ipv6.parse (PacketView (fragment #[1, 2, 3] --offset=8))
  expect-equals "queued" (reassembler.accept tail 40).status
  expect-null (reassembler.take-expired 50).quote

fragment data/ByteArray --offset/int=0 --more/bool=false --hop-by-hop/bool=false
    --next/int=17 --identification/int=1 --source/ByteArray=SOURCE --ecn/int=0 -> ByteArray:
  at := hop-by-hop ? 8 : 0
  payload := ByteArray (at + 8 + data.size)
  if hop-by-hop: payload[0] = ipv6.PROTOCOL-FRAGMENT
  payload[at] = next
  BIG-ENDIAN.put-uint16 payload (at + 2) (offset | (more ? 1 : 0))
  BIG-ENDIAN.put-uint32 payload (at + 4) identification
  payload.replace (at + 8) data
  protocol := hop-by-hop ? ipv6.PROTOCOL-HOP-BY-HOP : ipv6.PROTOCOL-FRAGMENT
  result := ipv6.build source DESTINATION protocol (PacketView payload)
  result[1] = ecn << 4
  return result
