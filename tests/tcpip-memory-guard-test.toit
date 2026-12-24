// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show *
import net.tcpip.memory-guard show MemoryGuard heap-limit_
import net.tcpip.tcp show *
import system

import .tcpip-tcp-test show Pair

PORT ::= 80
KB ::= 1024

main:
  test-guard
  test-process-memory
  test-refuse-connect
  test-refuse-accept
  test-idle-connections-reserve-memory
  test-few-connections
  test-release-closed-connections
  test-drop-data-beyond-the-limit
  test-drop-out-of-order-data
  test-collect-garbage
  test-udp
  test-pending-frames
  print "OK"

/** Memory whose free part the test sets. */
class Memory:
  free/int := ?
  garbage/int := 0
  samples/int := 0
  collections/int := 0
  constructor .free:

  install guard/MemoryGuard -> none:
    guard.probe = :: | collect/bool |
      samples++
      if collect:
        collections++
        free += garbage
        garbage = 0
      free

test-guard:
  guard := MemoryGuard
  expect (guard.take 1_000_000 0)
  expect (guard.has 1_000_000 0: unreachable)
  memory := Memory 12 * KB
  memory.install guard
  now := 1_000_000
  // The reserve stays free, although the memory is only measured once.
  4.repeat: expect (guard.take KB now)
  expect-not (guard.take KB now)
  expect-equals 1 memory.samples
  // Measured again if there wasn't enough, but not for every packet.
  expect-not (guard.take KB (now + 4_000))
  expect-equals 1 memory.samples
  expect (guard.take KB (now + 5_000))
  expect-equals 2 memory.samples
  // Garbage is only collected from time to time.
  now += 100_000
  memory.garbage = 10 * KB
  released := 0
  expect (guard.has 22 * KB now: released++)
  expect-equals 1 released
  expect-equals 1 memory.collections
  expect-not (guard.has 40 * KB (now + 200_000): released++)
  expect-equals 1 memory.collections
  expect-not (guard.has 40 * KB (now + 250_000): released++)
  expect-equals 2 memory.collections
  expect-equals 2 released

/** The limit of the heap counts, even if the system has more memory. */
test-process-memory:
  guard := MemoryGuard
  guard.use-process-memory
  expect (guard.take (100 * KB) 0)
  heap-limit_ = (system.process-stats)[system.STATS-INDEX-RESERVED-MEMORY] + 1000 * KB
  expect (guard.has (500 * KB) 1_000_000: null)
  // The process can use the memory up to the limit. The reserve isn't needed.
  expect (guard.has (900 * KB + MemoryGuard.OPTIONAL-RESERVE) 2_000_000: null)
  expect-not (guard.has (1010 * KB + MemoryGuard.OPTIONAL-RESERVE) 3_000_000: null)
  heap-limit_ = null
  expect (guard.has (1010 * KB + MemoryGuard.OPTIONAL-RESERVE) 4_000_000: null)

open pair/Pair listener -> List:
  client := pair.a.tcp-connect #[10, 0, 0, 2] PORT pair.now pair.a-effects
  server/TcpConnection? := null
  pair.run --until=::
    server = pair.b.tcp-accept listener
    server != null
  return [client, server]

connect-until-refused pair/Pair listener --limit/int=100 -> List:
  connections := []
  while connections.size < limit:
    exception := catch: connections.add (open pair listener)
    if exception:
      expect-equals "RESOURCE_EXHAUSTED" exception
      break
  return connections

test-refuse-connect:
  pair := Pair
  listener := pair.b.tcp-listen PORT
  (Memory 44 * KB).install pair.a.memory
  connections := connect-until-refused pair listener
  // Nothing of the memory is used, but the connections can still need it.
  expect-equals 8 connections.size
  expect-equals 8 pair.a.tcp-connection-count
  // The others still work, and there is space again when one closes.
  connections.do: | both/List |
    pair.a.tcp-write both[0] #[1, 2, 3] pair.now pair.a-effects
    pair.pump
    expect-equals #[1, 2, 3] (pair.b.tcp-read both[1] pair.now pair.b-effects)
  pair.a.tcp-abort connections[0][0] pair.now pair.a-effects
  open pair listener

test-refuse-accept:
  pair := Pair
  listener := pair.b.tcp-listen PORT
  memory := Memory 44 * KB
  memory.install pair.b.memory
  8.repeat: open pair listener
  client := pair.a.tcp-connect #[10, 0, 0, 2] PORT pair.now pair.a-effects
  pair.pump
  expect-equals STATE-SYN-SENT client.state
  expect-equals 1 (pair.b.drop-count "out-of-memory")
  // The peer tries again. It doesn't notice more than a delay.
  memory.free = 60 * KB
  pair.run --until=:: client.state == STATE-ESTABLISHED

test-idle-connections-reserve-memory:
  pair := Pair
  listener := pair.b.tcp-listen PORT
  memory := Memory 44 * KB
  memory.install pair.b.memory
  servers := (List 8: open pair listener).map: it[1]
  // Data that is already there doesn't need to be reserved.
  clients := pair.a.tcp-connections_.copy
  clients.do: pair.a.tcp-write it (ByteArray 2 * KB) pair.now pair.a-effects
  pair.pump
  memory.free -= pair.b.tcp-connections_.reduce --initial=0: | sum connection | sum + connection.unread-bytes
  pair.now += 100_000
  expect-not (pair.b.has-memory-for-connection_ pair.now pair.b-effects)
  memory.free += 4 * KB
  pair.now += 1_000_000
  expect (pair.b.has-memory-for-connection_ pair.now pair.b-effects)
  expect-equals 8 servers.size

/** Programs with one or two connections can use almost all memory. */
test-few-connections:
  pair := Pair
  listener := pair.b.tcp-listen PORT
  memory := Memory 12 * KB
  memory.install pair.a.memory
  expect-equals 3 (connect-until-refused pair listener).size
  pair = Pair
  listener = pair.b.tcp-listen PORT
  memory.free = 4 * KB
  memory.install pair.a.memory
  expect-equals 1 (connect-until-refused pair listener).size

test-release-closed-connections:
  pair := Pair
  listener := pair.b.tcp-listen PORT
  (Memory 44 * KB).install pair.a.memory
  connections := connect-until-refused pair listener
  expect-equals 8 connections.size
  // The peers don't close their side.
  connections.do: pair.a.tcp-close it[0] pair.now pair.a-effects
  pair.pump
  expect-equals 8 pair.a.tcp-connection-count
  pair.now += 2_000_000
  // They don't count, so that more connections can be opened.
  open pair listener
  expect-equals 9 pair.a.tcp-connection-count
  (Memory 27 * KB).install pair.a.memory
  open pair listener
  pair.now += 2_000_000
  open pair listener
  expect-equals 11 pair.a.tcp-connection-count
  // If the memory is short, they are dropped.
  expect-throw "RESOURCE_EXHAUSTED": open pair listener
  expect-equals 3 pair.a.tcp-connection-count
  pair.pump
  expect-equals STATE-CLOSE-WAIT connections[0][1].state

/** Opens $count connections. The first ones get larger windows than the later ones. */
fill-windows pair/Pair count/int -> List:
  listener := pair.b.tcp-listen PORT
  connections := List count: open pair listener
  connections.do: pair.a.tcp-write it[0] (ByteArray 5840: it & 0xff) pair.now pair.a-effects
  return connections

test-drop-data-beyond-the-limit:
  pair := Pair
  memory := Memory 100 * KB
  connections := fill-windows pair 3
  client/TcpConnection := connections[0][0]
  server/TcpConnection := connections[0][1]
  // The stack gets under pressure while the data is on its way.
  memory.install pair.b.memory
  memory.free = 8 * KB
  pair.b.set-tcp-buffer-limits pair.now pair.b-effects --bytes=1460
  end := pair.now + 5_000_000
  while pair.now < end:
    pair.pump
    pair.now += 10_000
    pair.a.handle-timeouts pair.now pair.a-effects
    pair.b.handle-timeouts pair.now pair.b-effects
  connections.do: expect it[1].unread-bytes <= 1460
  expect-equals STATE-ESTABLISHED client.state
  // Every connection gets all of its data as soon as it reads.
  connections.do: | both/List |
    received := 0
    pair.run --until=::
      while chunk := pair.b.tcp-read both[1] pair.now pair.b-effects:
        chunk.do: expect-equals (received++ & 0xff) it
      received == 5840
  expect-equals STATE-ESTABLISHED server.state

test-drop-out-of-order-data:
  pair := Pair
  connections := fill-windows pair 1
  memory := Memory 8 * KB
  memory.install pair.b.memory
  pair.drop-every = 3
  received := 0
  pair.run --until=::
    expect connections[0][1].out-of-order_.is-empty
    while chunk := pair.b.tcp-read connections[0][1] pair.now pair.b-effects:
      chunk.do: expect-equals (received++ & 0xff) it
    received == 5840

/** Garbage can keep the driver from receiving the acknowledgments. */
test-collect-garbage:
  pair := Pair
  connections := fill-windows pair 1
  pair.run --until=:: connections[0][0].flight-bytes_ == 0
  memory := Memory 0
  memory.garbage = 20 * KB
  memory.install pair.a.memory
  connections[0][0].retransmit-deadline-us_ = null
  pair.b.tcp-read connections[0][1] pair.now pair.b-effects
  pair.pump
  pair.a.tcp-write connections[0][0] #[1] pair.now pair.a-effects
  pair.a-effects.drain: null  // The segment is lost.
  expect-equals 0 memory.collections
  pair.now += 5_000_000
  pair.a.handle-timeouts pair.now pair.a-effects
  expect-equals 1 memory.collections

/** One datagram is always kept. */
test-udp:
  pair := Pair
  memory := Memory 8 * KB
  memory.install pair.b.memory
  receiver := pair.b.udp-bind 7
  sender := pair.a.udp-bind 9
  send := : | data/ByteArray |
    pair.a.udp-send-to sender #[10, 0, 0, 2] 7 data pair.now pair.a-effects
    pair.pump
  send.call #[1]
  send.call #[2]
  expect-equals 1 receiver.queued-datagrams
  expect-equals #[1] (pair.b.udp-receive receiver).data
  send.call #[3]
  expect-equals #[3] (pair.b.udp-receive receiver).data
  // Fragments aren't kept.
  send.call (ByteArray 4000)
  expect-equals 0 pair.b.ipv4-reassembly-bytes
  memory.free = 100 * KB
  pair.now += 100_000
  send.call #[4]
  send.call #[5]
  expect-equals 2 receiver.queued-datagrams
  send.call (ByteArray 1400)
  expect-equals 3 receiver.queued-datagrams

/** Frames that wait for the address of a neighbor. */
test-pending-frames:
  pair := Pair
  memory := Memory 8 * KB
  memory.install pair.a.memory
  sender := pair.a.udp-bind 9
  expect-not (pair.a.udp-send-to sender #[10, 0, 0, 7] 7 #[1] pair.now pair.a-effects).is-rejected
  expect (pair.a.udp-send-to sender #[10, 0, 0, 7] 7 #[1] pair.now pair.a-effects).is-rejected
  expect-not (pair.a.udp-send-to sender #[10, 0, 0, 8] 7 #[1] pair.now pair.a-effects).is-rejected
