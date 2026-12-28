// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.tcp show *
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.tcp as tcp

import .tcpip-tcp-test show Pair connect

main:
  test-writes-stay-whole
  test-large-writes
  test-small-writes
  test-smaller-buffer-while-blocked
  print "OK"

/**
Writes $data until the connection doesn't accept any more.

The array must be fresh for every write, as the connection keeps it.
*/
fill pair/Pair client/TcpConnection data/ByteArray -> int:
  writes := 0
  while true:
    written := pair.a.tcp-write-owned client data.copy pair.now pair.a-effects
    if written == 0: return writes
    expect-equals data.size written
    writes++

payload-sizes pair/Pair -> List:
  result := []
  while effect := pair.a-effects.take-first:
    if effect is TransmitEffect:
      transmit := effect as TransmitEffect
      frame := ethernet.parse (PacketView transmit.frame --to=transmit.length)
      size := (tcp.parse (ipv4.parse frame.payload).payload).payload-size
      if size > 0: result.add size
      pair.b.handle-frame transmit.frame pair.now pair.b-effects
    else:
      pair.events-a.add effect
  return result

is-writable-again pair/Pair -> bool:
  return pair.has-event pair.events-a: it is TcpWritableEffect

/** A write doesn't fill the last gap of the buffer with a part of its data. */
test-writes-stay-whole:
  pair := Pair
  client/TcpConnection := (connect pair)[1]
  client.no-delay = true
  data := ByteArray 1024: it & 0xff
  20.repeat:
    pair.events-a.clear
    writes := fill pair client data
    expect writes > 0
    expect client.send-queue_.size <= client.policy.send-capacity
    (payload-sizes pair).do: expect-equals data.size it
    pair.run --until=::
      while pair.b.tcp-read ((pair.b.tcp-connections_.first) as TcpConnection) pair.now pair.b-effects: null
      is-writable-again pair

/** A write that doesn't fit waits until half of the buffer is free. */
test-large-writes:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  capacity := client.policy.send-capacity
  data := ByteArray 4096: (it * 7) & 0xff
  written := 0
  received := 0
  while received < 40 * data.size:
    if written < 40 * data.size:
      pair.events-a.clear
      written += data.size * (fill pair client data)
      expect client.send-queue_.size <= capacity * 3 / 2
    pair.run --until=::
      while chunk := pair.b.tcp-read server pair.now pair.b-effects:
        chunk.size.repeat: expect-equals data[(received + it) % data.size] chunk[it]
        received += chunk.size
      received == written or (is-writable-again pair)
    // The writer isn't woken for less space than it needs.
    if is-writable-again pair: expect client.send-free-bytes * 2 >= capacity
  pair.run --until=:: client.unacknowledged-bytes == 0
  // Only data that is larger than the whole buffer is split.
  expect-equals capacity
      pair.a.tcp-write-owned client (ByteArray 3 * capacity) pair.now pair.a-effects

/** The memory of many small arrays is bounded, too. */
test-small-writes:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  client.no-delay = true
  capacity := client.policy.send-capacity
  writes := fill pair client #[42]
  expect 50 <= writes <= capacity / 32
  received := 0
  pair.run --until=::
    while chunk := pair.b.tcp-read server pair.now pair.b-effects: received += chunk.size
    received == writes and client.unacknowledged-bytes == 0
  expect-equals capacity client.send-free-bytes

/** A writer that waits for a large space is woken after the buffer has shrunk. */
test-smaller-buffer-while-blocked:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  data := ByteArray 4096
  written := data.size * (fill pair client data)
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects --bytes=1460
  pair.events-a.clear
  received := 0
  pair.run --until=::
    while chunk := pair.b.tcp-read server pair.now pair.b-effects: received += chunk.size
    received == written and (is-writable-again pair)
  expect-equals 1460
      pair.a.tcp-write-owned client data.copy pair.now pair.a-effects
