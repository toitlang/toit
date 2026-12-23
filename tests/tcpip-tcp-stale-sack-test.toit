// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show TransmitEffect
import net.tcpip.tcp show TcpConnection

import .tcpip-tcp-test show Pair connect

/**
Selective acknowledgments only name data that is still missing its start.

A block below the cumulative acknowledgment would tell the sender that it has
  sent the data twice (RFC 2883).
*/
main:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  client.no-delay = true
  start := client.send-next_
  4.repeat: pair.a.tcp-write client (ByteArray 100) pair.now pair.a-effects
  frames := []
  pair.a-effects.drain: if it is TransmitEffect: frames.add it.frame
  expect-equals 4 frames.size
  // The segment at 300 comes first, then the one at 100, then the one at 0.
  // The one at 200 stays missing.
  deliver pair frames[3]
  expect-equals [start + 300, start + 400] (sack server)
  deliver pair frames[1]
  expect-equals [start + 100, start + 200, start + 300, start + 400] (sack server)
  deliver pair frames[0]
  expect-equals [start + 300, start + 400] (sack server)
  print "OK"

deliver pair/Pair frame/ByteArray -> none:
  pair.b.handle-frame frame pair.now pair.b-effects

sack connection/TcpConnection -> List:
  return connection.sack-edges_
