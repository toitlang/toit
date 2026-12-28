// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.packet show PacketView
import net.tcpip.tcp show TcpConnection
import net.tcpip.wire.ethernet as ethernet
import net.tcpip.wire.ipv4 as ipv4
import net.tcpip.wire.tcp as tcp

import .tcpip-tcp-test show Pair connect

/**
The two sides disagree about the sequence numbers after a forged segment.

Each side then rejects the acknowledgments of the other one, and answers them.
  They must not do so without an end.
*/
main:
  pair := Pair
  parts := connect pair
  client/TcpConnection := parts[1]
  server/TcpConnection := parts[2]
  pair.pump

  forged := tcp.build server.local-address client.local-address server.local-port client.local-port
      client.receive-next_
      client.send-next_
      tcp.FLAG-ACK | tcp.FLAG-PSH
      5840
      PacketView (ByteArray 100)
  packet := ipv4.build server.local-address client.local-address tcp.PROTOCOL-NUMBER (PacketView forged) --identification=0
  frame := ethernet.build pair.a.hardware-address pair.b.hardware-address ethernet.ETHERTYPE-IPV4 (PacketView packet)
  pair.a.handle-frame frame pair.now pair.a-effects
  expect-equals 100 client.unread-bytes
  pair.now += 40_000  // Delayed ACK.
  pair.a.handle-timeouts pair.now pair.a-effects

  steps := 0
  while pair.step:
    steps++
    expect steps < 100
  print "OK"
