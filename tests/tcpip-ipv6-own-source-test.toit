// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.packet show PacketView
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv6 as ipv6
import net.tcpip.wire.udp as udp

import .tcpip-ipv6-discovery-test show Host SECOND HOST-MAC PEER-MAC HOST-LINK PEER-LINK

/** Packets from the network can't claim to come from this host. */
main:
  host := Host
  host.advance-to 5 * SECOND  // Duplicate address detection.
  host.effects.drain: null
  endpoint := host.stack.udp-bind 5000
  send host HOST-LINK
  expect-null (host.stack.udp-receive endpoint)
  send host PEER-LINK
  expect-not-null (host.stack.udp-receive endpoint)
  print "OK"

send host/Host source/ByteArray -> none:
  datagram := udp.build source HOST-LINK 6000 5000 (PacketView #[1])
  packet := ipv6.build source HOST-LINK ipv6.PROTOCOL-UDP (PacketView datagram)
  frame := ethernet.build HOST-MAC PEER-MAC ethernet.ETHERTYPE-IPV6 (PacketView packet)
  host.stack.handle-frame frame host.now host.effects
