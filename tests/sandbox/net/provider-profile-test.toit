// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The provider's profiles (the small one for devices like a classic ESP32,
  opentoit-sandbox-artifacts/net-device-fixes):
- the choice: small below 192 KB of free system memory at the start,
  normal above, or as configured; settings change single values and are
  checked;
- the small profile allows 2 connections in total, whatever the policy,
  and hands out chunks of at most 1 KB, the data intact;
- a new connection is refused (NETWORK_QUOTA_EXCEEDED) while the system
  has less free memory than the profile's minimum, in both profiles (the
  provider here sees a fake free-memory figure).
*/

import expect show *
import net.sandbox
import system.api.sandbox-network show CHUNK-SIZE
import .net-util
import ....services.sandbox-network.core show Profile
import ....services.sandbox-network.provider show run-sandbox-network

LOW-MEMORY-ROLE ::= "low-memory-provider"

main args:
  if args is Map and args["role"] == LOW-MEMORY-ROLE:
    // The start and the first connection see plenty of free memory, later
    // connections 10 KB.
    calls := 0
    run-sandbox-network --network=args["network"] --profile=args["profile"]
        --settings=args["settings"]
        --free-memory=::
          calls++
          calls <= 2 ? 1 << 20 : 10 * 1024
    return
  run-test args --roles={
    "two": :: | arguments/Map |
      network := sandbox.open
      port := arguments["port"]
      // Two connections, kept open (not ended): the third is refused.
      first := network.tcp-connect "127.0.0.1" port
      second := network.tcp-connect "127.0.0.1" port
      expect-equals "NETWORK_QUOTA_EXCEEDED" (catch: network.tcp-connect "127.0.0.1" port)
      // Chunks of at most 1 KB, the data intact.
      data := pattern 20_000
      task:: first.out.write data
      received := []
      size := 0
      while size < data.size:
        chunk := first.in.read
        expect chunk.size <= 1024
        received.add chunk
        size += chunk.size
      all := ByteArray size
      position := 0
      received.do: | chunk/ByteArray |
        all.replace position chunk
        position += chunk.size
      expect-equals data all
      first.close
      second.close
      // Given back: a new one can be opened.
      third := network.tcp-connect "127.0.0.1" port
      third.close,

    "low-memory": :: | arguments/Map |
      network := sandbox.open
      port := arguments["port"]
      socket := network.tcp-connect "127.0.0.1" port
      expect-equals "NETWORK_QUOTA_EXCEEDED" (catch: network.tcp-connect "127.0.0.1" port)
      socket.close,
  }:
    // The choice of the profile.
    expect-equals "small" (Profile.select null --free=110 * 1024).name
    expect-equals "normal" (Profile.select null --free=4 * 1024 * 1024).name
    expect-equals "small" (Profile.select "small" --free=1 << 30).name
    expect-equals "normal" (Profile.select "normal" --free=0).name
    expect-equals "INVALID_ARGUMENT" (catch: Profile.select "tiny" --free=0)
    expect-equals 2 Profile.SMALL.max-connections
    expect-equals 1024 Profile.SMALL.chunk-size
    expect-equals 1 Profile.SMALL.read-buffers
    expect-equals 8 Profile.NORMAL.max-connections
    expect-equals CHUNK-SIZE Profile.NORMAL.chunk-size
    changed := Profile.SMALL.with-settings {"chunk-size": 1024, "idle-close-ms": 0, "open-first": false}
    expect-equals 1024 changed.chunk-size
    expect-equals 0 changed.idle-close-ms
    expect-not changed.open-first
    expect-equals 2 changed.max-connections
    expect-equals "INVALID_ARGUMENT" (catch: Profile.NORMAL.with-settings {"chunk-size": 100_000})
    expect-equals "INVALID_ARGUMENT" (catch: Profile.NORMAL.with-settings {"max-connections": 0})
    expect-equals "INVALID_ARGUMENT" (catch: Profile.NORMAL.with-settings {"unknown": 1})
    expect-equals "INVALID_ARGUMENT" (catch: Profile.NORMAL.with-settings {"open-first": 1})

    server := EchoServer
    port := server.port
    policy := ["127.0.0.1:$port"]
    // The small profile, without its own heap quota (the 64-bit host's
    // pages are larger than a device's).
    provider := start-provider --network=policy --profile="small" --settings={"heap": 0}
    expect-equals 0 (run-sandbox "two" {"port": port})
    wait-for-connections 0
    provider.stop

    ["normal", "small"].do: | profile |
      provider = start-provider --network=policy --role=LOW-MEMORY-ROLE --profile=profile
          --settings={"heap": 0, "open-first": false}
      expect-equals 0 (run-sandbox "low-memory" {"port": port})
      wait-for-connections 0
      provider.stop
    server.close
