// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.dhcp4 show DHCP-CLIENT-PORT DHCP-SERVER-PORT
import net.tcpip.effects show TransmitEffect
import net.tcpip.packet show PacketView
import net.tcpip.stack show BROADCAST-IPV4-ADDRESS
import net.tcpip.wire.dhcp4 as wire
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.udp as udp

import .tcpip-dhcp-test show Pair

ANY ::= #[0, 0, 0, 0]

/** The server must survive a client identifier that is split over several options. */
main:
  pair := Pair
  pair.server.start-dhcp-server pair.now pair.server-effects
  while pair.server-effects.take-first: null

  // The options are concatenated, so this is an identifier of 260 bytes.
  request pair (List 2: ByteArray 130: 7)
  expect-null pair.server-effects.take-first

  request pair [ByteArray 255: 7]
  expect pair.server-effects.take-first is TransmitEffect
  print "OK"

request pair/Pair identifiers/List -> none:
  hardware := pair.client.hardware-address
  options := #[wire.OPTION-MESSAGE-TYPE, 1, wire.MESSAGE-DISCOVER]
  identifiers.do: | identifier/ByteArray |
    options += #[wire.OPTION-CLIENT-IDENTIFIER, identifier.size] + identifier
  message := (wire.build-client wire.MESSAGE-DISCOVER hardware 42)[..wire.OPTIONS-OFFSET]
  message += options + #[wire.OPTION-END]
  datagram := udp.build ANY BROADCAST-IPV4-ADDRESS DHCP-CLIENT-PORT DHCP-SERVER-PORT (PacketView message)
  packet := ipv4.build ANY BROADCAST-IPV4-ADDRESS ipv4.PROTOCOL-UDP (PacketView datagram) --identification=0
  frame := ethernet.build #[0xff, 0xff, 0xff, 0xff, 0xff, 0xff] hardware ethernet.ETHERTYPE-IPV4 (PacketView packet)
  pair.server.handle-frame frame pair.now pair.server-effects
