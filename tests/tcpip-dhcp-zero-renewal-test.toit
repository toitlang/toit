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

/** A renewal time of 0 must not make the client renew without a pause. */
main:
  pair := Pair
  pair.client.start-dhcp pair.now pair.client-effects
  answer pair wire.MESSAGE-OFFER
  answer pair wire.MESSAGE-ACK
  pair.run --until=:: pair.client.is-ipv4-configured
  acquired := pair.client.dhcp-lease.acquired-us
  pair.run --until=:: pair.client.dhcp-state == DHCP-RENEWING
  expect-equals (acquired + 300_000_000) pair.now
  print "OK"

/** Answers the client's pending request. */
answer pair/Pair type/int -> none:
  effect/TransmitEffect := pair.client-effects.take-first
  while effect.frame[23] != ipv4.PROTOCOL-UDP: effect = pair.client-effects.take-first
  packet := ipv4.parse (ethernet.parse (PacketView effect.frame)).payload
  request := wire.parse (udp.parse packet.payload).payload
  message := wire.build-server type request SERVER
      --your-address=#[192, 168, 4, 7]
      --subnet-mask=#[255, 255, 255, 0]
      --lease-seconds=600
      --renewal-seconds=300
  // The builder rejects 0. Clear the value in the finished message.
  at := message.size - 5
  while message[at] != wire.OPTION-RENEWAL-TIME or message[at + 1] != 4: at--
  message.fill --from=at + 2 --to=at + 6 0
  datagram := udp.build SERVER BROADCAST-IPV4-ADDRESS DHCP-SERVER-PORT DHCP-CLIENT-PORT (PacketView message)
  reply := ipv4.build SERVER BROADCAST-IPV4-ADDRESS ipv4.PROTOCOL-UDP (PacketView datagram) --identification=0
  frame := ethernet.build pair.client.hardware-address pair.server.hardware-address
      ethernet.ETHERTYPE-IPV4
      PacketView reply
  pair.client.handle-frame frame pair.now pair.client-effects
