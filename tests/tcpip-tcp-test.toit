// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.stack show Stack
import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.tcp show *
import net.tcpip.tcp-listener show TcpListener TcpListenerPolicy
import net.tcpip.tcp-serial as serial
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.tcp as tcp

import .tcpip-conformance-support show ConformanceStack

/** Two stacks joined by a lossy in-memory link with a virtual clock. */
class Pair:
  a/Stack
  b/Stack
  a-effects/Effects := Effects
  b-effects/Effects := Effects
  now/int := 1_000_000
  /** Drops every n-th frame when non-zero. */
  drop-every/int := 0
  frame-counter_/int := 0
  events-a/List := []
  events-b/List := []
  frames-a-to-b/int := 0
  frames-b-to-a/int := 0

  constructor --tcp-policy/TcpPolicy=TcpPolicy --client-isn/int?=null:
    a-address := Ipv4Configuration #[10, 0, 0, 1] 24
    a-hardware := #[2, 0, 0, 0, 0, 1]
    a = client-isn
        ? ConformanceStack a-hardware --ipv4=a-address --mtu=1500 --tcp-policy=tcp-policy --isn=client-isn --step=0
        : Stack a-hardware --ipv4=a-address --tcp-policy=tcp-policy
    b = Stack #[2, 0, 0, 0, 0, 2] --ipv4=(Ipv4Configuration #[10, 0, 0, 2] 24) --tcp-policy=tcp-policy
    a.set-link-up true now a-effects
    b.set-link-up true now b-effects

  drop_ -> bool:
    if drop-every == 0: return false
    frame-counter_++
    return frame-counter_ % drop-every == 0

  /** Delivers pending frames once. Returns whether anything moved. */
  step -> bool:
    moved := false
    while effect := a-effects.take-first:
      if effect is TransmitEffect:
        moved = true
        frames-a-to-b++
        if not drop_: b.handle-frame effect.frame now b-effects
      else: events-a.add effect
    while effect := b-effects.take-first:
      if effect is TransmitEffect:
        moved = true
        frames-b-to-a++
        if not drop_: a.handle-frame effect.frame now a-effects
      else: events-b.add effect
    return moved

  /** Pumps frames; when idle, advances the clock to the next deadline. */
  run --until/Lambda --max-us/int=600_000_000 -> none:
    limit := now + max-us
    while not until.call:
      while step: null
      if until.call: return
      // The condition may have issued commands; deliver their frames before
      // advancing the clock.
      if step: continue
      next := earliest a.next-deadline b.next-deadline
      if not next or next > limit: throw "STALLED at $now (next=$next)"
      if next > now: now = next
      a.handle-timeouts now a-effects
      b.handle-timeouts now b-effects

  /** Pumps frames without advancing the clock. */
  pump -> none:
    while step: null

  earliest x/int? y/int? -> int?:
    if not x: return y
    if not y: return x
    return min x y

  has-event events/List [predicate] -> bool:
    return events.any: predicate.call it

  take-events events/List [predicate] -> List:
    return events.filter: predicate.call it

connect pair/Pair -> List:
  listener := pair.b.tcp-listen 80
  client := pair.a.tcp-connect #[10, 0, 0, 2] 80 pair.now pair.a-effects
  expect-equals STATE-SYN-SENT client.state
  pair.run --until=::
    (pair.has-event pair.events-a: it is TcpConnectedEffect) and
        (pair.has-event pair.events-b: it is TcpAcceptableEffect)
  expect-equals STATE-ESTABLISHED client.state
  server := pair.b.tcp-accept listener
  expect-not-null server
  expect-equals STATE-ESTABLISHED server.state
  expect-null (pair.b.tcp-accept listener)
  return [listener, client, server]

main:
  test-handshake-and-echo
  test-simultaneous-open
  test-bulk-transfer 0
  test-bulk-transfer 7
  test-bulk-transfer 3
  test-cumulative-partial-ack-across-wrap
  test-ack-bounds-with-unsent-data
  test-close-sequence
  test-refused
  test-syn-timeout
  test-reset-on-data-after-close
  test-listener-backlog
  test-keepalive
  test-persist
  test-tcp-buffer-limits
  test-pressure-with-reordering
  test-pressure-during-handshake
  test-connect-with-tcp-buffer-limits
  test-read-ownership
  test-transfer-reads
  test-queue-tail
  test-close-with-unsent-data 0
  test-close-with-unsent-data 5
  test-link-loss
  test-address-change
  print "OK"

test-handshake-and-echo:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  expect-equals 5 (pair.a.tcp-write client "hello".to-byte-array pair.now pair.a-effects)
  pair.run --until=:: server.is-readable
  expect (pair.has-event pair.events-b: it is TcpReadableEffect)
  expect-equals "hello" (pair.b.tcp-read server pair.now pair.b-effects).to-string
  expect-null (pair.b.tcp-read server pair.now pair.b-effects)
  pair.b.tcp-write server "world".to-byte-array pair.now pair.b-effects
  pair.run --until=:: client.is-readable
  expect-equals "world" (pair.a.tcp-read client pair.now pair.a-effects).to-string
  // Delayed ACKs are eventually sent: no unacknowledged data remains.
  pair.run --until=:: client.unacknowledged-bytes == 0 and server.unacknowledged-bytes == 0
  expect-not-null client.smoothed-rtt-us

test-bulk-transfer drop-every/int:
  pair := Pair
  pair.drop-every = drop-every
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  total := 100_000
  payload := ByteArray total: (it * 7 + it / 253) & 0xff
  received := ByteArray total
  sent := 0
  got := 0
  pair.run --max-us=3_600_000_000 --until=::
    if sent < total:
      sent += pair.a.tcp-write client payload pair.now pair.a-effects --from=sent
    while data := pair.b.tcp-read server pair.now pair.b-effects:
      if data.size == 0: break
      received.replace got data
      got += data.size
    got == total
  expect-equals payload received
  // The stream is intact even with drops; retransmissions happened when lossy.
  if drop-every != 0: expect (pair.frames-a-to-b > total / 1460 + 10)
  pair.run --until=:: client.unacknowledged-bytes == 0
  // Both directions at once.
  back := ByteArray 20_000: it & 0xff
  echoed := ByteArray 20_000
  sent = 0
  got = 0
  pair.run --max-us=3_600_000_000 --until=::
    if sent < back.size:
      sent += pair.b.tcp-write server back pair.now pair.b-effects --from=sent
    while data := pair.a.tcp-read client pair.now pair.a-effects:
      if data.size == 0: break
      echoed.replace got data
      got += data.size
    got == back.size
  expect-equals back echoed

/** An ACK across sequence rollover retires one flight and trims the next. */
test-cumulative-partial-ack-across-wrap:
  client-isn := 0xffff_fc00
  pair := Pair --client-isn=client-isn
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  mss := client.send-mss
  payload := ByteArray (3 * mss): (it * 7 + it / 253) & 0xff
  initial-free := client.send-free-bytes
  expect-equals payload.size (pair.a.tcp-write client payload pair.now pair.a-effects)
  expect-equals 3 pair.a-effects.size
  pair.a-effects.drain: null
  expect-equals payload.size client.unacknowledged-bytes

  acknowledged := mss + 101
  next-sequence := serial.add client-isn (1 + acknowledged)
  pair.now += 30_000
  deliver-ack pair client server next-sequence
  expect-equals (payload.size - acknowledged) client.unacknowledged-bytes
  expect-equals (initial-free - payload.size + acknowledged) client.send-free-bytes
  expect pair.a-effects.is-empty

  pair.now = client.next-deadline
  pair.a.handle-timeouts pair.now pair.a-effects
  retry/TransmitEffect := pair.a-effects.take-first
  retry-frame := ethernet.parse (PacketView retry.frame --to=retry.length)
  segment := tcp.parse (ipv4.parse retry-frame.payload).payload
  expect-equals next-sequence segment.sequence-number
  expect-equals payload[acknowledged..2 * mss] segment.payload.copy
  expect pair.a-effects.is-empty

/** Accepts an ACK at SND.NXT after rollover and rejects one beyond it. */
test-ack-bounds-with-unsent-data:
  client-isn := 0xffff_fc00
  pair := Pair --client-isn=client-isn --tcp-policy=(TcpPolicy --initial-segments=1)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  mss := client.send-mss
  payload := ByteArray (2 * mss)
  expect-equals payload.size (pair.a.tcp-write client payload pair.now pair.a-effects)
  expect-equals mss client.unacknowledged-bytes
  pair.a-effects.drain: null
  free := client.send-free-bytes
  next-sequence := serial.add client-isn (1 + mss)

  // The byte at SND.NXT is queued for sending. A segment that ACKs it is discarded.
  deliver-ack pair client server (serial.add next-sequence 1) --payload=#[42]
  expect-equals 0 client.unread-bytes
  expect-equals mss client.unacknowledged-bytes
  expect-equals free client.send-free-bytes
  expect (pair.a-effects.take-first is TransmitEffect)
  expect pair.a-effects.is-empty

  // A stale ACK leaves the send queue alone.
  deliver-ack pair client server client-isn
  expect-equals mss client.unacknowledged-bytes
  expect-equals free client.send-free-bytes
  expect pair.a-effects.is-empty

  deliver-ack pair client server next-sequence
  expect-equals (free + mss) client.send-free-bytes
  expect-equals mss client.unacknowledged-bytes
  expect (pair.a-effects.take-first is TransmitEffect)
  expect pair.a-effects.is-empty

  // Closing and reopening the window with the same ACK must not count
  // toward fast retransmit, even with another segment outstanding.
  deliver-ack pair client server next-sequence --window=0
  expect-equals 0 client.statistics["send-window"]
  expect-not-null client.persist-deadline-us_
  deliver-ack pair client server next-sequence
  expect-equals server.policy.receive-capacity client.statistics["send-window"]
  expect-null client.persist-deadline-us_
  expect-equals 0 client.statistics["duplicate-acks"]
  deliver-ack pair client server next-sequence
  expect-equals 1 client.statistics["duplicate-acks"]
  expect-equals (free + mss) client.send-free-bytes
  expect pair.a-effects.is-empty

deliver-ack pair/Pair client/TcpConnection server/TcpConnection acknowledgment/int
    --payload/ByteArray=#[] --window/int=server.policy.receive-capacity -> none:
  ack := tcp.build server.local-address client.local-address server.local-port client.local-port
      client.receive-next_
      acknowledgment
      tcp.FLAG-ACK
      window
      (PacketView payload)
  packet := ipv4.build server.local-address client.local-address tcp.PROTOCOL-NUMBER (PacketView ack) --identification=0
  frame := ethernet.build pair.a.hardware-address pair.b.hardware-address ethernet.ETHERTYPE-IPV4 (PacketView packet)
  pair.a.handle-frame frame pair.now pair.a-effects

/**
Closing a no-delay connection while data is still unsent must deliver the
  data, then the FIN, without corrupting the send accounting (regression:
  the FIN's sequence byte was counted as unsent buffer space).
*/
test-close-with-unsent-data drop-every/int:
  pair := Pair --tcp-policy=(TcpPolicy --send-capacity=5840 --receive-capacity=5840)
  pair.drop-every = drop-every
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.a.tcp-set-no-delay client true pair.now pair.a-effects
  payload := ByteArray 5000: it & 0xff
  written := pair.a.tcp-write client payload pair.now pair.a-effects
  expect-equals payload.size written
  pair.a.tcp-close client pair.now pair.a-effects
  received := ByteArray payload.size
  got := 0
  pair.run --until=::
    while data := pair.b.tcp-read server pair.now pair.b-effects:
      if data.size == 0: break
      received.replace got data
      got += data.size
    got == payload.size and (pair.has-event pair.events-b: it is TcpEofEffect)
  expect-equals payload received
  pair.b.tcp-close server pair.now pair.b-effects
  pair.run --until=:: server.state == STATE-CLOSED and client.state == STATE-CLOSED
  expect-equals 1 pair.a.time-wait-count
  expect-equals 0 client.unacknowledged-bytes
  expect (client.statistics["bytes-sent"] >= payload.size)

/** A short link loss is transparent; a long one aborts connections. */
test-link-loss:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.a.set-link-up false pair.now pair.a-effects
  pair.now += 5_000_000
  pair.a.handle-timeouts pair.now pair.a-effects
  pair.a.set-link-up true pair.now pair.a-effects
  pair.a.tcp-write client "still here".to-byte-array pair.now pair.a-effects
  pair.run --until=:: server.unread-bytes == 10
  expect-equals STATE-ESTABLISHED client.state
  pair.a.set-link-up false pair.now pair.a-effects
  pair.run --max-us=60_000_000 --until=:: client.state == STATE-CLOSED
  expect-equals "network-down" client.close-reason
  expect-equals 0 pair.a.tcp-connection-count

/** A new address aborts connections bound to the old one. */
test-address-change:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  pair.a.set-ipv4-configuration (Ipv4Configuration #[10, 0, 0, 7] 24) pair.now pair.a-effects
  expect-equals STATE-CLOSED client.state
  expect-equals "address-changed" client.close-reason
  pair.pump
  expect (pair.has-event pair.events-a: it is TcpClosedEffect)
  // The same address again (a DHCP renewal) keeps connections.
  pair = Pair
  parts = connect pair
  client = parts[1]
  pair.a.set-ipv4-configuration (Ipv4Configuration #[10, 0, 0, 1] 24 --dns-servers=[#[1, 1, 1, 1]]) pair.now pair.a-effects
  expect-equals STATE-ESTABLISHED client.state

test-close-sequence:
  pair := Pair
  parts := connect pair
  listener/TcpListener := parts[0]
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.a.tcp-write client "bye".to-byte-array pair.now pair.a-effects
  pair.a.tcp-close-write client pair.now pair.a-effects
  pair.run --until=:: pair.has-event pair.events-b: it is TcpEofEffect
  expect-equals "bye" (pair.b.tcp-read server pair.now pair.b-effects).to-string
  expect-equals 0 (pair.b.tcp-read server pair.now pair.b-effects).size
  expect-equals STATE-CLOSE-WAIT server.state
  pair.run --until=:: client.state == STATE-FIN-WAIT-2
  pair.b.tcp-write server "ok".to-byte-array pair.now pair.b-effects
  pair.b.tcp-close server pair.now pair.b-effects
  pair.run --until=:: (pair.has-event pair.events-a: it is TcpEofEffect) and server.state == STATE-CLOSED
  expect-equals "ok" (pair.a.tcp-read client pair.now pair.a-effects).to-string
  expect-equals 0 (pair.a.tcp-read client pair.now pair.a-effects).size
  expect-equals STATE-CLOSED client.state
  expect (pair.has-event pair.events-a: it is TcpClosedEffect)
  expect-equals 0 pair.a.tcp-connection-count
  expect-equals 1 pair.a.time-wait-count
  expect-equals 0 pair.b.tcp-connection-count
  pair.run --until=:: pair.a.time-wait-count == 0
  expect (pair.now >= 1_000_000 + 60_000_000)
  pair.b.tcp-close-listener listener pair.now pair.b-effects
  pair.pump
  expect (pair.has-event pair.events-b: it is TcpListenerClosedEffect)

test-refused:
  pair := Pair
  client := pair.a.tcp-connect #[10, 0, 0, 2] 81 pair.now pair.a-effects
  pair.run --until=:: client.state == STATE-CLOSED
  expect-equals "connection-refused" client.close-reason
  closed := pair.take-events pair.events-a: it is TcpClosedEffect
  expect-equals 1 closed.size
  expect-equals 0 pair.a.tcp-connection-count

test-syn-timeout:
  pair := Pair
  pair.b.set-link-up false pair.now pair.b-effects
  client := pair.a.tcp-connect #[10, 0, 0, 2] 81 pair.now pair.a-effects
  pair.run --until=:: client.state == STATE-CLOSED
  expect-equals "timeout" client.close-reason
  // ARP never resolved; frames were dropped and SYNs retried.
  expect (pair.now - 1_000_000 > 30_000_000)

test-reset-on-data-after-close:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.b.tcp-close server pair.now pair.b-effects
  pair.run --until=:: client.state == STATE-CLOSE-WAIT
  pair.a.tcp-write client "late".to-byte-array pair.now pair.a-effects
  pair.run --until=:: client.state == STATE-CLOSED
  expect-equals "reset" client.close-reason
  expect-equals 0 pair.b.tcp-connection-count

test-listener-backlog:
  pair := Pair
  listener := pair.b.tcp-listen 80 --policy=(TcpListenerPolicy --backlog=2)
  clients := []
  3.repeat:
    clients.add (pair.a.tcp-connect #[10, 0, 0, 2] 80 pair.now pair.a-effects)
  pair.run --until=:: (clients[0] as TcpConnection).state == STATE-ESTABLISHED and (clients[1] as TcpConnection).state == STATE-ESTABLISHED
  pair.pump
  expect-equals 2 listener.pending-count
  expect-not-null (pair.b.tcp-accept listener)
  expect-not-null (pair.b.tcp-accept listener)
  expect-null (pair.b.tcp-accept listener)

test-keepalive:
  policy := TcpPolicy --keepalive-idle-us=10_000_000 --keepalive-interval-us=2_000_000 --keepalive-probes=3
  pair := Pair --tcp-policy=policy
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.a.tcp-set-keepalive client true pair.now pair.a-effects
  pair.run --until=:: client.unacknowledged-bytes == 0 and server.unacknowledged-bytes == 0
  before := pair.frames-a-to-b
  // An idle connection is probed after the idle time and stays up while the
  // peer answers.
  pair.run --until=:: pair.frames-a-to-b >= before + 3
  expect (pair.now >= 1_000_000 + 10_000_000)
  expect-equals STATE-ESTABLISHED client.state
  // A silent peer is detected after the configured probes.
  pair.b.set-link-up false pair.now pair.b-effects
  pair.run --until=:: client.state == STATE-CLOSED
  expect-equals "timeout" client.close-reason

/** A slow reader can hold its window shut beyond the ordinary retry limit. */
test-persist:
  policy := TcpPolicy --receive-capacity=4 --maximum-retransmissions=2
      --persist-maximum-us=1_000_000
      --delayed-ack-us=0
  pair := Pair --tcp-policy=policy
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  expect-equals 8 (pair.a.tcp-write client #[1, 2, 3, 4, 5, 6, 7, 8] pair.now pair.a-effects)
  pair.pump
  expect-equals 4 server.unread-bytes
  expect-equals 0 client.unacknowledged-bytes
  before := pair.frames-a-to-b
  pair.run --until=:: pair.frames-a-to-b >= before + 12 or not client.is-open
  expect-equals STATE-ESTABLISHED client.state
  expect-equals 0 client.statistics["timeouts"]
  expect-equals 1 client.unacknowledged-bytes
  expect-equals #[1, 2, 3, 4] (pair.b.tcp-read server pair.now pair.b-effects)
  // The window update does not ACK the probe. The missing byte must be
  // retransmitted before the remainder without waiting for another timer.
  pair.pump
  expect-equals #[5, 6, 7, 8] (pair.b.tcp-read server pair.now pair.b-effects)
  expect-equals 0 client.unacknowledged-bytes
  expect-null client.next-deadline

/** Tightening the limits keeps in-flight and queued bytes intact. */
test-tcp-buffer-limits:
  pair := Pair --tcp-policy=(TcpPolicy --delayed-ack-us=0)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  mss := client.send-mss
  capacity := 4 * mss
  payload := ByteArray (7 * mss): (it * 7 + it / 253) & 0xff

  expect-equals mss (pair.a.tcp-write client payload pair.now pair.a-effects --to=mss)
  pair.pump
  expect-equals mss server.unread-bytes
  expect-equals capacity (pair.a.tcp-write client payload pair.now pair.a-effects --from=mss --to=(5 * mss))
  expect-equals (3 * mss) client.unacknowledged-bytes

  pair.a.set-tcp-buffer-limits pair.now pair.a-effects --bytes=mss --cached-chunks=0
  pair.b.set-tcp-buffer-limits pair.now pair.b-effects --bytes=mss --cached-chunks=0
  expect-equals 0 client.send-free-bytes
  expect-equals 0 (pair.a.tcp-write client payload pair.now pair.a-effects --from=(5 * mss))
  pair.pump
  // The receiver still accepts the whole previously advertised window.
  expect-equals capacity server.unread-bytes
  expect-equals 0 client.unacknowledged-bytes
  expect-equals 0 client.send-free-bytes
  expect-equals 0 pair.a.chunk-pool_.free-count_
  expect (not (pair.has-event pair.events-a: it is TcpWritableEffect))

  4.repeat: | index |
    expect-equals payload[index * mss..(index + 1) * mss] (pair.b.tcp-read server pair.now pair.b-effects)
  expect-equals mss server.receive-queue_.capacity
  pair.pump
  expect-equals mss server.unread-bytes
  expect-equals mss client.send-free-bytes
  expect (pair.has-event pair.events-a: it is TcpWritableEffect)

  // Keep the receiver's window closed until restoring its capacity.
  expect-equals mss (pair.a.tcp-write client payload pair.now pair.a-effects --from=(5 * mss))
  expect-equals 0 (pair.a.tcp-write client payload pair.now pair.a-effects --from=(6 * mss))
  expect-equals 0 client.unacknowledged-bytes
  pair.events-a.clear
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects
  pair.pump
  expect-equals (capacity - mss) client.send-free-bytes
  expect (pair.has-event pair.events-a: it is TcpWritableEffect)
  expect-equals mss server.unread-bytes

  pair.b.set-tcp-buffer-limits pair.now pair.b-effects
  pair.pump
  expect-equals capacity server.receive-queue_.capacity
  expect-equals (2 * mss) server.unread-bytes
  expect-equals capacity client.send-free-bytes
  expect-equals mss (pair.a.tcp-write client payload pair.now pair.a-effects --from=(6 * mss))
  pair.pump
  3.repeat: | index |
    from := (index + 4) * mss
    expect-equals payload[from..from + mss] (pair.b.tcp-read server pair.now pair.b-effects)
  expect-null (pair.b.tcp-read server pair.now pair.b-effects)
  expect-equals 0 client.statistics["retransmits"]

/** Outstanding credit remains valid across sequence wrap and reordering. */
test-pressure-with-reordering:
  pair := Pair --client-isn=0xffff_f800 --tcp-policy=(TcpPolicy --receive-capacity=4380)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  mss := client.send-mss
  payload := ByteArray (3 * mss): (it / mss) + 1
  expect-equals payload.size (pair.a.tcp-write client payload pair.now pair.a-effects)
  first/TransmitEffect := pair.a-effects.take-first
  pair.b.set-tcp-buffer-limits pair.now pair.b-effects --bytes=mss --cached-chunks=0
  // Receive the later segments before filling the hole at the left edge.
  2.repeat:
    later/TransmitEffect := pair.a-effects.take-first
    pair.b.handle-frame later.frame pair.now pair.b-effects
    expect-equals payload.size server.receive-window_
  pair.b.handle-frame first.frame pair.now pair.b-effects
  expect-equals payload.size server.unread-bytes
  expect-equals 0 server.receive-window_
  expect-equals payload (pair.b.tcp-read server pair.now pair.b-effects --max-size=payload.size)
  expect-equals mss server.receive-window_

test-pressure-during-handshake:
  pair := Pair --tcp-policy=(TcpPolicy --receive-capacity=3000 --send-capacity=2000)
  listener := pair.b.tcp-listen 80
  client := pair.a.tcp-connect #[10, 0, 0, 2] 80 pair.now pair.a-effects
  while listener.half-open-count == 0: expect pair.step
  pair.b.set-tcp-buffer-limits pair.now pair.b-effects --bytes=1460
  pair.pump
  server := pair.b.tcp-accept listener
  expect-not-null server
  expect-equals 3000 client.statistics["send-window"]
  expect-equals 3000 server.receive-window_
  expect-equals 1460 server.send-free-bytes
  expect-throw "INVALID_ARGUMENT":
    pair.b.set-tcp-buffer-limits pair.now pair.b-effects --bytes=0
  expect-throw "INVALID_ARGUMENT":
    pair.b.set-tcp-buffer-limits pair.now pair.b-effects --cached-chunks=-1
  expect-equals 1460 server.send-free-bytes
  pair.b.set-tcp-buffer-limits pair.now pair.b-effects
  expect-equals 2000 server.send-free-bytes
  expect-equals 3000 server.receive-window_

test-connect-with-tcp-buffer-limits:
  pair := Pair --tcp-policy=(TcpPolicy --delayed-ack-us=0)
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects --bytes=2920 --cached-chunks=1
  pair.b.set-tcp-buffer-limits pair.now pair.b-effects --bytes=1460 --cached-chunks=0
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  expect-equals 2920 client.send-free-bytes
  expect-equals 1460 server.send-free-bytes
  expect-equals 1460 client.statistics["send-window"]
  expect-equals 2920 server.statistics["send-window"]

  payload := ByteArray 2920: (it * 7 + it / 253) & 0xff
  expect-equals payload.size (pair.a.tcp-write client payload pair.now pair.a-effects)
  pair.pump
  expect-equals payload[..1460] (pair.b.tcp-read server pair.now pair.b-effects)
  pair.pump
  expect-equals payload[1460..] (pair.b.tcp-read server pair.now pair.b-effects)
  expect-equals 1 pair.a.chunk-pool_.free-count_
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects --bytes=1460 --cached-chunks=0
  expect-equals 0 pair.a.chunk-pool_.free-count_

/** A segment handed to the application must never reenter the chunk pool. */
test-read-ownership:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  bytes := ByteArray 1460: it & 0xff
  pair.a.tcp-write client bytes pair.now pair.a-effects
  pair.pump
  first := pair.b.tcp-read server pair.now pair.b-effects
  expect-equals bytes first
  pair.a.tcp-write client (ByteArray 1460) pair.now pair.a-effects
  pair.pump
  second := pair.b.tcp-read server pair.now pair.b-effects
  expect-equals (ByteArray 1460) second
  expect-equals bytes first

/** RPC replies can outlive the receive chunks that supplied them. */
test-transfer-reads:
  pair := Pair --tcp-policy=(TcpPolicy --transfer-reads)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  mss := client.send-mss
  payload := ByteArray (2 * mss): (it * 7 + it / 253) & 0xff
  pair.a.tcp-write client payload pair.now pair.a-effects
  pair.pump
  first := pair.b.tcp-read server pair.now pair.b-effects
  expect-equals 1 pair.b.chunk-pool_.free-count_
  second := pair.b.tcp-read server pair.now pair.b-effects --max-size=128
  third := pair.b.tcp-read server pair.now pair.b-effects
  expect-equals 2 pair.b.chunk-pool_.free-count_
  pair.pump
  pair.a.tcp-write client (ByteArray payload.size) pair.now pair.a-effects
  pair.pump
  expect-equals 0 pair.b.chunk-pool_.free-count_
  expect-equals payload[..mss] first
  expect-equals payload[mss..mss + 128] second
  expect-equals payload[mss + 128..] third
  expect-equals (ByteArray payload.size) (pair.b.tcp-read server pair.now pair.b-effects --max-size=payload.size)

/** Covers new sends and retransmissions after a partial acknowledgment. */
test-queue-tail:
  queue := ChunkQueue_ 4096 ChunkPool_
  queue.append-owned #[0, 1, 2, 3]
  queue.append-owned #[4, 5, 6, 7, 8]
  queue.consume 2
  target := ByteArray 6
  queue.copy-to target 1 3 4
  expect-equals #[0, 5, 6, 7, 8, 0] target
  queue.copy-to target 0 0 6
  expect-equals #[2, 3, 4, 5, 6, 7] target
  queue.consume 3
  queue.copy-to target 0 0 4
  expect-equals #[5, 6, 7, 8, 6, 7] target

test-simultaneous-open:
  pair := Pair
  // Resolve both neighbors so both SYNs are in flight before either arrives.
  receiver := pair.b.udp-bind 8
  sender := pair.a.udp-bind 9
  pair.a.udp-send-to sender #[10, 0, 0, 2] 8 #[0] pair.now pair.a-effects
  pair.pump
  pair.a.udp-close sender pair.now pair.a-effects
  pair.b.udp-close receiver pair.now pair.b-effects
  first := pair.a.tcp-connect #[10, 0, 0, 2] 42 pair.now pair.a-effects --local-port=41
  second := pair.b.tcp-connect #[10, 0, 0, 1] 41 pair.now pair.b-effects --local-port=42
  pair.pump
  expect-equals STATE-ESTABLISHED first.state
  expect-equals STATE-ESTABLISHED second.state
  expect-null first.next-deadline
  expect-null second.next-deadline
  pair.a.tcp-write first #[1, 2, 3] pair.now pair.a-effects
  pair.pump
  expect-equals #[1, 2, 3] (pair.b.tcp-read second pair.now pair.b-effects)
