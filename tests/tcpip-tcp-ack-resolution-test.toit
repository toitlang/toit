// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show TransmitEffect
import net.tcpip.tcp show TcpConnection
import net.tcpip.wire.ethernet as ethernet

import .tcpip-tcp-test show Pair connect

/** An acknowledgment that has to wait for ARP gives the peer the time to answer. */
main:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  pair.pump
  pair.now += 10_000_000
  pair.b.neighbors_.clear pair.b-effects
  pair.a.tcp-write client "hello" pair.now pair.a-effects
  pair.a-effects.drain: | effect |
    if effect is TransmitEffect: pair.b.handle-frame effect.frame pair.now pair.b-effects
  pair.now += 40_000  // Delayed ACK.
  10.repeat: pair.b.handle-timeouts pair.now pair.b-effects
  requests := 0
  pair.b-effects.drain: | effect |
    if effect is TransmitEffect:
      expect-equals ethernet.ETHERTYPE-ARP (effect.frame[12] << 8 | effect.frame[13])
      requests++
      pair.a.handle-frame effect.frame pair.now pair.a-effects
  expect-equals 1 requests
  pair.pump
  expect-equals 0 client.unacknowledged-bytes
  print "OK"
