// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.tcp
import net.udp

/**
Checks that closing a socket is noticed at any point of an operation that runs
  in a different task.
*/

LOCALHOST ::= net.IpAddress.parse "127.0.0.1"

main:
  network := net.open
  // The number of yields determines how far the other task is when we close the
  // socket.
  30.repeat: | yields/int |
    test-udp-receive network yields
    test-tcp-read network yields
  network.close

test-udp-receive network/net.Client yields/int:
  server := network.udp-open
  client := network.udp-open
  address := net.SocketAddress LOCALHOST server.local-address.port
  done := monitor.Latch
  received := 0
  task::
    error := catch:
      while true:
        message/udp.Datagram? := server.receive
        if not message: break
        received++
    done.set error

  10.repeat: client.send (udp.Datagram #[1, 2, 3] address)
  while received == 0: yield
  yields.repeat: yield
  server.close
  error := with-timeout --ms=10_000: done.get
  // The error if the socket was closed before the call.
  expect (error == null or error == "NOT_CONNECTED")
  client.close

test-tcp-read network/net.Client yields/int:
  server := network.tcp-listen 0
  client := network.tcp-connect "127.0.0.1" server.local-address.port
  socket/tcp.Socket := server.accept
  done := monitor.Latch
  received := 0
  task::
    error := catch:
      while socket.in.read: received++
    done.set error

  client.out.write #[1, 2, 3]
  while received == 0: yield
  yields.repeat: yield
  socket.close
  error := with-timeout --ms=10_000: done.get
  expect (error == null or error == "NOT_CONNECTED")
  client.close
  server.close
