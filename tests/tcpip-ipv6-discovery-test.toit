// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import io show BIG-ENDIAN
import net show IpAddress
import net.tcpip.checksum show ipv6-checksum
import net.tcpip.effects show *
import net.tcpip.neighbors show SendResult
import net.tcpip.packet show PacketView
import net.tcpip.stack show Stack
import net.tcpip.udp show UdpEndpoint
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv6 as ipv6
import net.tcpip.wire.udp as udp

SECOND ::= 1_000_000
HOST-MAC ::= #[2, 0, 0, 0, 0, 1]
PEER-MAC ::= #[2, 0, 0, 0, 0, 2]
HOST-LINK ::= (IpAddress.parse "fe80::ff:fe00:1").raw
PEER-LINK ::= (IpAddress.parse "fe80::2").raw
SECOND-PEER-LINK ::= (IpAddress.parse "fe80::3").raw
STATIC-ADDRESS ::= (IpAddress.parse "2001:db8:1::12").raw
UNSPECIFIED ::= (IpAddress.parse "::").raw
ALL-NODES ::= (IpAddress.parse "ff02::1").raw
ALL-ROUTERS ::= (IpAddress.parse "ff02::2").raw
PREFIX-A ::= (IpAddress.parse "2001:db8:1::").raw
PREFIX-B ::= (IpAddress.parse "2001:db8:2::").raw
AUTOMATIC-A ::= (IpAddress.parse "2001:db8:1::ff:fe00:1").raw
AUTOMATIC-B ::= (IpAddress.parse "2001:db8:2::ff:fe00:1").raw
ON-LINK-PEER ::= (IpAddress.parse "2001:db8:1::22").raw
OFF-LINK-PEER ::= (IpAddress.parse "2001:db8:3::33").raw
DNS-A ::= (IpAddress.parse "2001:db8:53::1").raw
DNS-B ::= (IpAddress.parse "2001:db8:53::2").raw

ROUTER-SOLICITATION ::= 133
ROUTER-ADVERTISEMENT ::= 134
NEIGHBOR-SOLICITATION ::= 135
NEIGHBOR-ADVERTISEMENT ::= 136

class Transmission:
  frame/ethernet.EthernetFrame
  packet/ipv6.Packet

  constructor effect/TransmitEffect:
    frame = ethernet.parse (PacketView effect.frame --to=effect.length)
    expect-equals ethernet.ETHERTYPE-IPV6 frame.ether-type
    expect-equals HOST-MAC frame.source
    packet = ipv6.parse frame.payload
    expect-not-null packet

class Host:
  stack/Stack := Stack HOST-MAC
  effects/Effects := Effects
  now/int := 0
  sender/UdpEndpoint

  constructor --address/ByteArray?=null:
    stack.set-link-up true now effects
    stack.enable-ipv6 now effects --address=address
    sender = stack.udp-bind 1234

  advance-to time/int -> none:
    while deadline := stack.next-deadline:
      if deadline > time: break
      now = deadline
      stack.handle-timeouts now effects
    now = time

  receive message/ByteArray --source/ByteArray=PEER-LINK --destination/ByteArray=ALL-NODES
      --hop-limit/int=255 --corrupt-checksum/bool=false --atomic-fragment/bool=false -> FrameResult:
    BIG-ENDIAN.put-uint16 message 2 0
    checksum := ipv6-checksum source destination ipv6.PROTOCOL-ICMP6 (PacketView message)
    BIG-ENDIAN.put-uint16 message 2 (corrupt-checksum ? checksum ^ 1 : checksum)
    protocol := ipv6.PROTOCOL-ICMP6
    if atomic-fragment:
      message = #[58, 0, 0, 0, 0, 0, 0, 1] + message
      protocol = ipv6.PROTOCOL-FRAGMENT
    packet := ipv6.build source destination protocol (PacketView message) --hop-limit=hop-limit
    mac := destination[0] == 0xff ? (multicast-mac destination) : HOST-MAC
    frame := ethernet.build mac PEER-MAC ethernet.ETHERTYPE-IPV6 (PacketView packet)
    return stack.handle-frame frame now effects

  send destination/ByteArray payload/ByteArray=#[1] -> SendResult:
    return stack.udp-send-to sender destination 4321 payload now effects

  transmissions -> List:
    result := []
    effects.drain: | effect |
      expect effect is TransmitEffect
      result.add (Transmission effect)
    return result

  next-transmission -> Transmission:
    transmission := Transmission effects.take-first
    expect effects.is-empty
    return transmission

main:
  test-duplicate-address-detection --no-advertisement
  test-duplicate-address-detection --advertisement
  test-neighbor-resolution
  test-unresolved-default-router
  test-router-advertisements
  print "OK"

test-duplicate-address-detection --advertisement/bool:
  host := Host --address=STATIC-ADDRESS
  expect-equals [] host.stack.ipv6-addresses
  probes := find-icmp host.transmissions NEIGHBOR-SOLICITATION
  expect-equals 2 probes.size
  expect-solicitation probes[0] UNSPECIFIED HOST-LINK
  expect-solicitation probes[1] UNSPECIFIED STATIC-ADDRESS
  expect-equals "no-route" (host.send PEER-LINK).reason

  group := solicited-node STATIC-ADDRESS
  invalid := neighbor-message NEIGHBOR-SOLICITATION STATIC-ADDRESS --mac=PEER-MAC
  expect-equals "invalid-ns" (host.receive invalid --source=UNSPECIFIED --destination=group).reason
  expect (host.receive invalid --destination=group).is-accepted
  expect host.effects.is-empty  // Ordinary resolution never answers for a tentative address.

  if advertisement:
    conflict := neighbor-message NEIGHBOR-ADVERTISEMENT STATIC-ADDRESS --mac=PEER-MAC --flags=0x20
    expect (host.receive conflict).is-accepted
  else:
    conflict := neighbor-message NEIGHBOR-SOLICITATION STATIC-ADDRESS
    expect (host.receive conflict --source=UNSPECIFIED --destination=group).is-accepted
  conflicts := []
  host.effects.drain: | effect |
    if effect is AddressConflictEffect: conflicts.add effect.hardware-address
  expect-equals [PEER-MAC] conflicts

  host.advance-to (SECOND - 1)
  expect-equals [] host.stack.ipv6-addresses
  host.advance-to SECOND
  expect-equals [HOST-LINK] host.stack.ipv6-addresses
  solicitations := find-icmp host.transmissions ROUTER-SOLICITATION
  expect-equals 1 solicitations.size
  solicitation/Transmission := solicitations.first
  expect-icmp solicitation ROUTER-SOLICITATION HOST-LINK ALL-ROUTERS
  expect-equals (multicast-mac ALL-ROUTERS) solicitation.frame.destination
  expect-equals (mac-option 1 HOST-MAC) (solicitation.packet.payload.subview 8).copy

test-neighbor-resolution:
  host := Host
  host.advance-to SECOND
  host.transmissions

  expect (host.send PEER-LINK #[1, 2]).is-queued
  expect-solicitation host.next-transmission HOST-LINK PEER-LINK
  expect (host.send PEER-LINK #[3, 4]).is-queued
  expect host.effects.is-empty

  advertisement := neighbor-message NEIGHBOR-ADVERTISEMENT PEER-LINK --mac=PEER-MAC --flags=0x60
  stale := host.receive advertisement --destination=HOST-LINK --hop-limit=254
  expect-equals "invalid-nd" stale.reason
  expect-equals "invalid-na" (host.receive advertisement).reason
  expect host.effects.is-empty
  host.advance-to (SECOND + host.stack.neighbor-policy.request-interval-us)
  expect-solicitation host.next-transmission HOST-LINK PEER-LINK
  expect (host.receive advertisement --destination=HOST-LINK).is-accepted
  sent := host.transmissions
  expect-equals 2 sent.size
  expect-datagram sent[0] HOST-LINK PEER-LINK #[1, 2]
  expect-datagram sent[1] HOST-LINK PEER-LINK #[3, 4]
  expect (host.send PEER-LINK #[5]).is-sent
  expect-datagram host.next-transmission HOST-LINK PEER-LINK #[5]

  // An inbound solicitation both elicits an advertisement and learns its sender.
  request := neighbor-message NEIGHBOR-SOLICITATION HOST-LINK --mac=PEER-MAC
  result := host.receive request --source=SECOND-PEER-LINK --destination=(solicited-node HOST-LINK)
  expect result.is-replied
  response := host.next-transmission
  expect-icmp response NEIGHBOR-ADVERTISEMENT HOST-LINK SECOND-PEER-LINK
  expect-equals PEER-MAC response.frame.destination
  expect-equals 0x60 (response.packet.payload.byte-at 4)
  expect-equals HOST-LINK (response.packet.payload.subview 8 --to=24).copy
  expect-equals (mac-option 2 HOST-MAC) (response.packet.payload.subview 24).copy
  expect (host.send SECOND-PEER-LINK).is-sent
  expect-datagram host.next-transmission HOST-LINK SECOND-PEER-LINK #[1]

test-unresolved-default-router:
  host := Host --address=STATIC-ADDRESS
  host.advance-to SECOND
  host.transmissions
  expect (host.receive (router-header 4)).is-accepted
  expect (host.send OFF-LINK-PEER #[1]).is-queued
  expect-solicitation host.next-transmission HOST-LINK PEER-LINK

  // An incomplete cache entry needs a Target Link-Layer Address option.
  incomplete := neighbor-message NEIGHBOR-ADVERTISEMENT PEER-LINK --flags=0x40
  expect (host.receive incomplete --destination=HOST-LINK).is-accepted
  expect host.effects.is-empty
  expect (host.send OFF-LINK-PEER #[2]).is-queued
  expect host.effects.is-empty
  complete := neighbor-message NEIGHBOR-ADVERTISEMENT PEER-LINK --mac=PEER-MAC --flags=0xe0
  expect (host.receive complete --destination=HOST-LINK).is-accepted
  sent := host.transmissions
  expect-equals 2 sent.size
  expect-datagram sent[0] STATIC-ADDRESS OFF-LINK-PEER #[1]
  expect-datagram sent[1] STATIC-ADDRESS OFF-LINK-PEER #[2]

test-router-advertisements:
  host := Host
  host.advance-to SECOND
  host.transmissions
  advertisement := router-advertisement
  expect-equals "invalid-nd" (host.receive advertisement --hop-limit=64).reason
  expect-equals "invalid-nd" (host.receive advertisement --atomic-fragment).reason
  expect-equals "invalid-ra" (host.receive advertisement --source=STATIC-ADDRESS).reason
  expect-equals "invalid-icmp6" (host.receive advertisement --corrupt-checksum).reason
  malformed := advertisement.copy
  malformed[17] = 0
  expect-equals "invalid-ra" (host.receive malformed).reason
  expect-equals [] host.stack.ipv6-dns-servers
  expect-equals "no-route" (host.send OFF-LINK-PEER).reason
  expect host.effects.is-empty

  expect (host.receive advertisement).is-accepted
  expect-equals [HOST-LINK] host.stack.ipv6-addresses
  expect-equals [DNS-A, DNS-B] host.stack.ipv6-dns-servers
  expect-equals "no-route" (host.send OFF-LINK-PEER).reason
  probes := find-icmp host.transmissions NEIGHBOR-SOLICITATION
  expect-equals 2 probes.size
  expect-solicitation probes[0] UNSPECIFIED AUTOMATIC-A
  expect-solicitation probes[1] UNSPECIFIED AUTOMATIC-B
  host.advance-to (2 * SECOND)
  host.transmissions
  expect-equals [HOST-LINK, AUTOMATIC-A, AUTOMATIC-B] host.stack.ipv6-addresses
  expect (host.send OFF-LINK-PEER).is-sent
  expect-datagram host.next-transmission AUTOMATIC-A OFF-LINK-PEER #[1]

  host.advance-to (3 * SECOND)
  expect-equals [DNS-B] host.stack.ipv6-dns-servers
  host.advance-to (4 * SECOND)
  expect-equals [HOST-LINK, AUTOMATIC-A, AUTOMATIC-B] host.stack.ipv6-addresses
  expect (host.send OFF-LINK-PEER).is-sent
  expect-datagram host.next-transmission AUTOMATIC-B OFF-LINK-PEER #[1]

  host.advance-to (5 * SECOND)
  expect-equals "no-route" (host.send OFF-LINK-PEER).reason
  expect (host.send ON-LINK-PEER).is-queued
  expect-solicitation host.next-transmission AUTOMATIC-B ON-LINK-PEER
  host.advance-to (6 * SECOND)
  expect-equals [] host.stack.ipv6-dns-servers
  host.advance-to (8 * SECOND)
  expect-equals [HOST-LINK, AUTOMATIC-B] host.stack.ipv6-addresses
  expect-equals "no-route" (host.send ON-LINK-PEER).reason
  host.advance-to (10 * SECOND)
  expect-equals [HOST-LINK] host.stack.ipv6-addresses

find-icmp transmissions/List type/int -> List:
  return transmissions.filter: | transmission/Transmission |
    packet := transmission.packet
    packet.protocol == ipv6.PROTOCOL-ICMP6 and (packet.payload.byte-at 0) == type

expect-icmp transmission/Transmission type/int source/ByteArray destination/ByteArray -> none:
  packet := transmission.packet
  expect-equals ipv6.PROTOCOL-ICMP6 packet.protocol
  expect-equals 255 packet.hop-limit
  expect-equals source packet.source
  expect-equals destination packet.destination
  expect-equals type (packet.payload.byte-at 0)
  expect-equals 0 (packet.payload.byte-at 1)
  expect-equals 0 (ipv6-checksum source destination ipv6.PROTOCOL-ICMP6 packet.payload)

expect-solicitation transmission/Transmission source/ByteArray target/ByteArray -> none:
  group := solicited-node target
  expect-icmp transmission NEIGHBOR-SOLICITATION source group
  expect-equals (multicast-mac group) transmission.frame.destination
  expect-equals target (transmission.packet.payload.subview 8 --to=24).copy
  options := source == UNSPECIFIED ? #[] : (mac-option 1 HOST-MAC)
  expect-equals options (transmission.packet.payload.subview 24).copy

expect-datagram transmission/Transmission source/ByteArray destination/ByteArray payload/ByteArray -> none:
  packet := transmission.packet
  expect-equals ipv6.PROTOCOL-UDP packet.protocol
  expect-equals PEER-MAC transmission.frame.destination
  expect-equals source packet.source
  expect-equals destination packet.destination
  datagram := udp.parse packet.payload
  expect (datagram.checksum-valid source destination)
  expect-equals 1234 datagram.source-port
  expect-equals 4321 datagram.destination-port
  expect-equals payload datagram.payload.copy

solicited-node target/ByteArray -> ByteArray:
  return #[0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0xff, target[13], target[14], target[15]]

multicast-mac group/ByteArray -> ByteArray:
  return #[0x33, 0x33, group[12], group[13], group[14], group[15]]

mac-option kind/int hardware/ByteArray -> ByteArray:
  return #[kind, 1] + hardware

neighbor-message type/int target/ByteArray --mac/ByteArray?=null --flags/int=0 -> ByteArray:
  message := ByteArray (mac ? 32 : 24)
  message[0] = type
  message[4] = flags
  message.replace 8 target
  if mac: message.replace 24 (mac-option (type == NEIGHBOR-SOLICITATION ? 1 : 2) mac)
  return message

router-advertisement -> ByteArray:
  header := router-header 4
  prefix-a := prefix-option PREFIX-A --valid=7 --preferred=3
  prefix-b := prefix-option PREFIX-B --valid=9 --preferred=9
  return header + (mac-option 1 PEER-MAC) + prefix-a + prefix-b + (rdnss-option DNS-A 2) + (rdnss-option DNS-B 5)

router-header lifetime/int -> ByteArray:
  header := ByteArray 16
  header[0] = ROUTER-ADVERTISEMENT
  BIG-ENDIAN.put-uint16 header 6 lifetime
  return header

prefix-option prefix/ByteArray --valid/int --preferred/int -> ByteArray:
  option := ByteArray 32
  option.replace 0 #[3, 4, 64, 0xc0]
  BIG-ENDIAN.put-uint32 option 4 valid
  BIG-ENDIAN.put-uint32 option 8 preferred
  option.replace 16 prefix
  return option

rdnss-option address/ByteArray lifetime/int -> ByteArray:
  option := ByteArray 24
  option.replace 0 #[25, 3]
  BIG-ENDIAN.put-uint32 option 4 lifetime
  option.replace 8 address
  return option
