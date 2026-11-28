// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The provider opens the network when it needs it and again after it was
  closed, and closes it when idle. On a classic ESP32 the provider kept its
  first network client forever; after the WiFi closed (`[wifi] closing`)
  every request failed with CONNECT_FAILED for minutes
  (opentoit-sandbox-artifacts/device-net-smoke, run all-H).

The provider runs here with a network that can be closed under it (as the
  network service closes the clients when the WiFi is lost):
- "lost": the provider's network is closed under it after its first
  connection (1.5 s after it was opened); the next request opens it
  again and succeeds;
- "idle": with a short idle time the provider closes the network after its
  last connection; the next request opens it again;
- the small profile opens the network before it offers its services.
*/

import expect show *
import net
import net.sandbox
import .net-util
import ....services.sandbox-network.provider show run-sandbox-network

FAKE-ROLE ::= "fake-network-provider"

main args:
  if args is Map and args["role"] == FAKE-ROLE:
    run-fake-provider args
    return
  run-test args --roles={
    "echo-twice": :: | arguments/Map |
      network := sandbox.open
      2.repeat: | round |
        if round == 1: sleep --ms=arguments["pause-ms"]
        socket := network.tcp-connect "127.0.0.1" arguments["port"]
        socket.out.write "round $round"
        socket.out.close
        expect-equals "round $round" socket.in.read-all.to-string
        socket.close,
  }:
    server := EchoServer
    port := server.port
    policy := ["127.0.0.1:$port"]

    // The network is lost under the provider after its first connection.
    provider := start-provider --network=policy --role=FAKE-ROLE
        --settings={"idle-close-ms": 0, "lose-after-ms": 1500}
    expect-sandbox "echo-twice" {"port": port, "pause-ms": 3000}
    stats := provider-stats
    print "lost: $stats"
    expect-equals 2 stats["opens"]
    expect-equals 0 stats["idle-closes"]
    provider.stop

    // Closed by the provider when idle.
    provider = start-provider --network=policy --settings={"idle-close-ms": 200}
    expect-sandbox "echo-twice" {"port": port, "pause-ms": 600}
    stats = provider-stats
    print "idle: $stats"
    expect-equals 2 stats["opens"]
    expect-equals 1 stats["idle-closes"]
    // And closed again after the second connection.
    with-timeout --ms=10_000:
      while (provider-stats)["idle-closes"] != 2: sleep --ms=50
    provider.stop

    // The small profile opens the network first.
    provider = start-provider --network=policy --profile="small" --settings={"heap": 0}
    stats = provider-stats
    print "small: $stats"
    expect-equals 1 stats["opens"]
    expect-equals 0 stats["connections"]
    provider.stop
    server.close

/**
A provider whose network is closed "lose-after-ms" (a setting) after it was
  first opened, as the network service closes its clients when the WiFi is
  lost.
*/
run-fake-provider args/Map -> none:
  settings := args["settings"].copy
  lose-after := settings["lose-after-ms"]
  settings.remove "lose-after-ms"
  first := true
  run-sandbox-network --network=args["network"] --settings=settings
      --open-network=::
        client := net.open
        if first:
          first = false
          task::
            sleep --ms=lose-after
            client.close
        client
