// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.hex as hex
import expect show *
import io show BIG-ENDIAN
import net.tcpip.checksum show ipv6-checksum
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.stack show Stack
import net.tcpip.tcp show TcpPolicy STATE-ESTABLISHED
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv6 as ipv6
import net.tcpip.wire.tcp as tcp

CLIENT-ADDRESS ::= hex.decode "20010db8000100000000000000000001"
SERVER-ADDRESS ::= hex.decode "20010db8000100000000000000000002"
ROUTER-ADDRESS ::= hex.decode "20010db80001000000000000000000fe"

class Pair:
  client/Stack
  server/Stack
  client-effects/Effects := Effects
  server-effects/Effects := Effects
  now/int := 0

  constructor:
    policy := TcpPolicy --delayed-ack-us=0
    client = Stack #[2, 0, 0, 0, 0, 1] --tcp-policy=policy
    server = Stack #[2, 0, 0, 0, 0, 2] --tcp-policy=policy
    client.set-link-up true now client-effects
    server.set-link-up true now server-effects
    client.enable-ipv6 now client-effects --address=CLIENT-ADDRESS
    server.enable-ipv6 now server-effects --address=SERVER-ADDRESS
    pump
    now = 1_000_000
    client.handle-timeouts now client-effects
    server.handle-timeouts now server-effects
    pump

  pump -> none:
    while not client-effects.is-empty or not server-effects.is-empty:
      client-effects.drain: | effect |
        if effect is TransmitEffect:
          server.handle-frame effect.frame[..effect.length] now server-effects
      server-effects.drain: | effect |
        if effect is TransmitEffect:
          client.handle-frame effect.frame[..effect.length] now client-effects

  deliver-packet-too-big quote/ByteArray mtu/int -> none:
    message := ByteArray (8 + quote.size)
    message[0] = 2  // ICMPv6 Packet Too Big.
    BIG-ENDIAN.put-uint32 message 4 mtu
    message.replace 8 quote
    checksum := ipv6-checksum ROUTER-ADDRESS CLIENT-ADDRESS ipv6.PROTOCOL-ICMP6 (PacketView message)
    BIG-ENDIAN.put-uint16 message 2 checksum
    packet := ipv6.build ROUTER-ADDRESS CLIENT-ADDRESS ipv6.PROTOCOL-ICMP6 (PacketView message)
    frame := ethernet.build client.hardware-address #[2, 0, 0, 0, 0, 3] ethernet.ETHERTYPE-IPV6 (PacketView packet)
    client.handle-frame frame now client-effects

parse-tcp-packet effect/TransmitEffect -> ipv6.Packet:
  frame := ethernet.parse (PacketView effect.frame --to=effect.length)
  expect-equals ethernet.ETHERTYPE-IPV6 frame.ether-type
  packet := ipv6.parse frame.payload
  expect-equals ipv6.PROTOCOL-TCP packet.protocol
  return packet

quote packet/ipv6.Packet -> ByteArray:
  return packet.header.copy + (packet.payload.subview 0 --to=8).copy

main:
  pair := Pair
  listener := pair.server.tcp-listen 8080
  connection := pair.client.tcp-connect SERVER-ADDRESS listener.local-port pair.now pair.client-effects
  initial-sequence := connection.send-una_
  // The pending SYN becomes admissible only after neighbor resolution.
  expect-not (connection.has-flight initial-sequence)
  solicitation/TransmitEffect := pair.client-effects.take-first
  pair.server.handle-frame solicitation.frame[..solicitation.length] pair.now pair.server-effects
  advertisement/TransmitEffect := pair.server-effects.take-first
  pair.client.handle-frame advertisement.frame[..advertisement.length] pair.now pair.client-effects
  expect (connection.has-flight initial-sequence)
  pair.pump
  expect-equals STATE-ESTABLISHED connection.state
  expect-equals 1440 connection.send-mss
  accepted := pair.server.tcp-accept listener
  expect-not-null accepted
  expect-equals CLIENT-ADDRESS accepted.remote-address

  payload := ByteArray 1400: it & 0xff
  expect-equals payload.size (pair.client.tcp-write connection payload pair.now pair.client-effects)
  original := parse-tcp-packet pair.client-effects.take-first
  expect-equals 1460 original.total-length
  original-quote := quote original
  wrong-length := original-quote.copy
  BIG-ENDIAN.put-uint16 wrong-length 4 (original.total-length - ipv6.MINIMUM-HEADER-SIZE - 1)

  // Neither a below-minimum MTU nor a mismatched quote can resize the flight.
  pair.deliver-packet-too-big original-quote 1279
  expect pair.client-effects.is-empty
  pair.deliver-packet-too-big wrong-length 1280
  expect pair.client-effects.is-empty
  pair.now = connection.next-deadline
  pair.client.handle-timeouts pair.now pair.client-effects
  retransmission := parse-tcp-packet pair.client-effects.take-first
  expect-equals original.total-length retransmission.total-length
  expect-equals 1440 connection.send-mss

  pair.deliver-packet-too-big (quote retransmission) 1280
  advisory/TcpNetworkErrorEffect := pair.client-effects.take-first
  expect-identical connection advisory.connection
  expect-equals 2 advisory.icmp-type
  expect-equals 1280 advisory.next-hop-mtu
  expect-equals 1440 connection.send-mss
  expect pair.client-effects.is-empty
  pair.now = connection.next-deadline
  pair.client.handle-timeouts pair.now pair.client-effects
  repair/TransmitEffect := pair.client-effects.take-first
  reduced := parse-tcp-packet repair
  expect-equals 1280 reduced.total-length
  expect-equals 1220 connection.send-mss
  segment := tcp.parse reduced.payload
  expect (segment.checksum-valid CLIENT-ADDRESS SERVER-ADDRESS)
  expect-equals payload[..1220] segment.payload.copy

  pair.server.handle-frame repair.frame[..repair.length] pair.now pair.server-effects
  pair.pump
  received := pair.server.tcp-read accepted pair.now pair.server-effects --max-size=payload.size
  expect-equals payload received
  expect-equals 0 connection.unacknowledged-bytes
