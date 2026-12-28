// Copyright (C) 2026 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor show Latch
import net

main:
  network := net.open
  test-sequential network
  test-burst network
  test-close-while-waiting network
  test-closed network
  network.close

/**
`ServerSocket.accept` must never return null.

The READ state of a server socket is sticky. After the last connection of the
  backlog has been accepted, the next call to `ServerSocket.accept` used to see
  the stale state, find an empty backlog and return null.
*/
test-sequential network/net.Client -> none:
  server := network.tcp-listen 0
  port := server.local-address.port
  CONNECTIONS ::= 5
  task::
    CONNECTIONS.repeat:
      // Make sure the server is waiting in `accept` again.
      sleep --ms=50
      client := network.tcp-connect "127.0.0.1" port
      client.out.write "hello $it"
      client.close
  CONNECTIONS.repeat:
    socket/any := server.accept
    expect-not-null socket
    expect-equals "hello $it" (socket.in.read-string 7)
    socket.close
  server.close

/** Several connections are queued up before the first `accept`. */
test-burst network/net.Client -> none:
  server := network.tcp-listen 0
  port := server.local-address.port
  CONNECTIONS ::= 4
  clients := List CONNECTIONS: network.tcp-connect "127.0.0.1" port
  // Let the connections arrive in the backlog.
  sleep --ms=100
  CONNECTIONS.repeat:
    socket/any := server.accept
    expect-not-null socket
    socket.close
  // There is nothing left to accept. The call must block (and not return
  // null) until another client connects.
  accepted := Latch
  task::
    accepted.set server.accept
  sleep --ms=100
  expect-not accepted.has-value
  late := network.tcp-connect "127.0.0.1" port
  late-socket/any := accepted.get
  expect-not-null late-socket
  late-socket.close
  late.close
  clients.do: it.close
  server.close

test-close-while-waiting network/net.Client -> none:
  server := network.tcp-listen 0
  task::
    sleep --ms=100
    server.close
  exception := catch: server.accept
  expect-not-null exception

test-closed network/net.Client -> none:
  server := network.tcp-listen 0
  server.close
  exception := catch: server.accept
  expect-not-null exception
