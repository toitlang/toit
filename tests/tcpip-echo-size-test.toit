// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io show BIG-ENDIAN
import net.tcpip.checksum show internet-checksum
import net.tcpip.packet show PacketView
import net.tcpip.wire.icmp4 as icmp4
import net.tcpip.wire.ipv4 as ipv4

import .tcpip-core-test show Pair

/** The largest echo request that fits into an Ethernet frame is answered. */
main:
  pair := Pair
  request := ByteArray icmp4.ECHO-HEADER-SIZE + 1472
  request[0] = icmp4.TYPE-ECHO-REQUEST
  BIG-ENDIAN.put-uint16 request 2 (internet-checksum (PacketView request))
  pair.a.send-ipv4 #[10, 0, 0, 2] ipv4.PROTOCOL-ICMP request pair.now pair.a-effects
  pair.pump
  expect-equals 0 (pair.b.drop-count "icmp4-echo-too-large")
  // The other side counts the reply, since it has no use for it.
  expect-equals 1 (pair.a.drop-count "unsupported-icmp4-message")
  print "OK"
