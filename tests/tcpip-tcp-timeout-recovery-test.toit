// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.tcp show *

import .tcpip-tcp-test show Pair connect

SIZE ::= 14600

main:
  test-lost-window
  test-lost-window --close
  test-lost-window --reopen-slowly
  test-smaller-path-mtu
  print "OK"

/** Loses a whole window of segments. A single timeout must be enough to repair it. */
test-lost-window --close/bool=false --reopen-slowly/bool=false:
  pair := Pair --tcp-policy=(TcpPolicy --receive-capacity=SIZE --send-capacity=SIZE)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  data := ByteArray SIZE: (it * 7 + it / 253) & 0xff
  received := transfer pair client server data  // Opens the congestion window.
  expect-equals data received
  while pair.a-effects.take-first: null

  expect-equals SIZE (pair.a.tcp-write client data pair.now pair.a-effects)
  expect client.unacknowledged-bytes > 5 * 1460
  if close: pair.a.tcp-close-write client pair.now pair.a-effects
  while pair.a-effects.take-first: null  // All are lost.
  start := pair.now
  received = #[]
  pair.run --until=::
    while chunk := pair.b.tcp-read server pair.now pair.b-effects --max-size=(reopen-slowly ? 700 : 1460):
      if chunk.size == 0: break
      received += chunk
    received.size == SIZE and client.unacknowledged-bytes == 0
  expect-equals data received
  expect-equals 1 client.statistics["timeouts"]
  expect pair.now - start < 1_500_000
  if close:
    pair.pump
    expect-equals STATE-FIN-WAIT-2 client.state

/** The segments in flight are too big for the path that is known after the timeout. */
test-smaller-path-mtu:
  pair := Pair --tcp-policy=(TcpPolicy --receive-capacity=SIZE --send-capacity=SIZE)
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  data := ByteArray SIZE: (it * 7 + it / 253) & 0xff
  transfer pair client server data
  pair.a.tcp-write client data pair.now pair.a-effects
  while pair.a-effects.take-first: null
  client.limit-mss_ 1000
  received := #[]
  pair.run --until=::
    while chunk := pair.b.tcp-read server pair.now pair.b-effects: received += chunk
    received.size == SIZE and client.unacknowledged-bytes == 0
  expect-equals data received

transfer pair/Pair client/TcpConnection server/TcpConnection data/ByteArray -> ByteArray:
  received := #[]
  sent := 0
  pair.run --until=::
    if sent < data.size: sent += pair.a.tcp-write client data pair.now pair.a-effects --from=sent
    while chunk := pair.b.tcp-read server pair.now pair.b-effects: received += chunk
    received.size == data.size and client.unacknowledged-bytes == 0
  pair.pump
  return received
