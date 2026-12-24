// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show *
import net.tcpip.tcp show *

import .tcpip-tcp-test show Pair

PORT ::= 80
CONNECTIONS ::= 10

// The buffers of three full connections in one direction.
SHARED ::= 3 * 5840

main:
  test-stalled-peers
  test-unread-data
  test-buffers-grow-again
  test-pressure-limit
  test-small-queue-memory
  print "OK"

/** Opens $count connections and returns the clients and the servers. */
open pair/Pair count/int -> List:
  listener := pair.b.tcp-listen PORT
  clients := []
  servers := []
  count.repeat:
    client := pair.a.tcp-connect #[10, 0, 0, 2] PORT pair.now pair.a-effects
    clients.add client
    server/TcpConnection? := null
    pair.run --until=::
      server = pair.b.tcp-accept listener
      server != null
    servers.add server
  pair.pump
  return [clients, servers]

fill pair/Pair client/TcpConnection -> int:
  written := 0
  while true:
    count := pair.a.tcp-write client (ByteArray 1024: it & 0xff) pair.now pair.a-effects
    if count == 0: return written
    written += count

queued connections/List [size] -> int:
  return connections.reduce --initial=0: | sum connection | sum + (size.call connection)

/** The send queues of many connections share the memory of three. */
test-stalled-peers:
  pair := Pair
  connections := open pair CONNECTIONS
  clients := connections[0]
  // The peer doesn't answer.
  clients.do: expect (fill pair it) > 0
  expect (queued clients: it.send-queue_.size) <= SHARED

/** The receive queues share it as well, and no data is lost. */
test-unread-data:
  pair := Pair
  connections := open pair CONNECTIONS
  clients := connections[0]
  servers := connections[1]
  total := 32 * 1024
  written := List CONNECTIONS 0
  received := List CONNECTIONS 0
  write := ::
    CONNECTIONS.repeat: | i/int |
      while written[i] < total:
        data := ByteArray (min 512 (total - written[i])): (written[i] + it) & 0xff
        count := pair.a.tcp-write clients[i] data pair.now pair.a-effects
        if count == 0: break
        written[i] += count
  read := ::
    CONNECTIONS.repeat: | i/int |
      while chunk := pair.b.tcp-read servers[i] pair.now pair.b-effects:
        chunk.size.repeat: expect-equals ((received[i] + it) & 0xff) chunk[it]
        received[i] += chunk.size
  unread := : queued servers: it.unread-bytes
  // The servers don't read for some time.
  stall := :
    end := pair.now + 5_000_000
    while pair.now < end:
      write.call
      pair.pump
      pair.now += 10_000
      pair.a.handle-timeouts pair.now pair.a-effects
      pair.b.handle-timeouts pair.now pair.b-effects
  stall.call
  // The first connections can still use the larger windows that they got when
  // there were fewer connections.
  expect SHARED < unread.call <= 2 * SHARED + 2 * 1460
  // These windows shrink as soon as the servers have read the data.
  4.repeat:
    read.call
    stall.call
    expect 0 < unread.call
  expect unread.call <= SHARED
  pair.run --until=::
    read.call
    write.call
    received.every: it == total

/** Connections get the full buffers back when others close. */
test-buffers-grow-again:
  pair := Pair
  connections := open pair CONNECTIONS
  clients := connections[0]
  client/TcpConnection := clients[0]
  filled := fill pair client
  expect filled < client.policy.send-capacity
  // The writer waits, and is woken by the additional space.
  while pair.a-effects.take-first: null
  (clients.size - 3).repeat:
    pair.a.tcp-abort clients[clients.size - 1 - it] pair.now pair.a-effects
  expect-equals 3 pair.a.tcp-connection-count
  writable := false
  while effect := pair.a-effects.take-first:
    if effect is TcpWritableEffect and (effect as TcpWritableEffect).connection == client: writable = true
  expect writable
  expect-equals client.policy.send-capacity (filled + (fill pair client))

/** The limit for low memory is shared in the same way. */
test-pressure-limit:
  pair := Pair
  clients := (open pair 6)[0]
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects --bytes=2920
  expect-equals 1460 (fill pair clients[0])
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects --bytes=1460
  expect-equals 730 (fill pair clients[1])
  pair.a.set-tcp-buffer-limits pair.now pair.a-effects
  expect-equals 2920 (fill pair clients[2])

/** The memory of a queue with a small capacity depends on the capacity. */
test-small-queue-memory:
  [536, 1095, 1752, 2919].do: | capacity/int |
    pool := ChunkPool_
    queue := ChunkQueue_ capacity pool
    written := 0
    read := 0
    append := : | count/int |
      queue.append (ByteArray count: (written + it) & 0xff) 0 count
      written += count
    largest := 0
    // A full queue whose oldest and newest bytes are in different chunks.
    append.call capacity
    200.repeat:
      count := 1 + it % (min capacity 1460)
      taken := queue.take count --transfer
      taken.size.repeat: expect-equals ((read + it) & 0xff) taken[it]
      read += taken.size
      while queue.free > 0: append.call (min queue.free 100)
      held := 0
      for chunk := queue.head-chunk_; chunk; chunk = chunk.next: held += chunk.bytes.size
      largest = max largest held
    expect largest <= 2 * capacity
    // Only chunks of the full size are kept.
    queue.clear
    while pool.free-count_ > 0: expect-equals ChunkPool_.CHUNK-SIZE pool.take.bytes.size
