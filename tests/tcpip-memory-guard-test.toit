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
  test-tell-peers-of-released-connections
  test-keep-data-beyond-the-limit
  test-collect-garbage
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
  expect (guard.has 1_000_000 0: unreachable)
  memory := Memory 12 * KB
  memory.install guard
  now := 1_000_000
  expect (guard.has 12 * KB now: unreachable)
  memory.garbage = 10 * KB
  released := 0
  expect (guard.has 22 * KB now: released++)
  expect-equals 1 released
  expect-equals 1 memory.collections
  // Others can only cause a collection once per second.
  expect-not (guard.has 40 * KB (now + 999_999): released++)
  expect-equals 1 memory.collections
  expect-not (guard.has 40 * KB (now + 1_000_000): released++)
  expect-equals 2 memory.collections
  expect-equals 2 released
  // The programs of this device four times per second.
  now += 1_000_000
  expect-not (guard.has 40 * KB (now + 249_999) --local: released++)
  expect-equals 2 memory.collections
  memory.garbage = 20 * KB
  expect (guard.has 40 * KB (now + 250_000) --local: released++)
  expect-equals 3 memory.collections

/** The limit of the heap counts, even if the system has more memory. */
test-process-memory:
  guard := MemoryGuard
  guard.use-process-memory
  expect (guard.has (100 * KB) 0: null)
  heap-limit_ = (system.process-stats)[system.STATS-INDEX-RESERVED-MEMORY] + 1000 * KB
  expect (guard.has (500 * KB) 1_000_000: null)
  // The process can use the memory up to the limit. The reserve isn't needed.
  expect (guard.has (900 * KB + MemoryGuard.RESERVE) 2_000_000: null)
  expect-not (guard.has (1010 * KB + MemoryGuard.RESERVE) 3_000_000: null)
  heap-limit_ = null
  expect (guard.has (1010 * KB + MemoryGuard.RESERVE) 4_000_000: null)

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

/** A peer that doesn't get all of the data must notice it. */
test-tell-peers-of-released-connections:
  pair := Pair
  connections := fill-windows pair 1
  client/TcpConnection := connections[0][0]
  server/TcpConnection := connections[0][1]
  pair.run --until=:: client.flight-bytes_ == 0
  while pair.b.tcp-read server pair.now pair.b-effects: null
  pair.pump
  pair.a.tcp-write client #[1, 2, 3] pair.now pair.a-effects
  pair.a.tcp-close client pair.now pair.a-effects
  while not client.is-closed-and-stuck_:
    // The link loses the data, and the peer has no reason to send anything.
    pair.a-effects.drain: null
    pair.now += 100_000
    pair.a.handle-timeouts pair.now pair.a-effects
  pair.a-effects.drain: null
  (Memory 0).install pair.a.memory
  expect-throw "RESOURCE_EXHAUSTED":
    pair.a.tcp-connect #[10, 0, 0, 2] PORT pair.now pair.a-effects
  expect-equals 0 pair.a.tcp-connection-count
  pair.pump
  expect-equals STATE-CLOSED server.state
  expect-equals "reset" server.close-reason

/**
A peer can have a window that is larger than the current share of the memory.

Its data must arrive even if the memory stays short. Otherwise the connection
  would never continue.
*/
test-keep-data-beyond-the-limit:
  pair := Pair
  listener := pair.b.tcp-listen PORT
  connections := List 16: open pair listener
  client/TcpConnection := connections[0][0]
  expect pair.b.tcp-buffer-limit_ < 1460
  // The peer is a different kind of device. Its buffers don't shrink.
  client.send-queue_.capacity = 5840
  (Memory 9 * KB).install pair.b.memory
  expect-equals 1460 (pair.a.tcp-write client (ByteArray 1460) pair.now pair.a-effects)
  received := 0
  pair.run --until=::
    while chunk := pair.b.tcp-read connections[0][1] pair.now pair.b-effects: received += chunk.size
    received == 1460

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
