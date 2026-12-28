// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.tcp show *

import .tcpip-tcp-test show Pair connect

MINUTE ::= 60_000_000

main:
  test-slow-answer
  test-full-close-timeout
  test-keepalive
  print "OK"

/** The peer may take its time to answer a request that ended with a half-close. */
test-slow-answer:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.a.tcp-write client "request" pair.now pair.a-effects
  pair.a.tcp-close-write client pair.now pair.a-effects
  pair.run --until=:: client.state == STATE-FIN-WAIT-2
  pass-time pair 30 * MINUTE
  expect-equals STATE-FIN-WAIT-2 client.state
  pair.b.tcp-write server "answer" pair.now pair.b-effects
  pair.b.tcp-close server pair.now pair.b-effects
  pair.pump
  expect-equals "answer" (pair.a.tcp-read client pair.now pair.a-effects).to-string

/** A connection that nobody reads anymore doesn't wait forever for the peer's FIN. */
test-full-close-timeout:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  pair.a.tcp-close client pair.now pair.a-effects
  pair.run --until=:: client.state == STATE-FIN-WAIT-2
  pass-time pair 3 * MINUTE
  expect-equals STATE-CLOSED client.state
  expect-equals "close-timeout" client.close-reason

/** With keepalive, a half-closed connection notices that the peer is gone. */
test-keepalive:
  pair := Pair --tcp-policy=(TcpPolicy --keepalive-idle-us=10_000_000 --keepalive-interval-us=1_000_000 --keepalive-probes=3)
  parts := connect pair
  client/TcpConnection := parts[1]
  pair.a.tcp-set-keepalive client true pair.now pair.a-effects
  pair.a.tcp-close-write client pair.now pair.a-effects
  pair.run --until=:: client.state == STATE-FIN-WAIT-2
  pass-time pair MINUTE
  expect-equals STATE-FIN-WAIT-2 client.state
  pair.b.set-link-up false pair.now pair.b-effects
  pass-time pair MINUTE
  expect-equals STATE-CLOSED client.state
  expect-equals "timeout" client.close-reason

pass-time pair/Pair us/int -> none:
  end := pair.now + us
  pair.pump
  while pair.now < end:
    next := pair.earliest pair.a.next-deadline pair.b.next-deadline
    pair.now = next ? (max pair.now (min next end)) : end
    pair.a.handle-timeouts pair.now pair.a-effects
    pair.b.handle-timeouts pair.now pair.b-effects
    pair.pump
