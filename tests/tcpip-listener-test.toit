// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show TransmitEffect
import net.tcpip.tcp show TcpConnection STATE-ESTABLISHED STATE-SYN-SENT
import net.tcpip.tcp-listener show TcpListener TcpListenerPolicy
import net.tcpip.tcp-syn-cookie show EPOCH-US

import .tcpip-tcp-test show Pair

PORT ::= 8080
SERVER-ADDRESS ::= #[10, 0, 0, 2]

/** An active open whose final ACK is waiting for delivery. */
class PendingOpen:
  client/TcpConnection
  pair_/Pair
  ack_/ByteArray

  constructor .pair_:
    client = pair_.a.tcp-connect SERVER-ADDRESS PORT pair_.now pair_.a-effects
    while client.state == STATE-SYN-SENT and pair_.step: null
    expect-equals STATE-ESTABLISHED client.state
    held/ByteArray? := null
    pair_.a-effects.drain: | effect |
      if effect is TransmitEffect:
        expect-null held
        held = effect.frame
      else:
        pair_.events-a.add effect
    expect-not-null held
    ack_ = held

  finish -> none:
    pair_.b.handle-frame ack_ pair_.now pair_.b-effects
    pair_.pump

main:
  test-overflow-preserves-half-open
  test-reopened-listener-rejects-old-ack
  test-expired-ack
  test-full-backlog
  test-reset-before-accept
  print "OK"

listen pair/Pair --backlog/int=4 -> TcpListener:
  return pair.b.tcp-listen PORT --policy=(TcpListenerPolicy --max-half-open=1 --backlog=backlog)

accept pair/Pair listener/TcpListener client/TcpConnection -> TcpConnection:
  connection := pair.b.tcp-accept listener
  expect-not-null connection
  expect-equals STATE-ESTABLISHED connection.state
  expect-equals client.local-port connection.remote-port
  return connection

test-overflow-preserves-half-open:
  pair := Pair
  listener := listen pair
  first := PendingOpen pair
  expect-equals 1 listener.half-open-count
  second := PendingOpen pair
  expect-equals 1 listener.half-open-count
  expect-equals 0 listener.pending-count

  second.finish
  server := accept pair listener second.client
  expect-equals 1 listener.half-open-count
  expect-equals 4 (pair.a.tcp-write second.client "ping" pair.now pair.a-effects)
  pair.pump
  expect-equals "ping" (pair.b.tcp-read server pair.now pair.b-effects).to-string
  expect-equals 4 (pair.b.tcp-write server "pong" pair.now pair.b-effects)
  pair.pump
  expect-equals "pong" (pair.a.tcp-read second.client pair.now pair.a-effects).to-string

  first.finish
  accept pair listener first.client
  expect-equals 0 listener.half-open-count
  expect-equals 0 listener.pending-count

test-reopened-listener-rejects-old-ack:
  pair := Pair
  listener := listen pair
  PendingOpen pair
  old := PendingOpen pair
  pair.b.tcp-close-listener listener pair.now pair.b-effects
  listener = listen pair
  PendingOpen pair
  current := PendingOpen pair

  old.finish
  expect-equals 1 listener.half-open-count
  expect-null (pair.b.tcp-accept listener)

  current.finish
  accept pair listener current.client

test-expired-ack:
  pair := Pair
  listener := listen pair
  PendingOpen pair
  expired := PendingOpen pair
  // Keep the other handshake held while the cookie ages out.
  pair.now += 2 * EPOCH-US
  expired.finish
  expect-equals 1 listener.half-open-count
  expect-null (pair.b.tcp-accept listener)

  current := PendingOpen pair
  current.finish
  accept pair listener current.client

test-full-backlog:
  pair := Pair
  listener := listen pair --backlog=1
  first := PendingOpen pair
  overflow := PendingOpen pair
  first.finish
  expect-equals 1 listener.pending-count

  overflow.finish
  expect-equals 1 listener.pending-count
  expect-equals 1 pair.b.tcp-connection-count
  late := pair.a.tcp-connect SERVER-ADDRESS PORT pair.now pair.a-effects
  pair.pump
  expect-equals STATE-SYN-SENT late.state
  expect-equals 0 listener.half-open-count
  accept pair listener first.client
  expect-null (pair.b.tcp-accept listener)

test-reset-before-accept:
  pair := Pair
  listener := listen pair --backlog=1
  first := PendingOpen pair
  first.finish
  expect-equals 1 listener.pending-count
  pair.a.tcp-abort first.client pair.now pair.a-effects
  pair.pump
  expect-equals 0 listener.pending-count
  expect-null (pair.b.tcp-accept listener)
  next := PendingOpen pair
  next.finish
  accept pair listener next.client
