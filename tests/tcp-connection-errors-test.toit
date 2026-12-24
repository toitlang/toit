// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.tcp

main:
  network := net.open
  test-refused network
  test-reset network
  network.close

/**
Tests that other tasks run while a connection is established.

Windows needs about two seconds to report that there is no listener.
*/
test-refused network/net.Client:
  server := network.tcp-listen 0
  port := server.local-address.port
  server.close

  longest := Duration.ZERO
  last := Time.monotonic-us
  ticker := task::
    while true:
      sleep --ms=10
      now := Time.monotonic-us
      longest = max longest (Duration --us=(now - last))
      last = now

  expect-not-null (catch: network.tcp-connect "127.0.0.1" port)
  sleep --ms=50
  ticker.cancel
  expect longest < (Duration --ms=1_000)

/**
Tests that a reset of the connection is an error when reading, and not the end
  of the data.
*/
test-reset network/net.Client:
  server := network.tcp-listen 0
  accepted := monitor.Latch
  task:: accepted.set server.accept
  client := network.tcp-connect "127.0.0.1" server.local-address.port
  peer/tcp.Socket := accepted.get

  // Closing a socket that has unread data resets the connection. Write until all
  // buffers are full.
  catch: with-timeout --ms=500:
    while true: client.out.write (ByteArray 10_000)
  peer.close

  error := catch: with-timeout --ms=10_000:
    // Must not return.
    client.in.read
  // The text must not depend on the platform or on the language of the system.
  expect-equals "Connection reset by peer" error
  client.close
  server.close
