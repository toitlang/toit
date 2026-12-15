// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.stack show Stack
import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.tcp show STATE-ESTABLISHED STATE-SYN-SENT
import net.tcpip.udp show UdpDatagram UdpReceivePolicy
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.icmp4 as icmp4
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.checksum show internet-checksum
import io show BIG-ENDIAN

/** Two stacks joined by an in-memory link. */
class Pair:
  a/Stack
  b/Stack
  a-effects/Effects := Effects
  b-effects/Effects := Effects
  now/int := 1_000_000

  constructor:
    a = Stack #[2, 0, 0, 0, 0, 1] --ipv4=(Ipv4Configuration #[10, 0, 0, 1] 24)
    b = Stack #[2, 0, 0, 0, 0, 2] --ipv4=(Ipv4Configuration #[10, 0, 0, 2] 24)
    a.set-link-up true now a-effects
    b.set-link-up true now b-effects

  /** Pumps frames between the stacks until both effect queues are quiet. */
  pump -> none:
    progress := true
    while progress:
      progress = false
      while effect := a-effects.take-first:
        if effect is TransmitEffect:
          b.handle-frame effect.frame now b-effects
          progress = true
        else: other-a.add effect
      while effect := b-effects.take-first:
        if effect is TransmitEffect:
          a.handle-frame effect.frame now a-effects
          progress = true
        else: other-b.add effect

  other-a/List := []
  other-b/List := []

  advance us/int -> none:
    now += us
    a.handle-timeouts now a-effects
    b.handle-timeouts now b-effects

main:
  test-udp-echo
  test-arp-timeout
  test-link-rejection
  test-icmp-echo
  test-tcp-icmp-advisory
  test-path-mtu
  test-port-unreachable
  test-fragmentation
  test-broadcast
  print "OK"

test-udp-echo:
  pair := Pair
  server := pair.b.udp-bind 7000
  client := pair.a.udp-bind 0
  pair.a.udp-connect client #[10, 0, 0, 2] 7000
  result := pair.a.udp-send client "hello".to-byte-array pair.now pair.a-effects --token=1
  // Unresolved neighbor: the datagram is queued behind an ARP request.
  expect result.is-queued
  expect-equals 1 pair.a-effects.size
  pair.pump
  readable := pair.other-b.filter: it is UdpReadableEffect
  expect-equals 1 readable.size
  datagram := pair.b.udp-receive server
  expect-equals "hello" datagram.data.to-string
  expect-equals #[10, 0, 0, 1] datagram.source-address
  expect-equals client.local-port datagram.source-port
  expect-null (pair.b.udp-receive server)
  // Reply resolves without ARP: the server learned the client's address.
  reply := pair.b.udp-send-to server datagram.source-address datagram.source-port "world".to-byte-array pair.now pair.b-effects
  expect reply.is-sent
  pair.pump
  back := pair.a.udp-receive client
  expect-equals "world" back.data.to-string
  expect-equals 1 pair.a.neighbor-count
  expect-equals 1 pair.b.neighbor-count
  // Second send is immediate.
  expect (pair.a.udp-send client "again".to-byte-array pair.now pair.a-effects).is-sent
  pair.pump
  expect-equals "again" (pair.b.udp-receive server).data.to-string
  // Queue bound.
  10.repeat:
    pair.b.udp-send-to server #[10, 0, 0, 1] client.local-port "x".to-byte-array pair.now pair.b-effects
  pair.pump
  expect-equals 4 client.queued-datagrams
  expect (pair.a.drop-count "udp-receive-queue-full") > 0
  pair.a.udp-close client pair.now pair.a-effects
  pair.b.udp-close server pair.now pair.b-effects
  expect-equals 0 pair.a.udp-endpoint-count

/** Reports link backpressure and ignores ICMP quotes for rejected frames. */
test-link-rejection:
  pair := Pair
  endpoint := pair.a.udp-bind 5000
  peer := #[10, 0, 0, 2]
  pair.b.udp-bind 5000
  pair.a.udp-send-to endpoint peer 5000 #[1] pair.now pair.a-effects
  pair.pump
  rejected/ByteArray? := null
  pair.a-effects.transmitter = :: | frame/ByteArray length/int |
    rejected = frame[..length].copy
    false
  result := pair.a.udp-send-to endpoint peer 5000 #[1] pair.now pair.a-effects
  expect result.is-rejected
  expect-equals "link-busy" result.reason
  connection := pair.a.tcp-connect peer 80 pair.now pair.a-effects
  packet := ipv4.parse (ethernet.parse (PacketView rejected)).payload
  expect (deliver-tcp-icmp-error pair packet.quote-for-error.copy).is-accepted
  expect pair.a-effects.is-empty
  expect-equals STATE-SYN-SENT connection.state
  pair.a-effects.transmitter = null
  pair.advance (connection.next-deadline - pair.now)
  expect (pair.a-effects.take-first is TransmitEffect)

test-arp-timeout:
  pair := Pair
  client := pair.a.udp-bind 5000
  result := pair.a.udp-send-to client #[10, 0, 0, 99] 1 "x".to-byte-array pair.now pair.a-effects --token=42
  expect result.is-queued
  // Nobody answers; requests are retried then the frame is dropped.
  requests := 0
  failures := []
  4.repeat:
    while effect := pair.a-effects.take-first:
      if effect is TransmitEffect: requests++
      if effect is SendFailureEffect: failures.add effect
    pair.advance 1_100_000
  expect-equals 3 requests
  expect-equals 1 failures.size
  expect-equals 42 failures[0].token
  expect-equals "neighbor-unreachable" failures[0].reason
  // Failed entries reject immediately until the cooldown expires.
  expect (pair.a.udp-send-to client #[10, 0, 0, 99] 1 "x".to-byte-array pair.now pair.a-effects).is-rejected
  pair.advance 6_000_000
  expect-equals 0 pair.a.neighbor-count

test-icmp-echo:
  pair := Pair
  // Resolve b's address first via a UDP send.
  client := pair.a.udp-bind 5000
  pair.a.udp-send-to client #[10, 0, 0, 2] 9 "x".to-byte-array pair.now pair.a-effects
  pair.pump
  request := ByteArray 16
  request[0] = icmp4.TYPE-ECHO-REQUEST
  BIG-ENDIAN.put-uint16 request 4 0x1234
  BIG-ENDIAN.put-uint16 request 6 7
  request[8] = 0xaa
  BIG-ENDIAN.put-uint16 request 2 (internet-checksum (PacketView request))
  expect (pair.a.send-ipv4 #[10, 0, 0, 2] ipv4.PROTOCOL-ICMP request pair.now pair.a-effects).is-sent
  pair.pump
  // The reply arrived at a; it is dropped as an unsupported message but
  // must have been transmitted by b.
  expect-equals 1 (pair.a.drop-count "unsupported-icmp4-message")
  // Rate limiting kicks in after the burst.
  20.repeat:
    pair.a.send-ipv4 #[10, 0, 0, 2] ipv4.PROTOCOL-ICMP request pair.now pair.a-effects
  pair.pump
  expect pair.b.icmp-suppressed-count > 0

test-tcp-icmp-advisory:
  pair := Pair
  peer-address := #[10, 0, 0, 2]
  pair.b.udp-bind 5000
  client := pair.a.udp-bind 5000
  pair.a.udp-send-to client peer-address 5000 #[1] pair.now pair.a-effects
  pair.pump

  listener := pair.b.tcp-listen 80
  connection := pair.a.tcp-connect peer-address listener.local-port pair.now pair.a-effects
  deadline := pair.a.next-deadline
  syn/TransmitEffect := pair.a-effects.take-first
  frame := ethernet.parse (PacketView syn.frame)
  packet := ipv4.parse frame.payload
  quote := packet.quote-for-error.copy
  sequence := BIG-ENDIAN.uint32 quote (packet.header-length + 4)

  expect (deliver-tcp-icmp-error pair quote[..quote.size - 1]).is-dropped
  corrupt := quote.copy
  corrupt[8] ^= 1
  expect (deliver-tcp-icmp-error pair corrupt).is-dropped
  expect (deliver-tcp-icmp-error pair quote --code=16).is-dropped
  wrong-port := quote.copy
  BIG-ENDIAN.put-uint16 wrong-port (packet.header-length + 2) 81
  expect (deliver-tcp-icmp-error pair wrong-port).is-accepted
  wrong-sequence := quote.copy
  BIG-ENDIAN.put-uint32 wrong-sequence (packet.header-length + 4) ((sequence + 1) & 0xffff_ffff)
  expect (deliver-tcp-icmp-error pair wrong-sequence).is-accepted
  expect pair.a-effects.is-empty

  expect (deliver-tcp-icmp-error pair quote).is-accepted
  error/TcpNetworkErrorEffect := pair.a-effects.take-first
  expect (identical error.connection connection)
  expect-equals icmp4.TYPE-DESTINATION-UNREACHABLE error.icmp-type
  expect-equals 0 error.icmp-code
  expect-equals sequence error.quoted-sequence
  expect-null error.next-hop-mtu
  expect-equals STATE-SYN-SENT connection.state
  expect-equals deadline pair.a.next-deadline
  expect pair.a-effects.is-empty

  pair.b.handle-frame syn.frame pair.now pair.b-effects
  pair.pump
  expect-equals STATE-ESTABLISHED connection.state
  expect (deliver-tcp-icmp-error pair quote).is-accepted
  expect pair.a-effects.is-empty

deliver-tcp-icmp-error pair/Pair quote/ByteArray --code/int=0 --mtu/int=0 -> FrameResult:
  message := icmp4.build-destination-unreachable (PacketView quote) --code=code
  if mtu != 0:
    BIG-ENDIAN.put-uint16 message 6 mtu
    BIG-ENDIAN.put-uint16 message 2 0
    BIG-ENDIAN.put-uint16 message 2 (internet-checksum (PacketView message))
  packet := ipv4.build #[10, 0, 0, 2] #[10, 0, 0, 1] ipv4.PROTOCOL-ICMP (PacketView message)
      --identification=1
  frame := ethernet.build pair.a.hardware-address pair.b.hardware-address ethernet.ETHERTYPE-IPV4
      (PacketView packet)
  return pair.a.handle-frame frame pair.now pair.a-effects

/** Checks the entire repair, including the tail of a resegmented flight. */
test-path-mtu:
  pair := Pair
  listener := pair.b.tcp-listen 80
  client := pair.a.tcp-connect #[10, 0, 0, 2] 80 pair.now pair.a-effects
  pair.pump
  server := pair.b.tcp-accept listener
  data := ByteArray 1460: it & 0xff
  pair.a.tcp-write client data pair.now pair.a-effects
  original/TransmitEffect := pair.a-effects.take-first
  packet := ipv4.parse (ethernet.parse (PacketView original.frame)).payload
  quote := packet.quote-for-error.copy
  deadline := client.next-deadline
  // A correct sequence alone is insufficient to reduce the path MTU.
  modified := quote.copy
  modified[5] ^= 1
  BIG-ENDIAN.put-uint16 modified 10 0
  BIG-ENDIAN.put-uint16 modified 10 (internet-checksum (PacketView modified --to=20))
  deliver-tcp-icmp-error pair modified --code=4 --mtu=150
  deliver-tcp-icmp-error pair quote --code=4 --mtu=300
  expect-equals 1460 client.send-mss
  expect-equals deadline client.next-deadline
  pair.advance (deadline - pair.now)
  expect-equals 260 client.send-mss
  pair.pump
  // With the smaller segments each delayed ACK should advance the repair.
  6.repeat:
    if client.unacknowledged-bytes > 0:
      pair.advance 40_000
      pair.pump
  expect-equals 0 client.unacknowledged-bytes
  expect-equals 1 client.statistics["timeouts"]
  expect-equals data (pair.b.tcp-read server pair.now pair.b-effects)

test-port-unreachable:
  pair := Pair
  client := pair.a.udp-bind 5000
  pair.a.udp-connect client #[10, 0, 0, 2] 4242
  pair.a.udp-send client "x".to-byte-array pair.now pair.a-effects
  pair.pump
  errors := pair.other-a.filter: it is UdpErrorEffect
  expect-equals 1 errors.size
  expect-equals "connection-refused" errors[0].reason
  expect-equals 4242 errors[0].destination-port

test-fragmentation:
  pair := Pair
  server := pair.b.udp-bind 7000 --policy=(net-policy 4000)
  client := pair.a.udp-bind 0 --policy=(net-policy 4000)
  payload := ByteArray 3000: it & 0xff
  result := pair.a.udp-send-to client #[10, 0, 0, 2] 7000 payload pair.now pair.a-effects
  expect result.is-queued
  pair.pump
  datagram := pair.b.udp-receive server
  expect-not-null datagram
  expect-equals payload datagram.data
  expect-equals 0 pair.b.ipv4-reassembly-datagrams

net-policy size/int -> UdpReceivePolicy:
  return UdpReceivePolicy --max-datagram-size=size --max-bytes=(2 * size)

test-broadcast:
  pair := Pair
  server := pair.b.udp-bind 6000
  client := pair.a.udp-bind 6001
  expect (pair.a.udp-send-to client #[255, 255, 255, 255] 6000 "b".to-byte-array pair.now pair.a-effects).is-rejected
  pair.a.udp-set-broadcast client true
  expect (pair.a.udp-send-to client #[255, 255, 255, 255] 6000 "b".to-byte-array pair.now pair.a-effects).is-sent
  expect (pair.a.udp-send-to client #[10, 0, 0, 255] 6000 "c".to-byte-array pair.now pair.a-effects).is-sent
  pair.pump
  expect-equals "b" (pair.b.udp-receive server).data.to-string
  expect-equals "c" (pair.b.udp-receive server).data.to-string
