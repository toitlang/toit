// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.dhcp4 show *
import net.tcpip.dhcp4-server show DhcpServerConfig
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.stack show BROADCAST-IPV4-ADDRESS Stack
import net.tcpip.wire.dhcp4 as wire
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.udp as udp

SERVER-HARDWARE ::= #[2, 0, 0, 0, 0, 1]
SERVER ::= #[192, 168, 4, 1]

main:
  test-refusing-server
  test-server-config
  print "OK"

/** Connects a client to a server that refuses the first addresses it offers. */
test-refusing-server:
  client := Stack #[2, 0, 0, 0, 0, 2]
  effects := Effects
  now := 1_000_000
  client.set-link-up true now effects
  client.start-dhcp now effects
  requests := 0
  refusals := 10
  while not client.is-ipv4-configured:
    while effect := effects.take-first:
      message := effect is TransmitEffect ? (parse-dhcp effect.frame) : null
      if not message: continue
      type := message.option-uint8 wire.OPTION-MESSAGE-TYPE
      if type == wire.MESSAGE-DISCOVER:
        client.handle-frame (reply wire.MESSAGE-OFFER message client.hardware-address) now effects
      else if type == wire.MESSAGE-REQUEST:
        requests++
        reply-type := requests <= refusals ? wire.MESSAGE-NAK : wire.MESSAGE-ACK
        client.handle-frame (reply reply-type message client.hardware-address) now effects
    now = client.next-deadline
    client.handle-timeouts now effects
  expect-equals (refusals + 1) requests
  // The client doesn't repeat this at the speed of the network.
  expect now > refusals * 1_000_000

test-server-config:
  addresses := List 5: #[192, 168, 4, it + 1]
  DhcpServerConfig --gateways=addresses[..4] --dns-servers=addresses[..4]
  expect-throw "INVALID_ARGUMENT": DhcpServerConfig --gateways=addresses
  expect-throw "INVALID_ARGUMENT": DhcpServerConfig --dns-servers=addresses

parse-dhcp frame/ByteArray -> wire.Packet?:
  if frame[23] != ipv4.PROTOCOL-UDP: return null
  parsed := ethernet.parse (PacketView frame)
  if parsed.ether-type != ethernet.ETHERTYPE-IPV4: return null
  datagram := udp.parse (ipv4.parse parsed.payload).payload
  if datagram.destination-port != DHCP-SERVER-PORT: return null
  return wire.parse datagram.payload

reply type/int request/wire.Packet hardware-address/ByteArray -> ByteArray:
  is-nak := type == wire.MESSAGE-NAK
  message := wire.build-server type request SERVER
      --your-address=(is-nak ? #[0, 0, 0, 0] : #[192, 168, 4, 7])
      --subnet-mask=(is-nak ? null : #[255, 255, 255, 0])
      --lease-seconds=(is-nak ? null : 600)
  datagram := udp.build SERVER BROADCAST-IPV4-ADDRESS DHCP-SERVER-PORT DHCP-CLIENT-PORT (PacketView message)
  packet := ipv4.build SERVER BROADCAST-IPV4-ADDRESS ipv4.PROTOCOL-UDP (PacketView datagram) --identification=0
  return ethernet.build hardware-address SERVER-HARDWARE ethernet.ETHERTYPE-IPV4 (PacketView packet)
