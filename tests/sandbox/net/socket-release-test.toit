// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A connection is given back by the provider as soon as it has ended in both
  directions or failed, not only when the client closes it: on a classic
  ESP32 the close of a sandbox short of memory failed (OUT_OF_MEMORY or
  QUOTA_EXCEEDED in its close call), the provider kept the connection, its
  socket and buffers until the sandbox ended, and the leaked connections
  filled the provider's limit (opentoit-sandbox-artifacts/net-device-fixes).

- streams that ended in both directions don't count against the policy's
  connection limit, although the sandbox never closes them; a repeated read
  still gets the end of the stream;
- a stream with a pending direction still counts;
- a repeated open with the same token (its reply was lost) returns the same
  stream; a new token opens another.
*/

import expect show *
import net.sandbox
import system.api.sandbox-network show *
import .net-util

main args:
  run-test args --roles={
    "unclosed": :: | arguments/Map |
      network := sandbox.open
      sockets := []
      // The policy allows one connection: every stream ends in both
      // directions and is never closed.
      5.repeat: | i |
        socket := network.tcp-connect "127.0.0.1" arguments["port"]
        socket.out.write "round $i"
        socket.out.close
        expect-equals "round $i" socket.in.read-all.to-string
        // Read again after the end.
        expect-null socket.in.read
        sockets.add socket
      // A stream whose write side stays open still counts.
      open := network.tcp-connect "127.0.0.1" arguments["port"]
      open.out.write "open"
      expect-equals "open" open.in.read.to-string
      expect-equals "NETWORK_QUOTA_EXCEEDED" (catch: network.tcp-connect "127.0.0.1" arguments["port"])
      open.close
      sockets.do: it.close,

    "token": :: | arguments/Map |
      port := arguments["port"]
      client := SandboxNetworkClient SandboxSocketService.SELECTOR
      client.open
      first := client.invoke_ SandboxSocketService.CONNECT-INDEX ["127.0.0.1", port, false, null, 7]
      again := client.invoke_ SandboxSocketService.CONNECT-INDEX ["127.0.0.1", port, false, null, 7]
      expect-equals first again
      other := client.invoke_ SandboxSocketService.CONNECT-INDEX ["127.0.0.1", port, false, null, 8]
      expect-not-equals first other
      // The old shape of the call is refused.
      expect-equals "WRONG_OBJECT_TYPE" (catch: client.invoke_ SandboxSocketService.CONNECT-INDEX ["127.0.0.1", port, false, null])
      client.close,
  }:
    server := EchoServer
    port := server.port
    expect-sandbox "unclosed" {"port": port}
        --network={"allow": ["127.0.0.1:$port"], "connections": 1, "attempts-per-minute": 600}
    wait-for-connections 0
    expect-sandbox "token" {"port": port} --network=["127.0.0.1:$port"]
    wait-for-connections 0
    server.close
