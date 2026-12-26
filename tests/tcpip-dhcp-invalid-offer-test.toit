// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.dhcp4 show *
import net.tcpip.effects show TransmitEffect
import net.tcpip.packet show PacketView
import net.tcpip.stack show BROADCAST-IPV4-ADDRESS
import net.tcpip.wire.dhcp4 as wire
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.udp as udp

import .tcpip-dhcp-test show Pair

SERVER ::= #[192, 168, 4, 1]

/** Offers of addresses that no host can use are ignored. */
main:
  [
    #[192, 168, 4, 0],    // The network itself.
    #[192, 168, 4, 255],  // Its broadcast address.
    #[0, 0, 0, 0],
    #[224, 0, 0, 1],
  ].do: | address/ByteArray |
    pair := Pair
    pair.client.start-dhcp pair.now pair.client-effects
    request := discover pair
    offer pair request address
    expect-equals DHCP-SELECTING pair.client.dhcp-state
    // A later usable offer is still accepted.
    offer pair request #[192, 168, 4, 7]
    expect-equals DHCP-REQUESTING pair.client.dhcp-state
  print "OK"

/** Returns the DISCOVER message that the client has sent. */
discover pair/Pair -> wire.Packet:
  effect/TransmitEffect := pair.client-effects.take-first
  while effect.frame[23] != ipv4.PROTOCOL-UDP: effect = pair.client-effects.take-first
  packet := ipv4.parse (ethernet.parse (PacketView effect.frame)).payload
  return wire.parse (udp.parse packet.payload).payload

offer pair/Pair request/wire.Packet address/ByteArray -> none:
  message := wire.build-server wire.MESSAGE-OFFER request SERVER
      --your-address=address
      --subnet-mask=#[255, 255, 255, 0]
      --lease-seconds=600
  datagram := udp.build SERVER BROADCAST-IPV4-ADDRESS DHCP-SERVER-PORT DHCP-CLIENT-PORT (PacketView message)
  packet := ipv4.build SERVER BROADCAST-IPV4-ADDRESS ipv4.PROTOCOL-UDP (PacketView datagram) --identification=0
  frame := ethernet.build pair.client.hardware-address pair.server.hardware-address
      ethernet.ETHERTYPE-IPV4
      PacketView packet
  pair.client.handle-frame frame pair.now pair.client-effects
