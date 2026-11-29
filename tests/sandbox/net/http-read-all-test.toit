// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Variant H streams response bodies; `read-all` is bounded by the client's
  read-all limit (on a classic ESP32 a sandbox could not hold a 16 KB body
  read whole and died of OUT_OF_MEMORY again and again,
  opentoit-sandbox-artifacts/device-net-smoke):
- a body announced (Content-Length) larger than the limit throws
  BODY_TOO_LARGE before anything is read, and can then be read in chunks;
- a chunked body throws when it exceeds the limit, and the response is
  closed (the connection is given back);
- bodies within the limit are returned whole, with either framing;
- the default limit is DEFAULT-READ-ALL-LIMIT;
- a sandbox with a small heap quota reads a body many times its quota in
  chunks.
*/

import expect show *
import net.sandbox-http
import system.api.sandbox-network show SandboxNetworkClient SandboxSocketService
import .net-util

main args:
  run-test args --roles={
    "limits": :: | arguments/Map |
      base := "http://127.0.0.1:$arguments["port"]"
      client := sandbox-http.open --read-all-limit=4000
      expect-equals 4000 client.read-all-limit
      // Announced and too large: nothing is read, the body can be streamed.
      response := client.get "$base/big?n=10000"
      expect-equals 10000 response.body.content-size
      expect-equals "BODY_TOO_LARGE" (catch: response.body.read-all)
      received := 0
      while chunk := response.body.read: received += chunk.size
      expect-equals 10000 received
      response.close
      // Within the limit, announced.
      response = client.get "$base/big?n=4000"
      expect-equals (pattern 4000) response.body.read-all
      response.close
      // Chunked: unknown length.
      response = client.get "$base/chunked?n=3000"
      expect-null response.body.content-size
      expect-equals (pattern 3000) response.body.read-all
      response.close
      response = client.get "$base/chunked?n=10000"
      expect-equals "BODY_TOO_LARGE" (catch: response.body.read-all)
      // The response was closed: further reads end.
      expect-null response.body.read
      response.close
      // The default.
      expect-equals sandbox-http.DEFAULT-READ-ALL-LIMIT sandbox-http.open.read-all-limit
      client.close,

    "stream": :: | arguments/Map |
      base := "http://127.0.0.1:$arguments["port"]"
      client := sandbox-http.open
      10.repeat:
        response := client.get "$base/big?n=200000"
        received := 0
        while chunk := response.body.read: received += chunk.size
        expect-equals 200000 received
        response.close
      client.close,
  }:
    server := HttpServer
    port := server.port
    network := ["127.0.0.1:$port"]
    expect-sandbox "limits" {"port": port} --network=network
    // 200 KB bodies in a 64 KB heap.
    expect-sandbox "stream" {"port": port} --network=network --quotas={"heap": 64 * 1024}
    // Every connection was given back.
    stats := SandboxNetworkClient SandboxSocketService.SELECTOR
    stats.open
    s := stats.stats
    expect-equals 0 s[s.size - 1]
    stats.close
    server.close
