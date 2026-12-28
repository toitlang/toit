// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.packet show PacketView
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv6 as ipv6
import net.tcpip.wire.tcp as tcp

import .tcpip-ipv6-discovery-test show
    Host Transmission SECOND HOST-MAC PEER-MAC HOST-LINK PEER-LINK NEIGHBOR-ADVERTISEMENT

PORT ::= 80
PEER-PORT ::= 5000

/** An acknowledgment of the wrong SYN-ACK is reset over IPv6, too. */
main:
  host := Host
  host.advance-to 5 * SECOND  // Duplicate address detection.
  host.effects.drain: null
  host.stack.tcp-listen PORT
  send host 1000 0 tcp.FLAG-SYN
  // Answer the neighbor solicitation, so that the SYN-ACK can be sent.
  host.effects.drain: null
  host.receive --destination=HOST-LINK
      #[NEIGHBOR-ADVERTISEMENT, 0, 0, 0, 0x60, 0, 0, 0] + PEER-LINK + #[2, 1] + PEER-MAC
  syn-ack := receive host
  expect-equals (tcp.FLAG-SYN | tcp.FLAG-ACK) syn-ack.flags
  wrong := (syn-ack.sequence-number + 1000) & 0xffff_ffff
  send host 1001 wrong tcp.FLAG-ACK
  reset := receive host
  expect-equals tcp.FLAG-RST reset.flags
  expect-equals wrong reset.sequence-number
  print "OK"

send host/Host sequence/int acknowledgment/int flags/int -> none:
  segment := tcp.build PEER-LINK HOST-LINK PEER-PORT PORT sequence acknowledgment flags 4096 (PacketView #[])
  packet := ipv6.build PEER-LINK HOST-LINK ipv6.PROTOCOL-TCP (PacketView segment)
  frame := ethernet.build HOST-MAC PEER-MAC ethernet.ETHERTYPE-IPV6 (PacketView packet)
  host.stack.handle-frame frame host.now host.effects

receive host/Host -> tcp.Packet:
  packet := host.next-transmission.packet
  expect-equals ipv6.PROTOCOL-TCP packet.protocol
  return tcp.parse packet.payload
