// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.ethernet
import net.udp

// The QEMU user network maps this address to the host's loopback interface.
HOST ::= net.IpAddress #[10, 0, 2, 2]
TCP-PORT ::= 36_231
UDP-PORT ::= 36_232

main:
  exercise
  print "ETHERNET-DONE"

exercise --rounds/List=[0, 1] -> none:
  try:
    with-timeout --ms=45_000:
      rounds.do: | round/int |
        network := ethernet.open
        try:
          expect-equals #[10, 0, 2, 15] network.address.raw
          expect network.supports-connectivity-events
          initial := monitor.Latch
          network.on-connectivity-changed:: | state/net.Connectivity | initial.set state
          snapshot/net.Connectivity := initial.get
          expect snapshot.is-connected
          expect-equals network.address snapshot.address
          print "ETHERNET-DHCP $round $(network.address)"
          test-tcp network round
          // Both service selectors must share a link. Closing the first
          // client must leave the default network usable.
          shared := net.open
          try:
            expect-equals network.address shared.address
            network.close
            expect network.is-closed
            test-udp shared round
          finally:
            shared.close
        finally:
          if not network.is-closed: network.close
  finally:
    ethernet.reset

test-tcp network/net.Interface round/int:
  socket := network.tcp-connect (net.SocketAddress HOST TCP-PORT)
  try:
    payload := ByteArray 4096: (it + round) & 0xff
    socket.out.write payload
    expect-equals payload (socket.in.read-bytes payload.size)
  finally:
    socket.close

test-udp network/net.Interface round/int:
  socket := network.udp-open
  try:
    peer := net.SocketAddress HOST UDP-PORT
    payload := ByteArray 1200: (255 - it + round) & 0xff
    socket.send (udp.Datagram payload peer)
    response := socket.receive
    expect-not-null response
    expect-equals peer response.address
    expect-equals payload response.data
  finally:
    socket.close
