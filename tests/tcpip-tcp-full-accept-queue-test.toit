// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.tcp show *
import net.tcpip.tcp-listener show TcpListenerPolicy

import .tcpip-tcp-test show Pair

/** A handshake that completes while the accept queue is full isn't forgotten. */
main:
  pair := Pair
  listener := pair.b.tcp-listen 80 --policy=(TcpListenerPolicy --backlog=1)
  clients := List 2: pair.a.tcp-connect #[10, 0, 0, 2] 80 pair.now pair.a-effects
  pair.pump
  clients.do: | client/TcpConnection |
    expect-equals STATE-ESTABLISHED client.state
    pair.a.tcp-write client "hello" pair.now pair.a-effects
  pair.pump
  expect-equals 1 listener.pending-count
  2.repeat:
    pair.run --until=:: listener.pending-count > 0
    server := pair.b.tcp-accept listener
    pair.run --until=:: server.is-readable
    expect-equals "hello" (pair.b.tcp-read server pair.now pair.b-effects).to-string
  clients.do: | client/TcpConnection |
    expect-equals STATE-ESTABLISHED client.state
  print "OK"
