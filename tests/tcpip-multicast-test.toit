// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.stack show Stack
import net.tcpip.configuration show Ipv4Configuration ipv4-key
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.udp show UdpDatagram UdpEndpoint UdpReceivePolicy
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.igmp as igmp
import net.tcpip.wire.ipv4 as ipv4

GROUP ::= #[224, 0, 0, 251]

/** Two stacks on one link; frames from both are also recorded. */
class Pair:
  a/Stack
  b/Stack
  a-effects/Effects := Effects
  b-effects/Effects := Effects
  now/int := 1_000_000
  a-frames/List := []
  b-frames/List := []
  a-events/List := []
  b-events/List := []

  constructor:
    a = Stack #[2, 0, 0, 0, 0, 1] --ipv4=(Ipv4Configuration #[10, 0, 0, 1] 24)
    b = Stack #[2, 0, 0, 0, 0, 2] --ipv4=(Ipv4Configuration #[10, 0, 0, 2] 24)
    a.enable-igmp
    b.enable-igmp
    a.set-link-up true now a-effects
    b.set-link-up true now b-effects

  step -> bool:
    moved := false
    while effect := a-effects.take-first:
      if effect is TransmitEffect:
        moved = true
        a-frames.add effect.frame
        b.handle-frame effect.frame now b-effects
      else: a-events.add effect
    while effect := b-effects.take-first:
      if effect is TransmitEffect:
        moved = true
        b-frames.add effect.frame
        a.handle-frame effect.frame now a-effects
      else: b-events.add effect
    return moved

  run --until/Lambda --max-us/int=60_000_000 -> none:
    limit := now + max-us
    while not until.call:
      while step: null
      if until.call: return
      // The condition may have issued commands; deliver their frames before
      // advancing the clock.
      if step: continue
      next := earliest a.next-deadline b.next-deadline
      if not next or next > limit: throw "STALLED at $now"
      if next > now: now = next
      a.handle-timeouts now a-effects
      b.handle-timeouts now b-effects

  earliest x/int? y/int? -> int?:
    if not x: return y
    if not y: return x
    return min x y

igmp-messages frames/List -> List:
  result := []
  frames.do: | frame/ByteArray |
    parsed := ethernet.parse (PacketView frame)
    if parsed.ether-type != ethernet.ETHERTYPE-IPV4: continue.do
    packet := ipv4.parse parsed.payload
    if packet.protocol != ipv4.PROTOCOL-IGMP: continue.do
    message := igmp.parse packet.payload
    result.add [message.type, message.group, packet.ttl]
  return result

main:
  test-join-report-leave
  test-query-response
  test-delivery
  test-multicast-ownership
  test-multicast-fragments
  test-broadcast-ownership
  print "OK"

test-join-report-leave:
  pair := Pair
  socket := pair.a.udp-bind 5353
  pair.a.udp-join-multicast socket (ipv4-key GROUP) pair.now pair.a-effects
  while pair.step: null
  messages := igmp-messages pair.a-frames
  expect-equals 1 messages.size
  expect-equals [igmp.TYPE-REPORT-V2, ipv4-key GROUP, 1] messages[0]
  // The unsolicited repeat follows within a second.
  pair.run --until=:: (igmp-messages pair.a-frames).size == 2
  // Second socket joining does not report again.
  other := pair.a.udp-bind 5354
  pair.a.udp-join-multicast other (ipv4-key GROUP) pair.now pair.a-effects
  while pair.step: null
  expect-equals 2 (igmp-messages pair.a-frames).size
  expect-equals 1 pair.a.igmp.group-count
  // Leaving from one socket keeps the membership; the last leave sends Leave.
  pair.a.udp-close other pair.now pair.a-effects
  while pair.step: null
  expect-equals 1 pair.a.igmp.group-count
  pair.a.udp-leave-multicast socket (ipv4-key GROUP) pair.now pair.a-effects
  while pair.step: null
  expect-equals 0 pair.a.igmp.group-count
  messages = igmp-messages pair.a-frames
  expect-equals [igmp.TYPE-LEAVE, ipv4-key GROUP, 1] messages.last

test-query-response:
  pair := Pair
  socket := pair.a.udp-bind 5353
  pair.a.udp-join-multicast socket (ipv4-key GROUP) pair.now pair.a-effects
  pair.run --until=:: (igmp-messages pair.a-frames).size == 2
  // b acts as querier: a general query to all-systems.
  query := igmp.build-ipv4 #[10, 0, 0, 2] igmp.TYPE-REPORT-V2 igmp.ALL-SYSTEMS --identification=1
  // Patch the type into a general query with a 10 s max response time.
  query[24] = igmp.TYPE-QUERY
  query[25] = 100
  query[28] = 0
  query[29] = 0
  query[30] = 0
  query[31] = 0
  checksum := igmp-checksum query
  query[26] = checksum >> 8
  query[27] = checksum & 0xff
  frame := ethernet.build (igmp.ethernet-address igmp.ALL-SYSTEMS) #[2, 0, 0, 0, 0, 2] ethernet.ETHERTYPE-IPV4 (PacketView query)
  result := pair.a.handle-frame frame pair.now pair.a-effects
  expect result.is-accepted
  start := pair.now
  pair.run --until=:: (igmp-messages pair.a-frames).size == 3
  expect (pair.now - start <= 10_000_000)
  // A report from another host suppresses ours.
  pair.a.handle-frame frame pair.now pair.a-effects
  report := igmp.build-ipv4 #[10, 0, 0, 2] igmp.TYPE-REPORT-V2 (ipv4-key GROUP) --identification=2
  report-frame := ethernet.build (igmp.ethernet-address (ipv4-key GROUP)) #[2, 0, 0, 0, 0, 2] ethernet.ETHERTYPE-IPV4 (PacketView report)
  expect (pair.a.handle-frame report-frame pair.now pair.a-effects).is-accepted
  expect-null pair.a.next-deadline
  expect-equals 3 (igmp-messages pair.a-frames).size

igmp-checksum packet/ByteArray -> int:
  sum := 0
  4.repeat: sum += (packet[24 + 2 * it] << 8) | packet[25 + 2 * it]
  sum -= (packet[26] << 8) | packet[27]
  while sum > 0xffff: sum = (sum & 0xffff) + (sum >> 16)
  return (~sum) & 0xffff

test-delivery:
  pair := Pair
  receiver := pair.b.udp-bind 5353 --reuse-port
  pair.b.udp-join-multicast receiver (ipv4-key GROUP) pair.now pair.b-effects
  sender := pair.a.udp-bind 5353
  pair.a.udp-join-multicast sender (ipv4-key GROUP) pair.now pair.a-effects
  pair.a.udp-set-multicast sender --ttl=1 --loopback
  expect (pair.a.udp-send-to sender GROUP 5353 "hi".to-byte-array pair.now pair.a-effects).is-sent
  while pair.step: null
  got := pair.b.udp-receive receiver
  expect-equals "hi" got.data.to-string
  expect-equals GROUP got.destination-address
  // Loopback delivered a copy to the sender's own socket too.
  expect-equals "hi" (pair.a.udp-receive sender).data.to-string
  // Not joined: b's second socket on the port does not receive.
  other := pair.b.udp-bind 5353 --reuse-port
  pair.a.udp-send-to sender GROUP 5353 "again".to-byte-array pair.now pair.a-effects
  while pair.step: null
  expect-equals "again" (pair.b.udp-receive receiver).data.to-string
  expect-null (pair.b.udp-receive other)
  // After leaving, frames for the group are dropped.
  pair.b.udp-leave-multicast receiver (ipv4-key GROUP) pair.now pair.b-effects
  pair.a.udp-send-to sender GROUP 5353 "gone".to-byte-array pair.now pair.a-effects
  while pair.step: null
  expect-null (pair.b.udp-receive receiver)
  expect (pair.b.drop-count "multicast-not-for-us") > 0

test-multicast-ownership:
  pair := Pair
  local-first := bind-multicast pair.a pair.now pair.a-effects
  local-second := bind-multicast pair.a pair.now pair.a-effects
  remote-first := bind-multicast pair.b pair.now pair.b-effects
  remote-second := bind-multicast pair.b pair.now pair.b-effects
  sender := pair.a.udp-bind 0
  address := GROUP.copy
  payload := "hi".to-byte-array
  expect (pair.a.udp-send-to sender address 5353 payload pair.now pair.a-effects).is-sent
  while pair.step: null

  mutate-datagram (pair.b.udp-receive remote-first)
  expect-datagram (pair.b.udp-receive remote-second) GROUP
  mutate-datagram (pair.a.udp-receive local-first)
  expect-datagram (pair.a.udp-receive local-second) GROUP
  expect-equals #[10, 0, 0, 1] pair.a.ipv4-configuration.address
  expect-equals GROUP address
  expect-equals "hi" payload.to-string

test-broadcast-ownership:
  pair := Pair
  first := pair.b.udp-bind 5353 --reuse-port
  second := pair.b.udp-bind 5353 --reuse-port
  sender := pair.a.udp-bind 0
  pair.a.udp-set-broadcast sender true
  broadcast := #[255, 255, 255, 255]
  expect (pair.a.udp-send-to sender broadcast 5353 "hi".to-byte-array pair.now pair.a-effects).is-sent
  while pair.step: null

  mutate-datagram (pair.b.udp-receive first)
  expect-datagram (pair.b.udp-receive second) broadcast

bind-multicast stack/Stack now/int effects/Effects -> UdpEndpoint:
  endpoint := stack.udp-bind 5353 --reuse-port
  stack.udp-join-multicast endpoint (ipv4-key GROUP) now effects
  return endpoint

mutate-datagram datagram/UdpDatagram? -> none:
  expect-not-null datagram
  datagram.source-address[0] = 99
  datagram.destination-address[0] = 99
  datagram.data[0] = 0

expect-datagram datagram/UdpDatagram? destination/ByteArray -> none:
  expect-not-null datagram
  expect-equals #[10, 0, 0, 1] datagram.source-address
  expect-equals destination datagram.destination-address
  expect-equals "hi" datagram.data.to-string

test-multicast-fragments:
  pair := Pair
  policy := UdpReceivePolicy --max-datagram-size=4096
  receiver := pair.b.udp-bind 5353 --policy=policy
  pair.b.udp-join-multicast receiver (ipv4-key GROUP) pair.now pair.b-effects
  sender := bind-multicast pair.a pair.now pair.a-effects
  while pair.step: null
  payload := ByteArray 3001: it & 0xff
  expect (pair.a.udp-send-to sender GROUP 5353 payload pair.now pair.a-effects).is-sent
  while pair.step: null
  expect-equals payload (pair.b.udp-receive receiver).data
  // A TTL of zero confines the packet to local members.
  pair.a.udp-set-multicast sender --ttl=0
  before := pair.a-frames.size
  expect (pair.a.udp-send-to sender GROUP 5353 #[1, 2, 3] pair.now pair.a-effects).is-sent
  while pair.step: null
  expect-equals before pair.a-frames.size
  expect-equals #[1, 2, 3] (pair.a.udp-receive sender).data
  expect-null (pair.b.udp-receive receiver)
