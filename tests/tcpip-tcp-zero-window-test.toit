// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.checksum show *
import net.tcpip.packet show PacketView
import net.tcpip.effects show TransmitEffect
import net.tcpip.tcp show *
import net.tcpip.tcp-serial as serial
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.tcp as tcp

import .tcpip-tcp-test show Pair connect

main:
  test-both-windows-closed
  test-abort-with-closed-window
  test-acknowledgment-after-lost-window
  test-acknowledgment-after-probe
  print "OK"

/** Both sides write without reading, until both windows are closed. */
fill pair/Pair client/TcpConnection server/TcpConnection --minutes/int -> none:
  data := ByteArray 5840: it & 0xff
  end := pair.now + minutes * 60_000_000
  2.repeat:
    pair.a.tcp-write client data pair.now pair.a-effects
    pair.b.tcp-write server data pair.now pair.b-effects
    while pair.now < end - 30_000_000 * (1 - it): advance pair

advance pair/Pair -> none:
  frames := 0
  while pair.step:
    frames++
    expect frames < 1000
  next := pair.earliest pair.a.next-deadline pair.b.next-deadline
  limit := pair.now + 1_000_000
  pair.now = next ? (max pair.now (min next limit)) : limit
  pair.a.handle-timeouts pair.now pair.a-effects
  pair.b.handle-timeouts pair.now pair.b-effects

test-both-windows-closed:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  fill pair client server --minutes=60
  expect-equals STATE-ESTABLISHED client.state
  expect-equals STATE-ESTABLISHED server.state
  to-client := 0
  to-server := 0
  pair.run --until=::
    while data := pair.a.tcp-read client pair.now pair.a-effects: to-client += data.size
    while data := pair.b.tcp-read server pair.now pair.b-effects: to-server += data.size
    to-client == 2 * 5840 and to-server == 2 * 5840

/** The peer learns about the abort, even if the segment is behind its window. */
test-abort-with-closed-window:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  fill pair client server --minutes=2
  pair.a.tcp-abort client pair.now pair.a-effects
  pair.pump
  expect-equals STATE-CLOSED server.state

/** The peer has filled the window, but we don't have the data yet. */
test-acknowledgment-after-lost-window:
  pair := Pair --tcp-policy=(TcpPolicy --receive-capacity=1460)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.b.tcp-write server (ByteArray 1460) pair.now pair.b-effects
  while pair.b-effects.take-first: null  // Lost.
  pair.a.tcp-write client "hello" pair.now pair.a-effects
  pair.pump
  pair.now += 40_000  // Delayed ACK.
  pair.b.handle-timeouts pair.now pair.b-effects
  pair.pump
  expect-equals 0 client.unacknowledged-bytes

/** Some peers keep the sequence number of a window probe for the segments that follow. */
test-acknowledgment-after-probe:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.b.tcp-write server (ByteArray 5840) pair.now pair.b-effects
  pair.run --until=:: client.unread-bytes == 5840
  pair.pump
  pair.a.tcp-write client "hello" pair.now pair.a-effects
  expect-equals 5 client.unacknowledged-bytes
  while pair.a-effects.take-first: null
  segment := tcp.build #[10, 0, 0, 2] #[10, 0, 0, 1] server.local-port server.remote-port
      serial.add client.receive-next_ 1
      client.send-next_
      tcp.FLAG-ACK
      1000
      PacketView #[]
  packet := ipv4.build #[10, 0, 0, 2] #[10, 0, 0, 1] tcp.PROTOCOL-NUMBER (PacketView segment) --identification=0
  frame := ethernet.build pair.a.hardware-address pair.b.hardware-address ethernet.ETHERTYPE-IPV4 (PacketView packet)
  pair.a.handle-frame frame pair.now pair.a-effects
  expect-equals 0 client.unacknowledged-bytes
  expect-equals 1000 client.send-window_
